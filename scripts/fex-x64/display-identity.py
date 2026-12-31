#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Launch the Darwin display from its own bundle, like ARM 0024/0147.

The packaged WSD is a sealed, ad-hoc *template*. Only sign an independent
copy in the runner's private state, never the runtime, a link, or a guest mount.
"""

from contextlib import contextmanager
import hashlib
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import tempfile
import unicodedata
from xml.parsers.expat import ExpatError


TEMPLATE_ID = 'org.finewine.fex-darwin.display'


def _label(value):
    if not isinstance(value, str) or len(value) > 128 or not value.isprintable():
        return None
    name = unicodedata.normalize('NFC', value.strip())
    # One public label, also a single .app filename. Reject rather than
    # "cleaning up" paths, command lines, hidden names or bidi controls.
    if (not name or name.startswith(('.', '-', '~')) or name.endswith('.')
            or re.search(r'[/\\:"<>|*?`;$]|\s-\S|\.exe\s', name, re.I)
            or name.casefold().removesuffix('.app') == 'finewine fex display'
            or len(unicodedata.normalize('NFD', name + '.app').encode()) > 255):
        return None
    return name


def _identity(state, options):
    path = options.get('programIdentity')
    exe = None
    if (isinstance(path, str) and len(path) <= 32767 and path.isprintable()
            and re.fullmatch(r'[A-Za-z]:\\[^/:*?"<>|]+\.exe', path, re.I | re.ASCII)
            and all(part and not part.endswith(('.', ' ')) for part in path[3:].split('\\'))):
        exe = unicodedata.normalize('NFC', path)
    stem = exe.rsplit('\\', 1)[1][:-4] if exe else None
    name = _label(options.get('programName')) or _label(stem) or 'FineWine'
    # Keep the ID stable across launches and renames. Neither a user's path
    # nor a prefix UUID belongs in the plist, a command line or a log.
    key = (exe or name).casefold().encode()
    digest = hashlib.sha256(os.fsencode(state) + b'\0' + key).hexdigest()[:32]
    return name, 'org.finewine.fex-darwin.program.' + digest


def _copy_file(source, dest, limit, *, executable=False):
    if source.parent.resolve(strict=True) != source.parent:
        raise ValueError('redirected display template directory')
    with os.fdopen(os.open(source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as stream:
        info = os.fstat(stream.fileno())
        if (not stat.S_ISREG(info.st_mode) or not 0 < info.st_size <= limit
                or (executable and not info.st_mode & 0o111)):
            raise ValueError('invalid display template file')
        data = stream.read(limit + 1)
        if len(data) != info.st_size:
            raise ValueError('display template changed during copy')
    dest.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with dest.open('xb') as out:
        out.write(data)
        os.fchmod(out.fileno(), 0o700 if executable else 0o600)


def _codesign(app, *args):
    home = str(app.parent)
    try:
        return subprocess.run(['/usr/bin/codesign', *args, app], check=True, timeout=10,
                              env=dict(PATH='/usr/bin:/bin', HOME=home, TMPDIR=home, CFFIXED_USER_HOME=home, LC_ALL='C'),
                              cwd=home, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                              stderr=subprocess.PIPE).stderr
    except (OSError, subprocess.SubprocessError):
        raise ValueError('display bundle signature check or signing failed') from None


def _verify(app, identifier):
    _codesign(app, '--verify', '--strict', f'-R=identifier "{identifier}"')


def _snapshot(source, app):
    # Verify the actual snapshot before signing it, not a path checked before
    # copying. No copytree, aliases, hard links, xattrs or localized plist overrides.
    contents = app / 'Contents'
    for file, limit in [('MacOS/wsd', 32 << 20), ('Info.plist', 65536), ('_CodeSignature/CodeResources', 1 << 20)]:
        _copy_file(source / file, contents / file, limit, executable=file == 'MacOS/wsd')
    try:
        info = plistlib.loads((contents / 'Info.plist').read_bytes())
    except (ValueError, ExpatError, RecursionError, OverflowError):
        raise ValueError('invalid display template plist') from None
    if (not isinstance(info, dict) or info.get('CFBundleExecutable') != 'wsd'
            or info.get('CFBundleIdentifier') != TEMPLATE_ID or info.get('CFBundlePackageType') != 'APPL'):
        raise ValueError('unexpected display template')
    resources = source / 'Resources'
    if os.path.lexists(resources):
        if resources.resolve(strict=True) != resources:
            raise ValueError('redirected display resources')
        for index, entry in enumerate(resources.iterdir()):
            if index >= 256:
                raise ValueError('too many display resources')
            if re.fullmatch(r'[a-z]{2,3}(?:-[A-Za-z]{2,4}){0,2}\.lproj', entry.name):
                file = entry / 'Localizable.strings'
                _copy_file(file, contents / 'Resources' / entry.name / file.name, 65536)
            elif entry.name == 'AppIcon.icns':
                _copy_file(entry, contents / 'Resources' / entry.name, 8 << 20)
            else:
                raise ValueError('unexpected display resource')
    _verify(app, TEMPLATE_ID)
    if b'Signature=adhoc' not in _codesign(app, '--display', '--verbose=2').splitlines():
        raise ValueError('expected an ad-hoc display template')
    return info


@contextmanager
def _display(template, state, options):
    if (template.parts[-3:] != ('Contents', 'MacOS', 'wsd') or template.parents[2].suffix != '.app'
            or template.resolve(strict=True) != template):
        raise ValueError('invalid display template path')
    owner = state.lstat()
    if (not stat.S_ISDIR(owner.st_mode) or owner.st_uid != os.getuid() or owner.st_mode & 0o022
            or state.resolve(strict=True) != state or template.is_relative_to(state)
            or any(part.casefold().endswith('.app') for part in state.parts)):
        raise ValueError('unsafe display state directory')
    name, identifier = _identity(state, options)
    with tempfile.TemporaryDirectory(dir=state, prefix='.display-') as private:
        app = Path(private) / (name + '.app')
        info = _snapshot(template.parents[1], app)
        # Do not inherit handlers, environment overrides or unrelated plist keys.
        keep = ('CFBundleExecutable', 'CFBundlePackageType', 'CFBundleDevelopmentRegion',
                'CFBundleVersion', 'CFBundleShortVersionString', 'NSHighResolutionCapable', 'LSUIElement')
        plist = {k: info[k] for k in keep if k in info}
        plist.update(CFBundleName=name, CFBundleDisplayName=name, CFBundleIdentifier=identifier)
        if (app / 'Contents/Resources/AppIcon.icns').is_file():
            plist['CFBundleIconFile'] = 'AppIcon'
        (app / 'Contents/Info.plist').write_bytes(plistlib.dumps(plist))
        _codesign(app, '--force', '--sign', '-', '--timestamp=none', '--identifier', identifier)
        _verify(app, identifier)
        yield app / 'Contents/MacOS/wsd'


def named_display(stack, template, state, options):
    """Return a private WSD Path. Enter its process in the same ExitStack *after* this call.

    The caller verifies the packaged executable and owns the prefix lock.
    Use the returned path's parents[2].stem as the WSD menu label, not raw options.
    """
    try:
        return stack.enter_context(_display(template, state, options))
    except OSError:
        # run-fex reports errors to the launch log, not just to the local user.
        raise ValueError('cannot stage private display bundle') from None

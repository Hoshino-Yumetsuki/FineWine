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
import struct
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


def _executable(options):
    path = options.get('programIdentity')
    if (isinstance(path, str) and len(path) <= 32767 and path.isprintable()
            and re.fullmatch(r'[A-Za-z]:\\[^/:*?"<>|]+\.exe', path, re.I | re.ASCII)
            and all(part and not part.endswith(('.', ' ')) for part in path[3:].split('\\'))):
        return unicodedata.normalize('NFC', path)
    return None


def _identity(state, options):
    exe = _executable(options)
    stem = exe.rsplit('\\', 1)[1][:-4] if exe else None
    name = _label(options.get('programName')) or _label(stem) or 'FineWine'
    # Keep the ID stable across launches and renames. Neither a user's path
    # nor a prefix UUID belongs in the plist, a command line or a log.
    key = (exe or name).casefold().encode()
    digest = hashlib.sha256(os.fsencode(state) + b'\0' + key).hexdigest()[:32]
    return name, 'org.finewine.fex-darwin.program.' + digest


# Same first-launch heuristic as FineWineCore.PEImports. This is a category
# hint, not a claim that each imported API works on this runner.
_RENDERING = {b'd3d8.dll', b'd3d9.dll', b'd3d10.dll', b'd3d10_1.dll', b'd3d10core.dll',
              b'd3d11.dll', b'd3d12.dll', b'dxgi.dll', b'ddraw.dll', b'vulkan-1.dll', b'opengl32.dll'}


def _renders(fd):
    # Never map a guest-writable file. Read bounded AMD64 PE32+ headers, import
    # descriptors and DLL names only; unrelated strings are not imports.
    image = os.fstat(fd)
    if not stat.S_ISREG(image.st_mode) or image.st_uid != os.getuid() or image.st_nlink != 1:
        return False
    dos = os.pread(fd, 64, 0)
    if dos[:2] != b'MZ' or len(dos) != 64:
        return False
    pe, = struct.unpack_from('<I', dos, 60)
    header = os.pread(fd, 24, pe)
    if pe < 64 or len(header) != 24 or header[:4] != b'PE\0\0':
        return False
    cpu, count, size, flags = struct.unpack_from('<HH12xHH', header, 4)
    if cpu != 0x8664 or not 1 <= count <= 96 or not 112 <= size <= 4096 or flags & 0x2002 != 2:
        return False
    table = os.pread(fd, size + count * 40, pe + 24)
    if len(table) != size + count * 40 or table[:2] != b'\x0b\x02':
        return False
    directories, = struct.unpack_from('<I', table, 108)
    if 112 + directories * 8 > size:
        return False
    sections = [struct.unpack_from('<III', table, size + i * 40 + 12) for i in range(count)]

    def read_rva(rva, length):
        for base, extent, offset in sections:
            delta = rva - base
            if 0 <= delta < extent and offset >= pe + 24 + len(table) and offset + extent <= image.st_size:
                return os.pread(fd, min(length, extent - delta), offset + delta)
        return b''

    for index, stride, field in ((1, 20, 12), (13, 32, 4)):
        if index >= directories:
            continue
        rva, length = struct.unpack_from('<II', table, 112 + index * 8)
        if not rva or length < stride:
            continue
        descriptors = read_rva(rva, min(length, 4096 * stride))
        for pos in range(0, len(descriptors) - stride + 1, stride):
            name, = struct.unpack_from('<I', descriptors, pos + field)
            if not name:
                break
            if index == 13 and not (descriptors[pos] & 1):  # Only RVA-based delay imports.
                continue
            dll, end, _ = read_rva(name, 260).partition(b'\0')
            if end and dll.lower() in _RENDERING:
                return True
    return False


def _imports_rendering(directory, parts):
    # The runner supplies the private request directory or UUID state. Do not
    # traverse guest dosdevices, symlinks, FIFOs or an absolute Windows tail.
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    try:
        if directory.resolve(strict=True) != directory:
            return False
        parent = os.open(directory, flags)
        try:
            for part in parts[:-1]:
                child = os.open(part, flags, dir_fd=parent)
                os.close(parent)
                parent = child
            fd = os.open(parts[-1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
            try:
                return _renders(fd)
            finally:
                os.close(fd)
        finally:
            os.close(parent)
    except (OSError, RuntimeError):
        return False  # Classification cannot make an otherwise valid program fail to start.


def _marked(path):
    try:
        item = path.lstat()
        return (stat.S_ISREG(item.st_mode) and item.st_uid == os.getuid() and item.st_nlink == 1
                and not item.st_mode & 0o077 and not item.st_size)
    except OSError:
        return False


def _game(state, identifier, options, input_file):
    # The plan owns the preference; only runner.py knows that this invocation
    # is a user executable, not a command, tool or built-in graphics probe.
    if (options.get('gameMode') is not True or options.get('gameCandidate') is not True
            or options.get('probe') is not False or options.get('graphics') is not True):
        return False, None
    if input_file is not None:
        # Only inspect the staged copy. Uploaded files with the same basename
        # share a display label, so never persist a marker derived from it.
        if (isinstance(input_file, Path) and input_file.name == 'input.exe' and input_file.parent.parent == state
                and input_file.parent.name.startswith('request-')):
            return _imports_rendering(state, [input_file.parent.name, 'input.exe']), None
        return False, None
    exe = _executable(options)
    if not exe or not exe.lower().startswith('c:\\') or exe.lower().startswith('c:\\windows\\'):
        return False, None
    marker = state / ('.game-' + identifier.rsplit('.', 1)[1] + '.rendered')
    if _marked(marker) or _imports_rendering(state, ['home', 'prefix', 'drive_c', *exe[3:].split('\\')]):
        return True, None
    return False, marker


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
def _display(template, state, options, input_file):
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
        game, learn = _game(state, identifier, options, input_file)
        if game:
            # Same declarations as scripts/lib/make-game-loader.sh. macOS alone
            # decides whether Game Mode activates; no global settings are touched.
            plist.update(LSApplicationCategoryType='public.app-category.games',
                         GCSupportsGameMode=True, LSSupportsGameMode=True)
        elif learn:
            plist['FineWineObserveD3D'] = True
        (app / 'Contents/Info.plist').write_bytes(plistlib.dumps(plist))
        _codesign(app, '--force', '--sign', '-', '--timestamp=none', '--identifier', identifier)
        _verify(app, identifier)
        if not learn:
            yield app / 'Contents/MacOS/wsd'
            return
        # Pin the private owner across the launch. After ExitStack stops WSD,
        # keep only its one-bit receipt, outside the signed app and guest mounts.
        folder = os.open(state, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            if not os.path.samestat(os.fstat(folder), owner):
                raise ValueError('display state directory changed')
            yield app / 'Contents/MacOS/wsd'
            if _marked(app.parent / '.presented-d3d'):
                try:
                    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
                    os.close(os.open(learn.name, flags, 0o600, dir_fd=folder))
                except OSError:
                    pass  # Existing records are immutable; learning is best effort.
        finally:
            os.close(folder)


def named_display(stack, template, state, options, *, input_file=None):
    """Return a private WSD Path. Enter its process in the same ExitStack *after* this call.

    The caller verifies the packaged executable and owns the prefix lock.
    For run-file, input_file is request / 'input.exe', never the original path.
    Only a graphical, non-probe gameCandidate with gameMode set can opt in.
    Use the returned path's parents[2].stem as the WSD menu label, not raw options.
    """
    try:
        return stack.enter_context(_display(template, state, options, input_file))
    except OSError:
        # run-fex reports errors to the launch log, not just to the local user.
        raise ValueError('cannot stage private display bundle') from None

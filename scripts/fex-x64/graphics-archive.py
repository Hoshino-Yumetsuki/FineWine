# SPDX-License-Identifier: LGPL-2.1-or-later
"""Apply FineWine DXMT 0022 to the native bridge after the FEX graphics series.

The native target builds winemetal_unix.c directly. Its pointers are already
host pointers and 0007 counts pipeline activity in the D3D callers. Reuse the
archive, byte-budget and PSO fallback code without importing Wine thunks or
counting pipeline builds twice. Both the normal and --d3d12 builds use this.
"""

import re


BRIDGE = 'src/winemetal/unix/winemetal_unix.c'
PIPELINES = ('Compute', 'Render', 'MeshRender')


def _native_body(hunk, side):
    text = ''.join(line[1:] for line in hunk.splitlines(keepends=True) if line.startswith((' ', side)))
    text = text.replace('WMT_HOSTPTR(info->binary_archives_for_lookup.ptr)', 'info->binary_archives_for_lookup.ptr')
    text = re.sub(r'FW_GAME_COMPILE\(([^;]+)\);', r'\1;', text)
    if 'FW_GAME_COMPILE' in text or 'WMT_HOSTPTR' in text:
        raise ValueError('unexpected DXMT Wine pipeline wrapper')
    # Neptune workers do not necessarily run atexit. A successful Metal
    # FailOnBinaryArchiveMiss lookup is proof; loading a chunk is not.
    if side == '+':
        hit = 'atomic_fetch_add(&fw_dxmt_archive.hits, 1);'
        if text.count(hit) != 1:
            raise ValueError('unexpected DXMT archive hit path')
        text = text.replace(hit, 'fw_dxmt_archive_hit();')
    # Never bind the archive created by the first device to a different one.
    return text.replace('use_fw_archive = fw_dxmt_archive.on;',
                        'use_fw_archive = fw_dxmt_archive.on && fw_dxmt_archive.device == device;')


def _archive(hunk):
    code = ''.join(line[1:] for line in hunk.splitlines(keepends=True) if line.startswith('+'))

    def replace(old, new):
        nonlocal code
        if code.count(old) != 1:
            raise ValueError(f'unexpected DXMT archive source at {old!r}')
        code = code.replace(old, new)

    # Neptune can have several workers per prefix. Only the supervisor may
    # clean stale temporary files, before starting any of those workers.
    replace('''      if (startup && [name hasSuffix:@".tmp"]) {
        [fm removeItemAtPath:full error:nil];
        continue;
      }
''', '')
    # Do not open symlinks or recursively remove a directory named *.mtlarchive.
    replace('NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];',
            '''NSDictionary *attrs = [fm attributesOfItemAtPath:full error:NULL];
      if (![attrs[NSFileType] isEqualToString:NSFileTypeRegular])
        continue;''')
    replace('[fm removeItemAtPath:path error:nil];', 'unlink([path fileSystemRepresentation]);')
    # Another worker may have already reclaimed a chunk in this snapshot.
    replace('[fm removeItemAtPath:entry[@"path"] error:NULL]',
            'unlink([entry[@"path"] fileSystemRepresentation]) == 0 || errno == ENOENT')
    # Compilation threads race the first device setup, and the timer reads the
    # last flush time outside the serialization gate.
    replace('bool initialized;', '_Atomic bool initialized;')
    replace('uint64_t last_write_ns;', '_Atomic uint64_t last_write_ns;')
    # A fully warm run writes no chunk, so 0022's write diagnostic alone would
    # never report the result of a successful cross-process lookup.
    flush = '  fw_dxmt_archive_flush(0, 3000000000ull);'
    replace(flush, flush + r"""
  if (fw_dxmt_archive.log_enabled)
    fprintf(stderr, "dxmt-archive: finished hits=%u misses=%u\n",
            atomic_load(&fw_dxmt_archive.hits), atomic_load(&fw_dxmt_archive.misses));""")
    code += r"""
static inline void fw_dxmt_archive_hit(void) {
  if (atomic_fetch_add(&fw_dxmt_archive.hits, 1) == 0 && fw_dxmt_archive.log_enabled)
    fprintf(stderr, "dxmt-archive: first Metal lookup hit\n");
}
"""
    return '#include <errno.h>\n' + code.replace('error:nil', 'error:NULL')


def apply(src, patch):
    """As in build-dxmt-native.sources, edit only the temporary source export."""
    path = src / BRIDGE
    if path.is_symlink() or not path.is_file() or patch.is_symlink() or not patch.is_file():
        raise ValueError('expected regular DXMT bridge and archive patch')
    source = path.read_text()
    parts = re.split(r'(?m)^@@ [^\n]*? @@([^\n]*)\n', patch.read_text())
    anchor = '#include "../airconv_thunks.h"\n'
    if (len(parts) != 9 or not parts[0].endswith(f'--- a/{BRIDGE}\n+++ b/{BRIDGE}\n') or
            source.count(anchor) != 1 or 'fw_dxmt_archive' in source):
        raise ValueError('unexpected DXMT native archive inputs')
    for kind, heading, hunk in zip(PIPELINES, parts[3::2], parts[4::2]):
        name = f'_MTLDevice_new{kind}PipelineState(void *obj) {{'
        if heading.strip() != name or source.count(name) != 1:
            raise ValueError(f'unexpected DXMT {kind} pipeline')
        start = source.index(name)
        end = source.index('\n}', start) + 2
        # Native wraps the Objective-C call on different lines. Require the
        # entire preimage inside this function, ignoring only whitespace.
        before = r'\s+'.join(map(re.escape, _native_body(hunk, '-').split()))
        match = re.compile(before).search(source, start, end)
        if not match:
            raise ValueError(f'DXMT native {kind} pipeline no longer matches 0022')
        source = source[:match.start()] + _native_body(hunk, '+').strip() + source[match.end():]
    path.write_text(source.replace(anchor, anchor + _archive(parts[2])))

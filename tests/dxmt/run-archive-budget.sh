#!/usr/bin/env bash
# Test the byte budget in the patched DXMT bridge without launching a game.
# Usage: tests/dxmt/run-archive-budget.sh [patched DXMT tree, default build/dxmt-src]
# Uses only temporary files. An obsolete file limit must not affect retention.
set -euo pipefail
repo="$(cd "$(dirname "$0")/../.." && pwd)"
source_file="${1:-$repo/build/dxmt-src}/src/winemetal/unix/winemetal_unix.c"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# Compile the actual reader and pruning functions, with no Wine or Metal dependencies.
python3 -I - "$source_file" "$work/budget.m" <<'PYTEST'
from pathlib import Path
import sys
text = Path(sys.argv[1]).read_text()
if 'FW_DXMT_PIPELINE_ARCHIVE_MAX_FILES' in text or 'fw_dxmt_archive.max_files' in text:
    raise SystemExit('DXMT still has a file count limit')

def function(name):
    start = text.index(name + '(')
    start = text.rindex('\nstatic ', 0, start)
    return text[start:text.index('\n}', start) + 2]

Path(sys.argv[2]).write_text(r'''
#import <Foundation/Foundation.h>
#include <stdint.h>
#include <stdbool.h>
static struct { NSString *dir; uint64_t max_bytes; } fw_dxmt_archive;
''' + function('fw_dxmt_archive_max_bytes') + function('fw_dxmt_archive_prune') + r'''
int main(int argc, char **argv) {
  if (argc != 3) return 2;
  @autoreleasepool {
    fw_dxmt_archive.dir = [NSString stringWithUTF8String:argv[1]];
    fw_dxmt_archive.max_bytes = fw_dxmt_archive_max_bytes();
    fw_dxmt_archive_prune(atoi(argv[2]) != 0);
    printf("%llu\n", (unsigned long long)fw_dxmt_archive.max_bytes);
  }
  return 0;
}
''')
PYTEST
clang -fblocks -fno-objc-arc -framework Foundation "$work/budget.m" -o "$work/budget"
python3 -I - "$work" <<'PYTEST'
from pathlib import Path
import os
import subprocess
import sys

work = Path(sys.argv[1])
folder = work / 'archives'
folder.mkdir()
mib = 1 << 20

def prune(limit, startup=False):
    env = dict(os.environ, FW_DXMT_PIPELINE_ARCHIVE_MAX_FILES='1')
    key = 'FW_DXMT_PIPELINE_ARCHIVE_MAX_MB'
    if limit is None:
        env.pop(key, None)
    else:
        env[key] = limit
    return int(subprocess.check_output([work / 'budget', folder, str(int(startup))], env=env))

for invalid in (None, '', '-1', '4G', str(1 << 44)):
    assert prune(invalid) == 32768 * mib
files = [folder / f'{i}.mtlarchive' for i in range(260)]
for i, f in enumerate(files):
    f.write_bytes(bytes(4096))
    os.utime(f, (1700000000 + i,) * 2)
other = folder / 'other.bin'
other.write_bytes(bytes(mib))
assert prune('0', True) == 0 and all(f.exists() for f in files)
assert prune('2') == 2 * mib and all(f.exists() for f in files)
assert prune('1', True) == mib
assert set(folder.glob('*.mtlarchive')) == set(files[4:])
assert prune('1') == mib and all(f.exists() for f in files[4:])
extra = folder / 'new.mtlarchive'
extra.write_bytes(b'x')
assert prune('1') == mib
assert set(folder.glob('*.mtlarchive')) == set(files[5:] + [extra])
assert other.stat().st_size == mib
print('DXMT: 260 retained unlimited and below budget; 256 at 1 MiB; one byte over evicted only the oldest chunk')
PYTEST

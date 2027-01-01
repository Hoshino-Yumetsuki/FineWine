# SPDX-License-Identifier: LGPL-2.1-or-later
"""Offline 0036 port checks: no Wine, FEX process, real file remap or large allocation.

Set FEX_DARWIN_SOURCE to a local checkout of the LKD commit pinned by build-host.sh.
The C harness uses the actual LKD functions with a 48 KiB buffer and counted I/O.
"""

import os
from pathlib import Path
import re
import runpy
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
LAB = runpy.run_path(str(ROOT / 'tests/runtime/fex-x64-zero-pages.py'))
LKD = Path(os.getenv('FEX_DARWIN_SOURCE', ROOT / 'build/fex-darwin/lkd'))
BUILD = (ROOT / 'scripts/fex-x64/build-host.sh').read_text()
PIN, = re.findall(r'^LKD_SHA=([0-9a-f]{40})\b', BUILD, re.M)


def function(text, signature):
    start = text.index('\n' + signature) + 1
    return text[start:text.index('\n}', start) + 2] + '\n'


def run_c(code):
    with tempfile.TemporaryDirectory() as tmp:
        env = dict(PATH=os.environ['PATH'], HOME=tmp, TMPDIR=tmp, CLANG_MODULE_CACHE_PATH=tmp)
        exe = Path(tmp) / 'test'
        subprocess.run(['cc', '-std=c11', '-Wall', '-Werror', '-x', 'c', '-', '-o', exe],
                       cwd=tmp, env=env, input=code, text=True, check=True, timeout=30)
        return subprocess.check_output([exe], cwd=tmp, env=env, timeout=5, text=True).splitlines()


def lkd_sources():
    # Only read the pinned objects, and apply the project's mm changes in a disposable directory.
    with tempfile.TemporaryDirectory() as tmp:
        tree = Path(tmp).resolve()
        env = dict(PATH=os.environ['PATH'], HOME=tmp, TMPDIR=tmp, GIT_CEILING_DIRECTORIES=str(tree.parent),
                   GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=os.devnull, GIT_NO_LAZY_FETCH='1',
                   GIT_ALLOW_PROTOCOL='', GIT_NO_REPLACE_OBJECTS='1', GIT_OPTIONAL_LOCKS='0')
        files = ('lkd/src/mm/mm.c', 'lkd/src/mm/window.c', 'lkd/src/mm/sys.c')
        for name in files:
            body = subprocess.check_output(['git', '-C', LKD.resolve(), 'cat-file', 'blob', f'{PIN}:{name}'],
                                           cwd=tree, env=env, timeout=10)
            (tree / name).parent.mkdir(parents=True, exist_ok=True)
            (tree / name).write_bytes(body)
        for patch in sorted((ROOT / 'patches/fex-darwin/kernel').glob('*.patch')):
            data = patch.read_text()
            if any(f'+++ b/{name}\n' in data for name in files):
                subprocess.run(['git', 'apply', '--no-index', '--whitespace=error', *('--include=' + f for f in files),
                                patch], cwd=tree, env=env, check=True, timeout=10)
        return tuple((tree / name).read_text() for name in files)


class ZeroPages(unittest.TestCase):
    def test_shared_initialization_does_not_fail_closed_on_unlink_or_cloexec(self):
        # Do not create a real file. A production port must not publish a
        # writable backing descriptor when unlink or close-on-exec fails.
        init = function(LAB['shared_helpers'](), 'static void zero_pages_init(')
        lines = run_c(INIT_STUB + init + INIT_CASES)
        self.assertEqual(lines, ['unlink failure: fd=5', 'cloexec failure: fd=5'])

    def test_shared_mapping_failure_is_not_reported(self):
        # Characterize the existing void helper, including its anonymous fallback.
        # Both failures together are a port blocker, not a recommended error policy.
        mapper = function(LAB['shared_helpers'](), 'static void zero_pages_map(')
        self.assertEqual(run_c(MAP_STUB + mapper + MAP_CASES), ['file=2 fallback=2 failures=2'])

    @unittest.skipUnless((LKD / '.git').exists(), 'provide FEX_DARWIN_SOURCE for pinned LKD checks')
    def test_private_file_discard_refills_instead_of_releasing(self):
        mm, window, sys = lkd_sources()
        self.assertIn('return discard(mm, v, s, e);', sys)
        self.assertIn('mm_discard_range(mm, v, s, e)', sys)
        functions = (function(mm, 'int mm_fill(') + function(mm, 'int mm_discard_range(') +
                     function(mm, 'static int direct_ok(') + function(window, 'int mm_host_prot_of('))
        lines = run_c(MM_STUB + functions + MM_CASES)
        self.assertEqual(lines, ['anon: pread=0 reset=49152', 'file: pread=49152 reset=0',
                                 'partial: pread=4096 reset=0'])


INIT_STUB = r'''
#include <assert.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static int zero_pages_fd = -1, fail;
static const size_t zero_pages_size = 16384;
static const char *setting;
#define getenv(k) (!strcmp((k), "FINEWINE_ZERO_PAGES") ? setting : NULL)
#define mkstemp(p) 5
#define close(fd) ((void)(fd))
static int simulate(int op) { return fail == op ? -1 : 0; }
#define unlink(p) simulate(1)
#define ftruncate(fd,n) ((n) == zero_pages_size ? simulate(2) : -1)
#define fcntl(fd,cmd,flags) simulate(3)
'''

INIT_CASES = r'''
int main(void)
{
    zero_pages_init();
    assert(zero_pages_fd == -1);
    setting = "1";
    fail = 2;
    zero_pages_init();
    assert(zero_pages_fd == -1);
    fail = 1;
    zero_pages_init();
    printf("unlink failure: fd=%d\n", zero_pages_fd);
    zero_pages_fd = -1;
    fail = 3;
    zero_pages_init();
    printf("cloexec failure: fd=%d\n", zero_pages_fd);
}
'''

MAP_STUB = r'''
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/mman.h>
#ifndef MAP_ANON
#define MAP_ANON 0x20
#endif
#define min(a,b) ((a) < (b) ? (a) : (b))
typedef uintptr_t UINT_PTR;
static const UINT_PTR host_page_mask = 4095;
static const size_t zero_pages_size = 16384;
static const int zero_pages_fd = 5;
static int files, fallback, failures, fail;
static void *record(void *address, size_t len, int prot, int flags, int fd, int offset)
{
    assert(offset == 0 && len == zero_pages_size && prot == PROT_NONE);
    if (flags & MAP_ANON) {
        assert(fd == -1 && flags == (MAP_ANON | MAP_PRIVATE | MAP_FIXED));
        fallback++;
        if (fail == 2) failures++;
        return fail == 2 ? MAP_FAILED : address;
    }
    assert(fd == zero_pages_fd && flags == (MAP_PRIVATE | MAP_FIXED));
    files++;
    return fail ? MAP_FAILED : address;
}
#define mmap record
'''

MAP_CASES = r'''
int main(void)
{
    _Alignas(16384) static char pages[32768];
    for (fail = 0; fail <= 2; ++fail) {
        files = fallback = failures = 0;
        zero_pages_map(pages, sizeof(pages), PROT_NONE);
        assert(files == 2 && fallback == (fail ? 2 : 0));
    }
    printf("file=%d fallback=%d failures=%d\n", files, fallback, failures);
}
'''

MM_STUB = r'''
#include <assert.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/types.h>
#include <sys/mman.h>
#define GP 4096ull
#define HP_DOWN(x) ((x) & ~(mm_hps - 1))
#define HP_UP(x) (((x) + mm_hps - 1) & ~(mm_hps - 1))
#define LKD_HOST_ERR() (-errno)
enum { LX_PROT_READ=1, LX_PROT_WRITE=2, LX_PROT_EXEC=4, MB_FILE=1, VF_HOSTSHARED=2 };
static const uint64_t mm_hps = 4 * GP;
static unsigned char bytes[12 * GP];
static size_t filled, reset;
typedef struct { int unused; } lkd_mm;
struct mm_backing { int kind, host_fd; uint64_t hbias, file_size; };
typedef struct { uint64_t start, pgoff; struct mm_backing *bk; } mm_vma;
struct mm_mapreq { struct mm_backing *bk; uint64_t addr, pgoff; unsigned vflags; };
static unsigned char *mm_h(uint64_t off) { assert(off < sizeof(bytes)); return bytes + off; }
static int mm_temp_access(lkd_mm *mm, uint64_t s, uint64_t e, int write)
{
    assert(s < e && e <= sizeof(bytes) && write);
    return 0;
}
static int mm_host_reset(uint64_t s, uint64_t n)
{
    assert(s + n <= sizeof(bytes) && HP_DOWN(s) == s && HP_DOWN(n) == n);
    reset += n;
    memset(mm_h(s), 0, n);
    return 0;
}
static int page_hostshared(lkd_mm *mm, uint64_t p) { return 0; }
static ssize_t record_read(int fd, void *p, size_t n, off_t off)
{
    assert(fd == 3 && off >= 0 && (uint64_t)off + n <= sizeof(bytes) && p == mm_h(off));
    filled += n;
    memset(p, 0, n);
    return n;
}
#define pread record_read
'''

MM_CASES = r'''
int main(void)
{
    lkd_mm mm = {0};
    mm_vma v = {0};
    struct mm_backing file = {.kind=MB_FILE, .host_fd=3, .file_size=sizeof(bytes)};
    struct mm_mapreq rq = {.bk=&file};
    for (uint64_t i = 0; i < mm_hps; i += GP) {
        rq.addr = i;
        rq.pgoff = 0;
        assert(direct_ok(&rq) == (i == 0));
        rq.pgoff = i;
        assert(direct_ok(&rq));
    }
    for (unsigned p = 0; p < 8; ++p) {
        int host = mm_host_prot_of(p);
        assert(!(host & PROT_EXEC));
        assert(!!(host & PROT_WRITE) == !!(p & LX_PROT_WRITE));
        assert(!!(host & PROT_READ) == !!p);
    }
    assert(!mm_discard_range(&mm, &v, 0, sizeof(bytes)));
    printf("anon: pread=%zu reset=%zu\n", filled, reset);
    filled = reset = 0;
    v.bk = &file;
    assert(!mm_discard_range(&mm, &v, 0, sizeof(bytes)));
    printf("file: pread=%zu reset=%zu\n", filled, reset);
    filled = reset = 0;
    memset(bytes, 0x77, sizeof(bytes));
    assert(!mm_discard_range(&mm, &v, GP, 2 * GP));
    for (size_t i = 0; i < sizeof(bytes); ++i) assert(bytes[i] == (i >= GP && i < 2 * GP ? 0 : 0x77));
    printf("partial: pread=%zu reset=%zu\n", filled, reset);
}
'''

if __name__ == '__main__':
    unittest.main()

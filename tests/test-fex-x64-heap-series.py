# SPDX-License-Identifier: LGPL-2.1-or-later
"""Exercise the 0058 projection offline with a host C compiler, without a Wine tree or prefix."""

from pathlib import Path
import re
import runpy
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
HEAP = runpy.run_path(str(ROOT / 'scripts/fex-x64/heap-series.py'))
PATCH, = (ROOT / 'patches/runtime').glob('0058-*.patch')
LFH, = (ROOT / 'patches/runtime').glob('0185-*.patch')
FILES = ('dlls/ntdll/heap.c', 'dlls/ntdll/loader.c', 'dlls/ntdll/ntdll_misc.h',
         'dlls/ntdll/unix/system.c', 'dlls/ntdll/unix/unix_private.h', 'dlls/ntdll/unix/thread.c',
         'dlls/ntdll/unix/file.c', 'dlls/ntdll/unix/loader.c', 'dlls/ntdll/unix/virtual.c')


def sections(diff):
    return {part.split(' b/', 1)[0]: part for part in diff.split('diff --git a/')[1:]}


def additions(diff):
    return ''.join(line[1:] for line in diff.splitlines(keepends=True)
                   if line.startswith('+') and not line.startswith('+++ '))


def hunk_body(diff, marker, *, context=False):
    hunk, = (part for part in diff.split('@@ -')[1:] if marker in part)
    prefixes = ('+', ' ') if context else ('+',)
    return ''.join(line[1:] for line in hunk.splitlines(keepends=True) if line.startswith(prefixes))


def run_c(source, *flags):
    with tempfile.TemporaryDirectory() as tmp:
        exe = Path(tmp) / 'test'
        subprocess.run(['cc', '-std=c11', '-Wall', '-Werror', *flags, '-x', 'c', '-', '-o', exe],
                       cwd=tmp, text=True, input=source, check=True, timeout=30)
        subprocess.run([exe], cwd=tmp, check=True, timeout=5)


class HeapSeries(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.diff = HEAP['adapt'](PATCH)
        cls.files = sections(cls.diff)

    def test_only_reviewed_paths_and_controls(self):
        self.assertTrue(HEAP['required'](PATCH))
        self.assertEqual(HEAP['SERIES'], ('0058',))
        self.assertEqual(HEAP['FILES'], {'0058': FILES})
        self.assertEqual(re.findall(r'^diff --git a/(\S+) b/(\S+)$', self.diff, re.M), [(f, f) for f in FILES])
        for prefix in ('--- a/', '+++ b/'):
            self.assertEqual(tuple(line[len(prefix):] for line in self.diff.splitlines() if line.startswith(prefix)), FILES)
        added = additions(self.diff)
        self.assertEqual(set(re.findall(r'\bWINE_[A-Z_]+', added)), {
            'WINE_HEAP_DELAY_FREE', 'WINE_HEAP_ZERO_MEMORY', 'WINE_HEAP_TOP_DOWN', 'WINE_CPU_TOPOLOGY',
            'WINE_DISABLE_SFN', 'WINE_RAM_REPORTING_BIAS'})
        self.assertEqual(re.findall(r'\bgetenv\( "([^"]+)" \)', added),
                         ['WINE_CPU_TOPOLOGY', 'WINE_DISABLE_SFN', 'WINE_RAM_REPORTING_BIAS'])
        self.assertNotRegex(added, r'(?i)exports?|wintrust|msync|sysctl|architecture|cpuid|setaffinity|_machine|\.spec\b')
        for file in FILES[3:]:
            self.assertNotIn('L"', additions(self.files[file]))  # Linux wchar_t is not Wine WCHAR.

    def test_changed_ambiguous_or_redirected_inputs_fail_closed(self):
        for other in (PATCH.with_name('0059-other.patch'), ROOT / 'patches/fex-darwin' / PATCH.name):
            self.assertFalse(HEAP['required'](other))
            with self.assertRaises(ValueError):
                HEAP['adapt'](other)
        original = PATCH.read_text()
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'runtime' / PATCH.name
            path.parent.mkdir()
            for broken in ('', original * 2, original.replace('heap_zero_hack', 'other'),
                           original.replace('WINE_CPU_TOPOLOGY', 'OTHER'),
                           original.replace('WINE_DISABLE_SFN', 'OTHER'),
                           original.replace('ram_reporting_bias', 'other'),
                           original.replace('+    WCHAR buffer[8];', '+    unrelated();\n+    WCHAR buffer[8];')):
                path.write_text(broken)
                with self.assertRaises(ValueError):
                    HEAP['adapt'](path)
            path.unlink()
            path.symlink_to(PATCH)
            with self.assertRaises(ValueError):
                HEAP['adapt'](path)

    def test_shared_heap_and_lfh_prerequisite(self):
        original = sections(PATCH.read_text())
        heap, loader, header = (self.files[f] for f in FILES[:3])
        self.assertEqual(heap, original[FILES[0]])
        self.assertEqual(header, original[FILES[2]])
        for flag in ('delay_heap_free', 'heap_zero_hack', 'heap_top_down_hack'):
            self.assertIn(f'BOOL {flag} = FALSE;', additions(heap))
            self.assertIn(f'extern BOOL {flag};', additions(header))
        self.assertIn('heap_top_down_hack ? MEM_RESERVE | MEM_TOP_DOWN : MEM_RESERVE', additions(heap))
        self.assertIn('if (heap_zero_hack) flags |= HEAP_ZERO_MEMORY;', additions(heap))
        self.assertIn('if (!delay_heap_free && InterlockedCompareExchange', additions(heap))
        # 0185 consumes the delayed-free guard, then keeps the LFH disabled for that policy.
        followup = LFH.read_text()
        guard = hunk_body(heap, 'heap->pending_free &&')
        self.assertIn(''.join('-' + line for line in guard.splitlines(keepends=True)), followup)
        self.assertIn('if ((heap->flags & HEAP_GROWABLE) && !delay_heap_free)', additions(followup))
        self.assertRegex(loader, r'peb->LoaderLock\s*= &loader_section;\n\+ +finewine_heap_init\(\);\n'
                                 r' +peb->ProcessHeap\s*= RtlCreateHeap')

    def test_exact_utf16_heap_switches_are_independent(self):
        # Use the emitted globals and both loader functions. Only the environment lookup is a stub.
        globals_ = hunk_body(self.files[FILES[0]], 'BOOL delay_heap_free')
        helpers = hunk_body(self.files[FILES[1]], 'static BOOL finewine_env_is_one')
        run_c(PE_ENV + globals_ + helpers + PE_CASES, '-fshort-wchar')

    def test_linux_count_validation_and_clamp(self):
        system = self.files[FILES[3]]
        parser = hunk_body(system, 'static unsigned int finewine_cpu_limit')
        clamp = hunk_body(system, 'cpu_count_limit = finewine_cpu_limit();')
        self.assertIn('extern unsigned int cpu_count_limit;', additions(self.files[FILES[4]]))
        self.assertLess(system.index('cpu_count_limit = finewine_cpu_limit();'), system.index('init_cpu_model();'))
        run_c(LINUX + UNIX_ENV + parser + COUNT_CASES.replace('/* clamp */', clamp))

    def test_linux_masks_counters_and_host_cpu_path(self):
        system, thread = self.files[FILES[3]], self.files[FILES[5]]
        # Supply synthetic host IDs and bitmaps, not the test machine's CPU topology.
        source = MASK_CASES.replace('/* clip */', hunk_body(system, '*mask &= get_system_affinity_mask()'))
        source = source.replace('/* online */', hunk_body(system, 'physical_package_id'))
        source = source.replace('/* performance */', hunk_body(system, 'id > out_cpus'))
        source = source.replace('/* current */', hunk_body(thread, 'sched_getcpu()'))
        source = source.replace('/* affinity */', hunk_body(thread, 'ThreadAffinityMask', context=True))
        self.assertIn('thread_mask = (ULONG_PTR)1 << i;', additions(system))
        run_c(LINUX + source)

    def test_file_memory_options_are_independent_and_initialized_before_shared_data(self):
        header, loader = self.files[FILES[4]], self.files[FILES[7]]
        self.assertIn('extern BOOL disable_sfn;', additions(header))
        self.assertIn('extern long long ram_reporting_bias;', additions(header))
        for assignment in ('disable_sfn =', 'ram_reporting_bias ='):
            self.assertLess(loader.index(assignment), loader.index('server_init_process( data );'))
            self.assertLess(loader.index(assignment), loader.index('virtual_map_user_shared_data();'))
        decl, init = re.split(r'(?=^    const char \*sfn = getenv)', additions(loader), flags=re.M)
        run_c(FILE_MEMORY_ENV.replace('/* declarations */', decl).replace('/* init */', init))

    def test_short_names_disable_both_enumeration_and_alias_lookup(self):
        file = self.files[FILES[6]]
        self.assertTrue(file.startswith(sections(PATCH.read_text())[FILES[6]]))
        source = SHORT_NAME_CASES.replace('/* enumerate */', hunk_body(file, 'if (disable_sfn)'))
        run_c(source.replace('/* lookup */', hunk_body(file, '!disable_sfn')))

    def test_memory_load_rounds_only_after_scaling_page_counts(self):
        patch = ROOT / 'patches/fex-darwin/abi12/0022-file-memory-options.patch'
        body = sections(patch.read_text())['dlls/kernelbase/memory.c']
        # Compile the actual changed statements, including the availability bound.
        logic = hunk_body(body, 'dwMemoryLoad')
        run_c(r"""
#include <stdint.h>
#include <assert.h>
#define min(a,b) ((a) < (b) ? (a) : (b))
static unsigned int load(uint32_t total, uint32_t available)
{
    struct { uint32_t AvailablePages; } perf_info = { available };
    struct { uint64_t ullTotalPhys, ullAvailPhys; unsigned int dwMemoryLoad; }
        out = {total, 0, 0}, *status = &out;
    /* load */
    assert(status->ullAvailPhys <= total);
    return status->dwMemoryLoad;
}
int main(void)
{
    assert(load(0, 0) == 0);
    assert(load(1, 0) == 100);
    assert(load(1, 1) == 0);
    assert(load(3, 1) == 66);
    assert(load(3, 4) == 0);
    assert(load(UINT32_MAX, 0) == 100);
    assert(load(UINT32_MAX, 1) == 99);
}
""".replace('/* load */', logic))

    def test_physical_pages_and_linux_performance_counters_agree(self):
        system, virtual = self.files[FILES[3]], self.files[FILES[8]]
        self.assertLess(system.index('freeram = mem_available;'), system.index('if (ram_reporting_bias)'))
        self.assertLess(virtual.index('if (ram_reporting_bias)'), virtual.index('info->MmNumberOfPhysicalPages'))
        source = RAM_CASES.replace('/* performance */', hunk_body(system, 'if (ram_reporting_bias)'))
        run_c(source.replace('/* physical */', hunk_body(virtual, 'if (ram_reporting_bias)')))


PE_ENV = r'''
#include <assert.h>
#include <stddef.h>
#include <string.h>
typedef int BOOL;
typedef wchar_t WCHAR;
#define FALSE 0
_Static_assert(sizeof(WCHAR) == 2, "PE UTF-16");
typedef struct { unsigned short Length, MaximumLength; WCHAR *Buffer; } UNICODE_STRING;
static const char *values[3];
static const char *names[] = {"WINE_HEAP_DELAY_FREE", "WINE_HEAP_ZERO_MEMORY", "WINE_HEAP_TOP_DOWN"};

static void RtlInitUnicodeString(UNICODE_STRING *name, const WCHAR *s) { name->Buffer = (WCHAR *)s; }
static int RtlQueryEnvironmentVariable_U(void *env, UNICODE_STRING *name, UNICODE_STRING *value)
{
    assert(!env);
    for (int i = 0; i < 3; ++i)
    {
        size_t j = 0;
        while (names[i][j] && names[i][j] == name->Buffer[j]) ++j;
        if (names[i][j] || name->Buffer[j]) continue;
        if (!values[i]) return -1;
        value->Length = strlen(values[i]) * sizeof(WCHAR);
        if (value->Length > value->MaximumLength) return -1;
        for (size_t k = 0; k < strlen(values[i]); ++k) value->Buffer[k] = values[i][k];
        return 0;
    }
    assert(0);
    return -1;
}
'''

PE_CASES = r'''
int main(void)
{
    const char *off[] = {NULL, "0", "", "01", "true", "1 ", "111111111"};
    for (size_t j = 0; j < sizeof(off) / sizeof(*off); ++j)
        for (int bits = 0; bits < 8; ++bits)
        {
            for (int i = 0; i < 3; ++i) values[i] = bits & (1 << i) ? "1" : off[j];
            finewine_heap_init();
            assert(delay_heap_free == !!(bits & 1));
            assert(heap_zero_hack == !!(bits & 2));
            assert(heap_top_down_hack == !!(bits & 4));
        }
    return 0;
}
'''

LINUX = r'''
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#ifndef linux
#define linux 1
#endif
#define MAXIMUM_PROCESSORS 64u
static unsigned int cpu_count, cpu_count_limit;
'''

UNIX_ENV = r'''
static const char *setting;
#define getenv mock_getenv
static const char *mock_getenv(const char *name)
{
    assert(!strcmp(name, "WINE_CPU_TOPOLOGY"));
    return setting;
}
'''

COUNT_CASES = r'''
static unsigned int apply(unsigned int available, const char *input)
{
    cpu_count = available;
    setting = input;
    /* clamp */
    return cpu_count;
}

int main(void)
{
    const char *bad[] = {NULL, "", "0", "-1", "+2", " 2", "01", "1x", "2\n", "65", "4294967297", "18446744073709551617"};
    for (size_t i = 0; i < sizeof(bad) / sizeof(*bad); ++i)
        assert(apply(96, bad[i]) == 96 && !cpu_count_limit);
    for (unsigned int i = 1; i <= MAXIMUM_PROCESSORS; ++i)
    {
        char value[12];
        snprintf(value, sizeof(value), "%u", i);
        assert(apply(96, value) == i && cpu_count_limit == i);
        assert(apply(i, value) == i && !cpu_count_limit);
        assert(apply(1, value) == 1 && !cpu_count_limit);
    }
    /* The shared Unix switch consumes the count only. The runner accepts plain decimals. */
    assert(apply(8, "2:4,5") == 2);
    return 0;
}
'''

MASK_CASES = r'''
typedef uint64_t ULONG_PTR;
static ULONG_PTR get_system_affinity_mask(void) { return UINT64_MAX >> (64 - cpu_count); }
static int bitmap(ULONG_PTR *mask)
{
    /* clip */
    return 1;
}
static unsigned int online(unsigned int host)
{
    unsigned int i;
    for (i = 0; i < host; ++i) { /* online */ }
    return i;
}
static unsigned int rows(unsigned int host, unsigned int out_cpus)
{
    unsigned int id;
    for (id = 1; id <= host; ++id) { /* performance */ }
    return id - 1;
}
#define NtQueryInformationThread(thread, kind, out, len, ret) (*(out) = allowed, 0)
#define FIXME(...) ((void)0)
static unsigned int current(int res, ULONG_PTR allowed)
{
    unsigned int processor;
    ULONG_PTR thread_mask, processor_mask;
    /* current */
    /* The hunk ends inside the affinity loop and its successful query. */
    /* affinity */
        }
    }
    return 0;
}
int main(void)
{
    for (unsigned int n = 1; n <= 64; ++n)
    {
        ULONG_PTR all = UINT64_MAX, outside = n == 64 ? 0 : UINT64_C(1) << n;
        cpu_count = cpu_count_limit = n;
        assert(bitmap(&all) && all == get_system_affinity_mask());
        assert(!bitmap(&outside) && !outside);
        assert(online(96) == n && rows(96, 96) == n && rows(96, 1) == 1);
        ULONG_PTR last = UINT64_C(1) << (n - 1);
        assert(current(n - 1, all) == n - 1);
        assert(current(n, last) == n - 1 && current(-1, last) == n - 1);
        assert(current(n, 0) == 0);
    }
    cpu_count_limit = 0;
    cpu_count = 8;
    ULONG_PTR high = UINT64_C(1) << 40;
    assert(bitmap(&high) && high == (UINT64_C(1) << 40));
    assert(online(12) == 12 && rows(12, 12) == 12 && current(11, 1) == 11);
    return 0;
}
'''

FILE_MEMORY_ENV = r'''
#include <assert.h>
#include <string.h>
typedef int BOOL;
/* declarations */
static const char *setting, *bias;
static const char *getenv(const char *name)
{
    if (!strcmp(name, "WINE_DISABLE_SFN")) return setting;
    assert(!strcmp(name, "WINE_RAM_REPORTING_BIAS"));
    return bias;
}
static void apply(const char *flag, const char *value)
{
    setting = flag;
    bias = value;
    /* init */
}
int main(void)
{
    const char *bad[] = {NULL, "", "0", "-1", "+1", " 1", "01", "1x", "1\n", "1 ", "1:2", "true",
                         "1048577", "4294967297", "18446744073709551617"};
    for (size_t i = 0; i < sizeof(bad) / sizeof(*bad); ++i)
    {
        apply("1", bad[i]);
        assert(disable_sfn && !ram_reporting_bias);
        apply(bad[i], "1024");
        assert(!disable_sfn && ram_reporting_bias == 1LL << 30);
    }
    apply("1", "1");
    assert(disable_sfn && ram_reporting_bias == 1LL << 20);
    apply("2", "1048576");
    assert(!disable_sfn && ram_reporting_bias == 1LL << 40);
    apply(NULL, NULL);
    assert(!disable_sfn && !ram_reporting_bias);
    return 0;
}
'''

SHORT_NAME_CASES = r'''
#include <assert.h>
static int disable_sfn;
static int enumerate(int short_name)
{
    int short_len;
    /* enumerate */
        short_len = 8;  /* host-provided short name */
    else
        short_len = 12; /* generated alias */
    return short_len;
}
#define is_legal_8dot3_name(name, length) legal
static int lookup(int legal)
{
    int is_name_8_dot_3;
    /* lookup */
    return is_name_8_dot_3;
}
int main(void)
{
    for (int i = 0; i < 3; ++i)
    {
        disable_sfn = i == 1;
        assert(enumerate(0) == (disable_sfn ? 0 : 12));
        assert(enumerate(1) == (disable_sfn ? 0 : 8));
        assert(lookup(1) == !disable_sfn && !lookup(0));
    }
    return 0;
}
'''

RAM_CASES = r'''
#include <assert.h>
#include <stdint.h>
#define min(a,b) ((a) < (b) ? (a) : (b))
#define max(a,b) ((a) > (b) ? (a) : (b))
#define page_size 4096u
#define GiB (1ULL << 30)
typedef int64_t LONG64;
typedef unsigned long long bytes;
static void check(bytes totalram, bytes freeram, bytes totalswap, bytes freeswap,
                  LONG64 ram_reporting_bias, bytes physical, bytes available, bytes committed)
{
    struct { uint32_t MmHighestPhysicalPage; } data = {totalram / page_size}, *info = &data;
    /* physical */
    /* performance */
    assert((info->MmHighestPhysicalPage - 1ULL) * page_size == physical);
    assert(totalram == physical + page_size);
    assert(freeram == available && freeram <= physical);
    assert(totalram + totalswap - freeram - freeswap == committed);
}
int main(void)
{
    check(16*GiB, 8*GiB, 4*GiB, 3*GiB, 0, 16*GiB - page_size, 8*GiB, 9*GiB);
    check(16*GiB, 8*GiB, 4*GiB, 3*GiB, GiB, 15*GiB - page_size, 7*GiB, 9*GiB);
    check(16*GiB, page_size, 0, 0, GiB, 15*GiB - page_size, 0, 15*GiB);
    check(16*GiB, 8*GiB, 0, 0, 1024*GiB, page_size, 0, 2*page_size);
    check(16*GiB, 17*GiB, GiB, 2*GiB, GiB, 15*GiB - page_size, 15*GiB - page_size, page_size);
    return 0;
}
'''

if __name__ == '__main__':
    unittest.main()

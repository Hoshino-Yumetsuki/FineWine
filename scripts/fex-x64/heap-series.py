# SPDX-License-Identifier: LGPL-2.1-or-later
"""Project only the shared 0058 heap switches and CPU count onto Wine 12/Linux."""

from hashlib import sha256
from pathlib import Path
import re


HEAP, LOADER, MISC, SYSTEM, PRIVATE, THREAD = (
    'dlls/ntdll/' + name for name in ('heap.c', 'loader.c', 'ntdll_misc.h',
                                      'unix/system.c', 'unix/unix_private.h', 'unix/thread.c'))
FILES = {'0058': (HEAP, LOADER, MISC, SYSTEM, PRIVATE, THREAD)}
SERIES = tuple(FILES)
# The original mixes independent policies in the same hunk. Do not silently
# widen a slice if its contents change; re-review the selection on updates.
REVIEWED = '5a0f2d0083e5d9f23893165c7eb6dbef9c80ca0e8a05861a7fbc52457a5eaba3'


def required(path):
    return path.parent.name == 'runtime' and path.name[:4] in FILES


def _one(pattern, text):
    matches = re.findall(pattern, text, re.M)
    if len(matches) != 1:
        raise ValueError(f'0058: expected one match for {pattern!r}')
    return matches[0]


def _diff(parts, name):
    header = f'diff --git a/{name} b/{name}\n'
    found = [p for p in parts if p.startswith(header)]
    if len(found) != 1 or found[0].count(f'--- a/{name}\n+++ b/{name}\n') != 1:
        raise ValueError(f'0058: expected one diff for {name}')
    return found[0]


def _patch(name, *hunks):
    """Re-anchor only the selected lines, using the clean wine-12.0-rc1 context."""
    out = [f'diff --git a/{name} b/{name}\n--- a/{name}\n+++ b/{name}\n']
    delta = 0
    for start, body in hunks:
        lines = [line or ' ' for line in body.splitlines()]
        if not body.endswith('\n') or any(not line or line[0] not in ' +-' for line in lines):
            raise ValueError(f'0058: invalid hunk for {name}')
        before = sum(line[0] != '+' for line in lines)
        after = sum(line[0] != '-' for line in lines)
        out.extend((f'@@ -{start},{before} +{start + delta},{after} @@\n', '\n'.join(lines) + '\n'))
        delta += after - before
    return ''.join(out)


def _loader(diff):
    query = _one(r'^\+static BOOL finewine_env_is_one\( const WCHAR \*var \)\n(?:\+[^\n]*\n)+?\+}\n', diff)
    assignments = ''.join(_one(r'^\+    ' + flag + r' = finewine_env_is_one\( L"WINE_HEAP_[A-Z_]+" \);\n', diff)
                          for flag in ('delay_heap_free', 'heap_zero_hack', 'heap_top_down_hack'))
    # This is PE code: WCHAR and L"..." are both UTF-16. Query the initialized
    # process environment after FastPebLock is installed but before RtlCreateHeap.
    call = _one(r'^(         peb->TlsBitmap .*\n(?: [^\n]*\n){2}\+        finewine_compat_init\(\);\n(?: [^\n]*\n){3})', diff)
    return _patch(LOADER, (4426, ''' #endif
 }

''' + query + '''+
+static void finewine_heap_init(void)
+{
''' + assignments + '''+}
+
 /******************************************************************
  *\t\tloader_init
  *
'''),
                  (4458, call.replace('finewine_compat_init', 'finewine_heap_init')))


def _system(loader, system):
    # This target uses glibc, not the shared patch's Darwin CPU enumerator.
    # Read the Unix environment once, alongside sysconf. Only an effective cap
    # changes the Linux reporting paths. LKD exposes dense online IDs 0..N-1.
    declaration = _one(r'^\+unsigned int cpu_count_limit;\n', loader)
    lookup = _one(r'getenv\( "WINE_CPU_TOPOLOGY" \)', loader)
    clamp = _one(r'^\+    if \(cpu_count_limit && cpu_count > cpu_count_limit\) cpu_count = cpu_count_limit;\n', system)
    return _patch(SYSTEM, (305, ''' #define RSMB 0x52534D42

 ULONG cpu_count = 1;
''' + declaration + '''\x20
 static char cpu_name[49];
 static char cpu_vendor[13];
'''), (1094, '''         *mask = (sizeof(ULONG_PTR)>sizeof(int) ? *mask << (8 * sizeof(DWORD)) : 0) + r;
     }
     fclose( f );
+    /* CPU siblings, shared caches and NUMA nodes can span the cut. */
+    if (cpu_count_limit)
+    {
+        *mask &= get_system_affinity_mask();
+        return *mask != 0;
+    }
     return TRUE;
 }

'''), (1210, '''             unsigned int phys_core = 0;
             ULONG_PTR thread_mask = 0;

-            if (i > 8 * sizeof(ULONG_PTR)) break;
+            if (i >= 8 * sizeof(ULONG_PTR) || (cpu_count_limit && i >= cpu_count)) break;

             snprintf(name, sizeof(name), core_info, i, "physical_package_id");
             f = fopen(name, "r");
'''), (1239, '''\x20
             /* Mask of logical threads sharing same physical core in kernel core numbering. */
             snprintf(name, sizeof(name), core_info, i, "thread_siblings");
-            if(!sysfs_parse_bitmap(name, &thread_mask)) thread_mask = 1<<i;
+            if(!sysfs_parse_bitmap(name, &thread_mask)) thread_mask = (ULONG_PTR)1 << i;

             /* Needed later for NumaNode and Group. */
             all_cpus_mask |= thread_mask;
'''), (1752, ''' #endif
 }

+#ifdef linux
+/* Count only. Never change host scheduling or bind to the optional CPU list. */
+static unsigned int finewine_cpu_limit(void)
+{
+    const char *env = ''' + lookup + ''';
+    unsigned int count = 0;
+
+    if (!env || *env < '1' || *env > '9') return 0;
+    do
+    {
+        count = 10 * count + (*env++ - '0');
+        if (count > MAXIMUM_PROCESSORS) return 0;
+    } while (*env >= '0' && *env <= '9');
+    if (*env && *env != ':') return 0;
+    return count < cpu_count ? count : 0;
+}
+#endif
+
 /******************************************************************
  *\t\tinit_cpu_info
  *
'''), (1775, ''' #else
     FIXME("Detecting the number of processors is not supported.\\n");
 #endif
+#ifdef linux
+    cpu_count_limit = finewine_cpu_limit();
''' + clamp + '''+#endif
     init_cpu_model();
     get_random( &process_cookie, sizeof(process_cookie) );
 }
'''), (3517, '''                     sys += idle;
                     usr += nice;
                     id = atoi( name + 3 ) + 1;
-                    if (id > out_cpus) break;
+                    if (id > out_cpus || (cpu_count_limit && id > cpu_count)) break;
                     if (id > cpus) cpus = id;
                     sppi[id-1].IdleTime.QuadPart   = (ULONGLONG)idle * 10000000 / clk_tck;
                     sppi[id-1].KernelTime.QuadPart = (ULONGLONG)sys * 10000000 / clk_tck;
'''))


def _private(diff):
    declaration = _one(r'^\+extern unsigned int cpu_count_limit;[^\n]*\n', diff)
    return _patch(PRIVATE, (52, ''' #endif
 extern WORD native_machine;
 extern ULONG cpu_count;
''' + declaration + '''\x20
 static const BOOL is_win64 = (sizeof(void *) > sizeof(int));

'''))


def _thread():
    # sched_getcpu() can still report an online host CPU above the guest cap.
    # In that case use Wine's existing thread-affinity fallback, not host pinning.
    return _patch(THREAD, (2781, '''\x20
 #if defined(HAVE_SCHED_GETCPU)
     int res = sched_getcpu();
-    if (res >= 0) return res;
+    if (res >= 0 && (!cpu_count_limit || (unsigned int)res < cpu_count)) return res;
 #elif defined(__APPLE__) && defined(MAC_OS_VERSION_11_0)
     if (__builtin_available( macOS 11.0, * ))
     {
'''), (2808, '''         if (!NtQueryInformationThread( GetCurrentThread(), ThreadAffinityMask,
                                        &thread_mask, sizeof(thread_mask), NULL ))
         {
-            for (processor = 0; processor < cpu_count; processor++)
+            for (processor = 0; processor < cpu_count && processor < 8 * sizeof(processor_mask); processor++)
             {
-                processor_mask = (1 << processor);
+                processor_mask = (ULONG_PTR)1 << processor;
                 if (thread_mask & processor_mask)
                 {
-                    if (thread_mask != processor_mask)
+                    if (!cpu_count_limit && thread_mask != processor_mask)
                         FIXME( "need multicore support (%d processors)\\n", cpu_count );
                     return processor;
                 }
'''))


def adapt(path: Path):
    """For shared-wine.py: return a file-scoped patch, applied in place of 0058."""
    if not required(path) or path.is_symlink() or not path.is_file():
        raise ValueError('expected regular runtime patch 0058')
    payload = path.read_bytes()
    if sha256(payload).hexdigest() != REVIEWED:
        raise ValueError('0058 changed: review the selected hunks before adapting it')
    parts = re.split(r'(?m)(?=^diff --git )', payload.decode())
    # Preserve 0185's exact heap prerequisite. Never copy an entire mixed loader hunk.
    return ''.join((_diff(parts, HEAP), _loader(_diff(parts, LOADER)), _diff(parts, MISC),
                    _system(_diff(parts, 'dlls/ntdll/unix/loader.c'), _diff(parts, SYSTEM)),
                    _private(_diff(parts, PRIVATE)), _thread()))

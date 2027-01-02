/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Build in tests/runtime with the pinned Wine source and a glibc 2.36 target:
 *   x86_64-linux-gnu-gcc -O2 -mno-red-zone -fPIC -shared -DWINE_UNIX_LIB \
 *       -I"$WINE_SRC_DIR/include" -Wl,-z,max-page-size=16384 \
 *       fex-x64-guest-abi-unix.c -o fex-x64-guest-abi-unix.so
 *   x86_64-w64-mingw32-gcc -O2 fex-x64-guest-abi.c -o fex-x64-guest-abi.exe
 * Repeat with -Wl,--image-base,0x100000000,--disable-dynamicbase,--disable-reloc-section
 * on the PE link to check that early stack allocation leaves the image base free.
 * To test the first 4 GiB of Valve Wine's Linux callback range, repeat the
 * Unix build with -DCHECK_LOW_ELF -Wl,-Ttext-segment=0x700100000000 (GNU ld).
 * With ld.lld use --image-base=0x700100000000 at link time. The companion
 * rejects a relocated callback so a higher load address cannot mask a failure.
 * Place both outputs in C:\ of a disposable FEX x64 prefix (metadata $P).
 * With WINE_HACK_NATIVE_SYSCALLS=1 in the restarted prefix's settings, run:
 *   "$RT/runner.py" launch --prefix "$P" --target x64 \
 *       --path 'C:\fex-x64-guest-abi.exe' --wait tree
 * Guest exit: 0 passed, 1 failed, 2 both threads reached the NT dispatcher
 * instead of Linux (negative control with the option unset).
 */
#define WIN32_LEAN_AND_MEAN
#define WIN32_NO_STATUS
#include <windows.h>
#include <winternl.h>
#undef WIN32_NO_STATUS
#include <ntstatus.h>
#include <limits.h>
#include <stdio.h>
#include "fex-x64-guest-abi.h"

enum { PASSED, FAILED_TEST, NOT_ROUTED };
enum { BasicInformation = 0, MemoryWineLoadUnixLibByName = 1002, MemoryWineUnloadUnixLib = 1004 };
typedef NTSTATUS (NTAPI *query_fn)(HANDLE, LPCVOID, ULONG, PVOID, SIZE_T, PSIZE_T);
typedef NTSTATUS (WINAPI *dispatch_fn)(UINT64, unsigned int, void *);
static query_fn query;
static dispatch_fn dispatch;
/* Wine ntdll returns the unload handle first, then the Unix call table. */
static struct { UINT64 module, table; } unixlib;

static int windows_ok(DWORD tid, LARGE_INTEGER *time)
{
    MEMORY_BASIC_INFORMATION memory;
    SIZE_T size = 0;

    if (!tid || GetCurrentThreadId() != tid || GetThreadId(GetCurrentThread()) != tid ||
        !QueryPerformanceCounter(time) || VirtualQuery(time, &memory, sizeof(memory)) != sizeof(memory) ||
        memory.State != MEM_COMMIT) return 0;
    return !query(GetCurrentProcess(), time, BasicInformation, &memory, sizeof(memory), &size) &&
           size == sizeof(memory) && memory.State == MEM_COMMIT &&
           (uintptr_t)time - (uintptr_t)memory.BaseAddress < memory.RegionSize;
}

static DWORD WINAPI run_case(void *arg)
{
    const char *name = arg;
    struct guest_call call = {.cpu = UINT_MAX, .cpu_rc = -1, .limit_rc = -1};
    LARGE_INTEGER start, end;
    DWORD tid = GetCurrentThreadId();
    NTSTATUS status;
    int64_t written = -1;
    int after, match;

    if (!windows_ok(tid, &start))
    {
        fprintf(stderr, "%s: Win32/NT check failed before callback\n", name);
        return FAILED_TEST;
    }
    if ((status = dispatch(unixlib.table, GUEST_PREPARE, &call)))
    {
        fprintf(stderr, "%s: Unix controls failed: %#lx\n", name, (ULONG)status);
        return FAILED_TEST;
    }
    call.actual.soft = ~call.expected.soft;
    call.actual.hard = ~call.expected.hard;
    if ((uintptr_t)call.callback > UINT32_MAX) written = call.callback(&call);
    after = windows_ok(tid, &end) && end.QuadPart >= start.QuadPart;
    status = dispatch(unixlib.table, GUEST_FINISH, &call);
    match = call.actual.soft == call.expected.soft && call.actual.hard == call.expected.hard;
    printf("%s: getcpu=%ld updated=%d prlimit64=%ld match=%d write=%ld finish=%#lx Win32/NT=%d\n",
           name, (long)call.cpu_rc, call.cpu <= INT_MAX, (long)call.limit_rc, match,
           (long)written, (ULONG)status, after);
    if (!after || status) return FAILED_TEST;
    if (call.cpu_rc == call.limit_rc && ((NTSTATUS)call.cpu_rc == STATUS_INVALID_PARAMETER ||
        (NTSTATUS)call.cpu_rc == STATUS_INVALID_SYSTEM_SERVICE) && call.cpu == UINT_MAX &&
        call.actual.soft == ~call.expected.soft && call.actual.hard == ~call.expected.hard)
        return NOT_ROUTED;
    return !call.cpu_rc && call.cpu <= INT_MAX && !call.limit_rc && match &&
           written == sizeof(call.cpu) ? PASSED : FAILED_TEST;
}

int main(void)
{
    static WCHAR path[] = L"\\??\\C:\\fex-x64-guest-abi-unix.so";
    UNICODE_STRING name = {sizeof(path) - sizeof(WCHAR), sizeof(path), path};
    HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
    dispatch_fn *slot = (void *)GetProcAddress(ntdll, "__wine_unix_call_dispatcher");
    DWORD result, tid, code;
    HANDLE thread;
    NTSTATUS status;

    query = (void *)GetProcAddress(ntdll, "NtQueryVirtualMemory");
    if (!query || !slot || !(dispatch = *slot))
    {
        fputs("Wine ntdll exports unavailable\n", stderr);
        return FAILED_TEST;
    }
    status = query(GetCurrentProcess(), &name, MemoryWineLoadUnixLibByName, &unixlib, sizeof(unixlib), NULL);
    if (status)
    {
        fprintf(stderr, "Unix companion load failed: %#lx\n", (ULONG)status);
        return FAILED_TEST;
    }
    result = run_case("main");
    thread = CreateThread(NULL, 0, run_case, "worker", 0, &tid);
    if (thread && WaitForSingleObject(thread, 15000) != WAIT_OBJECT_0)
    {
        CloseHandle(thread);
        fputs("Worker did not finish\n", stderr);
        return FAILED_TEST; /* Do not unload a callback still in use. */
    }
    if (!thread || tid == GetCurrentThreadId() || !GetExitCodeThread(thread, &code) || code != result)
        result = FAILED_TEST;
    if (thread && !CloseHandle(thread)) result = FAILED_TEST;
    if (query(GetCurrentProcess(), &unixlib.module, MemoryWineUnloadUnixLib, NULL, 0, NULL))
        result = FAILED_TEST;
    puts(result == PASSED ? "fex-x64-guest-abi: PASS" :
         result == NOT_ROUTED ? "fex-x64-guest-abi: NOT ROUTED" : "fex-x64-guest-abi: FAIL");
    return result;
}

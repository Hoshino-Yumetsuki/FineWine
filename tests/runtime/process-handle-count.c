/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Link with -lntdll. Run the i386 build under WOW64. No other process is involved. */
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <windows.h>
#include <winternl.h>
#include <stdio.h>

#define GUARD 0xfeedfaceu

static BOOL read_count(HANDLE process, const char *phase, DWORD *count)
{
    DWORD win[2] = {0xaaaaaaaa, GUARD};
    ULONG nt[2] = {0xbbbbbbbb, GUARD}, len = 0;
    NTSTATUS status;

    if (!GetProcessHandleCount(process, win))
    {
        printf("process-handle-count: %s: GetProcessHandleCount failed: %lu\n", phase, GetLastError());
        return FALSE;
    }
    status = NtQueryInformationProcess(process, ProcessHandleCount, nt, sizeof(nt[0]), &len);
    if (status || len != sizeof(nt[0]) || nt[0] != win[0] || win[1] != GUARD || nt[1] != GUARD)
    {
        printf("process-handle-count: %s: Win32=%lu NT=%lu status=%#lx len=%lu guards=%#lx/%#lx\n",
               phase, win[0], nt[0], status, len, win[1], nt[1]);
        return FALSE;
    }
    *count = win[0];
    return TRUE;
}

static BOOL check_lengths(HANDLE self)
{
    ULONG data[3] = {GUARD, GUARD, GUARD}, len = 0;
    NTSTATUS status;

    status = NtQueryInformationProcess(self, ProcessHandleCount, data, 2, &len);
    if (status != STATUS_INFO_LENGTH_MISMATCH || HIWORD(data[0]) != HIWORD(GUARD) || data[1] != GUARD)
    {
        printf("process-handle-count: short buffer: status=%#lx len=%lu data=%#lx/%#lx\n",
               status, len, data[0], data[1]);
        return FALSE;
    }
    /* Like ntdll/tests/info.c, allow either result for an oversized buffer. */
    len = 0;
    status = NtQueryInformationProcess(self, ProcessHandleCount, data, 2 * sizeof(ULONG), &len);
    if ((status != STATUS_INFO_LENGTH_MISMATCH && status != STATUS_SUCCESS) ||
        len != sizeof(ULONG) || data[2] != GUARD)
    {
        printf("process-handle-count: long buffer: status=%#lx len=%lu guard=%#lx\n", status, len, data[2]);
        return FALSE;
    }
    return TRUE;
}

static BOOL check_denied(HANDLE sync)
{
    DWORD count, error;
    NTSTATUS status;
    BOOL ret;

    SetLastError(0xdeadbeef);
    ret = GetProcessHandleCount(sync, &count);
    error = ret ? ERROR_SUCCESS : GetLastError();
    status = NtQueryInformationProcess(sync, ProcessHandleCount, &count, sizeof(count), NULL);
    if (!ret && error == ERROR_ACCESS_DENIED && status == STATUS_ACCESS_DENIED) return TRUE;
    printf("process-handle-count: SYNCHRONIZE only: ret=%d error=%lu status=%#lx\n", ret, error, status);
    return FALSE;
}

static BOOL close_handle(HANDLE *slot)
{
    HANDLE handle = *slot;

    *slot = NULL;
    if (!handle || CloseHandle(handle)) return TRUE;
    printf("process-handle-count: CloseHandle failed: %lu\n", GetLastError());
    return FALSE;
}

static BOOL check_changes(HANDLE query, HANDLE limited)
{
    HANDLE self = GetCurrentProcess(), event = NULL, copies[32];
    DWORD base, created, peak, full_count, limited_count, remaining, final;
    unsigned int n = 0;
    BOOL ok = FALSE;

    /* Three real self handles are already open. Keep I/O out of the measurement
     * interval and compare deltas, not a particular startup handle count. */
    if (!read_count(self, "baseline", &base)) return FALSE;
    if (!(event = CreateEventW(NULL, FALSE, FALSE, NULL)))
    {
        printf("process-handle-count: CreateEventW failed: %lu\n", GetLastError());
        return FALSE;
    }
    if (!read_count(self, "created", &created)) goto done;
    for (; n < ARRAYSIZE(copies); ++n)
    {
        if (!DuplicateHandle(self, event, self, &copies[n], 0, FALSE, DUPLICATE_SAME_ACCESS))
        {
            printf("process-handle-count: DuplicateHandle %u failed: %lu\n", n, GetLastError());
            goto done;
        }
    }
    if (!read_count(self, "duplicated", &peak) || !read_count(query, "query", &full_count) ||
        !read_count(limited, "limited query", &limited_count)) goto done;

    /* Leave a hole below live duplicates: neither the highest slot nor the
     * number of distinct objects is the number of handles. */
    if (!close_handle(&event)) goto done;
    if (!read_count(self, "closed original", &remaining)) goto done;
    while (n) if (!close_handle(&copies[--n])) goto done;
    if (!read_count(self, "closed copies", &final)) goto done;

    ok = base >= 3 && created == base + 1 && peak == created + ARRAYSIZE(copies) &&
         full_count == peak && limited_count == peak && remaining == peak - 1 && final == base;
    printf("process-handle-count: base=%lu created=%lu +%u copies=%lu query=%lu limited=%lu "
           "closed original=%lu final=%lu\n", base, created, (unsigned int)ARRAYSIZE(copies),
           peak, full_count, limited_count, remaining, final);

done:
    if (!close_handle(&event)) ok = FALSE;
    while (n) if (!close_handle(&copies[--n])) ok = FALSE;
    return ok;
}

int main(void)
{
    DWORD pid = GetCurrentProcessId();
    HANDLE query = NULL, limited = NULL, sync = NULL;
    BOOL wow64, ok = FALSE;

    if (!IsWow64Process(GetCurrentProcess(), &wow64))
    {
        printf("process-handle-count: IsWow64Process failed: %lu\n", GetLastError());
        return 1;
    }
    printf("process-handle-count: %u-bit WOW64=%d\n", (unsigned int)(8 * sizeof(void *)), wow64);
    if (sizeof(void *) == 4 && !wow64) return 1;
    if (!(query = OpenProcess(PROCESS_QUERY_INFORMATION, FALSE, pid)) ||
        !(limited = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid)) ||
        !(sync = OpenProcess(SYNCHRONIZE, FALSE, pid)))
    {
        printf("process-handle-count: OpenProcess(self) failed: %lu\n", GetLastError());
        goto done;
    }
    ok = check_lengths(GetCurrentProcess());
    if (!check_denied(sync)) ok = FALSE;
    if (!check_changes(query, limited)) ok = FALSE;

done:
    if (!close_handle(&sync)) ok = FALSE;
    if (!close_handle(&limited)) ok = FALSE;
    if (!close_handle(&query)) ok = FALSE;
    if (ok) puts("process-handle-count: passed");
    return !ok;
}

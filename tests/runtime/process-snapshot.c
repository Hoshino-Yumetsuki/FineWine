/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Run via process-snapshot-checks.sh. Both images are copies of this ARM64 probe.
 * Only the child is inspected; the caller's PID anchors even the final snapshot.
 */
#include <ntstatus.h>
#define WIN32_NO_STATUS
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
/* Ask the build's Wine headers for the named SPI fields, not reserved bytes. */
#define __WINESRC__
#include <winternl.h>
#undef __WINESRC__
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#define CHILD_NAME L"OrchardSnapshotChild.exe"
#define TIMEOUT_MS 10000
#define MAX_SNAPSHOT (64u * 1024 * 1024)
#define HEADER_SIZE offsetof(SYSTEM_PROCESS_INFORMATION, ti)

enum phase { WORKER_LIVE, WORKER_GONE, CHILD_GONE };

/* Two inherited auto-reset events form a two-step handshake. No TID is
 * inferred from the order or number of records returned by ntdll. */
struct shared
{
    HANDLE ready, advance;
    DWORD pid, main_tid, worker_tid;
};

static BOOL fail(const char *what)
{
    printf("process-snapshot: FAIL %s\n", what);
    return FALSE;
}

static DWORD WINAPI worker(void *arg)
{
    struct shared *s = arg;

    s->worker_tid = GetCurrentThreadId();
    return !SetEvent(s->ready) || WaitForSingleObject(s->advance, TIMEOUT_MS) != WAIT_OBJECT_0;
}

static int child(HANDLE mapping)
{
    struct shared *s = MapViewOfFile(mapping, FILE_MAP_WRITE, 0, 0, sizeof(*s));
    HANDLE thread;
    DWORD code;
    BOOL ok;

    CloseHandle(mapping);
    if (!s) return 1;
    s->pid = GetCurrentProcessId();
    s->main_tid = GetCurrentThreadId();
    thread = CreateThread(NULL, 0, worker, s, 0, NULL);
    if (!thread || WaitForSingleObject(thread, TIMEOUT_MS) != WAIT_OBJECT_0) return 1;
    /* Keep the worker handle until the parent has checked the second snapshot. */
    ok = GetExitCodeThread(thread, &code) && !code && SetEvent(s->ready) &&
         WaitForSingleObject(s->advance, TIMEOUT_MS) == WAIT_OBJECT_0;
    CloseHandle(thread);
    UnmapViewOfFile(s);
    return !ok;
}

static BYTE *query_snapshot(ULONG *used)
{
    ULONG capacity, needed = 0;
    NTSTATUS status;
    BYTE *buffer;

    status = NtQuerySystemInformation(SystemProcessInformation, NULL, 0, &needed);
    if (status != STATUS_INFO_LENGTH_MISMATCH || needed < HEADER_SIZE)
    {
        fail("SPI zero length or ReturnLength");
        return NULL;
    }
    /* The process list can grow between sizing and filling the buffer. */
    for (capacity = needed; capacity <= MAX_SNAPSHOT; capacity = max(needed, capacity * 2))
    {
        if (!(buffer = malloc(capacity))) break;
        needed = 0;
        status = NtQuerySystemInformation(SystemProcessInformation, buffer, capacity, &needed);
        if (!status && needed >= HEADER_SIZE && needed <= capacity)
        {
            *used = needed;
            return buffer;
        }
        free(buffer);
        if (status != STATUS_INFO_LENGTH_MISMATCH) break;
    }
    fail("SPI query or returned size");
    return NULL;
}

static BOOL check_child(const SYSTEM_PROCESS_INFORMATION *p, ULONG bytes, const struct shared *s,
                        DWORD session, enum phase phase)
{
    const UNICODE_STRING *name = &p->ProcessName;
    ULONG_PTR offset = (ULONG_PTR)name->Buffer - (ULONG_PTR)p;
    DWORD i, main_count = 0, worker_count = 0;

    if (p->ParentProcessId != ULongToHandle(GetCurrentProcessId())) return fail("SPI parent PID");
    if (p->SessionId != session) return fail("SPI session");
    if (p->dwThreadCount > (bytes - HEADER_SIZE) / sizeof(p->ti[0])) return fail("SPI thread bounds");
    /* The name is counted, not necessarily NUL-terminated. Never print it. */
    if (offset < HEADER_SIZE + p->dwThreadCount * sizeof(p->ti[0]) || offset > bytes ||
        name->Length > bytes - offset || name->Length > name->MaximumLength ||
        name->Length != sizeof(CHILD_NAME) - sizeof(WCHAR) || memcmp(name->Buffer, CHILD_NAME, name->Length))
        return fail("SPI image basename");

    for (i = 0; i < p->dwThreadCount; ++i)
    {
        const CLIENT_ID *id = &p->ti[i].ClientId;
        if (id->UniqueProcess != p->UniqueProcessId || !id->UniqueThread) return fail("SPI thread owner or ID");
        main_count += id->UniqueThread == ULongToHandle(s->main_tid);
        worker_count += id->UniqueThread == ULongToHandle(s->worker_tid);
    }
    /* Allow runtime helper threads, but never duplicate or lose a known TID. */
    if (main_count != 1) return fail("SPI main TID");
    if (worker_count != (phase == WORKER_LIVE)) return fail("SPI worker TID presence");
    return TRUE;
}

static BOOL check_snapshot(const struct shared *s, DWORD session, enum phase phase)
{
    ULONG left, parents = 0, children = 0;
    BYTE *buffer = query_snapshot(&left), *cursor = buffer;
    BOOL ok = FALSE;

    if (!buffer) return FALSE;
    for (;;)
    {
        const SYSTEM_PROCESS_INFORMATION *p = (const SYSTEM_PROCESS_INFORMATION *)cursor;
        ULONG bytes;

        if (left < HEADER_SIZE) goto malformed;
        bytes = p->NextEntryOffset ? p->NextEntryOffset : left;
        if (bytes < HEADER_SIZE || bytes > left || p->NextEntryOffset % sizeof(void *)) goto malformed;
        if (p->UniqueProcessId == ULongToHandle(GetCurrentProcessId())) ++parents;
        if (p->UniqueProcessId == ULongToHandle(s->pid))
        {
            ++children;
            if (phase != CHILD_GONE && !check_child(p, bytes, s, session, phase)) goto done;
        }
        if (!p->NextEntryOffset) break;
        cursor += bytes;
        left -= bytes;
    }
    if (parents != 1) fail("SPI missing or duplicate caller PID");
    else if (children != (phase != CHILD_GONE))
        fail(phase == CHILD_GONE ? "SPI child PID after exit" : "SPI missing or duplicate child PID");
    else ok = TRUE;
    goto done;

malformed:
    fail("SPI record bounds or alignment");
done:
    free(buffer);
    return ok;
}

/* Machine type is NOT a SystemProcessInformation field. The runner builds
 * both images with -b aarch64-windows. Query the original process handle. */
static BOOL check_machine(HANDLE process)
{
    PROCESS_MACHINE_INFORMATION info = {0};

    if (!GetProcessInformation(process, ProcessMachineTypeInfo, &info, sizeof(info)) ||
        info.ProcessMachine != IMAGE_FILE_MACHINE_ARM64) return fail("ProcessMachineTypeInfo ARM64");
    SetLastError(ERROR_SUCCESS);
    if (GetProcessInformation(process, ProcessMachineTypeInfo, &info, sizeof(info) - 1) ||
        GetLastError() != ERROR_BAD_LENGTH) return fail("ProcessMachineTypeInfo short buffer");
    puts("process-snapshot: GetProcessInformation(ProcessMachineTypeInfo) ARM64, short buffer ERROR_BAD_LENGTH");
    return TRUE;
}

static BOOL observe(const PROCESS_INFORMATION *pi, const struct shared *s)
{
    HANDLE waits[] = {pi->hProcess, s->ready};
    DWORD session, parent_session, code;
    BOOL ok;

    if (WaitForMultipleObjects(2, waits, FALSE, TIMEOUT_MS) != WAIT_OBJECT_0 + 1)
        return fail("worker ready");
    if (s->pid != pi->dwProcessId || s->main_tid != pi->dwThreadId || !s->worker_tid ||
        s->main_tid == s->worker_tid) return fail("child identity handshake");
    if (!ProcessIdToSessionId(pi->dwProcessId, &session) ||
        !ProcessIdToSessionId(GetCurrentProcessId(), &parent_session) || session != parent_session)
        return fail("ProcessIdToSessionId");

    ok = check_snapshot(s, session, WORKER_LIVE);
    if (ok)
    {
        puts("process-snapshot: SPI zero length STATUS_INFO_LENGTH_MISMATCH");
        puts("process-snapshot: SPI live PID, parent, session, image, main and worker TIDs");
    }
    if (!check_machine(pi->hProcess)) ok = FALSE;
    if (!SetEvent(s->advance) || WaitForMultipleObjects(2, waits, FALSE, TIMEOUT_MS) != WAIT_OBJECT_0 + 1)
        return fail("worker exit handshake");
    if (check_snapshot(s, session, WORKER_GONE)) puts("process-snapshot: SPI main retained, worker absent");
    else ok = FALSE;
    if (!SetEvent(s->advance) || WaitForSingleObject(pi->hProcess, TIMEOUT_MS) != WAIT_OBJECT_0 ||
        !GetExitCodeProcess(pi->hProcess, &code) || code) return fail("normal child exit");
    /* Require absence in a fresh, valid snapshot with the original handles still open. */
    if (check_snapshot(s, session, CHILD_GONE)) puts("process-snapshot: SPI child absent after exit");
    else ok = FALSE;
    return ok;
}

int main(int argc, char **argv)
{
    const char *prefix = getenv("WINEPREFIX"), *expected = getenv("FINEWINE_TEST_PRIVATE_PREFIX");
    SECURITY_ATTRIBUTES sa = {sizeof(sa), NULL, TRUE};
    STARTUPINFOW si = {0};
    PROCESS_INFORMATION pi;
    WCHAR cmd[80];
    HANDLE mapping, ready = NULL, advance = NULL;
    struct shared *s;
    BOOL ok = FALSE;

    if (!prefix || *prefix != '/' || !expected || strcmp(prefix, expected) || GetLogicalDrives() != (1u << 2))
    {
        fail("private prefix required");
        return 2;
    }
    if (argc == 3 && !strcmp(argv[1], "--child")) return child(ULongToHandle(strtoul(argv[2], NULL, 10)));
    if (argc != 1) return 2;

    mapping = CreateFileMappingW(INVALID_HANDLE_VALUE, &sa, PAGE_READWRITE, 0, sizeof(*s), NULL);
    s = mapping ? MapViewOfFile(mapping, FILE_MAP_WRITE, 0, 0, sizeof(*s)) : NULL;
    ready = CreateEventW(&sa, FALSE, FALSE, NULL);
    advance = CreateEventW(&sa, FALSE, FALSE, NULL);
    if (!s || !ready || !advance ||
        swprintf(cmd, ARRAYSIZE(cmd), CHILD_NAME L" --child %lu", HandleToULong(mapping)) < 0)
    {
        fail("setup");
        goto done;
    }
    s->ready = ready;
    s->advance = advance;
    si.cb = sizeof(si);
    if (!CreateProcessW(L"C:\\" CHILD_NAME, cmd, NULL, NULL, TRUE, 0, NULL, NULL, &si, &pi))
    {
        fail("CreateProcessW");
        goto done;
    }
    ok = observe(&pi, s);
    if (!ok && WaitForSingleObject(pi.hProcess, 0) == WAIT_TIMEOUT)
    {
        TerminateProcess(pi.hProcess, 1);
        WaitForSingleObject(pi.hProcess, TIMEOUT_MS);
    }
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);

done:
    if (advance) CloseHandle(advance);
    if (ready) CloseHandle(ready);
    if (s) UnmapViewOfFile(s);
    if (mapping) CloseHandle(mapping);
    if (ok) puts("process-snapshot: passed");
    return !ok;
}

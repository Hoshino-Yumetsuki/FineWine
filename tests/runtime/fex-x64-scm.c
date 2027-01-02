/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Private Darwin FEX run-file probe: <delay_ms> <success|timeout|exit>.
 * Build: x86_64-w64-mingw32-gcc -O2 -Wall -Wextra -Werror -municode \
 *        -o fex-x64-scm.exe fex-x64-scm.c -ladvapi32
 * The guest launcher must explicitly export FINEWINE_TEST_PRIVATE_PREFIX=$WINEPREFIX.
 * No registry edits, external service names or caller-supplied executable paths.
 */
#define WIN32_LEAN_AND_MEAN
#define _WIN32_WINNT 0x0a00
#include <windows.h>
#include <winsvc.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#define FINEWINE_FEX_X64_TEST 1
#include "driver-test-target.h"

#define INPUT L"C:\\FineWineInput\\input.exe"
#define MAX_DELAY 60000u
#define EARLY_EXIT 0x59u
enum mode { CONNECT, TIMEOUT, EARLY };

/* StartServiceW is synchronous. Keep evidence of which process actually
 * reached the delay, including when SCM terminates it before dispatch. */
struct channel
{
    DWORD owner, cookie, delay, mode;
    volatile LONG pid, observed, dispatch, stop_seen;
    DWORD slept;
};

static WCHAR name[64], mapping_name[80];
static struct channel *shared;
static HANDLE stop_event;

static BOOL number(const WCHAR *s, DWORD limit, DWORD *value)
{
    DWORD n = 0;
    if (!*s || wcslen(s) > 10) return FALSE;
    for (; *s; ++s)
    {
        DWORD digit = *s - L'0';
        if (digit > 9 || n > (limit - digit) / 10) return FALSE;
        n = n * 10 + digit;
    }
    *value = n;
    return TRUE;
}

static void names(DWORD owner, DWORD cookie)
{
    swprintf(name, ARRAYSIZE(name), L"FineWineFexScm_%08lx_%08lx", owner, cookie);
    swprintf(mapping_name, ARRAYSIZE(mapping_name), L"Global\\%ls", name);
}

static BOOL test_image(HANDLE process, USHORT *machine)
{
    WCHAR path[MAX_PATH];
    DWORD length = ARRAYSIZE(path);
    USHORT guest = 0, native = 0;
    if (!QueryFullProcessImageNameW(process, 0, path, &length) || lstrcmpiW(path, INPUT) ||
        !IsWow64Process2(process, &guest, &native) || guest || native != IMAGE_FILE_MACHINE_AMD64) return FALSE;
    if (machine) *machine = native;
    return TRUE;
}

static BOOL private_target(BOOL service)
{
    const WCHAR *prefix = _wgetenv(L"WINEPREFIX"), *expected = _wgetenv(L"FINEWINE_TEST_PRIVATE_PREFIX");
    const WCHAR *config = _wgetenv(L"WINECONFIGDIR");
    DWORD drives = GetLogicalDrives();

    if (!driver_test_file(INPUT) || !test_image(GetCurrentProcess(), NULL) || !config) return FALSE;
    /* services.exe builds a fresh environment without the controller's
     * Unix variables. The service also requires the live, private mapping. */
    if ((!service && (!prefix || !expected || wcscmp(prefix, expected))) ||
        (prefix && wcscmp(prefix, L"/home/user/prefix")) || (expected && wcscmp(expected, L"/home/user/prefix")))
        return FALSE;
    if (drives == (1u << 2))
        return service ? driver_test_runtime() && !wcscmp(config, L"\\??\\unix\\home\\user\\prefix")
                       : driver_test_private_prefix(INPUT);
    return drives == ((1u << 2) | (1u << 25)) && !lstrcmpiW(config, L"\\??\\Z:\\home\\user\\prefix") &&
           driver_test_runtime();
}

static void WINAPI control(DWORD code)
{
    if (code == SERVICE_CONTROL_STOP) SetEvent(stop_event);
}

static void WINAPI service_main(DWORD argc, WCHAR **argv)
{
    SERVICE_STATUS status = {.dwServiceType = SERVICE_WIN32_OWN_PROCESS, .dwCurrentState = SERVICE_RUNNING,
                             .dwControlsAccepted = SERVICE_ACCEPT_STOP};
    SERVICE_STATUS_HANDLE handle;

    if (!argc || lstrcmpiW(argv[0], name)) return;
    handle = RegisterServiceCtrlHandlerW(name, control);
    if (!handle || !SetServiceStatus(handle, &status)) return;
    if (WaitForSingleObject(stop_event, 15000) == WAIT_OBJECT_0) InterlockedExchange(&shared->stop_seen, 1);
    else status.dwWin32ExitCode = ERROR_TIMEOUT;
    status.dwControlsAccepted = 0;
    status.dwCurrentState = SERVICE_STOPPED;
    SetServiceStatus(handle, &status);
}

static int run_service(DWORD owner, DWORD cookie)
{
    SERVICE_TABLE_ENTRYW table[] = {{name, service_main}, {NULL, NULL}};
    HANDLE mapping, controller;
    DWORD start, delay;
    int ret = 2;

    names(owner, cookie);
    mapping = OpenFileMappingW(FILE_MAP_WRITE, FALSE, mapping_name);
    if (!mapping) return 2;
    shared = MapViewOfFile(mapping, FILE_MAP_WRITE, 0, 0, sizeof(*shared));
    CloseHandle(mapping);
    if (!shared) return 2;
    controller = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, owner);
    if (!controller || owner == GetCurrentProcessId() || !test_image(controller, NULL) ||
        WaitForSingleObject(controller, 0) != WAIT_TIMEOUT || shared->owner != owner || shared->cookie != cookie ||
        shared->mode > EARLY || (delay = shared->delay) > MAX_DELAY ||
        InterlockedCompareExchange(&shared->pid, GetCurrentProcessId(), 0)) goto done;

    start = GetTickCount();
    if (shared->mode == EARLY)
    {
        /* Let the controller acquire a process handle before the PID goes
         * away. The controller checks our actual exit code, not just 1053. */
        while (!shared->observed && GetTickCount() - start < 3000) Sleep(5);
        if (shared->observed) ret = EARLY_EXIT;
        goto done;
    }

    /* Both cases take exactly the same path. A real timeout can end this
     * process during Sleep; there is no synthetic timeout or early return. */
    Sleep(delay);
    shared->slept = GetTickCount() - start;
    stop_event = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!stop_event || WaitForSingleObject(controller, 0) != WAIT_TIMEOUT) goto done;
    InterlockedExchange(&shared->dispatch, 1);
    if (StartServiceCtrlDispatcherW(table) && shared->stop_seen) ret = 0;
done:
    if (stop_event) CloseHandle(stop_event);
    if (controller) CloseHandle(controller);
    UnmapViewOfFile(shared);
    return ret;
}

struct observation { volatile LONG done; HANDLE process; USHORT machine; };

static DWORD WINAPI observe(void *arg)
{
    struct observation *o = arg;
    DWORD start = GetTickCount(), pid;
    while (!o->done && !shared->pid && GetTickCount() - start < MAX_DELAY + 10000) Sleep(5);
    pid = shared->pid;
    if (!pid || pid == GetCurrentProcessId()) return 1;
    o->process = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!o->process || GetProcessId(o->process) != pid || !test_image(o->process, &o->machine) ||
        WaitForSingleObject(o->process, 0) != WAIT_TIMEOUT) return 1;
    InterlockedExchange(&shared->observed, 1);
    return 0;
}

static BOOL wait_state(SC_HANDLE service, DWORD wanted, DWORD stopping_pid, SERVICE_STATUS_PROCESS *s)
{
    DWORD start = GetTickCount(), size;
    BOOL stop_pending = FALSE;
    do
    {
        if (!QueryServiceStatusEx(service, SC_STATUS_PROCESS_INFO, (BYTE *)s, sizeof(*s), &size) ||
            s->dwServiceType != SERVICE_WIN32_OWN_PROCESS) return FALSE;
        if (s->dwCurrentState == wanted) return TRUE;
        /* The handler only signals stop_event. Its reply can beat service_main's
         * STOPPED report. Only the process we successfully told to stop may
         * still be RUNNING, and never after a STOP_PENDING report. */
        if (s->dwCurrentState == SERVICE_RUNNING)
        {
            if (!stopping_pid || stop_pending || s->dwProcessId != stopping_pid || s->dwWin32ExitCode) return FALSE;
        }
        else if (s->dwCurrentState == SERVICE_STOP_PENDING && wanted == SERVICE_STOPPED) stop_pending = TRUE;
        else if (s->dwCurrentState != SERVICE_START_PENDING || stopping_pid || stop_pending) return FALSE;
        Sleep(20);
    } while (GetTickCount() - start < 5000);
    return FALSE;
}

/* Allow for tick granularity and process startup. Both Wine's original
 * 10 s and the extended 30 s connect deadline are useful test targets.
 * A private prefix may instead override the deadline in milliseconds. */
static BOOL near_deadline(DWORD elapsed, DWORD limit)
{
    return limit && limit <= MAX_DELAY && elapsed + min(100u, limit / 10) >= limit && elapsed <= limit + 5000;
}

static BOOL timeout_elapsed(DWORD elapsed)
{
    union { DWORD dword; WCHAR text[64]; } data;
    DWORD type, size = sizeof(data), limit = 0;
    if (!RegGetValueW(HKEY_LOCAL_MACHINE, L"System\\CurrentControlSet\\Control", L"ServicesPipeTimeout",
                      RRF_RT_REG_DWORD | RRF_RT_REG_SZ, &type, &data, &size))
    {
        if (type == REG_DWORD) limit = data.dword;
        else if (!number(data.text, MAXDWORD, &limit)) limit = 0;
    }
    if (limit && limit != INFINITE) return near_deadline(elapsed, limit);
    return near_deadline(elapsed, 10000) || near_deadline(elapsed, 30000);
}

static int run_test(DWORD delay, enum mode mode, const WCHAR *label)
{
    DWORD owner = GetCurrentProcessId(), cookie, error = ERROR_GEN_FAILURE, elapsed = 0, code = STILL_ACTIVE;
    DWORD start, retry, pid = 0, stopping_pid = 0;
    LARGE_INTEGER counter;
    WCHAR command[160];
    HANDLE mapping, watcher = NULL;
    static struct observation o;
    SC_HANDLE scm = NULL, service = NULL;
    SERVICE_STATUS_PROCESS state = {0};
    SERVICE_STATUS reply;
    BOOL ok = FALSE, running = FALSE, stopped = FALSE, deleted = FALSE, observed = FALSE;

    if (!QueryPerformanceCounter(&counter)) return 2;
    cookie = counter.LowPart;
    names(owner, cookie);
    swprintf(command, ARRAYSIZE(command), L"\"" INPUT L"\" --service %lu %lu", owner, cookie);
    mapping = CreateFileMappingW(INVALID_HANDLE_VALUE, NULL, PAGE_READWRITE, 0, sizeof(*shared), mapping_name);
    if (!mapping || GetLastError() == ERROR_ALREADY_EXISTS) goto done;
    shared = MapViewOfFile(mapping, FILE_MAP_WRITE, 0, 0, sizeof(*shared));
    if (!shared) goto done;
    shared->owner = owner;
    shared->cookie = cookie;
    shared->delay = delay;
    shared->mode = mode;

    scm = OpenSCManagerW(NULL, NULL, SC_MANAGER_CREATE_SERVICE);
    if (!scm) goto done;
    /* Never open, stop or delete a pre-existing service, even on collision. */
    service = CreateServiceW(scm, name, NULL, SERVICE_START | SERVICE_STOP | SERVICE_QUERY_STATUS | DELETE,
                             SERVICE_WIN32_OWN_PROCESS, SERVICE_DEMAND_START, SERVICE_ERROR_NORMAL,
                             command, NULL, NULL, NULL, NULL, NULL);
    if (!service) goto done;
    watcher = CreateThread(NULL, 0, observe, &o, 0, NULL);
    if (!watcher) goto done;
    retry = GetTickCount();
    for (;;)
    {
        start = GetTickCount();
        error = StartServiceW(service, 0, NULL) ? ERROR_SUCCESS : GetLastError();
        elapsed = GetTickCount() - start;
        if (error != ERROR_SERVICE_DATABASE_LOCKED || GetTickCount() - retry >= 5000) break;
        Sleep(100);
    }
    InterlockedExchange(&o.done, 1);
    if (WaitForSingleObject(watcher, 5000) != WAIT_OBJECT_0)
    {
        /* The observer may still be using the mapping. Let process exit
         * release it, but do not abandon the service we just created. */
        if (!error) ControlService(service, SERVICE_CONTROL_STOP, &reply);
        DeleteService(service);
        fputs("fex-x64-scm: observer timeout\n", stderr);
        ExitProcess(1);
    }
    CloseHandle(watcher);
    pid = shared->pid;
    observed = shared->observed != 0;
    if (!error)
    {
        running = wait_state(service, SERVICE_RUNNING, 0, &state) && observed && state.dwProcessId == pid &&
                  !state.dwWin32ExitCode && (state.dwControlsAccepted & SERVICE_ACCEPT_STOP) &&
                  WaitForSingleObject(o.process, 0) == WAIT_TIMEOUT;
        ok = mode == CONNECT && running && shared->dispatch && shared->slept + 32 >= delay &&
             elapsed + 32 >= delay && elapsed <= delay + 10000;
        if (!ControlService(service, SERVICE_CONTROL_STOP, &reply)) ok = FALSE;
        else if (ok && reply.dwCurrentState == SERVICE_RUNNING) stopping_pid = pid;
    }
    else if (error == ERROR_SERVICE_REQUEST_TIMEOUT && observed && !shared->dispatch)
    {
        /* A connection timeout must interrupt the requested sleep. An
         * early exit must wake SCM promptly, not wait out its pipe timer. */
        ok = mode == EARLY ? elapsed < 5000 : mode == TIMEOUT && !shared->slept &&
             elapsed < delay + 2000 && timeout_elapsed(elapsed);
    }

    stopped = wait_state(service, SERVICE_STOPPED, stopping_pid, &state) && !state.dwProcessId;
    if (error && state.dwCurrentState == SERVICE_RUNNING)
    {
        /* An unexpected live service is a failure even if cleanup succeeds. */
        ControlService(service, SERVICE_CONTROL_STOP, &reply);
        ok = FALSE;
    }
    if (!stopped || !o.process || WaitForSingleObject(o.process, 5000) != WAIT_OBJECT_0 ||
        !GetExitCodeProcess(o.process, &code)) ok = FALSE;
    if (mode == CONNECT && (!shared->stop_seen || state.dwWin32ExitCode || code)) ok = FALSE;
    if (mode == EARLY && code != EARLY_EXIT) ok = FALSE;
done:
    if (!watcher) fprintf(stderr, "fex-x64-scm: setup error %lu\n", GetLastError());
    if (service)
    {
        deleted = DeleteService(service);
        CloseServiceHandle(service);
    }
    if (scm) CloseServiceHandle(scm);
    if (o.process) CloseHandle(o.process);
    if (shared) UnmapViewOfFile(shared);
    if (mapping) CloseHandle(mapping);
    printf("fex-x64-scm: mode=%ls delay_ms=%lu elapsed_ms=%lu error=%lu pid=%lu observed=%d guest_machine=0x%04x "
           "running=%d stopped=%d exit=%lu deleted=%d controller=%04lx thread=%04lx\n",
           label, delay, elapsed, error, pid, observed, o.machine, running, stopped, code, deleted,
           owner, GetCurrentThreadId());
    puts(ok && deleted ? "fex-x64-scm: PASS" : "fex-x64-scm: FAIL");
    return ok && deleted ? 0 : 1;
}

int wmain(int argc, WCHAR **argv)
{
    DWORD delay, owner, cookie;
    enum mode mode;
    if (argc == 4 && !wcscmp(argv[1], L"--service"))
    {
        if (!number(argv[2], MAXDWORD, &owner) || !owner || !number(argv[3], MAXDWORD, &cookie) ||
            !private_target(TRUE)) return 2;
        return run_service(owner, cookie);
    }
    if (argc != 3 || !number(argv[1], MAX_DELAY, &delay)) goto usage;
    if (!wcscmp(argv[2], L"success")) mode = CONNECT;
    else if (!wcscmp(argv[2], L"timeout")) mode = TIMEOUT;
    else if (!wcscmp(argv[2], L"exit")) mode = EARLY;
    else goto usage;
    if (!private_target(FALSE))
    {
        fputs("fex-x64-scm: requires an opted-in private FEX run-file prefix and AMD64 Wine 12\n", stderr);
        return 2;
    }
    return run_test(delay, mode, argv[2]);
usage:
    fputs("usage: fex-x64-scm <delay_ms:0..60000> <success|timeout|exit>\n", stderr);
    return 2;
}

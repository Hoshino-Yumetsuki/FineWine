/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Driver services have no public PID. Hold the group's Win32 host handle
 * across STOP: SCM detaches the controller before the host has exited. */
#include <windows.h>
#include <winioctl.h>
#include <stdio.h>
#include <string.h>

#include "driver-kmdf-timer.h"

static BOOL check(SC_HANDLE scm, const WCHAR *name, DWORD state, DWORD error)
{
    SC_HANDLE service = OpenServiceW(scm, name, SERVICE_QUERY_STATUS);
    SERVICE_STATUS s = {0};
    SERVICE_STATUS_PROCESS ex = {0};
    DWORD size;
    BOOL ok;

    if (!service) return FALSE;
    ok = QueryServiceStatus(service, &s) &&
         QueryServiceStatusEx(service, SC_STATUS_PROCESS_INFO, (BYTE *)&ex, sizeof(ex), &size) &&
         s.dwServiceType == SERVICE_KERNEL_DRIVER && s.dwCurrentState == state &&
         s.dwWin32ExitCode == error && !s.dwServiceSpecificExitCode &&
         ex.dwServiceType == s.dwServiceType && ex.dwCurrentState == state &&
         ex.dwWin32ExitCode == error && !ex.dwServiceSpecificExitCode;
    CloseServiceHandle(service);
    if (!ok) fprintf(stderr, "driver-wdf: %ls status %lu/%lu, extended %lu/%lu, expected %lu/%lu\n",
                     name, s.dwCurrentState, s.dwWin32ExitCode, ex.dwCurrentState, ex.dwWin32ExitCode, state, error);
    return ok;
}

/* Check the installed service before the first client in a fresh SCM. The
 * service exists but has never been started in this session (Win32 1077). */
static BOOL check_kmdf_install(SC_HANDLE scm)
{
    static const WCHAR provider[] = L"Wdf01000";
    static const WCHAR key[] = L"System\\CurrentControlSet\\Control\\Wdf\\Kmdf\\KmdfLibrary\\Versions\\1";
    static const WCHAR suffix[] = L"\\drivers\\Wdf01000.sys";
    WCHAR path[MAX_PATH], value[ARRAYSIZE(provider)];
    DWORD len, size = sizeof(value);
    SC_HANDLE service;
    QUERY_SERVICE_CONFIGW *config;
    BOOL ok = FALSE;

    if (RegGetValueW(HKEY_LOCAL_MACHINE, key, L"Service", RRF_RT_REG_SZ, NULL, value, &size) ||
        size != sizeof(provider) || lstrcmpiW(value, provider)) return FALSE;
    len = GetSystemDirectoryW(path, ARRAYSIZE(path));
    if (!len || len > ARRAYSIZE(path) - ARRAYSIZE(suffix)) return FALSE;
    lstrcatW(path, suffix);
    if (!(service = OpenServiceW(scm, provider, SERVICE_QUERY_CONFIG))) return FALSE;
    if (!QueryServiceConfigW(service, NULL, 0, &size) && GetLastError() == ERROR_INSUFFICIENT_BUFFER &&
        (config = HeapAlloc(GetProcessHeap(), 0, size)))
    {
        ok = QueryServiceConfigW(service, config, size, &size) &&
             config->dwServiceType == SERVICE_KERNEL_DRIVER && config->dwStartType == SERVICE_DEMAND_START &&
             config->dwErrorControl == SERVICE_ERROR_NORMAL && config->lpBinaryPathName &&
             !lstrcmpiW(config->lpBinaryPathName, path);
        HeapFree(GetProcessHeap(), 0, config);
    }
    CloseServiceHandle(service);
    return ok && check(scm, provider, SERVICE_STOPPED, ERROR_SERVICE_NEVER_STARTED);
}

/* sc.exe's process exit code would lose the high bits of the error. */
static int check_failed_start(SC_HANDLE scm, const WCHAR *name, DWORD expected)
{
    SC_HANDLE service = OpenServiceW(scm, name, SERVICE_START);
    DWORD error;

    if (!service) return 1;
    error = StartServiceW(service, 0, NULL) ? ERROR_SUCCESS : GetLastError();
    CloseServiceHandle(service);
    printf("driver-wdf: %ls start error %lu (expected %lu)\n", name, error, expected);
    return error != expected || !check(scm, name, SERVICE_STOPPED, error);
}

static HANDLE open_host(SC_HANDLE scm, const WCHAR *group, DWORD *pid)
{
    ENUM_SERVICE_STATUS_PROCESSW hosts[16];
    DWORD count = 0, size;
    HANDLE process;
    BOOL listed;

    listed = EnumServicesStatusExW(scm, SC_ENUM_PROCESS_INFO, SERVICE_WIN32_OWN_PROCESS, SERVICE_ACTIVE,
                                  (BYTE *)hosts, sizeof(hosts), &size, &count, NULL, group);
    if (!listed || count != 1)
    {
        fprintf(stderr, "driver-wdf: %ls expected one host, got %lu (error %lu)\n",
                group, count, listed ? ERROR_SUCCESS : GetLastError());
        return NULL;
    }
    *pid = hosts[0].ServiceStatusProcess.dwProcessId;
    process = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, *pid);
    if (process && WaitForSingleObject(process, 0) == WAIT_TIMEOUT) return process;

    fprintf(stderr, "driver-wdf: %ls could not hold live host pid %lu\n", group, *pid);
    if (process) CloseHandle(process);
    return NULL;
}

#ifdef KMDF_EXPECT_HOST
/* The legacy IsWow64Process2 view can conflate AMD64 with native ARM64.
 * Ask Wine about the live process, not the on-disk ARM64X host image. */
static BOOL check_machines(HANDLE process)
{
    PROCESS_MACHINE_INFORMATION observer = {0}, host = {0};

    if (!GetProcessInformation(GetCurrentProcess(), ProcessMachineTypeInfo, &observer, sizeof(observer)) ||
        !GetProcessInformation(process, ProcessMachineTypeInfo, &host, sizeof(host)))
    {
        fprintf(stderr, "driver-wdf: process machine query failed: %lu\n", GetLastError());
        return FALSE;
    }
    printf("driver-wdf: observer machine %#x, host machine %#x (expected %#x)\n",
           observer.ProcessMachine, host.ProcessMachine, KMDF_EXPECT_HOST);
    return observer.ProcessMachine == IMAGE_FILE_MACHINE_AMD64 && host.ProcessMachine == KMDF_EXPECT_HOST;
}
#endif

static BOOL stop_host(SC_HANDLE scm, const WCHAR *controller, HANDLE process, DWORD pid, const WCHAR *soak_provider)
{
    SC_HANDLE service = OpenServiceW(scm, controller, SERVICE_STOP);
    SERVICE_STATUS status;
    DWORD code, start, wait, error, retries = 0;
    BOOL stopped;

    if (!service)
    {
        fprintf(stderr, "driver-wdf: %ls open for STOP failed: %lu\n", controller, GetLastError());
        return FALSE;
    }
    /* Only the soak observer opened a device. CloseHandle can return while
     * the host is still processing CLEANUP and CLOSE. Never accept a busy
     * result as a stop or retry after either service or the original host exits. */
    start = GetTickCount();
    while (!(stopped = ControlService(service, SERVICE_CONTROL_STOP, &status)))
    {
        error = GetLastError();
        if (!soak_provider || error != ERROR_BUSY || WaitForSingleObject(process, 10) != WAIT_TIMEOUT ||
            !check(scm, controller, SERVICE_RUNNING, 0) || !check(scm, soak_provider, SERVICE_RUNNING, 0) ||
            GetTickCount() - start >= 1000 || WaitForSingleObject(process, 0) != WAIT_TIMEOUT) break;
        printf("driver-wdf: pid %lu STOP returned busy after device close, retry %lu\n", pid, ++retries);
    }
    CloseServiceHandle(service);
    if (!stopped)
    {
        fprintf(stderr, "driver-wdf: %ls STOP failed: %lu\n", controller, error);
        return FALSE;
    }

    start = GetTickCount();
    printf("driver-wdf: pid %lu at STOP wait %lu\n", pid, WaitForSingleObject(process, 0));
    wait = WaitForSingleObject(process, 10000);
    if (wait != WAIT_OBJECT_0 || !GetExitCodeProcess(process, &code))
    {
        fprintf(stderr, "driver-wdf: pid %lu could not confirm exit (wait %lu, error %lu)\n",
                pid, wait, GetLastError());
        return FALSE;
    }
    printf("driver-wdf: pid %lu exited %lu after %lu ms\n", pid, code, GetTickCount() - start);
    return code == 0;
}

static BOOL wait_live_host(HANDLE process, DWORD pid, DWORD timeout)
{
    DWORD wait = WaitForSingleObject(process, timeout), code;

    if (wait == WAIT_TIMEOUT) return TRUE;
    if (wait == WAIT_OBJECT_0 && GetExitCodeProcess(process, &code))
        fprintf(stderr, "driver-wdf: kmdf-soak pid %lu exited before STOP with code %lu\n", pid, code);
    else
        fprintf(stderr, "driver-wdf: kmdf-soak pid %lu could not confirm liveness (wait %lu, error %lu)\n",
                pid, wait, GetLastError());
    return FALSE;
}

static BOOL wait_live_until(HANDLE process, DWORD pid, DWORD start, DWORD target)
{
    DWORD elapsed;

    while ((elapsed = GetTickCount() - start) < target)
        if (!wait_live_host(process, pid, target - elapsed)) return FALSE;
    return wait_live_host(process, pid, 0);
}

static BOOL queue_ioctl(HANDLE device, DWORD code, DWORD in_size, DWORD out_size, DWORD expected_error,
                        ULONG *sequence, struct orchard_sample *sample)
{
    struct orchard_reply reply = {0};
    ULONG cookie = 0xc10c0000 + ++(*sequence);
    DWORD bytes = 0, error;
    BOOL ok;

    ok = DeviceIoControl(device, code, &cookie, in_size, &reply, out_size, &bytes, NULL);
    error = ok ? ERROR_SUCCESS : GetLastError();
    if (expected_error && !ok && error == expected_error && !bytes) return TRUE;
    if (!expected_error && ok && bytes == sizeof(reply) && reply.cookie == cookie && reply.sequence == *sequence)
    {
        *sample = reply.sample;
        return TRUE;
    }
    fprintf(stderr, "driver-wdf: queue request %lu returned %d, error %lu (expected %lu), bytes %lu, cookie %#lx, sequence %lu\n",
            *sequence, ok, error, expected_error, bytes, reply.cookie, reply.sequence);
    return FALSE;
}

static BOOL clock_ioctl(HANDLE device, DWORD pid, DWORD ioctl, const char *phase, struct orchard_sample *sample, ULONG *sequence)
{
    DWORD bytes = 0;

    if (sequence) return queue_ioctl(device, ioctl, sizeof(ULONG), sizeof(struct orchard_reply), 0, sequence, sample);

    if (!DeviceIoControl(device, ioctl, NULL, 0, sample, sizeof(*sample), &bytes, NULL))
    {
        fprintf(stderr, "driver-wdf: kmdf-soak pid %lu %s IOCTL failed: %lu\n", pid, phase, GetLastError());
        return FALSE;
    }
    if (bytes == sizeof(*sample)) return TRUE;
    fprintf(stderr, "driver-wdf: kmdf-soak pid %lu %s IOCTL returned %lu bytes, expected %lu\n",
            pid, phase, bytes, (DWORD)sizeof(*sample));
    return FALSE;
}

static void log_clock_sample(DWORD pid, const char *phase, DWORD elapsed, const struct orchard_sample *sample)
{
    printf("driver-wdf: kmdf-soak pid %lu %s elapsed %lu ms ticks %lu state %lu\n",
           pid, phase, elapsed, sample->ticks, sample->state);
    fflush(stdout);
}

static BOOL soak_host(SC_HANDLE scm, const WCHAR *controller, const WCHAR *provider, HANDLE process, DWORD pid, BOOL queue)
{
    static const DWORD sample_at[] = {0, 20000, 40000, 61000};
    ULONG count = 0, *sequence = queue ? &count : NULL;
    struct orchard_sample sample;
    DWORD i, now, start = 0;
    ULONG ticks = 0;
    BOOL ok = FALSE;
    HANDLE device;

    device = CreateFileW(ORCHARD_CLOCK_PATH, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, 0, NULL);
    if (device == INVALID_HANDLE_VALUE)
    {
        fprintf(stderr, "driver-wdf: kmdf-soak pid %lu could not open %ls: %lu\n",
                pid, ORCHARD_CLOCK_PATH, GetLastError());
        return FALSE;
    }

    if (queue)
    {
        /* A short DRAIN must not stop the timer. The next valid reply must
         * count the three rejected requests too, proving dispatch continued. */
        if (!queue_ioctl(device, IOCTL_ORCHARD_QUERY, 1, sizeof(struct orchard_reply), ERROR_INSUFFICIENT_BUFFER, sequence, NULL) ||
            !queue_ioctl(device, IOCTL_ORCHARD_DRAIN, sizeof(ULONG), 1, ERROR_INSUFFICIENT_BUFFER, sequence, NULL) ||
            !queue_ioctl(device, CTL_CODE(FILE_DEVICE_UNKNOWN, 0x802, METHOD_BUFFERED, FILE_READ_ACCESS),
                         sizeof(ULONG), sizeof(struct orchard_reply), ERROR_INVALID_FUNCTION, sequence, NULL)) goto done;
    }
    for (i = 0; i < sizeof(sample_at) / sizeof(sample_at[0]); ++i)
    {
        if (!wait_live_until(process, pid, start, sample_at[i])) goto done;
        if (!check(scm, controller, SERVICE_RUNNING, 0) || !check(scm, provider, SERVICE_RUNNING, 0))
        {
            fprintf(stderr, "driver-wdf: kmdf-soak pid %lu expected both driver services RUNNING at sample %lu\n",
                    pid, i + 1);
            goto done;
        }
        if (!clock_ioctl(device, pid, IOCTL_ORCHARD_QUERY, "sample", &sample, sequence)) goto done;
        now = GetTickCount();
        if (!i) start = now; /* Time the soak from the first completed query. */
        log_clock_sample(pid, "sample", now - start, &sample);
        if (!wait_live_host(process, pid, 0)) goto done;
        if (sample.state != ORCHARD_TICKING || (i && sample.ticks <= ticks))
        {
            fprintf(stderr, "driver-wdf: kmdf-soak pid %lu sample %lu expected TICKING with advancing ticks (previous %lu)\n",
                    pid, i + 1, ticks);
            goto done;
        }
        ticks = sample.ticks;
    }

    if (!clock_ioctl(device, pid, IOCTL_ORCHARD_DRAIN, "drain", &sample, sequence)) goto done;
    now = GetTickCount();
    log_clock_sample(pid, "drain", now - start, &sample);
    if (sample.state != ORCHARD_DRAINED || sample.ticks < ticks)
    {
        fprintf(stderr, "driver-wdf: kmdf-soak pid %lu expected DRAINED with at least %lu ticks\n", pid, ticks);
        goto done;
    }
    ticks = sample.ticks;
    if (!wait_live_until(process, pid, now, 1000) ||
        !clock_ioctl(device, pid, IOCTL_ORCHARD_QUERY, "final", &sample, sequence)) goto done;
    log_clock_sample(pid, "final", GetTickCount() - start, &sample);
    if (!wait_live_host(process, pid, 0)) goto done;
    ok = sample.state == ORCHARD_DRAINED && sample.ticks == ticks;
    if (!ok) fprintf(stderr, "driver-wdf: kmdf-soak pid %lu expected DRAINED tick count to stay at %lu\n", pid, ticks);
    else if (queue) printf("driver-wdf: queue pid %lu verified %lu dispatches including three rejected requests\n", pid, count);

done:
    if (!CloseHandle(device))
    {
        fprintf(stderr, "driver-wdf: kmdf-soak pid %lu device close failed: %lu\n", pid, GetLastError());
        return FALSE;
    }
    return ok;
}

int main(int argc, char **argv)
{
    const WCHAR *controller, *group = L"OrchardWdf", *provider = L"OrchardLibrary";
    BOOL kmdf, soak, queue, failed, ok = FALSE;
    SC_HANDLE scm;
    HANDLE process;
    DWORD pid;

    if (argc != 2) return 2;
    scm = OpenSCManagerW(NULL, NULL, SC_MANAGER_CONNECT | SC_MANAGER_ENUMERATE_SERVICE);
    if (!scm) return 1;
    if (!strcmp(argv[1], "kmdf-installed"))
    {
        ok = check_kmdf_install(scm);
        if (!ok) fprintf(stderr, "driver-wdf: expected the major-version mapping and an unstarted demand service\n");
        goto done;
    }
    queue = !strcmp(argv[1], "kmdf-queue");
    soak = queue || !strcmp(argv[1], "kmdf-soak");
    kmdf = soak || !strcmp(argv[1], "kmdf");
    if (kmdf)
    {
        controller = L"FineWineKmdfClient";
        group = L"FineWineKmdfProbe";
        provider = L"Wdf01000";
    }
    else if (!strcmp(argv[1], "normal")) controller = L"OrchardFramework";
    else if (!strcmp(argv[1], "terminal")) controller = L"OrchardTerminal";
    else if (!strcmp(argv[1], "rollback")) controller = L"OrchardRollback";
    else
    {
        int ret;

        if (!strcmp(argv[1], "plain"))
            ret = check_failed_start(scm, L"FineWineFailProbe", ERROR_INVALID_FUNCTION);
        else if (!strcmp(argv[1], "unmapped"))
            ret = check_failed_start(scm, L"OrchardSplitClient", ERROR_FILE_NOT_FOUND);
        else if (!strcmp(argv[1], "missing-image"))
            ret = check_failed_start(scm, L"OrchardSplitClient", ERROR_DLL_INIT_FAILED) ||
                  !check(scm, L"OrchardSplitProvider", SERVICE_STOPPED, ERROR_DLL_INIT_FAILED);
        else if (!strcmp(argv[1], "recovered"))
            ret = !check(scm, L"OrchardSplitClient", SERVICE_RUNNING, 0) ||
                  !check(scm, L"OrchardSplitProvider", SERVICE_STOPPED, 0);
        else ret = 2;
        CloseServiceHandle(scm);
        return ret;
    }
    failed = !kmdf && strcmp(argv[1], "normal") != 0;
    if (!(process = open_host(scm, group, &pid))) goto done;
#ifdef KMDF_EXPECT_HOST
    if (kmdf && !check_machines(process)) goto close_host;
#endif
    if (soak)
    {
        if (!soak_host(scm, controller, provider, process, pid, queue)) goto close_host;
    }
    else
    {
        if (kmdf && !check(scm, controller, SERVICE_RUNNING, 0)) goto close_host;
        if (!check(scm, provider, SERVICE_RUNNING, 0)) goto close_host;
    }
    if (!kmdf &&
        (!check(scm, L"OrchardUser1", failed ? SERVICE_STOPPED : SERVICE_RUNNING, failed ? ERROR_OPERATION_ABORTED : 0) ||
         !check(scm, L"OrchardUser2", failed ? SERVICE_STOPPED : SERVICE_RUNNING, 0))) goto close_host;
    if (!stop_host(scm, controller, process, pid, soak ? provider : NULL) ||
        !check(scm, controller, SERVICE_STOPPED, 0)) goto close_host;
    if (!kmdf &&
        (!check(scm, L"OrchardUser1", SERVICE_STOPPED, failed ? ERROR_OPERATION_ABORTED : 0) ||
         !check(scm, L"OrchardUser2", SERVICE_STOPPED, 0))) goto close_host;
    ok = check(scm, provider, SERVICE_STOPPED, failed ? ERROR_BUSY : 0);

close_host:
    CloseHandle(process);
done:
    CloseServiceHandle(scm);
    return !ok;
}

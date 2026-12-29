/* SPDX-License-Identifier: LGPL-2.1-or-later
 * One image, two independent winedevice hosts. Each controller loads P in
 * its own host; only host shutdown unloads that instance of P.
 */
#define CONTROLLER_A L"FineWineMultiA"
#define CONTROLLER_B L"FineWineMultiB"
#define PROVIDER L"FineWineMultiP"
#define UNLOAD_EVENT PROVIDER L".Unloaded.%lu"

#ifdef DRIVER_MULTIHOST_KERNEL
#define _NO_CRT_STDIO_INLINE
#include <stdio.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <windef.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntddk.h>

#define SERVICE_KEY L"\\Registry\\Machine\\System\\CurrentControlSet\\Services\\"

static BOOL loading;
static HANDLE unloaded;

static void WINAPI unload_provider(DRIVER_OBJECT *driver)
{
    (void)driver;
    ZwSetEvent(unloaded, NULL);
    ZwClose(unloaded);
}

static void WINAPI unload_controller(DRIVER_OBJECT *driver)
{
    (void)driver;
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *registry)
{
    UNICODE_STRING a = RTL_CONSTANT_STRING(SERVICE_KEY CONTROLLER_A);
    UNICODE_STRING b = RTL_CONSTANT_STRING(SERVICE_KEY CONTROLLER_B);
    UNICODE_STRING p = RTL_CONSTANT_STRING(SERVICE_KEY PROVIDER);
    NTSTATUS status;

    if (RtlEqualUnicodeString(registry, &p, TRUE))
    {
        OBJECT_ATTRIBUTES attr;
        UNICODE_STRING name;
        WCHAR buffer[64];

        /* Only a nested entry in the controller's process shares this flag.
         * The observer holds the event across STOP, without pinning a device. */
        if (!loading || unloaded) return STATUS_INVALID_DEVICE_STATE;
        if (_snwprintf(buffer, ARRAYSIZE(buffer), L"\\BaseNamedObjects\\" UNLOAD_EVENT,
                       HandleToULong(PsGetCurrentProcessId())) < 0) return STATUS_BUFFER_TOO_SMALL;
        RtlInitUnicodeString(&name, buffer);
        InitializeObjectAttributes(&attr, &name, OBJ_KERNEL_HANDLE, NULL, NULL);
        driver->DriverUnload = unload_provider;
        return ZwCreateEvent(&unloaded, EVENT_MODIFY_STATE, &attr, NotificationEvent, FALSE);
    }
    if (!RtlEqualUnicodeString(registry, &a, TRUE) && !RtlEqualUnicodeString(registry, &b, TRUE))
        return STATUS_INVALID_PARAMETER;
    driver->DriverUnload = unload_controller;
    loading = TRUE;
    status = ZwLoadDriver(&p);
    loading = FALSE;
    return status;
}
#else
#include <windows.h>
#include <stdio.h>

struct driver
{
    const WCHAR *name;
    SC_HANDLE service;
    HANDLE process, unloaded;
    DWORD pid;
    BOOL started;
};

static BOOL failed(const struct driver *d, const char *operation)
{
    fprintf(stderr, "driver-multihost: %ls %s failed: %lu\n", d->name, operation, GetLastError());
    return FALSE;
}

static BOOL install(SC_HANDLE scm, struct driver *d, BOOL controller)
{
    DWORD access = SERVICE_QUERY_STATUS | DELETE;

    /* P gets neither SCM start/stop rights nor a dependency declaration. */
    if (controller) access |= SERVICE_START | SERVICE_STOP;
    d->service = CreateServiceW(scm, d->name, NULL, access, SERVICE_KERNEL_DRIVER, SERVICE_DEMAND_START,
                                SERVICE_ERROR_NORMAL, L"C:\\windows\\system32\\drivers\\OrchardMulti.sys",
                                controller ? d->name : NULL, NULL, NULL, NULL, NULL);
    return d->service || failed(d, "CreateService");
}

static BOOL check(const struct driver *d, DWORD state, DWORD error, DWORD timeout)
{
    SERVICE_STATUS s;
    SERVICE_STATUS_PROCESS ex;
    DWORD size, start = GetTickCount();

    for (;;)
    {
        if (!QueryServiceStatus(d->service, &s)) return failed(d, "QueryServiceStatus");
        if (!QueryServiceStatusEx(d->service, SC_STATUS_PROCESS_INFO, (BYTE *)&ex, sizeof(ex), &size))
            return failed(d, "QueryServiceStatusEx");
        if (s.dwCurrentState == state && ex.dwCurrentState == state) break;
        if (GetTickCount() - start >= timeout) break;
        Sleep(20);
    }
    if (s.dwServiceType == SERVICE_KERNEL_DRIVER && ex.dwServiceType == SERVICE_KERNEL_DRIVER &&
        s.dwCurrentState == state && ex.dwCurrentState == state && !ex.dwProcessId &&
        s.dwWin32ExitCode == error && ex.dwWin32ExitCode == error &&
        !s.dwServiceSpecificExitCode && !ex.dwServiceSpecificExitCode) return TRUE;
    fprintf(stderr, "driver-multihost: %ls expected %s (error %lu), QueryServiceStatus/Ex "
            "state %lu/%lu, Win32 %lu/%lu, specific %lu/%lu, type %lu/%lu, pid %lu\n",
            d->name, state == SERVICE_RUNNING ? "RUNNING" : "STOPPED", error,
            s.dwCurrentState, ex.dwCurrentState, s.dwWin32ExitCode, ex.dwWin32ExitCode,
            s.dwServiceSpecificExitCode, ex.dwServiceSpecificExitCode, s.dwServiceType, ex.dwServiceType,
            ex.dwProcessId);
    return FALSE;
}

static BOOL live(const struct driver *d)
{
    DWORD process = WaitForSingleObject(d->process, 0), event = WaitForSingleObject(d->unloaded, 0);

    if (process == WAIT_TIMEOUT && event == WAIT_TIMEOUT) return TRUE;
    fprintf(stderr, "driver-multihost: %ls pid %lu expected live host and P, waits %lu/%lu\n",
            d->name, d->pid, process, event);
    return FALSE;
}

static BOOL start_host(SC_HANDLE scm, struct driver *d)
{
    ENUM_SERVICE_STATUS_PROCESSW hosts[16];
    DWORD count, size;
    WCHAR name[64];

    if (!StartServiceW(d->service, 0, NULL)) return failed(d, "StartService");
    d->started = TRUE;
    if (!check(d, SERVICE_RUNNING, 0, 5000)) return FALSE;

    /* Driver services have no public PID. The group is named after its sole
     * controller; keep the original Win32 process handle until after STOP. */
    if (!EnumServicesStatusExW(scm, SC_ENUM_PROCESS_INFO, SERVICE_WIN32_OWN_PROCESS, SERVICE_ACTIVE,
                               (BYTE *)hosts, sizeof(hosts), &size, &count, NULL, d->name))
        return failed(d, "EnumServicesStatusEx");
    if (count != 1 || hosts[0].ServiceStatusProcess.dwCurrentState != SERVICE_RUNNING ||
        !(d->pid = hosts[0].ServiceStatusProcess.dwProcessId))
    {
        fprintf(stderr, "driver-multihost: %ls expected one running host, found %lu\n", d->name, count);
        return FALSE;
    }
    d->process = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, d->pid);
    if (!d->process) return failed(d, "OpenProcess");
    swprintf(name, ARRAYSIZE(name), L"Global\\" UNLOAD_EVENT, d->pid);
    d->unloaded = OpenEventW(SYNCHRONIZE, FALSE, name);
    if (!d->unloaded) return failed(d, "OpenEvent for nested P");
    if (!live(d)) return FALSE;
    printf("driver-multihost: %ls pid %lu loaded P\n", d->name, d->pid);
    return TRUE;
}

static BOOL stop_host(struct driver *d)
{
    SERVICE_STATUS s;
    DWORD wait, code;

    if (!live(d)) return FALSE;
    if (!ControlService(d->service, SERVICE_CONTROL_STOP, &s)) return failed(d, "STOP");
    d->started = FALSE;
    wait = WaitForSingleObject(d->process, 10000);
    if (wait != WAIT_OBJECT_0)
    {
        fprintf(stderr, "driver-multihost: %ls pid %lu exit wait %lu\n", d->name, d->pid, wait);
        return FALSE;
    }
    if (!GetExitCodeProcess(d->process, &code)) return failed(d, "GetExitCodeProcess");
    wait = WaitForSingleObject(d->unloaded, 0);
    if (code || wait != WAIT_OBJECT_0)
    {
        fprintf(stderr, "driver-multihost: %ls pid %lu exit code %lu, P unload wait %lu (expected 0/0)\n",
                d->name, d->pid, code, wait);
        return FALSE;
    }
    printf("driver-multihost: %ls pid %lu unloaded P and exited 0\n", d->name, d->pid);
    return check(d, SERVICE_STOPPED, 0, 5000);
}

static BOOL cleanup(struct driver *d)
{
    SERVICE_STATUS s;
    BOOL ok = TRUE;

    /* Best effort only on a failed setup or assertion. */
    if (d->started && ControlService(d->service, SERVICE_CONTROL_STOP, &s) && d->process)
        WaitForSingleObject(d->process, 10000);
    if (d->unloaded) CloseHandle(d->unloaded);
    if (d->process) CloseHandle(d->process);
    if (d->service)
    {
        if (!DeleteService(d->service)) ok = failed(d, "DeleteService");
        CloseServiceHandle(d->service);
    }
    return ok;
}

int main(void)
{
    struct driver a = {.name = CONTROLLER_A}, b = {.name = CONTROLLER_B}, p = {.name = PROVIDER};
    SC_HANDLE scm;
    BOOL ok = FALSE;

    setvbuf(stdout, NULL, _IONBF, 0);
    scm = OpenSCManagerW(NULL, NULL, SC_MANAGER_CONNECT | SC_MANAGER_CREATE_SERVICE | SC_MANAGER_ENUMERATE_SERVICE);
    if (!scm)
    {
        fprintf(stderr, "driver-multihost: OpenSCManager failed: %lu\n", GetLastError());
        return 1;
    }
    if (!install(scm, &p, FALSE) || !install(scm, &a, TRUE) || !install(scm, &b, TRUE) ||
        !check(&p, SERVICE_STOPPED, ERROR_SERVICE_NEVER_STARTED, 0) ||
        !start_host(scm, &a) || !check(&p, SERVICE_RUNNING, 0, 0) || !start_host(scm, &b)) goto done;
    if (a.pid == b.pid)
    {
        fprintf(stderr, "driver-multihost: A and B share pid %lu\n", a.pid);
        goto done;
    }
    if (!check(&a, SERVICE_RUNNING, 0, 0) || !check(&p, SERVICE_RUNNING, 0, 0) || !live(&b)) goto done;
    printf("driver-multihost: before STOP, A, B and P RUNNING\n");
    if (!stop_host(&a)) goto done;

    /* A's final P report has happened. Do not retry a lost RUNNING state,
     * and still exercise the last shutdown if this is the broken runtime. */
    if (live(&b) && check(&b, SERVICE_RUNNING, 0, 0))
    {
        printf("driver-multihost: after A exit, B pid %lu RUNNING with P still loaded\n", b.pid);
        ok = check(&p, SERVICE_RUNNING, 0, 0);
        if (ok) printf("driver-multihost: after A exit, P RUNNING\n");
    }
    if (!stop_host(&b) || !check(&p, SERVICE_STOPPED, 0, 5000)) ok = FALSE;
    else printf("driver-multihost: after B exit, P STOPPED\n");

done:
    if (!cleanup(&a)) ok = FALSE;
    if (!cleanup(&b)) ok = FALSE;
    if (!cleanup(&p)) ok = FALSE;
    CloseServiceHandle(scm);
    return !ok;
}
#endif

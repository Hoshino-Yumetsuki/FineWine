/* SPDX-License-Identifier: LGPL-2.1-or-later
 * A standalone host with several directly loaded driver services. Only the
 * controller has an SCM process reference, so stopping it shuts the host down.
 */
#define ROOT L"FineWineGrove"
#define SERVICE_KEY L"\\Registry\\Machine\\System\\CurrentControlSet\\Services\\"
#define NODES 9

#ifdef DRIVER_SHUTDOWN_KERNEL
#include <stdarg.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <windef.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntddk.h>

static unsigned int unloaded;
static BOOL failed;

static NTSTATUS WINAPI late_init(DRIVER_OBJECT *driver, UNICODE_STRING *registry)
{
    (void)driver;
    (void)registry;
    failed = TRUE;
    return STATUS_CANCELLED;
}

static void WINAPI unload(DRIVER_OBJECT *driver)
{
    UNICODE_STRING late = RTL_CONSTANT_STRING(L"\\Driver\\OrchardLateRegistration");
    UNICODE_STRING marker = RTL_CONSTANT_STRING(L"\\??\\C:\\OrchardGrove.done");
    WCHAR last = driver->DriverName.Buffer[driver->DriverName.Length / sizeof(WCHAR) - 1];
    OBJECT_ATTRIBUTES attr;
    IO_STATUS_BLOCK io;
    HANDLE file;
    NTSTATUS status;
    unsigned int bit;

    /* Only the controller is stopped explicitly. The children are unloaded
     * by host shutdown and must not admit new registrations at this point. */
    if (last == 'e') bit = 1u << NODES;
    else
    {
        if (last < '0' || last >= '0' + NODES) return;
        bit = 1u << (last - '0');
        status = IoCreateDriver(&late, late_init);
        if (status != STATUS_SHUTDOWN_IN_PROGRESS) failed = TRUE;
        DbgPrint("driver-shutdown: child %u late registration %#lx\n", last - '0', status);
    }
    if (unloaded & bit) failed = TRUE;
    unloaded |= bit;
    if (failed || unloaded != (1u << (NODES + 1)) - 1) return;
    InitializeObjectAttributes(&attr, &marker, OBJ_KERNEL_HANDLE | OBJ_CASE_INSENSITIVE, NULL, NULL);
    status = ZwCreateFile(&file, GENERIC_WRITE | SYNCHRONIZE, &attr, &io, NULL, FILE_ATTRIBUTE_NORMAL,
                          0, FILE_CREATE, FILE_NON_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT, NULL, 0);
    if (!status) ZwClose(file);
    else DbgPrint("driver-shutdown: marker creation failed %#lx\n", status);
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *registry)
{
    UNICODE_STRING root = RTL_CONSTANT_STRING(SERVICE_KEY ROOT);
    WCHAR buffer[] = SERVICE_KEY ROOT L"0";
    UNICODE_STRING path;
    NTSTATUS status;
    unsigned int i;

    driver->DriverUnload = unload;
    if (!RtlEqualUnicodeString(registry, &root, TRUE)) return STATUS_SUCCESS;
    RtlInitUnicodeString(&path, buffer);
    for (i = 0; i < NODES; ++i)
    {
        buffer[path.Length / sizeof(WCHAR) - 1] = '0' + i;
        if ((status = ZwLoadDriver(&path))) return status;
    }
    return STATUS_SUCCESS;
}
#else
#include <windows.h>
#include <stdio.h>

static BOOL check_status(SC_HANDLE manager, const WCHAR *name, DWORD expected)
{
    SC_HANDLE service = OpenServiceW(manager, name, SERVICE_QUERY_STATUS);
    SERVICE_STATUS state = {0};
    ULONGLONG deadline = GetTickCount64() + 5000;
    BOOL ok = FALSE;

    if (!service) return FALSE;
    do
    {
        if (!QueryServiceStatus(service, &state)) break;
        if (state.dwServiceType != SERVICE_KERNEL_DRIVER) break;
        if (state.dwCurrentState == expected)
        {
            ok = !state.dwWin32ExitCode && !state.dwServiceSpecificExitCode;
            break;
        }
        Sleep(20);
    } while (GetTickCount64() < deadline);
    CloseServiceHandle(service);
    if (!ok) fprintf(stderr, "driver-shutdown: %ls type %lu, state %lu (expected %lu), error %lu\n",
                     name, state.dwServiceType, state.dwCurrentState, expected, state.dwWin32ExitCode);
    return ok;
}

int main(int argc, char **argv)
{
    SC_HANDLE manager = OpenSCManagerW(NULL, NULL, SC_MANAGER_CONNECT);
    WCHAR name[] = ROOT L"0";
    unsigned int i;
    DWORD state;
    BOOL ok;

    if (!manager || argc != 2) return 1;
    if (!strcmp(argv[1], "nested")) ok = check_status(manager, L"FineWineNestedChild", SERVICE_STOPPED);
    else
    {
        if (!strcmp(argv[1], "running")) state = SERVICE_RUNNING;
        else if (!strcmp(argv[1], "stopped")) state = SERVICE_STOPPED;
        else return 1;
        ok = check_status(manager, ROOT, state);
        for (i = 0; ok && i < NODES; ++i)
        {
            name[sizeof(name) / sizeof(WCHAR) - 2] = '0' + i;
            ok = check_status(manager, name, state);
        }
    }
    CloseServiceHandle(manager);
    if (!ok) return 1;
    if (!strcmp(argv[1], "stopped") && !DeleteFileW(L"C:\\OrchardGrove.done"))
    {
        fprintf(stderr, "driver-shutdown: missing successful unload marker, error %lu\n", GetLastError());
        return 1;
    }
    printf("driver-shutdown: %s passed\n", argv[1]);
    return 0;
}
#endif

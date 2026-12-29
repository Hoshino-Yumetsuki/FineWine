/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Check the actual ControlService result, not a truncated sc.exe exit code.
 * The service initially has no unload routine. An IOCTL enables it only
 * after two refused stops have left the driver and its device usable.
 */
#define PROBE_LINK L"\\DosDevices\\OrchardUnload"
#define PROBE_PATH L"\\\\.\\OrchardUnload"
#define ENABLE_UNLOAD CTL_CODE(FILE_DEVICE_UNKNOWN, 0x803, METHOD_BUFFERED, FILE_WRITE_ACCESS)

#ifdef DRIVER_UNLOAD_KERNEL
#include <stdarg.h>
#include <string.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <windef.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntddk.h>

static void WINAPI unload(DRIVER_OBJECT *driver)
{
    UNICODE_STRING link;
    RtlInitUnicodeString(&link, PROBE_LINK);
    IoDeleteSymbolicLink(&link);
    IoDeleteDevice(driver->DeviceObject);
}

static NTSTATUS WINAPI dispatch(DEVICE_OBJECT *device, IRP *irp)
{
    IO_STACK_LOCATION *stack = IoGetCurrentIrpStackLocation(irp);
    NTSTATUS status = STATUS_SUCCESS;

    if (stack->MajorFunction == IRP_MJ_DEVICE_CONTROL)
    {
        if (stack->Parameters.DeviceIoControl.IoControlCode != ENABLE_UNLOAD)
            status = STATUS_INVALID_DEVICE_REQUEST;
        else device->DriverObject->DriverUnload = unload;
    }
    irp->IoStatus.Status = status;
    irp->IoStatus.Information = 0;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    return status;
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *registry)
{
    UNICODE_STRING name, link;
    DEVICE_OBJECT *device;
    NTSTATUS status;

    static const WCHAR failed_service[] = L"\\FineWineUnloadFail";
    static BOOL entered;
    unsigned int len = registry->Length / sizeof(WCHAR), suffix = sizeof(failed_service) / sizeof(WCHAR) - 1;

    /* The failed service uses this same image while a sibling keeps the
     * host alive. A stale loader reference preserves this static variable. */
    if (entered) return STATUS_ASSERTION_FAILURE;
    entered = TRUE;
    if (len >= suffix && !memcmp(registry->Buffer + len - suffix, failed_service, suffix * sizeof(WCHAR)))
        return STATUS_NOT_IMPLEMENTED;
    driver->MajorFunction[IRP_MJ_CREATE] = dispatch;
    driver->MajorFunction[IRP_MJ_CLEANUP] = dispatch;
    driver->MajorFunction[IRP_MJ_CLOSE] = dispatch;
    driver->MajorFunction[IRP_MJ_DEVICE_CONTROL] = dispatch;
    RtlInitUnicodeString(&name, L"\\Device\\OrchardUnload");
    RtlInitUnicodeString(&link, PROBE_LINK);
    status = IoCreateDevice(driver, 0, &name, FILE_DEVICE_UNKNOWN, 0, FALSE, &device);
    if (status) return status;
    status = IoCreateSymbolicLink(&link, &name);
    if (status) IoDeleteDevice(device);
    else device->Flags &= ~DO_DEVICE_INITIALIZING;
    return status;
}
#else
#include <windows.h>
#include <winioctl.h>
#include <stdio.h>

int main(void)
{
    SC_HANDLE manager, service;
    SERVICE_STATUS state;
    HANDLE file;
    unsigned int i;
    DWORD size;
    BOOL ret;

    if (!(manager = OpenSCManagerW(NULL, NULL, SC_MANAGER_CONNECT))) return 1;
    service = OpenServiceW(manager, L"FineWineUnload", SERVICE_STOP | SERVICE_QUERY_STATUS);
    CloseServiceHandle(manager);
    if (!service) return 1;
    for (i = 0; i < 2; ++i)
    {
        SetLastError(0);
        ret = ControlService(service, SERVICE_CONTROL_STOP, &state);
        if (ret || GetLastError() != ERROR_INVALID_FUNCTION)
        {
            fprintf(stderr, "refused stop %u: result %d, error %lu\n", i + 1, ret, GetLastError());
            return 1;
        }
        if (!QueryServiceStatus(service, &state) || state.dwCurrentState != SERVICE_RUNNING) return 1;
    }
    file = CreateFileW(PROBE_PATH, GENERIC_WRITE, 0, NULL, OPEN_EXISTING, 0, NULL);
    if (file == INVALID_HANDLE_VALUE) return 1;
    if (!DeviceIoControl(file, ENABLE_UNLOAD, NULL, 0, NULL, 0, &size, NULL)) return 1;
    SetLastError(0);
    if (ControlService(service, SERVICE_CONTROL_STOP, &state) || GetLastError() != ERROR_BUSY ||
        !QueryServiceStatus(service, &state) || state.dwCurrentState != SERVICE_RUNNING ||
        !DeviceIoControl(file, ENABLE_UNLOAD, NULL, 0, NULL, 0, &size, NULL))
    {
        fprintf(stderr, "open device did not prevent unload: %lu\n", GetLastError());
        return 1;
    }
    if (!CloseHandle(file)) return 1;
    /* CloseHandle queues cleanup; the host can still be completing CLOSE. */
    for (i = 0; i < 100; ++i)
    {
        ret = ControlService(service, SERVICE_CONTROL_STOP, &state);
        if (ret || GetLastError() != ERROR_BUSY) break;
        Sleep(10);
    }
    if (!ret || !QueryServiceStatus(service, &state) || state.dwCurrentState != SERVICE_STOPPED)
    {
        fprintf(stderr, "unload retry failed: %lu\n", GetLastError());
        return 1;
    }
    /* Unlike the earlier refusals, the SCM must reject this before forwarding it. */
    SetLastError(0);
    if (ControlService(service, SERVICE_CONTROL_STOP, &state) || GetLastError() != ERROR_SERVICE_NOT_ACTIVE)
    {
        fprintf(stderr, "inactive stop: unexpected result, error %lu\n", GetLastError());
        return 1;
    }
    CloseServiceHandle(service);
    puts("driver-unload: two refused stops, busy device, continued I/O, retry and inactive stop passed");
    return 0;
}
#endif

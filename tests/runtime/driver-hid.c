/* SPDX-License-Identifier: LGPL-2.1-or-later
 * A private, report-less Wine HID PDO. No physical device or PnP enumeration.
 * Compile the driver with the matching Wine dlls/hidclass.sys headers.
 */
#define LINK L"\\DosDevices\\OrchardHid"
#define PATH_W L"\\\\.\\OrchardHid"
#ifdef DRIVER_HID_KERNEL
#include <stdarg.h>
#include "hid.h"

static HIDP_COLLECTION_DESC collection = {.InputLength = 8};

static void WINAPI unload(DRIVER_OBJECT *driver)
{
    UNICODE_STRING link;
    RtlInitUnicodeString(&link, LINK);
    IoDeleteSymbolicLink(&link);
    IoDeleteDevice(driver->DeviceObject);
}

/* Kernel consumers can issue CLOSE directly on their own FILE_OBJECT. */
static IRP *build_irp(DEVICE_OBJECT *device, FILE_OBJECT *file, ULONG major, IO_STATUS_BLOCK *io,
                      void *buffer, ULONG length)
{
    IRP *irp = IoBuildAsynchronousFsdRequest(major, device, buffer, length, NULL, io);
    if (!irp) return NULL;
    irp->Tail.Overlay.OriginalFileObject = file;
    IoGetNextIrpStackLocation(irp)->FileObject = file;
    if (major == IRP_MJ_CREATE) irp->Flags |= IRP_CREATE_OPERATION;
    if (major == IRP_MJ_CLOSE) irp->Flags |= IRP_CLOSE_OPERATION;
    return irp;
}

static NTSTATUS check_direct_close(DEVICE_OBJECT *device)
{
    struct phys_device *pdo = device->DeviceExtension;
    FILE_OBJECT file = {0};
    IO_STATUS_BLOCK io = {0}, read_io = {0};
    IRP *create, *read, *close;
    BYTE buf[8];
    NTSTATUS status;

    file.DeviceObject = device;
    if (!(create = build_irp(device, &file, IRP_MJ_CREATE, &io, NULL, 0))) return STATUS_NO_MEMORY;
    if (!(close = build_irp(device, &file, IRP_MJ_CLOSE, &io, NULL, 0)))
    {
        IoFreeIrp(create);
        return STATUS_NO_MEMORY;
    }
    if ((status = IoCallDriver(device, create)))
    {
        IoFreeIrp(close);
        return status;
    }
    read = build_irp(device, &file, IRP_MJ_READ, &read_io, buf, sizeof(buf));
    status = read ? IoCallDriver(device, read) : STATUS_NO_MEMORY;
    if (IoCallDriver(device, close) || io.Status || file.FsContext || !list_empty(&pdo->queues) ||
        status != STATUS_PENDING || read_io.Status != STATUS_CANCELLED || read_io.Information)
        return STATUS_ASSERTION_FAILURE;
    return STATUS_SUCCESS;
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *registry)
{
    HID_MINIDRIVER_REGISTRATION registration = {0};
    struct phys_device *pdo;
    DEVICE_OBJECT *device;
    UNICODE_STRING link, name;
    NTSTATUS status;

    RtlInitUnicodeString(&name, L"\\Device\\OrchardHid");
    RtlInitUnicodeString(&link, LINK);
    status = IoCreateDevice(driver, sizeof(*pdo), &name, FILE_DEVICE_UNKNOWN, 0, FALSE, &device);
    if (status) return status;
    pdo = device->DeviceExtension;
    list_init(&pdo->queues);
    KeInitializeSpinLock(&pdo->lock);
    pdo->collection_desc = &collection;
    device->Flags |= DO_BUFFERED_IO;
    if ((status = IoCreateSymbolicLink(&link, &name)))
    {
        IoDeleteDevice(device);
        return status;
    }
    driver->DriverUnload = unload;
    registration.DriverObject = driver;
    registration.RegistryPath = registry;
    registration.DeviceExtensionSize = sizeof(HID_DEVICE_EXTENSION);
    if ((status = HidRegisterMinidriver(&registration))) unload(driver);
    else if ((status = check_direct_close(device))) driver->DriverUnload(driver);
    else device->Flags &= ~DO_DEVICE_INITIALIZING;
    return status;
}
#else
#include <stdio.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <windows.h>
#include <ddk/hidsdi.h>

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "driver-hid: line %u: %s (error %lu)\n", \
    (unsigned int)__LINE__, #expr, GetLastError()); return 1; } } while (0)

int main(void)
{
    OVERLAPPED ovl[2] = {0};
    HANDLE file[2];
    BYTE buf[2][8];
    DWORD size;
    ULONG length;
    unsigned int i, j;

    for (j = 0; j < 16; ++j)
    {
        for (i = 0; i < 2; ++i)
        {
            file[i] = CreateFileW(PATH_W, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_FLAG_OVERLAPPED, NULL);
            CHECK(file[i] != INVALID_HANDLE_VALUE);
            CHECK(HidD_SetNumInputBuffers(file[i], 8 + i));
            ovl[i].hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
            CHECK(ovl[i].hEvent);
            CHECK(!ReadFile(file[i], buf[i], sizeof(buf[i]), &size, &ovl[i]) && GetLastError() == ERROR_IO_PENDING);
        }
        for (i = 0; i < 2; ++i)
        {
            CHECK(HidD_GetNumInputBuffers(file[i], &length) && length == 8 + i);
            CHECK(WaitForSingleObject(ovl[i].hEvent, 0) == WAIT_TIMEOUT);
            if (i && (j & 1)) CHECK(CancelIoEx(file[i], &ovl[i]));
            CHECK(CloseHandle(file[i]));
            CHECK(WaitForSingleObject(ovl[i].hEvent, 3000) == WAIT_OBJECT_0);
            CHECK((NTSTATUS)ovl[i].Internal == STATUS_CANCELLED);
            CHECK(CloseHandle(ovl[i].hEvent));
        }
    }
    puts("driver-hid: 32 pending reads cancelled on independent files");
    return 0;
}
#endif

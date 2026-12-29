/* SPDX-License-Identifier: LGPL-2.1-or-later
 * A root-enumerated WDM stack for the named KMDF remote-target test.
 * The setup helper removes the actual node, never sends a notification. */
#ifdef ORCHARD_ROOT_DRIVER
#include <stdarg.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <windef.h>
#include <winternl.h>
#include <ddk/ntddk.h>

static GUID category = {0x50e38730,0xbdad,0x44d1,{0x94,0x90,0xd7,0x42,0xa5,0xa0,0x02,0x4c}};
static DEVICE_OBJECT *lower;
static UNICODE_STRING link;
static FILE_OBJECT *opened;
static KEVENT closed;
static LONG creates, cleanups, closes, queries, registered, surprise, removed, errors;

static NTSTATUS WINAPI files(DEVICE_OBJECT *device, IRP *irp)
{
    UNICODE_STRING suffix = RTL_CONSTANT_STRING(L"\\Pear");
    IO_STACK_LOCATION *stack = IoGetCurrentIrpStackLocation(irp);
    FILE_OBJECT *file = stack->FileObject;
    NTSTATUS status = STATUS_SUCCESS;
    BOOLEAN final = stack->MajorFunction == IRP_MJ_CLOSE;
    (void)device;

    if (!file || file != irp->Tail.Overlay.OriginalFileObject || file->DeviceObject != lower ||
        !file->FileName.Buffer || file->FileName.MaximumLength < suffix.Length ||
        !RtlEqualUnicodeString(&suffix, &file->FileName, FALSE))
        status = STATUS_OBJECT_NAME_NOT_FOUND;
    else if (stack->MajorFunction == IRP_MJ_CREATE && InterlockedIncrement(&creates) == 1) opened = file;
    else if (file != opened) status = STATUS_INVALID_PARAMETER;
    else if (stack->MajorFunction == IRP_MJ_CLEANUP && surprise == 1 && !cleanups)
        InterlockedIncrement(&cleanups);
    else if (final && cleanups == 1) InterlockedIncrement(&closes);
    else status = STATUS_INVALID_DEVICE_STATE;
    if (status) InterlockedIncrement(&errors);
    irp->IoStatus.Status = status;
    irp->IoStatus.Information = !status && stack->MajorFunction == IRP_MJ_CREATE ? FILE_OPENED : 0;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    if (final) KeSetEvent(&closed, IO_NO_INCREMENT, FALSE);
    return status;
}

static NTSTATUS WINAPI pnp(DEVICE_OBJECT *device, IRP *irp)
{
    IO_STACK_LOCATION *stack = IoGetCurrentIrpStackLocation(irp);
    UCHAR minor = stack->MinorFunction;
    NTSTATUS status;
    LARGE_INTEGER limit;

    if (minor == IRP_MN_START_DEVICE && IoSetDeviceInterfaceState(&link, TRUE)) InterlockedIncrement(&errors);
    if (minor == IRP_MN_QUERY_DEVICE_RELATIONS && stack->Parameters.QueryDeviceRelations.Type == TargetDeviceRelation)
    {
        /* KMDF queries the physical device once without the file. PnP then
         * asks for the controlling PDO of that specific open file. */
        if (!opened || cleanups || irp->IoStatus.Status != STATUS_NOT_SUPPORTED) InterlockedIncrement(&errors);
        else if (!stack->FileObject) InterlockedIncrement(&queries);
        else if (opened == stack->FileObject && opened == irp->Tail.Overlay.OriginalFileObject && queries == 1)
            InterlockedIncrement(&registered);
        else InterlockedIncrement(&errors);
    }
    if (minor == IRP_MN_SURPRISE_REMOVAL)
    {
        if (cleanups || closes || !opened) InterlockedIncrement(&errors);
        InterlockedIncrement(&surprise);
    }
    if (minor == IRP_MN_REMOVE_DEVICE)
    {
        limit.QuadPart = -30000000;
        if (KeWaitForSingleObject(&closed, Executive, KernelMode, FALSE, &limit)) InterlockedIncrement(&errors);
        if (IoSetDeviceInterfaceState(&link, FALSE)) InterlockedIncrement(&errors);
        InterlockedIncrement(&removed);
        RtlFreeUnicodeString(&link);
    }
    IoSkipCurrentIrpStackLocation(irp);
    status = IoCallDriver(lower, irp);
    if (minor == IRP_MN_REMOVE_DEVICE)
    {
        IoDetachDevice(lower);
        lower = NULL;
        IoDeleteDevice(device);
    }
    return status;
}

static NTSTATUS WINAPI attach(DRIVER_OBJECT *driver, DEVICE_OBJECT *pdo)
{
    UNICODE_STRING ref = RTL_CONSTANT_STRING(L"Pear");
    DEVICE_OBJECT *device;
    NTSTATUS status;
    if (lower) return STATUS_INVALID_DEVICE_STATE;
    if ((status = IoCreateDevice(driver, 0, NULL, FILE_DEVICE_UNKNOWN, 0, FALSE, &device))) return status;
    status = IoRegisterDeviceInterface(pdo, &category, &ref, &link);
    if (!status && !(lower = IoAttachDeviceToDeviceStack(device, pdo)))
    {
        RtlFreeUnicodeString(&link);
        status = STATUS_NO_SUCH_DEVICE;
    }
    if (status) IoDeleteDevice(device);
    else device->Flags &= ~DO_DEVICE_INITIALIZING;
    return status;
}

static void WINAPI unload(DRIVER_OBJECT *driver)
{
    UNICODE_STRING path = RTL_CONSTANT_STRING(L"\\??\\C:\\OrchardPear.done");
    OBJECT_ATTRIBUTES attr;
    IO_STATUS_BLOCK io;
    HANDLE file;
    DbgPrint("root: create %ld queries %ld/%ld removal %ld/%ld cleanup %ld/%ld errors %ld\n",
             creates, queries, registered, surprise, removed, cleanups, closes, errors);
    if (driver->DeviceObject || lower || creates != 1 || queries != 1 || registered != 1 || surprise != 1 ||
        removed != 1 || cleanups != 1 || closes != 1 || errors) return;
    InitializeObjectAttributes(&attr, &path, OBJ_CASE_INSENSITIVE | OBJ_KERNEL_HANDLE, NULL, NULL);
    if (!ZwCreateFile(&file, GENERIC_WRITE | SYNCHRONIZE, &attr, &io, NULL, FILE_ATTRIBUTE_NORMAL, 0,
                      FILE_CREATE, FILE_NON_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT, NULL, 0)) ZwClose(file);
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *path)
{
    (void)path;
    KeInitializeEvent(&closed, NotificationEvent, FALSE);
    driver->DriverExtension->AddDevice = attach;
    driver->DriverUnload = unload;
    driver->MajorFunction[IRP_MJ_PNP] = pnp;
    driver->MajorFunction[IRP_MJ_CREATE] = files;
    driver->MajorFunction[IRP_MJ_CLEANUP] = files;
    driver->MajorFunction[IRP_MJ_CLOSE] = files;
    return STATUS_SUCCESS;
}
#else
#include <windows.h>
#include <setupapi.h>
#include <stdio.h>
#include <string.h>
int main(int argc, char **argv)
{
    static const GUID cls = {0x4d36e97e,0xe325,0x11ce,{0xbf,0xc1,0x08,0x00,0x2b,0xe1,0x03,0x18}};
    static const WCHAR id[] = L"ROOT\\OrchardPear\\0001", service[] = L"OrchardPear";
    SP_DEVINFO_DATA node = {0};
    BOOL ok;
    HDEVINFO set;
    if (argc != 2 || (strcmp(argv[1], "add") && strcmp(argv[1], "remove"))) return 2;
    set = SetupDiCreateDeviceInfoList(&cls, NULL);
    if (set == INVALID_HANDLE_VALUE) return 1;
    node.cbSize = sizeof(node);
    if (!strcmp(argv[1], "add"))
        ok = SetupDiCreateDeviceInfoW(set, id, &cls, NULL, NULL, 0, &node) &&
             SetupDiRegisterDeviceInfo(set, &node, 0, NULL, NULL, NULL) &&
             SetupDiSetDeviceRegistryPropertyW(set, &node, SPDRP_SERVICE, (const BYTE *)service, sizeof(service));
    else ok = SetupDiOpenDeviceInfoW(set, id, NULL, 0, &node) && SetupDiRemoveDevice(set, &node);
    if (!ok) fprintf(stderr, "target node %s failed: %lu\n", argv[1], GetLastError());
    SetupDiDestroyDeviceInfoList(set);
    return !ok;
}
#endif

/* SPDX-License-Identifier: LGPL-2.1-or-later
 * ARM64 driver for driver-checks.sh. Only run in a disposable Wine prefix.
 * Service startup fails on any assertion.
 */

#include <stdarg.h>
#include <windef.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntddk.h>
#include <ddk/ntifs.h>

#define CHECK(expr) do { if (!(expr)) { \
    DbgPrint("driver-stack: line %u: %s\n", (unsigned int)__LINE__, #expr); \
    goto done; \
} } while (0)

/* With no type argument, Wine looks up the pointer in the server without
 * dereferencing it. A handle from the probe itself must not keep it alive. */
static NTSTATUS probe_object(ULONG_PTR cookie)
{
    HANDLE handle;
    NTSTATUS status;

    status = ObOpenObjectByPointer((void *)cookie, OBJ_KERNEL_HANDLE, NULL, 0, NULL, KernelMode, &handle);
    if (!status) ZwClose(handle);
    return status;
}

static BOOL check_reference(DEVICE_OBJECT *device)
{
    ULONG_PTR cookie = (ULONG_PTR)device;
    NTSTATUS status;

    IoDeleteDevice(device);
    if ((status = probe_object(cookie)))
    {
        DbgPrint("driver-stack: object did not survive deletion: %#lx\n", status);
        return FALSE;
    }

    ObDereferenceObject(device);
    status = probe_object(cookie);
    if (status != STATUS_INVALID_HANDLE)
        DbgPrint("driver-stack: object lookup after dereference returned %#lx\n", status);
    return status == STATUS_INVALID_HANDLE;
}

/* Use a separate storage stack and volume stack. The file can keep its
 * original VPB after a different volume becomes current on the device. */
static BOOL check_file_stack(DEVICE_OBJECT **device)
{
    FILE_OBJECT file = {0};
    VPB mounted = {0}, original = {0};
    BOOL passed = FALSE;

    file.DeviceObject = device[0];
    CHECK(IoGetBaseFileSystemDeviceObject(&file) == device[0]);
    CHECK(IoGetRelatedDeviceObject(&file) == device[1]);
    device[0]->Vpb = &mounted;
    CHECK(IoGetRelatedDeviceObject(&file) == device[1]);
    mounted.Flags = VPB_MOUNTED;
    mounted.DeviceObject = device[2];
    mounted.RealDevice = device[0];
    CHECK(IoGetBaseFileSystemDeviceObject(&file) == device[2]);
    CHECK(IoGetRelatedDeviceObject(&file) == device[3]);
    file.Flags = FO_DIRECT_DEVICE_OPEN;
    CHECK(IoGetBaseFileSystemDeviceObject(&file) == device[0]);
    CHECK(IoGetRelatedDeviceObject(&file) == device[1]);
    file.Flags = 0;
    original.DeviceObject = device[4];
    original.RealDevice = device[0];
    file.Vpb = &original;
    CHECK(IoGetBaseFileSystemDeviceObject(&file) == device[4]);
    CHECK(IoGetRelatedDeviceObject(&file) == device[4]);
    passed = TRUE;
done:
    device[0]->Vpb = NULL;
    return passed;
}

static void WINAPI unload(DRIVER_OBJECT *driver)
{
    (void)driver; /* DriverEntry tears down all test devices. */
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *registry)
{
    DEVICE_OBJECT *device[5] = {NULL}, *target[2] = {NULL}, *refs[3] = {NULL}, *lower = NULL;
    NTSTATUS status;
    BOOL passed;
    unsigned int i;

    (void)registry;
    for (i = 0; i < 5; ++i)
    {
        status = IoCreateDevice(driver, 0, NULL, FILE_DEVICE_UNKNOWN, 0, FALSE, &device[i]);
        if (status) goto done;
        device[i]->Flags &= ~DO_DEVICE_INITIALIZING;
    }

    status = STATUS_ASSERTION_FAILURE;
    target[0] = IoAttachDeviceToDeviceStack(device[1], device[0]);
    CHECK(target[0] == device[0]);
    target[1] = IoAttachDeviceToDeviceStack(device[3], device[2]);
    CHECK(target[1] == device[2]);
    CHECK(check_file_stack(device));
    IoDetachDevice(target[1]);
    target[1] = NULL;
    IoDeleteDevice(device[4]);
    device[4] = NULL;
    IoDeleteDevice(device[3]);
    device[3] = NULL;
    target[1] = IoAttachDeviceToDeviceStack(device[2], device[0]);
    CHECK(target[1] == device[1]);

    lower = IoGetLowerDeviceObject(device[0]);
    CHECK(!lower);
    refs[1] = IoGetLowerDeviceObject(device[2]);
    CHECK(refs[1] == device[1]);
    refs[0] = IoGetDeviceAttachmentBaseRef(device[2]);
    CHECK(refs[0] == device[0]);

    IoDetachDevice(target[1]);
    target[1] = NULL;
    lower = IoGetLowerDeviceObject(device[2]);
    CHECK(!lower);
    refs[2] = IoGetDeviceAttachmentBaseRef(device[2]);
    CHECK(refs[2] == device[2]);
    IoDetachDevice(target[0]);
    target[0] = NULL;
    lower = IoGetLowerDeviceObject(device[1]);
    CHECK(!lower);

    passed = TRUE;
    for (i = 0; i < 3; ++i)
        if (!check_reference(refs[i])) passed = FALSE;
    if (!passed) return status;

    driver->DriverUnload = unload;
    return STATUS_SUCCESS;

done:
    for (i = 2; i; --i)
        if (target[i - 1]) IoDetachDevice(target[i - 1]);
    if (lower) ObDereferenceObject(lower);
    for (i = 0; i < 3; ++i)
        if (refs[i]) ObDereferenceObject(refs[i]);
    for (i = 5; i; --i)
        if (device[i - 1]) IoDeleteDevice(device[i - 1]);
    return status;
}

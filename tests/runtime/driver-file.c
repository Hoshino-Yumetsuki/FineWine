/* SPDX-License-Identifier: LGPL-2.1-or-later
 * File object queries in a disposable Wine prefix (driver-checks.sh).
 */
#include <stdarg.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <windef.h>
#include <winbase.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntifs.h>

extern DECLSPEC_IMPORT POBJECT_TYPE IoFileObjectType;

#define CHECK(expr) do { if (!(expr)) { \
    DbgPrint("driver-file: line %u: %s (last status %#lx)\n", (unsigned int)__LINE__, #expr, status); \
    goto done; \
} } while (0)

static void WINAPI unload(DRIVER_OBJECT *driver)
{
    (void)driver;
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *path)
{
    static const char data[] = "Orchard file probe";
    FILE_STANDARD_INFORMATION info;
    IO_DRIVER_CREATE_CONTEXT context;
    LARGE_INTEGER allocation;
    UNICODE_STRING name;
    OBJECT_ATTRIBUTES attr;
    IO_STATUS_BLOCK io;
    HANDLE handle = NULL, other = NULL;
    FILE_OBJECT *file = NULL;
    DEVICE_OBJECT *device = NULL;
    ULONG returned;
    NTSTATUS status, result = STATUS_ASSERTION_FAILURE;

    (void)path;
    RtlInitUnicodeString(&name, L"\\??\\C:\\windows\\OrchardFile.tmp");
    InitializeObjectAttributes(&attr, &name, OBJ_KERNEL_HANDLE | OBJ_CASE_INSENSITIVE, NULL, NULL);
    /* A real but unrelated device cannot route this open. Do not create the
     * file by ignoring the hint: the following FILE_CREATE must still work. */
    status = IoCreateDevice(driver, 0, NULL, FILE_DEVICE_UNKNOWN, 0, FALSE, &device);
    CHECK(!status);
    device->Flags &= ~DO_DEVICE_INITIALIZING;
    status = IoCreateFileSpecifyDeviceObjectHint(&handle, DELETE | SYNCHRONIZE, &attr, &io, NULL,
             FILE_ATTRIBUTE_NORMAL, FILE_SHARE_READ, FILE_CREATE, FILE_SYNCHRONOUS_IO_NONALERT,
             NULL, 0, CreateFileTypeNone, NULL, 0, device);
    CHECK(status == STATUS_INVALID_DEVICE_OBJECT_PARAMETER && !handle);
    IoInitializeDriverCreateContext(&context);
    context.DeviceObjectHint = device;
    status = IoCreateFileEx(&handle, DELETE | SYNCHRONIZE, &attr, &io, NULL, FILE_ATTRIBUTE_NORMAL,
             FILE_SHARE_READ, FILE_CREATE, 0, NULL, 0, CreateFileTypeNone, NULL, 0, &context);
    CHECK(status == STATUS_INVALID_DEVICE_OBJECT_PARAMETER && !handle);
    IoDeleteDevice(device);
    device = NULL;
    IoInitializeDriverCreateContext(&context);
    context.Size = 1;
    status = IoCreateFileEx(&handle, DELETE, &attr, &io, NULL, FILE_ATTRIBUTE_NORMAL,
             FILE_SHARE_READ, FILE_CREATE, 0, NULL, 0, CreateFileTypeNone, NULL, 0, &context);
    CHECK(status == STATUS_INVALID_PARAMETER && !handle);
    IoInitializeDriverCreateContext(&context);
    context.SiloContext = (void *)&context;
    status = IoCreateFileEx(&handle, DELETE, &attr, &io, NULL, FILE_ATTRIBUTE_NORMAL,
             FILE_SHARE_READ, FILE_CREATE, 0, NULL, 0, CreateFileTypeNone, NULL, 0, &context);
    CHECK(status == STATUS_NOT_SUPPORTED && !handle);
    status = IoCreateFile(&handle, DELETE, &attr, &io, NULL, FILE_ATTRIBUTE_NORMAL,
             FILE_SHARE_READ, FILE_CREATE, 0, NULL, 0, CreateFileTypeNamedPipe, NULL, 0);
    CHECK(status == STATUS_INVALID_PARAMETER && !handle);
    status = IoCreateFile(&handle, DELETE, &attr, &io, NULL, FILE_ATTRIBUTE_NORMAL,
             FILE_SHARE_READ, FILE_CREATE, 0, NULL, 0, CreateFileTypeNone, NULL,
             IO_NO_PARAMETER_CHECKING | IO_IGNORE_SHARE_ACCESS_CHECK);
    CHECK(status == STATUS_NOT_SUPPORTED && io.Status == status && !io.Information && !handle);
    status = IoCreateFile(&handle, DELETE, &attr, &io, NULL, FILE_ATTRIBUTE_NORMAL,
             FILE_SHARE_READ, FILE_CREATE, 0, &context, sizeof(context), CreateFileTypeNone, NULL, 0);
    CHECK(status == STATUS_NOT_SUPPORTED && !handle);
    allocation.QuadPart = 4096;
    status = IoCreateFile(&handle, FILE_WRITE_DATA, &attr, &io, &allocation, FILE_ATTRIBUTE_NORMAL,
             FILE_SHARE_READ, FILE_CREATE, 0, NULL, 0, CreateFileTypeNone, NULL, 0);
    CHECK(status == STATUS_NOT_SUPPORTED && !handle);
    io.Status = STATUS_SUCCESS;
    io.Information = FILE_CREATED;
    status = IoCreateFile(&handle, FILE_WRITE_DATA, &attr, &io, NULL, FILE_ATTRIBUTE_NORMAL,
             FILE_SHARE_READ, FILE_CREATE, FILE_SYNCHRONOUS_IO_NONALERT, NULL, 0, CreateFileTypeNone, NULL,
             IO_NO_PARAMETER_CHECKING);
    CHECK(status == STATUS_INVALID_PARAMETER && !handle && io.Status == status && !io.Information);
    status = IoCreateFileSpecifyDeviceObjectHint(&handle, DELETE | FILE_WRITE_DATA | SYNCHRONIZE,
             &attr, &io, NULL, FILE_ATTRIBUTE_NORMAL, FILE_SHARE_READ, FILE_CREATE,
             FILE_DELETE_ON_CLOSE | FILE_SYNCHRONOUS_IO_NONALERT, NULL, 0, CreateFileTypeNone, NULL, 0, NULL);
    CHECK(!status && handle && io.Information == FILE_CREATED);
    status = IoCreateFile(&other, FILE_WRITE_DATA, &attr, &io, NULL, FILE_ATTRIBUTE_NORMAL,
             FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, FILE_OPEN, 0, NULL, 0, CreateFileTypeNone, NULL,
             IO_NO_PARAMETER_CHECKING);
    CHECK(status == STATUS_SHARING_VIOLATION && io.Status == status && !other);
    status = IoCreateFile(&other, FILE_READ_DATA, &attr, &io, NULL, FILE_ATTRIBUTE_NORMAL,
             FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, FILE_OPEN, 0, NULL, 0, CreateFileTypeNone, NULL,
             IO_NO_PARAMETER_CHECKING);
    CHECK(!status && other && io.Information == FILE_OPENED);
    ZwClose(other);
    other = NULL;
    IoInitializeDriverCreateContext(&context);
    status = IoCreateFileEx(&other, FILE_READ_DATA, &attr, &io, NULL, FILE_ATTRIBUTE_NORMAL,
             FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, FILE_OPEN, 0, NULL, 0, CreateFileTypeNone, NULL, 0, &context);
    CHECK(!status && other && io.Information == FILE_OPENED);
    ZwClose(other);
    other = NULL;
    /* The old layout ends before SiloContext; that memory is not part of the request. */
    context.Size = FIELD_OFFSET(IO_DRIVER_CREATE_CONTEXT, SiloContext);
    context.SiloContext = (void *)&context;
    status = IoCreateFileEx(&other, FILE_READ_DATA, &attr, &io, &allocation, FILE_ATTRIBUTE_NORMAL,
             FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, FILE_OPEN, 0, NULL, 0, CreateFileTypeNone, NULL, 0, &context);
    CHECK(!status && other && io.Information == FILE_OPENED);
    ZwClose(other);
    other = NULL;
    status = ZwWriteFile(handle, NULL, NULL, NULL, &io, data, sizeof(data), NULL, NULL);
    CHECK(!status && io.Information == sizeof(data));
    status = ObReferenceObjectByHandle(handle, 0, IoFileObjectType, KernelMode, (void **)&file, NULL);
    CHECK(!status && file);
    /* A host file with no Wine device must not acquire an invented stack. */
    CHECK(!IoGetBaseFileSystemDeviceObject(file) && !IoGetRelatedDeviceObject(file));
    ZwClose(handle);
    handle = NULL;

    /* Only the object reference remains. Neither an old handle nor a guessed
     * pathname should be needed, even for a delete-on-close file. */
    returned = 0xdeadbeef;
    status = IoQueryFileInformation(file, FileStandardInformation, sizeof(info) - 1, &info, &returned);
    CHECK(status == STATUS_INFO_LENGTH_MISMATCH && !returned);
    status = IoQueryFileInformation(file, FileStandardInformation, sizeof(info), &info, &returned);
    CHECK(!status && returned == sizeof(info) && !info.Directory && info.EndOfFile.QuadPart == sizeof(data));
    status = IoQueryFileInformation(file, FileMaximumInformation, sizeof(info), &info, &returned);
    CHECK(status == STATUS_INVALID_INFO_CLASS && !returned);
    result = STATUS_SUCCESS;
    driver->DriverUnload = unload;

done:
    if (device) IoDeleteDevice(device);
    if (other) ZwClose(other);
    if (file) ObDereferenceObject(file);
    if (handle) ZwClose(handle);
    return result;
}

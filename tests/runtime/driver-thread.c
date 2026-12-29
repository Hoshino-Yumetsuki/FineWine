/* driver-checks.sh builds this as a driver and a client for ARM64 and, with
 * FEX and a MinGW DDK, x64. Each driver handles both 64-bit clients in turn.
 */

#define THREAD_IOCTL CTL_CODE(FILE_DEVICE_UNKNOWN, 0x800, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define THREAD_LINK L"\\DosDevices\\FineWineThreadProbe"
#define THREAD_PATH L"\\\\.\\FineWineThreadProbe"

#ifdef DRIVER_THREAD_KERNEL
#ifdef __MINGW32__
#include <ntifs.h>
#else
#include <stdarg.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <windef.h>
#include <winbase.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntifs.h>
extern DECLSPEC_IMPORT PEPROCESS PsInitialSystemProcess;
#endif
#else
#include <windows.h>
#include <winioctl.h>
#include <stdio.h>
#endif

struct thread_result
{
    ULONG_PTR tid, pid, teb;
    ULONG failures;
};

enum
{
    BAD_CLIENT_PROCESS = 1,
    BAD_SYSTEM_PROCESS = 2,
    BAD_SYSTEM_TEB = 4,
    BAD_EXIT_STATUS = 8,
    BAD_DEVICE_QUERY = 16
};

#ifdef DRIVER_THREAD_KERNEL

PEPROCESS NTAPI PsGetCurrentThreadProcess(void);
HANDLE NTAPI PsGetCurrentThreadProcessId(void);
PVOID NTAPI PsGetCurrentThreadTeb(void);
NTSTATUS NTAPI PsGetProcessExitStatus(PEPROCESS);

static void NTAPI check_system_thread(void *arg)
{
    struct thread_result *result = arg;
    PEPROCESS process = PsGetCurrentThreadProcess();
    HANDLE pid = PsGetCurrentThreadProcessId();

    if (!process || !pid || process != PsInitialSystemProcess || pid != PsGetProcessId(process))
        result->failures |= BAD_SYSTEM_PROCESS;
    if (PsGetCurrentThreadTeb()) result->failures |= BAD_SYSTEM_TEB;
    PsTerminateSystemThread(STATUS_SUCCESS);
}

static void NTAPI complete_query(void *arg)
{
    IRP *irp = arg;
    FILE_STANDARD_INFORMATION *info = irp->AssociatedIrp.SystemBuffer;
    LARGE_INTEGER delay;

    /* Give IoQueryFileInformation time to enter its wait, then complete on
     * a different thread. Only the waiting caller may use the buffer next. */
    delay.QuadPart = -100000;
    KeDelayExecutionThread(KernelMode, FALSE, &delay);
    info->EndOfFile.QuadPart = 0x5678;
    irp->IoStatus.Status = STATUS_SUCCESS;
    irp->IoStatus.Information = sizeof(*info);
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    PsTerminateSystemThread(STATUS_SUCCESS);
}

static NTSTATUS NTAPI dispatch(DEVICE_OBJECT *device, IRP *irp)
{
    IO_STACK_LOCATION *stack = IoGetCurrentIrpStackLocation(irp);
    NTSTATUS status = STATUS_SUCCESS;
    ULONG_PTR size = 0;

    if (stack->MajorFunction == IRP_MJ_QUERY_INFORMATION)
    {
        FILE_POSITION_INFORMATION *pos = irp->AssociatedIrp.SystemBuffer;

        if (!stack->FileObject || stack->FileObject->DeviceObject != device || irp->RequestorMode != KernelMode ||
            IoGetBaseFileSystemDeviceObject(stack->FileObject) != device || IoGetRelatedDeviceObject(stack->FileObject) != device)
            status = STATUS_INVALID_DEVICE_REQUEST;
        else if (stack->Parameters.QueryFile.FileInformationClass == FileStandardInformation &&
                 stack->Parameters.QueryFile.Length == sizeof(FILE_STANDARD_INFORMATION))
        {
            OBJECT_ATTRIBUTES attr;
            FILE_OBJECT *file = stack->FileObject;

            InitializeObjectAttributes(&attr, NULL, OBJ_KERNEL_HANDLE, NULL, NULL);
            IoMarkIrpPending(irp);
            status = PsCreateSystemThread(&file->FsContext, SYNCHRONIZE, &attr, NULL, NULL, complete_query, irp);
            if (status)
            {
                irp->IoStatus.Status = status;
                irp->IoStatus.Information = 0;
                IoCompleteRequest(irp, IO_NO_INCREMENT);
            }
            return STATUS_PENDING;
        }
        else if (stack->Parameters.QueryFile.FileInformationClass != FilePositionInformation)
            status = STATUS_INVALID_DEVICE_REQUEST;
        else if (stack->Parameters.QueryFile.Length < sizeof(*pos)) status = STATUS_INFO_LENGTH_MISMATCH;
        else
        {
            /* A pending IRP may complete before IoCallDriver returns. */
            IoMarkIrpPending(irp);
            pos->CurrentByteOffset.QuadPart = 0x1234;
            irp->IoStatus.Status = STATUS_SUCCESS;
            irp->IoStatus.Information = sizeof(*pos);
            IoCompleteRequest(irp, IO_NO_INCREMENT);
            return STATUS_PENDING;
        }
    }
    else if (stack->MajorFunction == IRP_MJ_DEVICE_CONTROL)
    {
        struct thread_result *result = irp->AssociatedIrp.SystemBuffer;
        OBJECT_ATTRIBUTES attr;
        PEPROCESS process;
        HANDLE thread;

        if (stack->Parameters.DeviceIoControl.IoControlCode != THREAD_IOCTL)
            status = STATUS_INVALID_DEVICE_REQUEST;
        else if (!result || stack->Parameters.DeviceIoControl.InputBufferLength < sizeof(*result)
                 || stack->Parameters.DeviceIoControl.OutputBufferLength < sizeof(*result))
            status = STATUS_BUFFER_TOO_SMALL;
        else
        {
            FILE_POSITION_INFORMATION pos = {0};
            FILE_STANDARD_INFORMATION info = {0};
            FILE_OBJECT *file = stack->FileObject;
            ULONG returned;

            result->tid = (ULONG_PTR)PsGetCurrentThreadId();
            result->pid = (ULONG_PTR)PsGetCurrentThreadProcessId();
            result->teb = (ULONG_PTR)PsGetCurrentThreadTeb();
            result->failures = 0;
            process = PsGetCurrentThreadProcess();
            if (!process || process != IoGetCurrentProcess() || result->pid != (ULONG_PTR)PsGetProcessId(process))
                result->failures |= BAD_CLIENT_PROCESS;
            if (process && PsGetProcessExitStatus(process) != STATUS_PENDING)
                result->failures |= BAD_EXIT_STATUS;
            if (IoQueryFileInformation(file, FilePositionInformation, sizeof(pos), &pos, &returned) ||
                returned != sizeof(pos) || pos.CurrentByteOffset.QuadPart != 0x1234)
                result->failures |= BAD_DEVICE_QUERY;
            /* Requests on this test file are serial. Join the completion thread
             * before returning the IOCTL, so unload cannot race its epilogue. */
            file->FsContext = NULL;
            if (IoQueryFileInformation(file, FileStandardInformation, sizeof(info), &info, &returned) ||
                returned != sizeof(info) || info.EndOfFile.QuadPart != 0x5678 || !file->FsContext)
                result->failures |= BAD_DEVICE_QUERY;
            if (file->FsContext)
            {
                if (ZwWaitForSingleObject(file->FsContext, FALSE, NULL)) result->failures |= BAD_DEVICE_QUERY;
                ZwClose(file->FsContext);
                file->FsContext = NULL;
            }

            InitializeObjectAttributes(&attr, NULL, OBJ_KERNEL_HANDLE, NULL, NULL);
            status = PsCreateSystemThread(&thread, SYNCHRONIZE, &attr, NULL, NULL, check_system_thread, result);
            if (!status)
            {
                status = ZwWaitForSingleObject(thread, FALSE, NULL);
                ZwClose(thread);
                if (!status) size = sizeof(*result);
            }
        }
    }

    irp->IoStatus.Status = status;
    irp->IoStatus.Information = size;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    return status;
}

static void NTAPI unload(DRIVER_OBJECT *driver)
{
    UNICODE_STRING link;

    RtlInitUnicodeString(&link, THREAD_LINK);
    IoDeleteSymbolicLink(&link);
    IoDeleteDevice(driver->DeviceObject);
}

NTSTATUS NTAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *registry)
{
    UNICODE_STRING name, link;
    DEVICE_OBJECT *device;
    NTSTATUS status;

    (void)registry;
    driver->DriverUnload = unload;
    driver->MajorFunction[IRP_MJ_CREATE] = dispatch;
    driver->MajorFunction[IRP_MJ_CLOSE] = dispatch;
    driver->MajorFunction[IRP_MJ_CLEANUP] = dispatch;
    driver->MajorFunction[IRP_MJ_DEVICE_CONTROL] = dispatch;
    driver->MajorFunction[IRP_MJ_QUERY_INFORMATION] = dispatch;
    RtlInitUnicodeString(&name, L"\\Device\\FineWineThreadProbe");
    status = IoCreateDevice(driver, 0, &name, FILE_DEVICE_UNKNOWN, FILE_DEVICE_SECURE_OPEN, FALSE, &device);
    if (status) return status;

    RtlInitUnicodeString(&link, THREAD_LINK);
    status = IoCreateSymbolicLink(&link, &name);
    if (status) IoDeleteDevice(device);
    else device->Flags &= ~DO_DEVICE_INITIALIZING;
    return status;
}

#else

static DWORD WINAPI check_client_thread(void *device)
{
    struct thread_result input = {0}, result = {0};
    ULONG_PTR teb = (ULONG_PTR)NtCurrentTeb();
    DWORD tid = GetCurrentThreadId(), pid = GetCurrentProcessId(), size;

    /* Wine uses the input allocation for a buffered request's system buffer. */
    if (!DeviceIoControl(device, THREAD_IOCTL, &input, sizeof(input), &result, sizeof(result), &size, NULL))
    {
        fprintf(stderr, "DeviceIoControl failed: %lu\n", GetLastError());
        return 1;
    }
    if (size != sizeof(result) || result.tid != tid || result.pid != pid || result.teb != teb || result.failures)
    {
        fprintf(stderr, "tid %#llx/%#lx, pid %#llx/%#lx, teb %p/%p, size %lu, failure bits %#lx\n",
                (unsigned long long)result.tid, tid, (unsigned long long)result.pid, pid,
                (void *)result.teb, (void *)teb, size, result.failures);
        return 1;
    }
    return 0;
}

int main(void)
{
    HANDLE device, worker;
    DWORD result = 1;

    device = CreateFileW(THREAD_PATH, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, 0, NULL);
    if (device == INVALID_HANDLE_VALUE)
    {
        fprintf(stderr, "Opening the thread probe failed: %lu\n", GetLastError());
        return 1;
    }
    if (check_client_thread(device)) goto done;
    worker = CreateThread(NULL, 0, check_client_thread, device, 0, NULL);
    if (!worker)
    {
        fprintf(stderr, "CreateThread failed: %lu\n", GetLastError());
        goto done;
    }
    if (WaitForSingleObject(worker, INFINITE) != WAIT_OBJECT_0 || !GetExitCodeThread(worker, &result))
    {
        fprintf(stderr, "Worker completion failed: %lu\n", GetLastError());
        result = 1;
    }
    CloseHandle(worker);
    if (!result) result = check_client_thread(device);
    if (!result) puts("PASS: client and system thread information");

done:
    CloseHandle(device);
    return result ? 1 : 0;
}
#endif

/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Exercise the distinction between closing a handle and releasing an object.
 * Run only in a disposable Wine prefix. One test client at a time.
 */
#define LINK L"\\DosDevices\\OrchardLifetime"
#define PATH_W L"\\\\.\\OrchardLifetime"
#define HOLD CTL_CODE(FILE_DEVICE_UNKNOWN, 0x820, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define INSPECT CTL_CODE(FILE_DEVICE_UNKNOWN, 0x821, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define RELEASE CTL_CODE(FILE_DEVICE_UNKNOWN, 0x822, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define REJECT CTL_CODE(FILE_DEVICE_UNKNOWN, 0x823, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define DEFER CTL_CODE(FILE_DEVICE_UNKNOWN, 0x824, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define FINISH CTL_CODE(FILE_DEVICE_UNKNOWN, 0x825, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define DEFER_CLOSE CTL_CODE(FILE_DEVICE_UNKNOWN, 0x826, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define RELEASE_ASYNC CTL_CODE(FILE_DEVICE_UNKNOWN, 0x827, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define DROP_EXTRA CTL_CODE(FILE_DEVICE_UNKNOWN, 0x828, METHOD_BUFFERED, FILE_ANY_ACCESS)

#ifdef DRIVER_LIFETIME_KERNEL
#include <stdarg.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <windef.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntifs.h>
#else
#include <windows.h>
#include <winioctl.h>
#include <stdio.h>
#endif

struct result { ULONG creates, cleanups, closes, errors; };

#ifdef DRIVER_LIFETIME_KERNEL
static struct result state;
static FILE_OBJECT *held;
static HANDLE owner;
static BOOL reject_next;
static int cookie;
static FILE_OBJECT *deferred;
static KEVENT gate;
static HANDLE worker;
static NTSTATUS wait_status;
static BOOL defer_close;

static void NTAPI complete_irp(void *arg)
{
    IRP *irp = arg;
    LARGE_INTEGER timeout;

    timeout.QuadPart = -50000000;
    wait_status = KeWaitForSingleObject(&gate, Executive, KernelMode, FALSE, &timeout);
    if (wait_status != STATUS_SUCCESS || !irp->Tail.Overlay.OriginalFileObject->FsContext)
        wait_status = STATUS_ASSERTION_FAILURE;
    if (defer_close) irp->Tail.Overlay.OriginalFileObject->FsContext = NULL;
    irp->IoStatus.Status = wait_status;
    irp->IoStatus.Information = 0;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    PsTerminateSystemThread(STATUS_SUCCESS);
}

static NTSTATUS pend_irp(IRP *irp)
{
    OBJECT_ATTRIBUTES attr;
    NTSTATUS status;
    InitializeObjectAttributes(&attr, NULL, OBJ_KERNEL_HANDLE, NULL, NULL);
    KeInitializeEvent(&gate, NotificationEvent, FALSE);
    IoMarkIrpPending(irp);
    status = PsCreateSystemThread(&worker, SYNCHRONIZE, &attr, NULL, NULL, complete_irp, irp);
    if (!status) return STATUS_PENDING;
    ++state.errors;
    irp->IoStatus.Status = status;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    return status;
}

static NTSTATUS finish_irp(void)
{
    NTSTATUS status;
    if (!worker) return STATUS_INVALID_DEVICE_REQUEST;
    KeSetEvent(&gate, IO_NO_INCREMENT, FALSE);
    status = ZwWaitForSingleObject(worker, FALSE, NULL);
    ZwClose(worker);
    worker = NULL;
    deferred = NULL;
    return status ? status : wait_status;
}

static NTSTATUS WINAPI dispatch(DEVICE_OBJECT *device, IRP *irp)
{
    IO_STACK_LOCATION *stack = IoGetCurrentIrpStackLocation(irp);
    FILE_OBJECT *file = stack->FileObject;
    NTSTATUS status = STATUS_SUCCESS;
    ULONG size = 0;

    if (!file || file->DeviceObject != device || file != irp->Tail.Overlay.OriginalFileObject)
        status = STATUS_INVALID_PARAMETER;
    else switch (stack->MajorFunction)
    {
    case IRP_MJ_CREATE:
        if (reject_next)
        {
            reject_next = FALSE;
            status = STATUS_ACCESS_DENIED;
            break;
        }
        ++state.creates;
        file->FsContext = &cookie;
        size = FILE_OPENED;
        break;
    case IRP_MJ_CLEANUP:
        if (file->FsContext != &cookie || file->FsContext2 || (file == held && owner != PsGetCurrentThreadProcessId()))
            ++state.errors;
        file->FsContext2 = &cookie;
        ++state.cleanups;
        if (file == deferred && !defer_close) return pend_irp(irp);
        break;
    case IRP_MJ_CLOSE:
        if (file == held || (file == deferred && !defer_close) || !(file->Flags & FO_CLEANUP_COMPLETE) ||
            file->FsContext != &cookie || file->FsContext2 != &cookie) ++state.errors;
        ++state.closes;
        if (file == deferred && defer_close) return pend_irp(irp);
        file->FsContext = NULL;
        break;
    case IRP_MJ_DEVICE_CONTROL:
        switch (stack->Parameters.DeviceIoControl.IoControlCode)
        {
        case HOLD:
            if (held) { status = STATUS_INVALID_DEVICE_REQUEST; break; }
            ObfReferenceObject(file);
            held = file;
            owner = PsGetCurrentThreadProcessId();
            break;
        case INSPECT:
            if (stack->Parameters.DeviceIoControl.OutputBufferLength < sizeof(state))
            {
                status = STATUS_BUFFER_TOO_SMALL;
                break;
            }
            if (held && held->FsContext != &cookie) ++state.errors;
            *(struct result *)irp->AssociatedIrp.SystemBuffer = state;
            size = sizeof(state);
            break;
        case DROP_EXTRA:
            if (!held) { status = STATUS_INVALID_DEVICE_REQUEST; break; }
            ObfReferenceObject(held);
            ObDereferenceObjectDeferDelete(held);
            break;
        case RELEASE:
        case RELEASE_ASYNC:
            if (!held || held == file || held->FsContext != &cookie || held->FsContext2 != &cookie)
            {
                status = STATUS_INVALID_DEVICE_REQUEST;
                break;
            }
            file = held;
            held = NULL;
            if (stack->Parameters.DeviceIoControl.IoControlCode == RELEASE_ASYNC)
                ObDereferenceObjectDeferDelete(file);
            else ObDereferenceObject(file);
            break;
        case REJECT:
            reject_next = TRUE;
            break;
        case DEFER:
        case DEFER_CLOSE:
            if (deferred) status = STATUS_INVALID_DEVICE_REQUEST;
            else
            {
                deferred = file;
                defer_close = stack->Parameters.DeviceIoControl.IoControlCode == DEFER_CLOSE;
            }
            break;
        case FINISH:
            status = finish_irp();
            break;
        default:
            status = STATUS_INVALID_DEVICE_REQUEST;
        }
        break;
    default:
        status = STATUS_INVALID_DEVICE_REQUEST;
    }
    irp->IoStatus.Status = status;
    irp->IoStatus.Information = size;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    return status;
}

static void WINAPI unload(DRIVER_OBJECT *driver)
{
    UNICODE_STRING link;
    if (worker) finish_irp();
    if (held) ObDereferenceObject(held);
    RtlInitUnicodeString(&link, LINK);
    IoDeleteSymbolicLink(&link);
    IoDeleteDevice(driver->DeviceObject);
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *registry)
{
    DEVICE_OBJECT *device;
    UNICODE_STRING link, name;
    NTSTATUS status;

    (void)registry;
    driver->DriverUnload = unload;
    driver->MajorFunction[IRP_MJ_CREATE] = dispatch;
    driver->MajorFunction[IRP_MJ_CLEANUP] = dispatch;
    driver->MajorFunction[IRP_MJ_CLOSE] = dispatch;
    driver->MajorFunction[IRP_MJ_DEVICE_CONTROL] = dispatch;
    RtlInitUnicodeString(&name, L"\\Device\\OrchardLifetime");
    RtlInitUnicodeString(&link, LINK);
    status = IoCreateDevice(driver, 0, &name, FILE_DEVICE_UNKNOWN, 0, FALSE, &device);
    if (status) return status;
    status = IoCreateSymbolicLink(&link, &name);
    if (status) IoDeleteDevice(device);
    else device->Flags &= ~DO_DEVICE_INITIALIZING;
    return status;
}
#else
#define CHECK(test) do { if (!(test)) { fprintf(stderr, "driver-lifetime: line %u: %s (error %lu)\n", \
    (unsigned int)__LINE__, #test, GetLastError()); return 1; } } while (0)

static HANDLE open_probe(void)
{
    return CreateFileW(PATH_W, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE,
                       NULL, OPEN_EXISTING, 0, NULL);
}

static BOOL control(HANDLE file, DWORD code)
{
    DWORD size;
    return DeviceIoControl(file, code, NULL, 0, NULL, 0, &size, NULL);
}

static BOOL check_counts(HANDLE observer, ULONG creates, ULONG cleanups, ULONG closes)
{
    struct result state = {0};
    DWORD size;
    unsigned int i;

    for (i = 0; i < 100; ++i)
    {
        if (!DeviceIoControl(observer, INSPECT, NULL, 0, &state, sizeof(state), &size, NULL) || size != sizeof(state))
            return FALSE;
        if (state.errors || state.creates != creates || state.cleanups > cleanups || state.closes > closes) break;
        if (state.cleanups == cleanups && state.closes == closes) return TRUE;
        Sleep(10);
    }
    fprintf(stderr, "create/cleanup/close: got %lu/%lu/%lu, expected %lu/%lu/%lu, errors %lu\n",
            state.creates, state.cleanups, state.closes, creates, cleanups, closes, state.errors);
    return FALSE;
}

int main(void)
{
    HANDLE observer = open_probe(), file, dup;
    CHECK(observer != INVALID_HANDLE_VALUE);
    file = open_probe();
    CHECK(file != INVALID_HANDLE_VALUE);
    CHECK(control(file, HOLD));
    CHECK(DuplicateHandle(GetCurrentProcess(), file, GetCurrentProcess(), &dup, 0, FALSE, DUPLICATE_SAME_ACCESS));
    CHECK(CloseHandle(file));
    CHECK(check_counts(observer, 2, 0, 0));
    CHECK(CloseHandle(dup));
    CHECK(check_counts(observer, 2, 1, 0));
    CHECK(control(observer, RELEASE));
    CHECK(check_counts(observer, 2, 1, 1));
    CHECK(control(observer, REJECT));
    CHECK(open_probe() == INVALID_HANDLE_VALUE && GetLastError() == ERROR_ACCESS_DENIED);
    CHECK(check_counts(observer, 2, 1, 1));
    file = open_probe();
    CHECK(file != INVALID_HANDLE_VALUE && CloseHandle(file));
    CHECK(check_counts(observer, 3, 2, 2));
    file = open_probe();
    CHECK(file != INVALID_HANDLE_VALUE && control(file, DEFER) && CloseHandle(file));
    /* Two round trips let the pump dispatch even a CLOSE queued behind the
     * first inspection. The worker cannot complete CLEANUP until FINISH. */
    CHECK(check_counts(observer, 4, 3, 2));
    CHECK(check_counts(observer, 4, 3, 2));
    CHECK(control(observer, FINISH));
    CHECK(check_counts(observer, 4, 3, 3));
    file = open_probe();
    CHECK(file != INVALID_HANDLE_VALUE && control(file, DEFER_CLOSE) && CloseHandle(file));
    CHECK(check_counts(observer, 5, 4, 4));
    CHECK(control(observer, FINISH));
    CHECK(check_counts(observer, 5, 4, 4));
    file = open_probe();
    CHECK(file != INVALID_HANDLE_VALUE && control(file, HOLD) && CloseHandle(file));
    CHECK(check_counts(observer, 6, 5, 4));
    CHECK(control(observer, DROP_EXTRA));
    CHECK(check_counts(observer, 6, 5, 4));
    CHECK(control(observer, RELEASE_ASYNC));
    CHECK(check_counts(observer, 6, 5, 5));
    CHECK(CloseHandle(observer));
    puts("driver-lifetime: duplicate handles, retained file, rejected open, pending cleanup, deferred release and close passed");
    return 0;
}
#endif

/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Standalone IoGetDeviceObjectPointer fixture for the FineWinePointer service
 * (OrchardPointer.sys). Run one client per load in a disposable prefix
 * with driver-thread.c running in a separate host.
 */
#if defined(DRIVER_POINTER_KERNEL) && defined(__MINGW32__)
#include <ntifs.h>
#else
#include <stdarg.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#ifdef DRIVER_POINTER_KERNEL
#include <windef.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntifs.h>
#else
#include <windows.h>
#include <winioctl.h>
#include <stdio.h>
#endif
#endif

#define OBSERVER_NAME L"\\Device\\OrchardPointerObserver"
#define TARGET_NAME L"\\Device\\OrchardPointerTarget"
#define MISSING_NAME L"\\Device\\OrchardPointerMissing"
#define FOREIGN_NAME L"\\Device\\FineWineThreadProbe"
#define TARGET_LINK L"\\DosDevices\\OrchardPointerAlias"
#define PREFIX_LINK L"\\DosDevices\\OrchardPointerPrefix"
#define FIXED_LINK L"\\DosDevices\\OrchardPointerFixed"
#define LINK_NAME L"\\DosDevices\\OrchardPointer"
#define CLIENT_PATH L"\\\\.\\OrchardPointer"
#define LOOKUP CTL_CODE(FILE_DEVICE_UNKNOWN, 0x830, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define LOOKUP_REJECTED CTL_CODE(FILE_DEVICE_UNKNOWN, 0x831, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define LOOKUP_MISSING CTL_CODE(FILE_DEVICE_UNKNOWN, 0x832, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define LOOKUP_PENDING CTL_CODE(FILE_DEVICE_UNKNOWN, 0x833, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define INSPECT CTL_CODE(FILE_DEVICE_UNKNOWN, 0x834, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define RELEASE CTL_CODE(FILE_DEVICE_UNKNOWN, 0x835, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define LOOKUP_FOREIGN CTL_CODE(FILE_DEVICE_UNKNOWN, 0x836, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define LOOKUP_REPARSE CTL_CODE(FILE_DEVICE_UNKNOWN, 0x837, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define LOOKUP_DELETE CTL_CODE(FILE_DEVICE_UNKNOWN, 0x838, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define LOOKUP_PREFIXED CTL_CODE(FILE_DEVICE_UNKNOWN, 0x839, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define LOOKUP_FIXED CTL_CODE(FILE_DEVICE_UNKNOWN, 0x83a, METHOD_BUFFERED, FILE_ANY_ACCESS)

#define OUT_FILE 0x01
#define OUT_DEVICE 0x02
#define BAD_CREATE 0x01
#define BAD_ACCESS 0x02
#define BAD_RESULT 0x04
#define BAD_CONTEXT 0x08
#define BAD_CLEANUP 0x10
#define BAD_CLOSE 0x20
#define BAD_WORKER 0x40

struct result
{
    LONG lookup_status;
    ULONG outputs, creates, rejections, cleanups, closes, pending, completed, errors;
};

#ifdef DRIVER_POINTER_KERNEL
static DEVICE_OBJECT *observer, *base, *top;
static KSPIN_LOCK lock;
static struct result state;
static FILE_OBJECT *live, *held;
static BOOL cleaned, released;
static ULONG active_lookup;
static HANDLE lookup_thread;
static int cookie;
static KEVENT worker_gate;
static HANDLE worker;

static NTSTATUS complete(IRP *irp, NTSTATUS status, ULONG_PTR info)
{
    irp->IoStatus.Status = status;
    irp->IoStatus.Information = info;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    return status;
}

#define PENDING_NAME L"\\Mixed\\\x03a9"
/* Force the short-reply retry in open_kernel_device. It must not dispatch
 * a second CREATE or truncate the resolved name to the input size. */
#define FIXED_PART L"\\LongComponent0123456789abcdef"
#define FIXED_NAME L"\\Fixed\\OrchardPointer" FIXED_PART FIXED_PART FIXED_PART FIXED_PART L"\\\x03a9"
C_ASSERT(sizeof(FIXED_NAME) > sizeof(FIXED_LINK));
C_ASSERT(sizeof(FIXED_NAME) - sizeof(WCHAR) > 256);

static BOOL is_pending_lookup(ULONG code)
{
    return code == LOOKUP_PENDING || code == LOOKUP_PREFIXED || code == LOOKUP_FIXED;
}

static BOOL has_pending_name(FILE_OBJECT *file, ULONG code)
{
    static const UNICODE_STRING mixed = RTL_CONSTANT_STRING(PENDING_NAME);
    static const UNICODE_STRING fixed = RTL_CONSTANT_STRING(FIXED_NAME);
    const UNICODE_STRING *suffix = code == LOOKUP_FIXED ? &fixed : &mixed;
    ULONG size = suffix->Length;

    return file->FileName.Buffer && file->FileName.Length == size && file->FileName.MaximumLength >= size &&
           RtlCompareMemory(file->FileName.Buffer, suffix->Buffer, size) == size;
}

static void NTAPI create_worker(void *arg)
{
    IRP *irp = arg;
    FILE_OBJECT *file;
    LARGE_INTEGER delay;
    NTSTATUS status;
    KIRQL irql;

    status = KeWaitForSingleObject(&worker_gate, Executive, KernelMode, FALSE, NULL);
    /* Leave time for the dispatch to return STATUS_PENDING to the caller. */
    delay.QuadPart = -500000;
    if (!status) status = KeDelayExecutionThread(KernelMode, FALSE, &delay);
    file = IoGetCurrentIrpStackLocation(irp)->FileObject;
    KeAcquireSpinLock(&lock, &irql);
    ++state.completed;
    if (!status && file && file == live && has_pending_name(file, active_lookup)) file->FsContext = &cookie;
    else
    {
        state.errors |= BAD_WORKER;
        live = NULL;
        if (!status) status = STATUS_INVALID_DEVICE_STATE;
    }
    KeReleaseSpinLock(&lock, irql);
    complete(irp, status, status ? 0 : FILE_OPENED);
    PsTerminateSystemThread(status);
}

static NTSTATUS pend_create(IRP *irp)
{
    OBJECT_ATTRIBUTES attr;
    NTSTATUS status;
    KIRQL irql;

    InitializeObjectAttributes(&attr, NULL, OBJ_KERNEL_HANDLE, NULL, NULL);
    KeInitializeEvent(&worker_gate, NotificationEvent, FALSE);
    status = PsCreateSystemThread(&worker, SYNCHRONIZE, &attr, NULL, NULL, create_worker, irp);
    KeAcquireSpinLock(&lock, &irql);
    if (!status) ++state.pending;
    else
    {
        state.errors |= BAD_WORKER;
        live = NULL;
    }
    KeReleaseSpinLock(&lock, irql);
    if (status) return complete(irp, status, 0);

    IoMarkIrpPending(irp);
    KeSetEvent(&worker_gate, IO_NO_INCREMENT, FALSE);
    return STATUS_PENDING;
}

static NTSTATUS join_worker(void)
{
    NTSTATUS status;

    if (!worker) return STATUS_SUCCESS;
    status = ZwWaitForSingleObject(worker, FALSE, NULL);
    if (!status)
    {
        status = ZwClose(worker);
        worker = NULL;
    }
    return status;
}

static NTSTATUS dispatch_target(DEVICE_OBJECT *device, IRP *irp, IO_STACK_LOCATION *stack)
{
    FILE_OBJECT *file = stack->FileObject;
    NTSTATUS status = STATUS_SUCCESS;
    ULONG_PTR info = 0;
    BOOL pend = FALSE;
    KIRQL irql;

    switch (stack->MajorFunction)
    {
    case IRP_MJ_CREATE:
    {
        IO_SECURITY_CONTEXT *security = stack->Parameters.Create.SecurityContext;
        HANDLE thread = PsGetCurrentThreadId();

        KeAcquireSpinLock(&lock, &irql);
        ++state.creates;
        if (device != top || !file || file->DeviceObject != base || !thread || thread != lookup_thread || live ||
            file != irp->Tail.Overlay.OriginalFileObject || !(irp->Flags & IRP_CREATE_OPERATION) ||
            (stack->Parameters.Create.Options >> 24) != FILE_OPEN || !active_lookup ||
            (is_pending_lookup(active_lookup) ? !has_pending_name(file, active_lookup) : file->FileName.Length != 0))
        {
            state.errors |= BAD_CREATE;
            status = STATUS_INVALID_DEVICE_REQUEST;
        }
        else if (irp->RequestorMode != KernelMode || !security || !security->AccessState ||
                 !file->ReadAccess || file->WriteAccess || file->DeleteAccess ||
                 (security->DesiredAccess & (FILE_READ_DATA | FILE_WRITE_DATA | FILE_APPEND_DATA)) != FILE_READ_DATA)
        {
            state.errors |= BAD_ACCESS;
            status = STATUS_INVALID_PARAMETER;
        }
        else if (active_lookup == LOOKUP_REJECTED)
        {
            ++state.rejections;
            status = STATUS_ACCESS_DENIED;
        }
        else if (active_lookup == LOOKUP_REPARSE) status = STATUS_REPARSE;
        else if (active_lookup == LOOKUP_DELETE)
        {
            /* Retire the named device before reporting CREATE. A late
             * success must not resurrect the deleted file or issue CLOSE. */
            KeReleaseSpinLock(&lock, irql);
            IoDetachDevice(base);
            IoDeleteDevice(base);
            base = NULL;
            return complete(irp, STATUS_SUCCESS, FILE_OPENED);
        }
        else
        {
            live = file;
            cleaned = released = FALSE;
            pend = is_pending_lookup(active_lookup);
            if (!pend) file->FsContext = &cookie;
            info = FILE_OPENED;
        }
        KeReleaseSpinLock(&lock, irql);
        if (pend) return pend_create(irp);
        break;
    }
    case IRP_MJ_CLEANUP:
        KeAcquireSpinLock(&lock, &irql);
        ++state.cleanups;
        if (device != top || !file || file != live || cleaned || released) state.errors |= BAD_CLEANUP;
        if (file && file == live)
        {
            if (file->DeviceObject != base || file->FsContext != &cookie) state.errors |= BAD_CONTEXT;
            cleaned = TRUE;
        }
        KeReleaseSpinLock(&lock, irql);
        break;
    case IRP_MJ_CLOSE:
        KeAcquireSpinLock(&lock, &irql);
        ++state.closes;
        if (device != top || !file || file != live || !cleaned || !released || held) state.errors |= BAD_CLOSE;
        if (file && file == live)
        {
            if (file->DeviceObject != base || file->FsContext != &cookie) state.errors |= BAD_CONTEXT;
            if (file == held) held = NULL;
            file->FsContext = NULL;
            live = NULL;
        }
        KeReleaseSpinLock(&lock, irql);
        break;
    default:
        status = STATUS_INVALID_DEVICE_REQUEST;
        break;
    }
    return complete(irp, status, info);
}

static NTSTATUS lookup(ULONG code)
{
    HANDLE thread = PsGetCurrentThreadId();
    UNICODE_STRING name;
    FILE_OBJECT *file = NULL;
    DEVICE_OBJECT *device = NULL;
    ULONG completed;
    BOOL pending = is_pending_lookup(code);
    BOOL check_related = FALSE;
    NTSTATUS status;
    KIRQL irql;

    KeAcquireSpinLock(&lock, &irql);
    if (active_lookup || live || held || worker)
    {
        KeReleaseSpinLock(&lock, irql);
        return STATUS_INVALID_DEVICE_STATE;
    }
    active_lookup = code;
    lookup_thread = thread;
    completed = state.completed;
    KeReleaseSpinLock(&lock, irql);

    /* Intentionally in the observer's IOCTL, on the servicing thread. No
     * other thread is created to call this API or to pump device requests. */
    switch (code)
    {
    case LOOKUP_MISSING: RtlInitUnicodeString(&name, MISSING_NAME); break;
    case LOOKUP_FOREIGN: RtlInitUnicodeString(&name, FOREIGN_NAME); break;
    case LOOKUP_PENDING: RtlInitUnicodeString(&name, L"\\dosdevices\\orchardpointeralias" PENDING_NAME); break;
    /* These links supply the first component or the entire tail, respectively. */
    case LOOKUP_PREFIXED: RtlInitUnicodeString(&name, PREFIX_LINK L"\\\x03a9"); break;
    case LOOKUP_FIXED: RtlInitUnicodeString(&name, FIXED_LINK); break;
    default: RtlInitUnicodeString(&name, TARGET_NAME); break;
    }
    status = IoGetDeviceObjectPointer(&name, pending ? GENERIC_READ : FILE_READ_DATA, &file, &device);

    KeAcquireSpinLock(&lock, &irql);
    active_lookup = 0;
    lookup_thread = NULL;
    state.lookup_status = status;
    state.outputs = (file ? OUT_FILE : 0) | (device ? OUT_DEVICE : 0);
    if (pending && state.completed != completed + 1) state.errors |= BAD_WORKER;
    if ((code == LOOKUP && base) || pending)
    {
        /* Do not touch the old success/NULL-file stub's device or an
         * unrecognized pointer. Only trust the FILE_OBJECT seen by CREATE. */
        if (status != STATUS_SUCCESS || !file || file != live || device != top) state.errors |= BAD_RESULT;
        if (status == STATUS_SUCCESS && file && file == live)
        {
            held = file;
            if (pending && !has_pending_name(file, code)) state.errors |= BAD_RESULT;
            if (file->DeviceObject != base || file->FsContext != &cookie) state.errors |= BAD_CONTEXT;
            check_related = device == top;
        }
    }
    KeReleaseSpinLock(&lock, irql);

    if (check_related && IoGetRelatedDeviceObject(file) != device)
    {
        KeAcquireSpinLock(&lock, &irql);
        state.errors |= BAD_RESULT;
        KeReleaseSpinLock(&lock, irql);
    }
    if (join_worker())
    {
        KeAcquireSpinLock(&lock, &irql);
        state.errors |= BAD_WORKER;
        KeReleaseSpinLock(&lock, irql);
    }
    return STATUS_SUCCESS;
}

static NTSTATUS release_target(void)
{
    FILE_OBJECT *file;
    NTSTATUS status;
    KIRQL irql;

    KeAcquireSpinLock(&lock, &irql);
    file = held;
    status = file && cleaned ? STATUS_SUCCESS : STATUS_INVALID_DEVICE_STATE;
    held = NULL;
    if (file) released = TRUE;
    KeReleaseSpinLock(&lock, irql);
    if (file) ObDereferenceObject(file); /* CLOSE may occur synchronously. */
    return status;
}

static NTSTATUS WINAPI dispatch(DEVICE_OBJECT *device, IRP *irp)
{
    IO_STACK_LOCATION *stack = IoGetCurrentIrpStackLocation(irp);
    KIRQL irql;

    if (device != observer) return dispatch_target(device, irp, stack);

    switch (stack->MajorFunction)
    {
    case IRP_MJ_CREATE:
        return complete(irp, STATUS_SUCCESS, FILE_OPENED);
    case IRP_MJ_CLEANUP:
    case IRP_MJ_CLOSE:
        return complete(irp, STATUS_SUCCESS, 0);
    case IRP_MJ_DEVICE_CONTROL:
        switch (stack->Parameters.DeviceIoControl.IoControlCode)
        {
        case LOOKUP:
        case LOOKUP_REJECTED:
        case LOOKUP_MISSING:
        case LOOKUP_PENDING:
        case LOOKUP_PREFIXED:
        case LOOKUP_FIXED:
        case LOOKUP_FOREIGN:
        case LOOKUP_REPARSE:
        case LOOKUP_DELETE:
            return complete(irp, lookup(stack->Parameters.DeviceIoControl.IoControlCode), 0);
        case RELEASE:
            return complete(irp, release_target(), 0);
        case INSPECT:
            if (stack->Parameters.DeviceIoControl.OutputBufferLength < sizeof(state))
                return complete(irp, STATUS_BUFFER_TOO_SMALL, 0);
            KeAcquireSpinLock(&lock, &irql);
            if (held && held->FsContext != &cookie) state.errors |= BAD_CONTEXT;
            *(struct result *)irp->AssociatedIrp.SystemBuffer = state;
            KeReleaseSpinLock(&lock, irql);
            return complete(irp, STATUS_SUCCESS, sizeof(state));
        }
    }
    return complete(irp, STATUS_INVALID_DEVICE_REQUEST, 0);
}

static NTSTATUS create_link(const WCHAR *name, const WCHAR *target)
{
    UNICODE_STRING link, dest;

    RtlInitUnicodeString(&link, name);
    RtlInitUnicodeString(&dest, target);
    return IoCreateSymbolicLink(&link, &dest);
}

static void delete_link(const WCHAR *name)
{
    UNICODE_STRING link;

    RtlInitUnicodeString(&link, name);
    IoDeleteSymbolicLink(&link);
}

static void WINAPI unload(DRIVER_OBJECT *driver)
{
    (void)driver;
    join_worker();
    release_target();
    delete_link(LINK_NAME);
    delete_link(FIXED_LINK);
    delete_link(PREFIX_LINK);
    delete_link(TARGET_LINK);
    if (base) IoDetachDevice(base);
    IoDeleteDevice(top);
    if (base) IoDeleteDevice(base);
    IoDeleteDevice(observer);
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *registry)
{
    UNICODE_STRING name, link;
    NTSTATUS status;

    (void)registry;
    KeInitializeSpinLock(&lock);
    driver->DriverUnload = unload;
    driver->MajorFunction[IRP_MJ_CREATE] = dispatch;
    driver->MajorFunction[IRP_MJ_CLEANUP] = dispatch;
    driver->MajorFunction[IRP_MJ_CLOSE] = dispatch;
    driver->MajorFunction[IRP_MJ_DEVICE_CONTROL] = dispatch;

    RtlInitUnicodeString(&name, OBSERVER_NAME);
    status = IoCreateDevice(driver, 0, &name, FILE_DEVICE_UNKNOWN, 0, FALSE, &observer);
    if (status) return status;
    RtlInitUnicodeString(&name, TARGET_NAME);
    status = IoCreateDevice(driver, 0, &name, FILE_DEVICE_UNKNOWN, 0, FALSE, &base);
    if (status) goto delete_observer;
    status = IoCreateDevice(driver, 0, NULL, FILE_DEVICE_UNKNOWN, 0, FALSE, &top);
    if (status) goto delete_base;
    if (!(observer->Flags & DO_DEVICE_INITIALIZING) || !(base->Flags & DO_DEVICE_INITIALIZING) ||
        !(top->Flags & DO_DEVICE_INITIALIZING))
    {
        status = STATUS_ASSERTION_FAILURE;
        goto delete_top;
    }
    if (!IoAttachDeviceToDeviceStack(top, base))
    {
        status = STATUS_NO_SUCH_DEVICE;
        goto delete_top;
    }
    status = create_link(TARGET_LINK, TARGET_NAME);
    if (status) goto detach;
    /* Do not accept a second publisher as the owner of an existing link.
     * The client later uses the original target through this same alias. */
    RtlInitUnicodeString(&link, L"\\dosdevices\\orchardpointeralias");
    RtlInitUnicodeString(&name, OBSERVER_NAME);
    if (IoCreateSymbolicLink(&link, &name) != STATUS_OBJECT_NAME_COLLISION ||
        IoCreateUnprotectedSymbolicLink(&link, &name) != STATUS_OBJECT_NAME_COLLISION)
    {
        status = STATUS_ASSERTION_FAILURE;
        goto delete_target_link;
    }
    status = create_link(PREFIX_LINK, TARGET_LINK L"\\Mixed");
    if (status) goto delete_target_link;
    status = create_link(FIXED_LINK, TARGET_NAME FIXED_NAME);
    if (status) goto delete_prefix_link;
    status = create_link(LINK_NAME, OBSERVER_NAME);
    if (status) goto delete_fixed_link;
    top->Flags &= ~DO_DEVICE_INITIALIZING;
    base->Flags &= ~DO_DEVICE_INITIALIZING;
    observer->Flags &= ~DO_DEVICE_INITIALIZING;
    return STATUS_SUCCESS;

delete_fixed_link:
    delete_link(FIXED_LINK);
delete_prefix_link:
    delete_link(PREFIX_LINK);
delete_target_link:
    delete_link(TARGET_LINK);
detach:
    IoDetachDevice(base);
delete_top:
    IoDeleteDevice(top);
delete_base:
    IoDeleteDevice(base);
delete_observer:
    IoDeleteDevice(observer);
    return status;
}
#else
static BOOL control(HANDLE handle, DWORD code)
{
    DWORD size;

    if (DeviceIoControl(handle, code, NULL, 0, NULL, 0, &size, NULL)) return TRUE;
    fprintf(stderr, "driver-pointer: IOCTL %#lx failed (error %lu)\n", code, GetLastError());
    return FALSE;
}

static BOOL check_state(HANDLE handle, LONG status, ULONG outputs, ULONG creates, ULONG rejections,
                        ULONG cleanups, ULONG closes, ULONG pending)
{
    struct result state = {0};
    unsigned int i;
    DWORD size;

    for (i = 0; i < 200; ++i)
    {
        if (!DeviceIoControl(handle, INSPECT, NULL, 0, &state, sizeof(state), &size, NULL) || size != sizeof(state))
        {
            fprintf(stderr, "driver-pointer: INSPECT failed (error %lu)\n", GetLastError());
            return FALSE;
        }
        if (state.errors || state.lookup_status != status || state.outputs != outputs || state.creates != creates ||
            state.rejections != rejections || state.cleanups > cleanups || state.closes > closes ||
            state.pending != pending || state.completed != pending) break;
        if (state.cleanups == cleanups && state.closes == closes) return TRUE;
        Sleep(10);
    }
    fprintf(stderr, "driver-pointer: status %#lx, outputs %#lx, create/reject/cleanup/close %lu/%lu/%lu/%lu, "
                    "pending/complete %lu/%lu, errors %#lx\n",
            (ULONG)state.lookup_status, state.outputs, state.creates, state.rejections, state.cleanups, state.closes,
            state.pending, state.completed, state.errors);
    fprintf(stderr, "driver-pointer: expected status %#lx, outputs %#lx, create/reject/cleanup/close %lu/%lu/%lu/%lu, "
                    "pending/complete %lu/%lu, no errors\n",
            (ULONG)status, outputs, creates, rejections, cleanups, closes, pending, pending);
    return FALSE;
}

static BOOL check_open(HANDLE handle, DWORD code, ULONG creates, ULONG rejections, ULONG opened, ULONG pending)
{
    ULONG outputs = OUT_FILE | OUT_DEVICE;

    return control(handle, code) &&
           check_state(handle, STATUS_SUCCESS, outputs, creates, rejections, opened, opened - 1, pending) &&
           /* Let the request pump process a CLOSE queued behind the first INSPECT too. */
           check_state(handle, STATUS_SUCCESS, outputs, creates, rejections, opened, opened - 1, pending) &&
           control(handle, RELEASE) &&
           check_state(handle, STATUS_SUCCESS, outputs, creates, rejections, opened, opened, pending);
}

int main(void)
{
    HANDLE handle;
    BOOL passed;

    handle = CreateFileW(CLIENT_PATH, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE,
                         NULL, OPEN_EXISTING, 0, NULL);
    if (handle == INVALID_HANDLE_VALUE)
    {
        fprintf(stderr, "driver-pointer: open observer failed (error %lu)\n", GetLastError());
        return 1;
    }
    passed = check_open(handle, LOOKUP, 1, 0, 1, 0) &&
             control(handle, LOOKUP_REJECTED) && check_state(handle, STATUS_ACCESS_DENIED, 0, 2, 1, 1, 1, 0) &&
             control(handle, LOOKUP_MISSING) && check_state(handle, STATUS_OBJECT_NAME_NOT_FOUND, 0, 2, 1, 1, 1, 0) &&
             check_open(handle, LOOKUP_PENDING, 3, 1, 2, 1) &&
             check_open(handle, LOOKUP_PREFIXED, 4, 1, 3, 2) &&
             check_open(handle, LOOKUP_FIXED, 5, 1, 4, 3) &&
             control(handle, LOOKUP_FOREIGN) && check_state(handle, STATUS_NOT_SUPPORTED, 0, 5, 1, 4, 4, 3) &&
             control(handle, LOOKUP_REPARSE) && check_state(handle, STATUS_REPARSE_POINT_NOT_RESOLVED, 0, 6, 1, 4, 4, 3) &&
             control(handle, LOOKUP_DELETE) && check_state(handle, STATUS_FILE_DELETED, 0, 7, 1, 4, 4, 3) &&
             control(handle, LOOKUP) && check_state(handle, STATUS_OBJECT_NAME_NOT_FOUND, 0, 7, 1, 4, 4, 3);
    if (!passed) DeviceIoControl(handle, RELEASE, NULL, 0, NULL, 0, &(DWORD){0}, NULL);
    CloseHandle(handle);
    if (!passed) return 1;
    puts("driver-pointer: same-host stacked CREATE, lifetime, pending alias, prefixed and fixed tails, "
         "rejection, missing name, foreign host, reparse and deletion passed");
    return 0;
}
#endif

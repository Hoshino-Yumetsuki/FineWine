/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Root-enumerated test driver. The first PDO fails START and the second
 * succeeds. Both complete on a worker, never on the dispatch thread.
 */
#if defined(DRIVER_PNP_START_KERNEL) && defined(__MINGW32__)
#include <ntifs.h>
NTSTATUS NTAPI IoCreateDriver(UNICODE_STRING *, PDRIVER_INITIALIZE);
void NTAPI IoDeleteDriver(DRIVER_OBJECT *);
#elif defined(DRIVER_PNP_START_KERNEL)
#include <stdarg.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <windef.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntddk.h>
#else
#include <windows.h>
#include <setupapi.h>
#include <cfgmgr32.h>
#include <stdio.h>
#include <string.h>
#endif

#define SUBSCRIBE CTL_CODE(FILE_DEVICE_UNKNOWN, 0x803, METHOD_BUFFERED, FILE_ANY_ACCESS)
static GUID category = {0xf7b787e3,0xe5f3,0x4994,{0x89,0xaf,0xc9,0x37,0x7a,0x67,0xb0,0x39}};

#ifdef DRIVER_PNP_START_KERNEL
static const GUID arrival = {0xcb3a4004,0x46f0,0x11d0,{0xb0,0x8f,0,0x60,0x97,0x13,5,0x3f}};
static const GUID removal = {0xcb3a4005,0x46f0,0x11d0,{0xb0,0x8f,0,0x60,0x97,0x13,5,0x3f}};
struct endpoint
{
    DEVICE_OBJECT *lower;
    UNICODE_STRING link;
    HANDLE worker;
    void *cookie;
    KEVENT event;
    LONG calls, errors, completing;
    BOOL fail, closed;
};
static struct endpoint ports[2];
static unsigned int added;

/* Keep the observer separate from the function driver. Only the PDO returned
 * for the open file may receive the report. The file is closed before the
 * root rescan; callbacks use its value as an identifier, never dereference it. */
static DRIVER_OBJECT *observer;
static const GUID complete = {0xcb3a4008,0x46f0,0x11d0,{0xb0,0x8f,0,0x60,0x97,0x13,5,0x3f}};
static const GUID custom = {0xee87b617,0x6baa,0x438c,{0xbf,0x5b,0x4d,0xa0,0x25,0xd0,0x3a,0xf4}};
#define CUSTOM_SIZE (FIELD_OFFSET(TARGET_DEVICE_CUSTOM_NOTIFICATION, CustomDataBuffer) + 3)
union target_report
{
    TARGET_DEVICE_CUSTOM_NOTIFICATION info;
    UCHAR bytes[80];
};
static KEVENT entered, release, reported, delivered, relation_ready;
static void *rejected_cookie;
static LONG returns, relations, surprise, removed, in_dispatch, deferred;
static HANDLE relation_worker, relation_thread;
static KEVENT surprise_ready;
static HANDLE surprise_worker, surprise_thread;
/* The x64 DDK inlines native kernel register reads for these routines.
 * Call the host exports on all three machines. */
static PETHREAD (NTAPI *get_thread)(void);
static KIRQL (NTAPI *get_irql)(void);
static struct listener
{
    void *cookie;
    ULONG_PTR file;
    LONG calls;
} live, once, queued;

/* A pending relation query and then a synchronous report start inside
 * one IOCTL. Each worker needs server-backed I/O on a second device in
 * the same host. Bound both waits so a blocked pump fails the test. */
static UNICODE_STRING tap_name = RTL_CONSTANT_STRING(L"\\Device\\OrchardTap");
static DEVICE_OBJECT *tap;
static HANDLE tap_workers[2], tap_thread;
static KEVENT tap_closed;
static LONG tap_calls, tap_errors;

static NTSTATUS NTAPI tap_dispatch(DEVICE_OBJECT *device, IRP *irp)
{
    IO_STACK_LOCATION *stack = IoGetCurrentIrpStackLocation(irp);
    LONG index = (InterlockedIncrement(&tap_calls) - 1) % 3 + 1;
    UCHAR major = stack->MajorFunction;

    if (device != tap || !stack->FileObject || stack->FileObject != irp->Tail.Overlay.OriginalFileObject ||
        (index == 1 && (major != IRP_MJ_CREATE || PsGetCurrentThreadId() != tap_thread ||
                        !irp->Tail.Overlay.Thread || irp->Tail.Overlay.Thread != get_thread())) ||
        (index == 2 && major != IRP_MJ_CLEANUP) || (index == 3 && major != IRP_MJ_CLOSE) || tap_calls > 6)
        InterlockedIncrement(&tap_errors);
    irp->IoStatus.Status = STATUS_SUCCESS;
    irp->IoStatus.Information = major == IRP_MJ_CREATE ? FILE_OPENED : 0;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    if (major == IRP_MJ_CLOSE) KeSetEvent(&tap_closed, IO_NO_INCREMENT, FALSE);
    return STATUS_SUCCESS;
}

static void NTAPI open_tap(void *unused)
{
    OBJECT_ATTRIBUTES attr;
    IO_STATUS_BLOCK io;
    HANDLE handle;
    NTSTATUS status;

    (void)unused;
    tap_thread = PsGetCurrentThreadId();
    InitializeObjectAttributes(&attr, &tap_name, OBJ_KERNEL_HANDLE | OBJ_CASE_INSENSITIVE, NULL, NULL);
    status = ZwCreateFile(&handle, GENERIC_READ | SYNCHRONIZE, &attr, &io, NULL, 0, FILE_SHARE_READ,
                          FILE_OPEN, FILE_NON_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT, NULL, 0);
    if (status || ZwClose(handle))
    {
        InterlockedIncrement(&tap_errors);
        KeSetEvent(&tap_closed, IO_NO_INCREMENT, FALSE);
    }
    PsTerminateSystemThread(STATUS_SUCCESS);
}

static NTSTATUS NTAPI observe(DRIVER_OBJECT *driver, UNICODE_STRING *path)
{
    NTSTATUS status;
    (void)path;
    observer = driver;
    driver->MajorFunction[IRP_MJ_CREATE] = tap_dispatch;
    driver->MajorFunction[IRP_MJ_CLEANUP] = tap_dispatch;
    driver->MajorFunction[IRP_MJ_CLOSE] = tap_dispatch;
    status = IoCreateDevice(driver, 0, &tap_name, FILE_DEVICE_UNKNOWN, 0, FALSE, &tap);
    if (!status) tap->Flags &= ~DO_DEVICE_INITIALIZING;
    return status;
}

static NTSTATUS wait_event(KEVENT *event)
{
    LARGE_INTEGER timeout;
    timeout.QuadPart = -30000000;
    return KeWaitForSingleObject(event, Executive, KernelMode, FALSE, &timeout);
}

static void check_tap(unsigned int pass)
{
    OBJECT_ATTRIBUTES attr;
    NTSTATUS status;

    /* A failed first open may still be waiting for dispatch. Do not
     * recycle the event or thread ID before that request is retired. */
    if (pass && (tap_calls != 3 || tap_errors)) return;
    KeResetEvent(&tap_closed);
    InitializeObjectAttributes(&attr, NULL, OBJ_KERNEL_HANDLE, NULL, NULL);
    status = PsCreateSystemThread(&tap_workers[pass], SYNCHRONIZE, &attr, NULL, NULL, open_tap, NULL);
    if (!status) status = wait_event(&tap_closed);
    if (status || tap_calls != 3 * (LONG)(pass + 1) || tap_errors)
    {
        DbgPrint("nested target I/O %u: %#lx calls %ld errors %ld\n", pass, status, tap_calls, tap_errors);
        InterlockedIncrement(&tap_errors);
    }
}

static BOOL unsubscribe(void **cookie)
{
    if (*cookie && IoUnregisterPlugPlayNotificationEx(*cookie)) return FALSE;
    *cookie = NULL;
    return TRUE;
}

static void cleanup_targets(void)
{
    if (!unsubscribe(&rejected_cookie)) InterlockedIncrement(&ports[1].errors);
    if (!unsubscribe(&once.cookie)) InterlockedIncrement(&ports[1].errors);
    if (!unsubscribe(&queued.cookie)) InterlockedIncrement(&ports[1].errors);
}

static NTSTATUS NTAPI target_changed(void *data, void *context)
{
    TARGET_DEVICE_REMOVAL_NOTIFICATION *info = data;
    struct listener *listener = context;
    LONG index = InterlockedIncrement(&listener->calls);
    BOOL passive = get_irql() == PASSIVE_LEVEL;

    if (listener == &live && index == 1 && passive) check_tap(1);

    /* Park before touching the report bytes, so both async copies are tested. */
    if (listener == &live && index == 2 && passive)
    {
        KeSetEvent(&entered, IO_NO_INCREMENT, FALSE);
        if (wait_event(&release)) InterlockedIncrement(&ports[1].errors);
    }

    if (!info || !passive || info->Version != 1 || listener == &queued)
        InterlockedIncrement(&ports[1].errors);
    else if (listener == &live && index == 6)
    {
        if (deferred != 2 || info->Size != sizeof(*info) || (ULONG_PTR)info->FileObject != listener->file ||
            RtlCompareMemory(&info->Event, &complete, sizeof(GUID)) != sizeof(GUID) || surprise != 1 || removed ||
            !ports[1].closed || !listener->cookie || !unsubscribe(&listener->cookie))
            InterlockedIncrement(&ports[1].errors);
    }
    else if (info->Size != CUSTOM_SIZE || (ULONG_PTR)info->FileObject != listener->file)
        InterlockedIncrement(&ports[1].errors);
    else
    {
        TARGET_DEVICE_CUSTOM_NOTIFICATION *event = data;
        UCHAR *payload = (UCHAR *)data + FIELD_OFFSET(TARGET_DEVICE_CUSTOM_NOTIFICATION, CustomDataBuffer);
        if (RtlCompareMemory(&event->Event, &custom, sizeof(GUID)) != sizeof(GUID) || event->NameBufferOffset != -1 ||
            payload[0] != index || payload[1] != 0x34 || payload[2] != 0x99 ||
            (index >= 4 && (index > 5 || in_dispatch || deferred != index - 4 || !ports[1].closed ||
                            surprise != 1 || removed)))
            InterlockedIncrement(&ports[1].errors);
        if (listener == &once && (index != 1 || !listener->cookie || !unsubscribe(&listener->cookie)))
            InterlockedIncrement(&ports[1].errors);
    }
    if (listener == &live && index == 3) KeSetEvent(&delivered, IO_NO_INCREMENT, FALSE);
    return STATUS_SUCCESS;
}

static void NTAPI report_done(void *context)
{
    if (context != &live || live.calls != 2 || queued.calls || get_irql() != PASSIVE_LEVEL)
        InterlockedIncrement(&ports[1].errors);
    InterlockedIncrement(&returns);
    KeSetEvent(&reported, IO_NO_INCREMENT, FALSE);
}

/* Reports from both the dispatch thread and its worker must stay queued
 * until surprise removal unwinds. REMOVE_COMPLETE is terminal. */
static UCHAR removal_context[3];
static void NTAPI removal_done(void *context)
{
    LONG seq = InterlockedIncrement(&deferred);
    if (seq < 1 || seq > 2 || context != &removal_context[seq - 1] || in_dispatch ||
        get_irql() != PASSIVE_LEVEL || live.calls != 3 + seq || removed)
        InterlockedIncrement(&ports[1].errors);
}

static void report_removal(struct endpoint *port, UCHAR index)
{
    union target_report report = {0};
    UCHAR *payload = report.bytes + FIELD_OFFSET(TARGET_DEVICE_CUSTOM_NOTIFICATION, CustomDataBuffer);
    NTSTATUS status;

    report.info.Version = 1;
    report.info.Size = CUSTOM_SIZE;
    report.info.Event = custom;
    report.info.NameBufferOffset = -1;
    payload[0] = index;
    payload[1] = 0x34;
    payload[2] = 0x99;
    InterlockedExchange(&in_dispatch, 1);
    if (IoReportTargetDeviceChange(port->lower, &report.info) != STATUS_DELETE_PENDING)
        InterlockedIncrement(&port->errors);
    status = IoReportTargetDeviceChangeAsynchronous(port->lower, &report.info, removal_done, &removal_context[index - 4]);
    if ((removed ? status != STATUS_DELETE_PENDING : !NT_SUCCESS(status)) || deferred != 2 * removed)
    {
        DbgPrint("removal report %u: %#lx completed %ld\n", index, status, deferred);
        InterlockedIncrement(&port->errors);
    }
}

/* A forwarded query uses the root bus's answer. Also exercise a genuinely
 * pending relation, and a failure which must not subscribe to the stack base. */
static void NTAPI complete_relation(void *arg)
{
    IRP *irp = arg;
    if (wait_event(&relation_ready) || !relation_worker || relation_thread == PsGetCurrentThreadId())
        InterlockedIncrement(&ports[1].errors);
    check_tap(0);
    IoSkipCurrentIrpStackLocation(irp);
    IoCallDriver(ports[1].lower, irp);
    PsTerminateSystemThread(STATUS_SUCCESS);
}

static NTSTATUS query_relation(struct endpoint *port, IRP *irp)
{
    IO_STACK_LOCATION *stack = IoGetCurrentIrpStackLocation(irp);
    OBJECT_ATTRIBUTES attr;
    LONG index = InterlockedIncrement(&relations);
    NTSTATUS status;

    if (port != &ports[1] || !stack->FileObject || stack->FileObject != irp->Tail.Overlay.OriginalFileObject ||
        irp->RequestorMode != KernelMode || irp->IoStatus.Status != STATUS_NOT_SUPPORTED || irp->IoStatus.Information ||
        (irp->Flags & (IRP_CREATE_OPERATION | IRP_CLOSE_OPERATION))) status = STATUS_ASSERTION_FAILURE;
    else if (index == 1)
    {
        InitializeObjectAttributes(&attr, NULL, OBJ_KERNEL_HANDLE, NULL, NULL);
        IoMarkIrpPending(irp);
        relation_thread = PsGetCurrentThreadId();
        status = PsCreateSystemThread(&relation_worker, SYNCHRONIZE, &attr, NULL, NULL, complete_relation, irp);
        if (!status)
        {
            KeSetEvent(&relation_ready, IO_NO_INCREMENT, FALSE);
            return STATUS_PENDING;
        }
    }
    else if (index == 2) status = STATUS_ACCESS_DENIED;
    else if (index == 3) status = STATUS_SUCCESS; /* Deliberately missing relations. */
    else
    {
        IoSkipCurrentIrpStackLocation(irp);
        return IoCallDriver(port->lower, irp);
    }
    irp->IoStatus.Status = status;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    return status;
}

static NTSTATUS subscribe(FILE_OBJECT *file, struct listener *listener)
{
    listener->file = (ULONG_PTR)file;
    return IoRegisterPlugPlayNotification(EventCategoryTargetDeviceChange, 0, file, observer,
                                         target_changed, listener, &listener->cookie);
}

#define VERIFY(expr) do { if (!(expr)) { DbgPrint("target failed: %u %s\n", (unsigned int)__LINE__, #expr); goto done; } } while (0)
static NTSTATUS exercise_targets(FILE_OBJECT *file, FILE_OBJECT *second)
{
    /* Keep the input storage valid even if a delivery wait times out. */
    static union target_report report;
    TARGET_DEVICE_CUSTOM_NOTIFICATION *event = &report.info;
    UCHAR *payload = report.bytes + FIELD_OFFSET(TARGET_DEVICE_CUSTOM_NOTIFICATION, CustomDataBuffer);
    DEVICE_OBJECT *pdo = ports[1].lower;
    NTSTATUS result, status = STATUS_ASSERTION_FAILURE;
    BOOL accepted_with_completion = FALSE, accepted_third = FALSE;
    unsigned int i;

    result = subscribe(file, &live);
    if (relation_worker)
    {
        NTSTATUS wait_status = ZwWaitForSingleObject(relation_worker, FALSE, NULL);
        NTSTATUS close_status = ZwClose(relation_worker);
        relation_worker = NULL;
        VERIFY(!wait_status && !close_status);
    }
    if (result) { status = result; goto done; }
    VERIFY(live.cookie && relations == 1);
    VERIFY(subscribe(second, &once) == STATUS_ACCESS_DENIED && !once.cookie);
    VERIFY(subscribe(second, &once) == STATUS_INVALID_DEVICE_STATE && !once.cookie);
    VERIFY(!subscribe(second, &once) && once.cookie && relations == 4);
    VERIFY(IoRegisterPlugPlayNotification(EventCategoryTargetDeviceChange, 1, file, observer, target_changed,
                                          &live, &rejected_cookie) == STATUS_INVALID_PARAMETER && !rejected_cookie && relations == 4);
    event->Version = 1;
    event->Size = CUSTOM_SIZE;
    event->NameBufferOffset = -1;
    event->Event = complete;
    for (i = 0; i < 3; ++i)
    {
        event->Event.Data1 = complete.Data1 - i;
        VERIFY(IoReportTargetDeviceChange(pdo, event) == STATUS_INVALID_DEVICE_REQUEST);
        result = IoReportTargetDeviceChangeAsynchronous(pdo, event, report_done, &live);
        accepted_with_completion = NT_SUCCESS(result);
        VERIFY(result == STATUS_INVALID_DEVICE_REQUEST);
    }
    event->Event = custom;
    event->FileObject = file;
    VERIFY(IoReportTargetDeviceChange(pdo, event) == STATUS_INVALID_PARAMETER);
    result = IoReportTargetDeviceChangeAsynchronous(pdo, event, report_done, &live);
    accepted_with_completion = NT_SUCCESS(result);
    VERIFY(result == STATUS_INVALID_PARAMETER);
    event->FileObject = NULL;
    payload[0] = 1;
    payload[1] = 0x34;
    payload[2] = 0x99;
    VERIFY(!IoReportTargetDeviceChange(ports[0].lower, event) && !once.calls && !live.calls);
    VERIFY(!IoReportTargetDeviceChange(pdo, event) && !event->FileObject && once.calls == 1 && !once.cookie && live.calls == 1);
    payload[0] = 2;
    result = IoReportTargetDeviceChangeAsynchronous(pdo, event, report_done, &live);
    accepted_with_completion = NT_SUCCESS(result);
    VERIFY(accepted_with_completion);
    VERIFY(!wait_event(&entered) && !returns);
    VERIFY(!subscribe(second, &queued) && queued.cookie && relations == 5);
    payload[0] = 3;
    result = IoReportTargetDeviceChangeAsynchronous(pdo, event, NULL, NULL);
    accepted_third = NT_SUCCESS(result);
    VERIFY(accepted_third);
    /* The worker is still parked; poison every byte of the caller's record. */
    for (i = 0; i < sizeof(report.bytes); ++i) ((volatile UCHAR *)report.bytes)[i] = 0xa5;
    VERIFY(unsubscribe(&queued.cookie));
    status = STATUS_SUCCESS;
done:
    KeSetEvent(&release, IO_NO_INCREMENT, FALSE);
    if (accepted_with_completion && wait_event(&reported)) status = STATUS_ASSERTION_FAILURE;
    if (accepted_third && wait_event(&delivered)) status = STATUS_ASSERTION_FAILURE;
    cleanup_targets();
    if (!status && (returns != 1 || live.calls != 3 || queued.calls || ports[1].errors)) status = STATUS_ASSERTION_FAILURE;
    if (status)
    {
        DbgPrint("target exercise: %#lx calls %ld/%ld returns %ld errors %ld\n", status,
                 live.calls, queued.calls, returns, ports[1].errors);
        if (!unsubscribe(&live.cookie)) InterlockedIncrement(&ports[1].errors);
    }
    return status;
}

static BOOL visible(struct endpoint *port)
{
    WCHAR *names = NULL;
    BOOL result;
    if (IoGetDeviceInterfaces(&category, port->lower, 0, &names) || !names)
    {
        InterlockedIncrement(&port->errors);
        return FALSE;
    }
    result = !!*names;
    ExFreePool(names);
    return result;
}

static NTSTATUS NTAPI changed(void *data, void *context)
{
    DEVICE_INTERFACE_CHANGE_NOTIFICATION *info = data;
    struct endpoint *port = context;
    LONG seq;
    if (!info || !info->SymbolicLinkName)
    {
        InterlockedIncrement(&port->errors);
        return STATUS_INVALID_PARAMETER;
    }
    if (!RtlEqualUnicodeString(info->SymbolicLinkName, &port->link, TRUE)) return STATUS_SUCCESS;
    seq = InterlockedIncrement(&port->calls);
    if (!InterlockedCompareExchange(&port->completing, 0, 0) || port->fail || seq > 2 ||
        RtlCompareMemory(&info->Event, seq == 1 ? &arrival : &removal, sizeof(GUID)) != sizeof(GUID))
        InterlockedIncrement(&port->errors);
    KeSetEvent(&port->event, IO_NO_INCREMENT, FALSE);
    return STATUS_SUCCESS;
}

static void NTAPI complete_start(void *arg)
{
    IRP *irp = arg;
    DEVICE_OBJECT *fdo = IoGetCurrentIrpStackLocation(irp)->DeviceObject;
    struct endpoint *port = *(struct endpoint **)fdo->DeviceExtension;
    LARGE_INTEGER delay;
    delay.QuadPart = -500000;
    if (KeDelayExecutionThread(KernelMode, FALSE, &delay) || visible(port) ||
        InterlockedCompareExchange(&port->calls, 0, 0))
        InterlockedIncrement(&port->errors);
    irp->IoStatus.Status = port->fail ? STATUS_UNSUCCESSFUL : STATUS_SUCCESS;
    irp->IoStatus.Information = 0;
    InterlockedExchange(&port->completing, 1);
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    PsTerminateSystemThread(STATUS_SUCCESS);
}

static void NTAPI finish_surprise(void *arg)
{
    IRP *irp = arg;
    struct endpoint *port = &ports[1];

    if (wait_event(&surprise_ready) || !surprise_worker || surprise_thread == PsGetCurrentThreadId())
        InterlockedIncrement(&port->errors);
    report_removal(port, 5);
    if (live.calls != 3 || deferred) InterlockedIncrement(&port->errors);
    /* The lower driver can complete inline. Do not touch the IRP afterwards. */
    IoCopyCurrentIrpStackLocationToNext(irp);
    InterlockedExchange(&in_dispatch, 0);
    IoCallDriver(port->lower, irp);
    PsTerminateSystemThread(STATUS_SUCCESS);
}

static NTSTATUS NTAPI dispatch(DEVICE_OBJECT *device, IRP *irp)
{
    struct endpoint *port = *(struct endpoint **)device->DeviceExtension;
    IO_STACK_LOCATION *stack = IoGetCurrentIrpStackLocation(irp);
    OBJECT_ATTRIBUTES attr;
    NTSTATUS status;
    LARGE_INTEGER timeout;

    if (stack->MinorFunction == IRP_MN_QUERY_DEVICE_RELATIONS &&
        stack->Parameters.QueryDeviceRelations.Type == TargetDeviceRelation) return query_relation(port, irp);
    if (stack->MinorFunction == IRP_MN_SURPRISE_REMOVAL && !port->fail)
    {
        if (live.calls != 3 || !port->closed || !live.cookie) InterlockedIncrement(&port->errors);
        InterlockedIncrement(&surprise);
        report_removal(port, 4);
        surprise_thread = PsGetCurrentThreadId();
        InitializeObjectAttributes(&attr, NULL, OBJ_KERNEL_HANDLE, NULL, NULL);
        IoMarkIrpPending(irp);
        status = PsCreateSystemThread(&surprise_worker, SYNCHRONIZE, &attr, NULL, NULL, finish_surprise, irp);
        if (status)
        {
            InterlockedIncrement(&port->errors);
            InterlockedExchange(&in_dispatch, 0);
            irp->IoStatus.Status = status;
            IoCompleteRequest(irp, IO_NO_INCREMENT);
        }
        else KeSetEvent(&surprise_ready, IO_NO_INCREMENT, FALSE);
        return STATUS_PENDING;
    }
    if (stack->MinorFunction == IRP_MN_START_DEVICE)
    {
        /* Reject a missing event before pending the request: the old host
         * would otherwise wait forever for a completion it cannot observe. */
        if (!irp->UserEvent || IoSetDeviceInterfaceState(&port->link, TRUE) || visible(port) ||
            IoRegisterPlugPlayNotification(EventCategoryDeviceInterfaceChange,
                PNPNOTIFY_DEVICE_INTERFACE_INCLUDE_EXISTING_INTERFACES, &category,
                device->DriverObject, changed, port, &port->cookie) || !port->cookie)
            status = STATUS_ASSERTION_FAILURE;
        else
        {
            InitializeObjectAttributes(&attr, NULL, OBJ_KERNEL_HANDLE, NULL, NULL);
            IoMarkIrpPending(irp);
            status = PsCreateSystemThread(&port->worker, SYNCHRONIZE, &attr, NULL, NULL, complete_start, irp);
            if (!status) return STATUS_PENDING;
        }
        InterlockedIncrement(&port->errors);
        irp->IoStatus.Status = status;
        IoCompleteRequest(irp, IO_NO_INCREMENT);
        return status;
    }
    if (stack->MinorFunction == IRP_MN_REMOVE_DEVICE)
    {
        if (port->worker)
        {
            if (ZwWaitForSingleObject(port->worker, FALSE, NULL)) ++port->errors;
            ZwClose(port->worker);
        }
        else ++port->errors;
        if (visible(port) == port->fail) ++port->errors;
        if (!port->fail)
        {
            if (!surprise_worker || ZwWaitForSingleObject(surprise_worker, FALSE, NULL) || ZwClose(surprise_worker))
                ++port->errors;
            InterlockedIncrement(&removed);
            if (live.calls != 6 || live.cookie || surprise != 1 || deferred != 2 ||
                queued.calls || returns != 1 || relations != 5) ++port->errors;
            report_removal(port, 6);
            if (!unsubscribe(&live.cookie)) InterlockedIncrement(&port->errors);
            cleanup_targets();
            timeout.QuadPart = -30000000;
            if (KeWaitForSingleObject(&port->event, Executive, KernelMode, FALSE, &timeout) ||
                port->calls != 1 || IoSetDeviceInterfaceState(&port->link, FALSE) ||
                KeWaitForSingleObject(&port->event, Executive, KernelMode, FALSE, &timeout)) ++port->errors;
        }
        if (!port->cookie || IoUnregisterPlugPlayNotificationEx(port->cookie)) ++port->errors;
        if (port->calls != (port->fail ? 0 : 2)) ++port->errors;
        RtlFreeUnicodeString(&port->link);
        IoSkipCurrentIrpStackLocation(irp);
        status = IoCallDriver(port->lower, irp);
        IoDetachDevice(port->lower);
        IoDeleteDevice(device);
        if (!port->fail) InterlockedExchange(&in_dispatch, 0);
        return status;
    }
    IoSkipCurrentIrpStackLocation(irp);
    return IoCallDriver(port->lower, irp);
}

/* Keep three handles open together. Check each file again after the pump
 * has handled other names, including a fourth CREATE rejected by the driver. */
static const WCHAR *const tails[] = {L"", L"\\Branch", L"\\MiXeD\\\x03a9", L"\\Refused"};
static struct open_file
{
    FILE_OBJECT *file;
    BOOL cleaned, closed;
} opened[3];
static unsigned int creates;

static NTSTATUS NTAPI file_dispatch(DEVICE_OBJECT *device, IRP *irp)
{
    struct endpoint *port = *(struct endpoint **)device->DeviceExtension;
    IO_STACK_LOCATION *stack = IoGetCurrentIrpStackLocation(irp);
    FILE_OBJECT *file = stack->FileObject;
    NTSTATUS status = STATUS_ASSERTION_FAILURE;
    UNICODE_STRING expected;
    unsigned int i;

    if (port->fail || !file || file != irp->Tail.Overlay.OriginalFileObject) goto done;
    if (stack->MajorFunction == IRP_MJ_DEVICE_CONTROL)
    {
        if (stack->Parameters.DeviceIoControl.IoControlCode == SUBSCRIBE && file == opened[1].file &&
            opened[2].file && !live.cookie && !relations)
        {
            PETHREAD caller = get_thread();
            HANDLE tid = PsGetCurrentThreadId();
            status = exercise_targets(file, opened[2].file);
            if (!caller || caller != irp->Tail.Overlay.Thread || get_thread() != caller || PsGetCurrentThreadId() != tid || device->CurrentIrp != irp)
                status = STATUS_ASSERTION_FAILURE;
        }
        goto done;
    }
    if (stack->MajorFunction == IRP_MJ_CREATE)
    {
        if ((i = creates++) >= ARRAYSIZE(tails)) goto done;
    }
    else
    {
        for (i = 0; i < ARRAYSIZE(opened); ++i) if (file == opened[i].file) break;
        if (i == ARRAYSIZE(opened)) goto done;
    }
    RtlInitUnicodeString(&expected, tails[i]);
    if (file->FileName.Length != expected.Length || file->FileName.MaximumLength < expected.Length ||
        (expected.Length && (!file->FileName.Buffer || !RtlEqualUnicodeString(&file->FileName, &expected, FALSE))))
        goto done;
    if (i == ARRAYSIZE(opened)) status = STATUS_ACCESS_DENIED;
    else if (stack->MajorFunction == IRP_MJ_CREATE)
    {
        opened[i].file = file;
        status = STATUS_SUCCESS;
    }
    else if (stack->MajorFunction == IRP_MJ_CLEANUP && !opened[i].cleaned)
    {
        opened[i].cleaned = TRUE;
        status = STATUS_SUCCESS;
    }
    else if (stack->MajorFunction == IRP_MJ_CLOSE && opened[i].cleaned && !opened[i].closed)
    {
        opened[i].closed = TRUE;
        if (i == 1) port->closed = TRUE;
        status = STATUS_SUCCESS;
    }
done:
    if (status == STATUS_ASSERTION_FAILURE) InterlockedIncrement(&port->errors);
    irp->IoStatus.Status = status;
    irp->IoStatus.Information = !status && stack->MajorFunction == IRP_MJ_CREATE ? FILE_OPENED : 0;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    return status;
}

static NTSTATUS NTAPI attach(DRIVER_OBJECT *driver, DEVICE_OBJECT *pdo)
{
    UNICODE_STRING reference = RTL_CONSTANT_STRING(L"Branch");
    struct endpoint *port;
    DEVICE_OBJECT *fdo;
    NTSTATUS status;
    if (added >= 2) return STATUS_ASSERTION_FAILURE;
    port = &ports[added++];
    port->fail = added == 1;
    KeInitializeEvent(&port->event, SynchronizationEvent, FALSE);
    if ((status = IoRegisterDeviceInterface(pdo, &category, &reference, &port->link))) return status;
    if ((status = IoCreateDevice(driver, sizeof(port), NULL, FILE_DEVICE_UNKNOWN, 0, FALSE, &fdo)))
    {
        RtlFreeUnicodeString(&port->link);
        return status;
    }
    *(struct endpoint **)fdo->DeviceExtension = port;
    port->lower = IoAttachDeviceToDeviceStack(fdo, pdo);
    if (!port->lower)
    {
        IoDeleteDevice(fdo);
        RtlFreeUnicodeString(&port->link);
        return STATUS_NO_SUCH_DEVICE;
    }
    fdo->Flags &= ~DO_DEVICE_INITIALIZING;
    return STATUS_SUCCESS;
}

static void NTAPI unload(DRIVER_OBJECT *driver)
{
#if defined(__MINGW32__) && defined(__x86_64__)
    UNICODE_STRING marker = RTL_CONSTANT_STRING(L"\\??\\C:\\OrchardStart64.done");
#elif defined(_WIN64)
    UNICODE_STRING marker = RTL_CONSTANT_STRING(L"\\??\\C:\\OrchardStart.done");
#else
    UNICODE_STRING marker = RTL_CONSTANT_STRING(L"\\??\\C:\\OrchardStart32.done");
#endif
    OBJECT_ATTRIBUTES attr;
    IO_STATUS_BLOCK io;
    HANDLE file;
    unsigned int i;

    for (i = 0; i < ARRAYSIZE(tap_workers); ++i)
        if (!tap_workers[i] || ZwWaitForSingleObject(tap_workers[i], FALSE, NULL) || ZwClose(tap_workers[i]))
            ++tap_errors;
    IoDeleteDevice(tap);
    IoDeleteDriver(observer);
    if (tap_calls == 6 && !tap_errors && removed == 1 && live.calls == 6 && !live.cookie && deferred == 2 && !in_dispatch &&
        added == 2 && !driver->DeviceObject && !ports[0].errors && !ports[1].errors &&
        !ports[0].calls && ports[1].calls == 2 && creates == ARRAYSIZE(tails) &&
        opened[0].closed && opened[1].closed && opened[2].closed)
    {
        InitializeObjectAttributes(&attr, &marker, OBJ_KERNEL_HANDLE | OBJ_CASE_INSENSITIVE, NULL, NULL);
        if (!ZwCreateFile(&file, GENERIC_WRITE | SYNCHRONIZE, &attr, &io, NULL, FILE_ATTRIBUTE_NORMAL,
                          0, FILE_CREATE, FILE_NON_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT, NULL, 0))
            ZwClose(file);
    }
    else DbgPrint("pending start: failed added %u errors %ld/%ld calls %ld/%ld\n", added,
                  ports[0].errors, ports[1].errors, ports[0].calls, ports[1].calls);
}

NTSTATUS NTAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *registry)
{
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"\\Driver\\OrchardListener");
    UNICODE_STRING routine = RTL_CONSTANT_STRING(L"KeGetCurrentIrql");
    UNICODE_STRING thread = RTL_CONSTANT_STRING(L"PsGetCurrentThread");
    NTSTATUS status;
    (void)registry;
    if (!(get_irql = (void *)MmGetSystemRoutineAddress(&routine))) return STATUS_PROCEDURE_NOT_FOUND;
    if (!(get_thread = (void *)MmGetSystemRoutineAddress(&thread))) return STATUS_PROCEDURE_NOT_FOUND;
    KeInitializeEvent(&tap_closed, NotificationEvent, FALSE);
    KeInitializeEvent(&surprise_ready, NotificationEvent, FALSE);
    KeInitializeEvent(&entered, NotificationEvent, FALSE);
    KeInitializeEvent(&release, NotificationEvent, FALSE);
    KeInitializeEvent(&reported, NotificationEvent, FALSE);
    KeInitializeEvent(&delivered, NotificationEvent, FALSE);
    KeInitializeEvent(&relation_ready, NotificationEvent, FALSE);
    if ((status = IoCreateDriver(&name, observe))) return status;
    driver->MajorFunction[IRP_MJ_DEVICE_CONTROL] = file_dispatch;
    driver->DriverExtension->AddDevice = attach;
    driver->MajorFunction[IRP_MJ_PNP] = dispatch;
    driver->MajorFunction[IRP_MJ_CREATE] = file_dispatch;
    driver->MajorFunction[IRP_MJ_CLEANUP] = file_dispatch;
    driver->MajorFunction[IRP_MJ_CLOSE] = file_dispatch;
    driver->DriverUnload = unload;
    return STATUS_SUCCESS;
}

#else
static const GUID setup_class = {0x4d36e97e,0xe325,0x11ce,{0xbf,0xc1,0x08,0x00,0x2b,0xe1,0x03,0x18}};
static const WCHAR service[] = L"OrchardStart";
static WCHAR ids[][32] = {L"ROOT\\OrchardStart\\0001", L"ROOT\\OrchardStart\\0002"};
#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "start node failed: %d %lu\n", __LINE__, GetLastError()); goto done; } } while (0)
static HANDLE open_path(const WCHAR *name)
{
    return CreateFileW(name, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_EXISTING, 0, NULL);
}

static BOOL check_opens(const WCHAR *name)
{
    HANDLE root = INVALID_HANDLE_VALUE, branch = INVALID_HANDLE_VALUE, mixed = INVALID_HANDLE_VALUE, refused;
    WCHAR path[528], *tail;
    DWORD bytes;
    int len = lstrlenW(name);
    BOOL ok = FALSE;

    CHECK(len > 7 && len < 512 && !lstrcmpiW(name + len - 7, L"\\Branch"));
    lstrcpyW(path, name);
    tail = path + len - 7;
    *tail = 0;
    CHECK((root = open_path(path)) != INVALID_HANDLE_VALUE);
    CHECK((branch = open_path(name)) != INVALID_HANDLE_VALUE);
    lstrcpyW(tail, L"\\MiXeD\\\x03a9");
    CHECK((mixed = open_path(path)) != INVALID_HANDLE_VALUE);
    lstrcpyW(tail, L"\\Refused");
    refused = open_path(path);
    if (refused != INVALID_HANDLE_VALUE) CloseHandle(refused);
    CHECK(refused == INVALID_HANDLE_VALUE && GetLastError() == ERROR_ACCESS_DENIED);
    CHECK(DeviceIoControl(branch, SUBSCRIBE, NULL, 0, NULL, 0, &bytes, NULL) && !bytes);
    ok = TRUE;
done:
    if (branch != INVALID_HANDLE_VALUE && !CloseHandle(branch)) ok = FALSE;
    if (root != INVALID_HANDLE_VALUE && !CloseHandle(root)) ok = FALSE;
    if (mixed != INVALID_HANDLE_VALUE && !CloseHandle(mixed)) ok = FALSE;
    return ok;
}

int main(int argc, char **argv)
{
    WCHAR names[512];
    SP_DEVINFO_DATA node = {0};
    HDEVINFO set;
    unsigned int i;
    int result = 1;
    BOOL add = argc == 2 && !strcmp(argv[1], "add");
    if (!add && (argc != 2 || strcmp(argv[1], "remove"))) return 1;
    set = SetupDiCreateDeviceInfoList(&setup_class, NULL);
    if (set == INVALID_HANDLE_VALUE) return 1;
    node.cbSize = sizeof(node);
    if (!add)
    {
        CHECK(!CM_Get_Device_Interface_ListW(&category, NULL, names, 512, CM_GET_DEVICE_INTERFACE_LIST_PRESENT));
        CHECK(*names && !names[lstrlenW(names) + 1]);
        CHECK(check_opens(names));
    }
    for (i = 0; i < 2; ++i)
    {
        if (add)
        {
            CHECK(SetupDiCreateDeviceInfoW(set, ids[i], &setup_class, NULL, NULL, 0, &node));
            CHECK(SetupDiRegisterDeviceInfo(set, &node, 0, NULL, NULL, NULL));
            CHECK(SetupDiSetDeviceRegistryPropertyW(set, &node, SPDRP_SERVICE, (BYTE *)service, sizeof(service)));
        }
        else
        {
            CHECK(SetupDiOpenDeviceInfoW(set, ids[i], NULL, 0, &node));
            CHECK(SetupDiRemoveDevice(set, &node));
        }
    }
    if (!add)
    {
        HANDLE file = open_path(names);
        if (file != INVALID_HANDLE_VALUE) CloseHandle(file);
        CHECK(file == INVALID_HANDLE_VALUE && (GetLastError() == ERROR_FILE_NOT_FOUND || GetLastError() == ERROR_PATH_NOT_FOUND));
        puts("interface file names: passed");
    }
    result = 0;
done:
    if (!SetupDiDestroyDeviceInfoList(set)) return 1;
    return result;
}
#endif

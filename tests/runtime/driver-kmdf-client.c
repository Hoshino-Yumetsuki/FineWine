/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Non-PnP client of the public KMDF 1.15 inline DDIs. The loader
 * glue lives here so the probe does not need the WDK entry library.
 */
#include <stdarg.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <winternl.h>
#if defined(KMDF_SOAK) || defined(KMDF_REQUEST_TIMEOUT)
#include <winioctl.h>
#include "driver-kmdf-timer.h"
#endif
#include <ddk/ntddk.h>
#include <sdkddkver.h>
#include <driverspecs.h>
#include <wine/wdf.h>

/* Use the public DDI headers directly rather than pulling in unrelated
 * WDK device headers through wdf.h. */
#include <wdftypes.h>
#include <wdfglobals.h>
#include <wdffuncenum.h>
#define WdfFunctions WdfFunctions_01015
typedef VOID (*WDFFUNC)(VOID);
const WDFFUNC *WdfFunctions;
PWDF_DRIVER_GLOBALS WdfDriverGlobals;
#include <wdfobject.h>
#include <wdfdriver.h>
/* SAL annotations not provided by Wine's older headers. */
#ifndef _Strict_type_match_
#define _Strict_type_match_
#endif
#ifndef _Pre_writable_byte_size_
#define _Pre_writable_byte_size_(size)
#endif
#ifndef _Outptr_opt_result_bytebuffer_
#define _Outptr_opt_result_bytebuffer_(size)
#endif
#include <wdfmemory.h>
#include <wdfcontrol.h>
#include <wdftimer.h>
#if defined(KMDF_QUEUE) || defined(KMDF_REQUEST_TIMEOUT)
#ifndef _Outptr_result_bytebuffer_maybenull_
#define _Outptr_result_bytebuffer_maybenull_(size)
#endif
#include <wdfrequest.h>
#ifdef KMDF_REQUEST_TIMEOUT
#include <wdfiotarget.h>
#else
#include <wdfio.h>
#endif
#endif

NTSTATUS WINAPI WdfVersionBind(DRIVER_OBJECT *, UNICODE_STRING *, WDF_BIND_INFO *, void **);
NTSTATUS WINAPI WdfVersionUnbind(UNICODE_STRING *, WDF_BIND_INFO *, void *);

C_ASSERT(WdfFunctionTableNumEntries == 444);

static void *table;
static WDF_BIND_INFO binding = {sizeof(binding), L"KmdfLibrary", {1,15,0}, WdfFunctionTableNumEntries, &table, NULL};
static UNICODE_STRING registry_path;
static PDRIVER_UNLOAD framework_unload;
static WDFDRIVER wdf_driver;
static BOOLEAN callback_ran;
static WDFTIMER test_timer;
static WDFDEVICE control;
static LONG timer_count;
#ifdef KMDF_SOAK
static BOOLEAN control_cleaned;
static LONG timer_state, timer_errors;
#ifdef KMDF_QUEUE
static WDFQUEUE clock_queue;
static LONG dispatched;
static BOOLEAN queue_cleaned;
#endif
#else
static KEVENT timer_done;
#endif

static NTSTATUS write_marker(const WCHAR *name, const char *data, ULONG length)
{
    UNICODE_STRING path;
    OBJECT_ATTRIBUTES attr;
    IO_STATUS_BLOCK io;
    NTSTATUS status;
    HANDLE file;

    RtlInitUnicodeString(&path, name);
    InitializeObjectAttributes(&attr, &path, OBJ_KERNEL_HANDLE | OBJ_CASE_INSENSITIVE, NULL, NULL);
    status = ZwCreateFile(&file, FILE_WRITE_DATA | SYNCHRONIZE, &attr, &io, NULL, FILE_ATTRIBUTE_NORMAL,
                          0, FILE_CREATE, FILE_NON_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT, NULL, 0);
    if (status) return status;
    status = ZwWriteFile(file, NULL, NULL, NULL, &io, (void *)data, length, NULL, NULL);
    ZwClose(file);
    return !status && io.Information != length ? STATUS_UNSUCCESSFUL : status;
}

#ifdef KMDF_NAMED_TARGET
#if !defined(KMDF_REQUEST_TIMEOUT) || !defined(KMDF_REQUEST_SEND) || defined(KMDF_SOAK)
#error Named targets require the send, timeout and cancel probes without soak mode
#endif
static WDFIOTARGET named_target;
static LONG named_calls, named_closed;

static void named_removed(WDFIOTARGET target)
{
    NTSTATUS status = STATUS_ASSERTION_FAILURE;
    if (InterlockedIncrement(&named_calls) == 1 && target == named_target)
    {
        WdfIoTargetClose(target);
        if (WdfIoTargetGetState(target) == WdfIoTargetClosed)
            status = write_marker(L"\\??\\C:\\FineWineKmdfClient.removed", "closed", 6);
    }
    if (!status) InterlockedExchange(&named_closed, 1);
    DbgPrint("kmdf-client: named remove complete %#lx x%ld\n", status, named_calls);
}

static NTSTATUS open_named_target(void)
{
    static const GUID category = {0x50e38730,0xbdad,0x44d1,{0x94,0x90,0xd7,0x42,0xa5,0xa0,0x02,0x4c}};
    UNICODE_STRING name, suffix = RTL_CONSTANT_STRING(L"\\Pear");
    WDF_IO_TARGET_OPEN_PARAMS params;
    DEVICE_OBJECT *pdo, *fdo;
    FILE_OBJECT *file;
    WCHAR *names = NULL;
    NTSTATUS status;

    if ((status = IoGetDeviceInterfaces(&category, NULL, 0, &names))) return status;
    if (!names) return STATUS_INVALID_DEVICE_STATE;
    RtlInitUnicodeString(&name, names);
    if (!name.Length || names[name.Length / sizeof(WCHAR) + 1]) status = STATUS_NO_SUCH_DEVICE;
    else status = WdfIoTargetCreate(control, WDF_NO_OBJECT_ATTRIBUTES, &named_target);
    if (!status)
    {
        WDF_IO_TARGET_OPEN_PARAMS_INIT_OPEN_BY_NAME(&params, &name, GENERIC_READ);
        params.ShareAccess = FILE_SHARE_READ;
        params.EvtIoTargetRemoveComplete = named_removed;
        status = WdfIoTargetOpen(named_target, &params);
        DbgPrint("kmdf-client: named open %#lx\n", status);
        if (!status)
        {
            file = WdfIoTargetWdmGetTargetFileObject(named_target);
            pdo = WdfIoTargetWdmGetTargetPhysicalDevice(named_target);
            fdo = WdfIoTargetWdmGetTargetDeviceObject(named_target);
            if (WdfIoTargetGetState(named_target) != WdfIoTargetStarted || !file || !pdo || !fdo || fdo == pdo ||
                !WdfIoTargetWdmGetTargetFileHandle(named_target) || !file->FileName.Buffer ||
                file->FileName.MaximumLength < suffix.Length || !RtlEqualUnicodeString(&file->FileName, &suffix, FALSE) ||
                file->DeviceObject != pdo || IoGetRelatedDeviceObject(file) != fdo || named_calls)
                status = STATUS_ASSERTION_FAILURE;
            else status = write_marker(L"\\??\\C:\\FineWineKmdfClient.named", "opened", 6);
            if (status) WdfIoTargetClose(named_target);
        }
        if (status) WdfObjectDelete(named_target);
    }
    ExFreePool(names);
    return status;
}
#endif

static void evt_unload(WDFDRIVER driver)
{
    callback_ran = driver == wdf_driver;
}

static NTSTATUS unbind(void)
{
    NTSTATUS status = WdfVersionUnbind(&registry_path, &binding, WdfDriverGlobals);

    RtlFreeUnicodeString(&registry_path);
    return !status && binding.Module ? STATUS_ASSERTION_FAILURE : status;
}

static void WINAPI driver_unload(DRIVER_OBJECT *driver)
{
    NTSTATUS status;
#ifdef KMDF_NAMED_TARGET
    /* Fail a missing notification even when explicit cleanup succeeds. */
    BOOLEAN closed = WdfIoTargetGetState(named_target) == WdfIoTargetClosed;
    if (!closed) WdfIoTargetClose(named_target);
    WdfObjectDelete(named_target);
    WdfObjectDelete(control);
#endif
#ifdef KMDF_SOAK
    /* Stop before handing the driver back to KMDF, even if the observer failed. */
    BOOLEAN drained = InterlockedCompareExchange(&timer_state, 0, 0) == ORCHARD_DRAINED;
    if (!drained) WdfTimerStop(test_timer, TRUE);
    WdfObjectDelete(test_timer);
    WdfObjectDelete(control);
#endif

    /* The framework disposes of the WDF driver and calls EvtDriverUnload
     * while its client globals and table are still bound. */
    framework_unload(driver);
    status = unbind();
#ifdef KMDF_NAMED_TARGET
    if (!status && (!closed || named_calls != 1 || !named_closed)) status = STATUS_ASSERTION_FAILURE;
#endif
#ifdef KMDF_SOAK
    if (!status && (!drained || !control_cleaned || timer_errors)) status = STATUS_ASSERTION_FAILURE;
#ifdef KMDF_QUEUE
    if (!status && (!queue_cleaned || !dispatched)) status = STATUS_ASSERTION_FAILURE;
#endif
#endif
    if (!status && callback_ran)
        status = write_marker(L"\\??\\C:\\FineWineKmdfClient.unbound", "unbound", sizeof("unbound") - 1);
    if (status || !callback_ran)
        DbgPrint("kmdf-client: unload callback %u, cleanup status %#lx\n", callback_ran, status);
}

static NTSTATUS exercise_memory(void)
{
    WDFMEMORY memory;
    char result[sizeof("KMDF 1.15 memory") - 1];
    char *buffer;
    size_t length;
    NTSTATUS status;

    status = WdfMemoryCreate(WDF_NO_OBJECT_ATTRIBUTES, NonPagedPool, 0x746d644b, sizeof(result) + 1,
                            &memory, (void **)&buffer);
    if (status) return status;
    if (WdfMemoryGetBuffer(memory, &length) != buffer || length != sizeof(result) + 1)
        status = STATUS_ASSERTION_FAILURE;
    else
    {
        memcpy(buffer + 1, "KMDF 1.15 memory", sizeof(result));
        status = WdfMemoryCopyToBuffer(memory, 1, result, sizeof(result));
        if (!status && memcmp(result, "KMDF 1.15 memory", sizeof(result))) status = STATUS_ASSERTION_FAILURE;
    }
    WdfObjectDelete(memory);
    if (status) return status;
    return write_marker(L"\\??\\C:\\FineWineKmdfClient.memory", result, sizeof(result));
}

/* Signatures from public 1.15 wdfdevice.h. Including that entire header
 * requires unrelated WDK PnP types. Use its public indices, not literals. */
typedef NTSTATUS (WDFAPI *assign_name_fn)(PWDF_DRIVER_GLOBALS, PWDFDEVICE_INIT, const UNICODE_STRING *);
typedef NTSTATUS (WDFAPI *create_device_fn)(PWDF_DRIVER_GLOBALS, PWDFDEVICE_INIT *, PWDF_OBJECT_ATTRIBUTES, WDFDEVICE *);
typedef void (WDFAPI *free_init_fn)(PWDF_DRIVER_GLOBALS, PWDFDEVICE_INIT);

static void evt_timer(WDFTIMER timer)
{
    if (timer == test_timer && WdfTimerGetParentObject(timer) == (WDFOBJECT)control)
        InterlockedIncrement(&timer_count);
#ifdef KMDF_SOAK
    else InterlockedIncrement(&timer_errors);
#else
    KeSetEvent(&timer_done, IO_NO_INCREMENT, FALSE);
#endif
}

#if defined(KMDF_SOAK) || defined(KMDF_REQUEST_TIMEOUT)
typedef NTSTATUS (*preprocess_callback)(WDFDEVICE, PIRP);
typedef NTSTATUS (WDFAPI *assign_preprocess_fn)(PWDF_DRIVER_GLOBALS, PWDFDEVICE_INIT, preprocess_callback,
                                                UCHAR, PUCHAR, ULONG);
#endif

#if defined(KMDF_QUEUE) || defined(KMDF_REQUEST_TIMEOUT)
static DEVICE_OBJECT *control_device(void)
{
    typedef DEVICE_OBJECT *(WDFAPI *get_device_fn)(PWDF_DRIVER_GLOBALS, WDFDEVICE);
    get_device_fn get_device = (get_device_fn)WdfFunctions[WdfDeviceWdmGetDeviceObjectTableIndex];
    return get_device(WdfDriverGlobals, control);
}
#endif

#ifdef KMDF_SOAK
typedef NTSTATUS (WDFAPI *create_link_fn)(PWDF_DRIVER_GLOBALS, WDFDEVICE, PCUNICODE_STRING);

static void evt_control_cleanup(WDFOBJECT object)
{
    control_cleaned = object == (WDFOBJECT)control;
}

/* Only the observer issues requests. Keep blocking work out of the timer DPC. */
static NTSTATUS sample_timer(WDFDEVICE device, ULONG code, struct orchard_sample *out, size_t size)
{
    if (device != control || KeGetCurrentIrql() != PASSIVE_LEVEL) return STATUS_INVALID_DEVICE_STATE;
    if (code != IOCTL_ORCHARD_QUERY && code != IOCTL_ORCHARD_DRAIN) return STATUS_INVALID_DEVICE_REQUEST;
    if (!out || size < sizeof(*out)) return STATUS_BUFFER_TOO_SMALL;
    if (code == IOCTL_ORCHARD_DRAIN &&
        InterlockedCompareExchange(&timer_state, ORCHARD_DRAINING, ORCHARD_TICKING) == ORCHARD_TICKING)
    {
        WdfTimerStop(test_timer, TRUE);
        InterlockedExchange(&timer_state, ORCHARD_DRAINED);
    }
    out->state = InterlockedCompareExchange(&timer_state, 0, 0);
    out->ticks = InterlockedCompareExchange(&timer_count, 0, 0);
    return STATUS_SUCCESS;
}

#ifdef KMDF_QUEUE
/* Read the underlying device after queue creation and again during I/O.
 * Only the framework should finish initializing this control device. */
static BOOL check_initializing(BOOL expected)
{
    DEVICE_OBJECT *device = control_device();

    return device && !!(device->Flags & DO_DEVICE_INITIALIZING) == expected;
}

static void evt_queue_cleanup(WDFOBJECT object)
{
    queue_cleaned = object == (WDFOBJECT)clock_queue;
}

static void evt_clock_request(WDFQUEUE queue, WDFREQUEST request, size_t out_len, size_t in_len, ULONG code)
{
    WDF_REQUEST_PARAMETERS params;
    struct orchard_reply *out;
    ULONG *input, cookie, sequence = InterlockedIncrement(&dispatched);
    size_t size;
    NTSTATUS status = STATUS_ASSERTION_FAILURE;

    WDF_REQUEST_PARAMETERS_INIT(&params);
    WdfRequestGetParameters(request, &params);
    if (queue != clock_queue || WdfRequestGetIoQueue(request) != queue || WdfIoQueueGetDevice(queue) != control ||
        !check_initializing(FALSE) || WdfRequestGetRequestorMode(request) != UserMode ||
        params.Type != WdfRequestTypeDeviceControl ||
        params.Parameters.DeviceIoControl.IoControlCode != code || params.Parameters.DeviceIoControl.InputBufferLength != in_len ||
        params.Parameters.DeviceIoControl.OutputBufferLength != out_len)
        goto done;

    status = WdfRequestRetrieveInputBuffer(request, sizeof(*input), (void **)&input, &size);
    if (status) goto done;
    if (!input || size != in_len || size < sizeof(*input))
    {
        status = STATUS_ASSERTION_FAILURE;
        goto done;
    }
    cookie = *input; /* METHOD_BUFFERED aliases the input and output buffers. */
    status = WdfRequestRetrieveOutputBuffer(request, sizeof(*out), (void **)&out, &size);
    if (status) goto done;
    if ((void *)out != input || size != out_len || size < sizeof(*out))
    {
        status = STATUS_ASSERTION_FAILURE;
        goto done;
    }
    status = sample_timer(control, code, &out->sample, sizeof(out->sample));
    if (!status)
    {
        out->cookie = cookie;
        out->sequence = sequence;
    }
done:
    WdfRequestCompleteWithInformation(request, status, status ? 0 : sizeof(*out));
}

static NTSTATUS create_queue(void)
{
    WDF_IO_QUEUE_CONFIG config;
    WDF_OBJECT_ATTRIBUTES attributes;

    WDF_IO_QUEUE_CONFIG_INIT_DEFAULT_QUEUE(&config, WdfIoQueueDispatchSequential);
    config.PowerManaged = WdfFalse;
    config.EvtIoDeviceControl = evt_clock_request;
    WDF_OBJECT_ATTRIBUTES_INIT(&attributes);
    attributes.ExecutionLevel = WdfExecutionLevelPassive; /* DRAIN waits for the timer. */
    attributes.EvtCleanupCallback = evt_queue_cleanup;
    return WdfIoQueueCreate(control, &config, &attributes, &clock_queue);
}
#else
static NTSTATUS preprocess_clock(WDFDEVICE device, PIRP irp)
{
    const IO_STACK_LOCATION *stack = IoGetCurrentIrpStackLocation(irp);
    NTSTATUS status = sample_timer(device, stack->Parameters.DeviceIoControl.IoControlCode,
                                   irp->AssociatedIrp.SystemBuffer, stack->Parameters.DeviceIoControl.OutputBufferLength);

    irp->IoStatus.Information = status ? 0 : sizeof(struct orchard_sample);
    irp->IoStatus.Status = status;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    return status;
}
#endif
#endif

#ifdef KMDF_REQUEST_TIMEOUT
/* Only the running-target request may reach the device. */
#define IOCTL_ORCHARD_PING CTL_CODE(FILE_DEVICE_UNKNOWN, 0x802, METHOD_BUFFERED, FILE_READ_ACCESS)
#ifdef KMDF_REQUEST_SEND
static const BOOL send_started = TRUE;
#else
static const BOOL send_started = FALSE;
#endif
static LONG unexpected_io, delivered;
static NTSTATUS preprocess_request(WDFDEVICE device, PIRP irp)
{
    IO_STACK_LOCATION *stack = IoGetCurrentIrpStackLocation(irp);
    NTSTATUS status = STATUS_INVALID_DEVICE_REQUEST;

    if (send_started && device == control && stack->Parameters.DeviceIoControl.IoControlCode == IOCTL_ORCHARD_PING &&
        !stack->Parameters.DeviceIoControl.InputBufferLength && !stack->Parameters.DeviceIoControl.OutputBufferLength)
    {
        InterlockedIncrement(&delivered);
        status = STATUS_SUCCESS;
    }
    else InterlockedIncrement(&unexpected_io);
    irp->IoStatus.Status = status;
    irp->IoStatus.Information = 0;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    return status;
}

struct request_probe
{
    WDFREQUEST request;
    KEVENT done;
    LONG calls;
    NTSTATUS result;
};
static struct request_probe timed, cancelled, started;
static WDFIOTARGET request_target;

static void request_complete(WDFREQUEST request, WDFIOTARGET target, WDF_REQUEST_COMPLETION_PARAMS *params,
                             WDFCONTEXT context)
{
    struct request_probe *probe = context;

    if (probe != &timed && probe != &cancelled && probe != &started) return;
    InterlockedIncrement(&probe->calls);
    probe->result = STATUS_ASSERTION_FAILURE;
    if (request == probe->request && target == request_target && params && params->Size == sizeof(*params) &&
        params->Type == WdfRequestTypeDeviceControl &&
        params->Parameters.Ioctl.IoControlCode == (probe == &started ? IOCTL_ORCHARD_PING : IOCTL_ORCHARD_QUERY) &&
        !params->IoStatus.Information && !params->Parameters.Ioctl.Output.Length &&
        params->IoStatus.Status == WdfRequestGetStatus(request))
        probe->result = params->IoStatus.Status;
    KeSetEvent(&probe->done, IO_NO_INCREMENT, FALSE);
}

static NTSTATUS send_probe(struct request_probe *probe, LONGLONG due)
{
    WDF_REQUEST_SEND_OPTIONS options;
    ULONG code = probe == &started ? IOCTL_ORCHARD_PING : IOCTL_ORCHARD_QUERY;
    NTSTATUS status;

    KeInitializeEvent(&probe->done, NotificationEvent, FALSE);
    status = WdfRequestCreate(WDF_NO_OBJECT_ATTRIBUTES, request_target, &probe->request);
    if (status) return status;
    if (probe == &cancelled && (status = WdfRequestAllocateTimer(probe->request))) return status;
    status = WdfIoTargetFormatRequestForIoctl(request_target, probe->request, code, NULL, NULL, NULL, NULL);
    if (status) return status;
    WdfRequestSetCompletionRoutine(probe->request, request_complete, probe);
    WDF_REQUEST_SEND_OPTIONS_INIT(&options, 0);
    WDF_REQUEST_SEND_OPTIONS_SET_TIMEOUT(&options, due);
    if (WdfRequestSend(probe->request, request_target, &options)) return STATUS_SUCCESS;
    status = WdfRequestGetStatus(probe->request);
    return status ? status : STATUS_ASSERTION_FAILURE;
}

static NTSTATUS exercise_requests(void)
{
    WDF_IO_TARGET_OPEN_PARAMS open;
    DEVICE_OBJECT *device = control_device();
    LARGE_INTEGER wait;
    NTSTATUS status;

    if (!device || (device->Flags & DO_DEVICE_INITIALIZING)) return STATUS_INVALID_DEVICE_STATE;
    status = WdfIoTargetCreate(control, WDF_NO_OBJECT_ATTRIBUTES, &request_target);
    if (status) return status;
    WDF_IO_TARGET_OPEN_PARAMS_INIT_EXISTING_DEVICE(&open, device);
    status = WdfIoTargetOpen(request_target, &open);
    if (status) goto done;
    if (WdfIoTargetGetState(request_target) != WdfIoTargetStarted) status = STATUS_INVALID_DEVICE_STATE;
    if (!status && send_started)
    {
        /* The control completes this request inline. Its timer must be retired
         * before the two queued probes use the same target. */
        status = send_probe(&started, -150000000); /* 15 s */
        wait.QuadPart = -50000000;
        if (!status) status = KeWaitForSingleObject(&started.done, Executive, KernelMode, FALSE, &wait);
        if (!status && (started.calls != 1 || started.result || delivered != 1 ||
                        WdfIoTargetGetState(request_target) != WdfIoTargetStarted)) status = STATUS_ASSERTION_FAILURE;
    }
    WdfIoTargetStop(request_target, WdfIoTargetWaitForSentIoToComplete);
    if (WdfIoTargetGetState(request_target) != WdfIoTargetStopped) status = STATUS_INVALID_DEVICE_STATE;
    if (!status) status = send_probe(&cancelled, -300000000); /* 30 s, preallocated */
    if (!status) status = send_probe(&timed, -2000000); /* 200 ms, allocated on send */
    if (!status && !WdfRequestCancelSentRequest(cancelled.request)) status = STATUS_ASSERTION_FAILURE;
    wait.QuadPart = -50000000;
    if (!status) status = KeWaitForSingleObject(&cancelled.done, Executive, KernelMode, FALSE, &wait);
    if (!status) status = KeWaitForSingleObject(&timed.done, Executive, KernelMode, FALSE, &wait);
    if (!status && WdfIoTargetGetState(request_target) != WdfIoTargetStopped) status = STATUS_INVALID_DEVICE_STATE;

    /* Also unwind partial submissions. The requests have the default driver
     * parent, so target rundown precedes release of both request handles. */
    WdfIoTargetPurge(request_target, WdfIoTargetPurgeIoAndWait);
    KeFlushQueuedDpcs();
    WdfIoTargetClose(request_target);
done:
    WdfObjectDelete(request_target);
    if (started.request) WdfObjectDelete(started.request);
    if (cancelled.request) WdfObjectDelete(cancelled.request);
    if (timed.request) WdfObjectDelete(timed.request);
    if (send_started) DbgPrint("kmdf-client: started %#lx x%ld, delivered %ld\n", started.result, started.calls, delivered);
    DbgPrint("kmdf-client: requests %#lx, timed %#lx x%ld, cancelled %#lx x%ld, dispatches %ld\n", status,
             timed.result, timed.calls, cancelled.result, cancelled.calls, unexpected_io);
    if (status) return NT_SUCCESS(status) ? STATUS_ASSERTION_FAILURE : status;
    if (delivered != send_started || started.calls != send_started || started.result ||
        unexpected_io || timed.calls != 1 || timed.result != STATUS_IO_TIMEOUT ||
        cancelled.calls != 1 || cancelled.result != STATUS_CANCELLED) return STATUS_ASSERTION_FAILURE;
    if (send_started)
        return write_marker(L"\\??\\C:\\FineWineKmdfClient.requests", "send timeout cancel", sizeof("send timeout cancel") - 1);
    return write_marker(L"\\??\\C:\\FineWineKmdfClient.requests", "timeout cancel", sizeof("timeout cancel") - 1);
}
#endif

static NTSTATUS exercise_timer(void)
{
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"\\Device\\OrchardClock");
#ifdef KMDF_SOAK
    UNICODE_STRING link = RTL_CONSTANT_STRING(L"\\DosDevices\\OrchardClock");
    UNICODE_STRING acl = RTL_CONSTANT_STRING(L"D:P(A;;GA;;;SY)(A;;GRGW;;;BA)");
#else
    UNICODE_STRING acl = RTL_CONSTANT_STRING(L"D:P(A;;GA;;;SY)");
    LARGE_INTEGER timeout;
#endif
    WDF_OBJECT_ATTRIBUTES attributes;
    WDF_TIMER_CONFIG config;
    PWDFDEVICE_INIT init;
    NTSTATUS status;

    /* A WDFDRIVER alone is not a valid timer parent. */
    init = WdfControlDeviceInitAllocate(wdf_driver, &acl);
    if (!init) return STATUS_INSUFFICIENT_RESOURCES;
    status = ((assign_name_fn)WdfFunctions[WdfDeviceInitAssignNameTableIndex])(WdfDriverGlobals, init, &name);
    WDF_OBJECT_ATTRIBUTES_INIT(&attributes);
#ifdef KMDF_SOAK
#ifndef KMDF_QUEUE
    if (!status) status = ((assign_preprocess_fn)WdfFunctions[WdfDeviceInitAssignWdmIrpPreprocessCallbackTableIndex])(
        WdfDriverGlobals, init, preprocess_clock, IRP_MJ_DEVICE_CONTROL, NULL, 0);
#endif
    attributes.EvtCleanupCallback = evt_control_cleanup;
#elif defined(KMDF_REQUEST_TIMEOUT)
    if (!status) status = ((assign_preprocess_fn)WdfFunctions[WdfDeviceInitAssignWdmIrpPreprocessCallbackTableIndex])(
        WdfDriverGlobals, init, preprocess_request, IRP_MJ_DEVICE_CONTROL, NULL, 0);
#endif
    if (!status) status = ((create_device_fn)WdfFunctions[WdfDeviceCreateTableIndex])(
        WdfDriverGlobals, &init, &attributes, &control);
    if (init) ((free_init_fn)WdfFunctions[WdfDeviceInitFreeTableIndex])(WdfDriverGlobals, init);
    if (status) return status;
    WDF_OBJECT_ATTRIBUTES_INIT(&attributes);
    attributes.ParentObject = control;
    timer_count = 0;
#ifdef KMDF_SOAK
    status = ((create_link_fn)WdfFunctions[WdfDeviceCreateSymbolicLinkTableIndex])(WdfDriverGlobals, control, &link);
#ifdef KMDF_QUEUE
    if (!status) status = create_queue();
    if (!status && !check_initializing(TRUE)) status = STATUS_ASSERTION_FAILURE;
#endif
    WDF_TIMER_CONFIG_INIT_PERIODIC(&config, evt_timer, 250);
    timer_state = ORCHARD_TICKING;
    timer_errors = 0;
    control_cleaned = FALSE;
#else
    WDF_TIMER_CONFIG_INIT(&config, evt_timer);
    KeInitializeEvent(&timer_done, NotificationEvent, FALSE);
#endif
    config.AutomaticSerialization = FALSE;
    if (!status) status = WdfTimerCreate(&config, &attributes, &test_timer);
    if (!status)
    {
#ifdef KMDF_SOAK
        /* Only publish the control device after the timer is usable. */
        if (!WdfTimerStart(test_timer, -2500000))
        {
            WdfControlFinishInitializing(control);
            return STATUS_SUCCESS;
        }
        WdfTimerStop(test_timer, TRUE);
        status = STATUS_ASSERTION_FAILURE;
#else
        WdfControlFinishInitializing(control);
        /* Replace a pending one-minute deadline with a 10 ms one-shot. */
        timeout.QuadPart = -50000000;
        if (WdfTimerStart(test_timer, -600000000) || !WdfTimerStart(test_timer, -100000))
            status = STATUS_ASSERTION_FAILURE;
        else status = KeWaitForSingleObject(&timer_done, Executive, KernelMode, FALSE, &timeout);
        if (WdfTimerStop(test_timer, TRUE) || timer_count != 1) status = STATUS_ASSERTION_FAILURE;
#endif
        WdfObjectDelete(test_timer);
    }
#ifdef KMDF_REQUEST_TIMEOUT
    if (!status) status = exercise_requests();
#endif
#ifndef KMDF_NAMED_TARGET
    WdfObjectDelete(control);
#endif
#ifndef KMDF_SOAK
    if (!status) status = write_marker(L"\\??\\C:\\FineWineKmdfClient.timer", "timer", 5);
#endif
#ifdef KMDF_NAMED_TARGET
    /* A live remote target needs its control device through node removal. */
    if (!status) status = open_named_target();
    if (status) WdfObjectDelete(control);
#endif
    return status;
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *path)
{
    WDF_DRIVER_CONFIG config;
    void *globals = NULL;
    NTSTATUS status, cleanup;

    if ((status = RtlDuplicateUnicodeString(0, path, &registry_path))) return status;
    status = WdfVersionBind(driver, path, &binding, &globals);
    if (status)
    {
        RtlFreeUnicodeString(&registry_path);
        if ((status == STATUS_OBJECT_NAME_NOT_FOUND || status == STATUS_OBJECT_PATH_NOT_FOUND) &&
            !globals && !binding.Module && !table)
            write_marker(L"\\??\\C:\\FineWineKmdfClient.unmapped", "unmapped", sizeof("unmapped") - 1);
        return status;
    }

    WdfDriverGlobals = globals;
    WdfFunctions = table;
    if (!binding.Module || !WdfDriverGlobals || !WdfFunctions)
    {
        unbind();
        return STATUS_ASSERTION_FAILURE;
    }
    callback_ran = FALSE;
    WDF_DRIVER_CONFIG_INIT(&config, WDF_NO_EVENT_CALLBACK);
    config.DriverInitFlags = WdfDriverInitNonPnpDriver;
    config.EvtDriverUnload = evt_unload;
    status = WdfDriverCreate(driver, path, WDF_NO_OBJECT_ATTRIBUTES, &config, &wdf_driver);
    if (!status)
    {
        framework_unload = driver->DriverUnload;
        if (!framework_unload || !wdf_driver || WdfGetDriver() != wdf_driver ||
            WdfDriverWdmGetDriverObject(wdf_driver) != driver)
            status = STATUS_ASSERTION_FAILURE;
        else
            status = exercise_memory();
        if (!status) status = exercise_timer();
        if (!status)
        {
            driver->DriverUnload = driver_unload;
            return STATUS_SUCCESS;
        }
        if (framework_unload) framework_unload(driver);
    }
    cleanup = unbind();
    DbgPrint("kmdf-client: DriverEntry status %#lx, cleanup status %#lx\n", status, cleanup);
    return status;
}

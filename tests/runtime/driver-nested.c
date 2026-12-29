/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Install the same image under a controller and a child service. Loading
 * the child through ZwLoadDriver lets both entries share the event gates.
 * A second SCM control would instead be serialized by the host mutex.
 */
#include <stdarg.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <windef.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntddk.h>

#define CHILD L"FineWineNestedChild"
#define CHILD_KEY L"\\Registry\\Machine\\System\\CurrentControlSet\\Services\\" CHILD

static KEVENT entered, resume;
static NTSTATUS worker_status;
static LONG starts, stops;
static BOOL fail_init, gate_unload;
static DRIVER_OBJECT *child;
static DEVICE_OBJECT *owner;

static NTSTATUS pause_callback(void)
{
    LARGE_INTEGER timeout;
    timeout.QuadPart = -50000000;
    KeSetEvent(&entered, IO_NO_INCREMENT, FALSE);
    return KeWaitForSingleObject(&resume, Executive, KernelMode, FALSE, &timeout);
}

static void WINAPI unload_child(DRIVER_OBJECT *driver)
{
    if (child != driver || (gate_unload && pause_callback())) stops = -100;
    if (owner) IoDeleteDevice(owner);
    owner = NULL;
    ++stops;
    child = NULL;
}

static void WINAPI unload_controller(DRIVER_OBJECT *driver)
{
    (void)driver;
}

static void NTAPI load_worker(void *arg)
{
    UNICODE_STRING *path = arg;
    worker_status = gate_unload ? ZwUnloadDriver(path) : ZwLoadDriver(path);
    PsTerminateSystemThread(STATUS_SUCCESS);
}

static BOOL race(UNICODE_STRING *path, BOOL unloading)
{
    NTSTATUS status, load = STATUS_UNSUCCESSFUL, unload = STATUS_UNSUCCESSFUL, lookup = STATUS_UNSUCCESSFUL;
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"\\Driver\\" CHILD);
    void *object = NULL;
    LARGE_INTEGER timeout;
    OBJECT_ATTRIBUTES attr;
    HANDLE worker;

    gate_unload = unloading;
    worker_status = STATUS_PENDING;
    KeInitializeEvent(&entered, NotificationEvent, FALSE);
    KeInitializeEvent(&resume, NotificationEvent, FALSE);
    InitializeObjectAttributes(&attr, NULL, OBJ_KERNEL_HANDLE, NULL, NULL);
    if (PsCreateSystemThread(&worker, SYNCHRONIZE, &attr, NULL, NULL, load_worker, path)) return FALSE;
    timeout.QuadPart = -50000000;
    status = KeWaitForSingleObject(&entered, Executive, KernelMode, FALSE, &timeout);
    if (!status)
    {
        lookup = ObReferenceObjectByName(&name, OBJ_CASE_INSENSITIVE, NULL, 0, NULL, KernelMode, NULL, &object);
        if (!lookup && object) ObDereferenceObject(object);
        load = ZwLoadDriver(path);
        unload = ZwUnloadDriver(path);
    }
    KeSetEvent(&resume, IO_NO_INCREMENT, FALSE);
    if (ZwWaitForSingleObject(worker, FALSE, NULL)) status = STATUS_UNSUCCESSFUL;
    ZwClose(worker);
    gate_unload = FALSE;
    if (status || worker_status || load != STATUS_DEVICE_BUSY || unload != STATUS_DEVICE_BUSY ||
        lookup != (unloading ? STATUS_DELETE_PENDING : STATUS_DEVICE_BUSY) || object)
    {
        DbgPrint("driver-nested: unloading %d, wait %#lx, worker %#lx, reload %#lx, stop %#lx, lookup %#lx\n",
                 unloading, status, worker_status, load, unload, lookup);
        return FALSE;
    }
    return TRUE;
}

/* The child has finished starting. Its only remaining unload guard during
 * these sends should be the extended completion, not an open file. */
static NTSTATUS WINAPI pend_ioctl(DEVICE_OBJECT *device, IRP *irp)
{
    IoMarkIrpPending(irp);
    return STATUS_PENDING;
}

struct completion_probe
{
    UNICODE_STRING *path;
    NTSTATUS unload;
    unsigned int calls;
    BOOL valid;
};

static NTSTATUS WINAPI complete_child(DEVICE_OBJECT *device, IRP *irp, void *context)
{
    struct completion_probe *probe = context;

    ++probe->calls;
    probe->valid = !device && irp->PendingReturned && !irp->IoStatus.Status;
    probe->unload = ZwUnloadDriver(probe->path);
    IoFreeIrp(irp);
    return STATUS_MORE_PROCESSING_REQUIRED;
}

static BOOL check_completion(UNICODE_STRING *path, DEVICE_OBJECT *lower, BOOL invoke)
{
    struct completion_probe probe = {.path = path};
    NTSTATUS status, pending;
    IO_STATUS_BLOCK io = {.Status = STATUS_PENDING};
    KEVENT event;
    IRP *irp;

    /* Only the invoked callback takes ownership of the allocation. Use an
     * I/O manager request with a status block for the filtered case. */
    KeInitializeEvent(&event, NotificationEvent, FALSE);
    if (invoke)
    {
        if (!(irp = IoAllocateIrp(1, FALSE))) return FALSE;
        IoGetNextIrpStackLocation(irp)->MajorFunction = IRP_MJ_DEVICE_CONTROL;
    }
    else if (!(irp = IoBuildDeviceIoControlRequest(0, lower, NULL, 0, NULL, 0, FALSE, &event, &io)))
        return FALSE;
    status = IoSetCompletionRoutineEx(owner, irp, complete_child, &probe, invoke, TRUE, TRUE);
    if (status)
    {
        if (invoke) IoFreeIrp(irp);
        else
        {
            irp->IoStatus.Status = status;
            IoCompleteRequest(irp, IO_NO_INCREMENT);
        }
        return FALSE;
    }
    status = IoCallDriver(lower, irp);
    if (status != STATUS_PENDING) return FALSE;
    pending = ZwUnloadDriver(path);
    irp->IoStatus.Status = STATUS_SUCCESS;
    irp->IoStatus.Information = 0;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    if (pending != STATUS_DEVICE_BUSY || !child || !owner || stops) return FALSE;
    if (invoke) return probe.calls == 1 && probe.valid && probe.unload == STATUS_DEVICE_BUSY;
    return !probe.calls && KeReadStateEvent(&event) && !io.Status && !io.Information;
}

static NTSTATUS WINAPI unexpected_change(void *data, void *context)
{
    (void)data;
    InterlockedIncrement((LONG *)context);
    return STATUS_SUCCESS;
}

/* An idle subscription alone must keep the child's code mapped. */
static BOOL check_subscription(UNICODE_STRING *path)
{
    GUID class = {0x18e771f2,0xfbc9,0x4857,{0x9e,0x52,0x53,0xa2,0x3c,0x32,0xbf,0x15}};
    NTSTATUS status;
    static void *cookie;
    static LONG calls;

    if (IoRegisterPlugPlayNotification(EventCategoryDeviceInterfaceChange, 0, &class, child,
                                       unexpected_change, &calls, &cookie) || !cookie) return FALSE;
    status = ZwUnloadDriver(path);
    if (IoUnregisterPlugPlayNotificationEx(cookie)) return FALSE;
    cookie = NULL;
    return status == STATUS_DEVICE_BUSY && child && !stops && !calls;
}

static BOOL check_owner(DRIVER_OBJECT *controller, UNICODE_STRING *path)
{
    DEVICE_OBJECT *lower;
    BOOL ok;

    controller->MajorFunction[IRP_MJ_DEVICE_CONTROL] = pend_ioctl;
    if (IoCreateDevice(controller, 0, NULL, FILE_DEVICE_UNKNOWN, 0, FALSE, &lower)) return FALSE;
    lower->Flags &= ~DO_DEVICE_INITIALIZING;
    if (IoCreateDevice(child, 0, NULL, FILE_DEVICE_UNKNOWN, 0, FALSE, &owner))
    {
        IoDeleteDevice(lower);
        return FALSE;
    }
    owner->Flags &= ~DO_DEVICE_INITIALIZING;
    ok = check_completion(path, lower, TRUE) && check_completion(path, lower, FALSE);
    IoDeleteDevice(lower);
    return ok;
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *registry)
{
    UNICODE_STRING path, name;
    DRIVER_OBJECT *object;
    NTSTATUS status;
    BOOL ok;

    RtlInitUnicodeString(&path, CHILD_KEY);
    RtlInitUnicodeString(&name, L"\\Driver\\" CHILD);
    if (RtlEqualUnicodeString(registry, &path, TRUE))
    {
        ++starts;
        if (fail_init) return STATUS_NOT_IMPLEMENTED;
        /* Root PnP startup can recursively request this driver on its own
         * thread. It must see exactly the object held by this callback. */
        status = ObReferenceObjectByName(&name, OBJ_CASE_INSENSITIVE, NULL, 0, NULL, KernelMode, NULL, (void **)&object);
        if (status || !object) return STATUS_ASSERTION_FAILURE;
        ok = object == driver;
        ObDereferenceObject(object);
        if (!ok || ZwLoadDriver(&path) != STATUS_IMAGE_ALREADY_LOADED) return STATUS_ASSERTION_FAILURE;
        driver->DriverUnload = unload_child;
        if (pause_callback()) return STATUS_ASSERTION_FAILURE;
        child = driver;
        return STATUS_SUCCESS;
    }

    driver->DriverUnload = unload_controller;
    fail_init = TRUE;
    status = ZwLoadDriver(&path);
    fail_init = FALSE;
    if (status != STATUS_NOT_IMPLEMENTED || starts != 1) return STATUS_ASSERTION_FAILURE;
    ok = race(&path, FALSE) && starts == 2 && !stops && child && child != driver &&
         ZwLoadDriver(&path) == STATUS_IMAGE_ALREADY_LOADED;
    if (ok)
    {
        status = ObReferenceObjectByName(&name, OBJ_CASE_INSENSITIVE, NULL, 0, NULL, KernelMode, NULL, (void **)&object);
        ok = !status && object == child;
        if (!status) ObDereferenceObject(object);
    }
    if (ok) ok = check_subscription(&path);
    if (ok) ok = check_owner(driver, &path);
    if (ok) ok = race(&path, TRUE) && starts == 2 && stops == 1 && !child &&
                 ZwUnloadDriver(&path) == STATUS_OBJECT_NAME_NOT_FOUND;
    if (child) ZwUnloadDriver(&path);
    return ok ? STATUS_SUCCESS : STATUS_ASSERTION_FAILURE;
}

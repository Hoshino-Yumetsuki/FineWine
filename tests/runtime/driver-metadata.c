/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Request metadata in a private driver host. No actual power transition,
 * ETW session, or WMI registration is involved.
 */
#ifdef __MINGW32__
#include <ntifs.h>
#else
#include <stdarg.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <windef.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntddk.h>
#endif
#include <evntprov.h>

#define CHECK(expr) do { if (!(expr)) { \
    DbgPrint("metadata failed: line %u: %s\n", (unsigned int)__LINE__, #expr); \
    goto done; \
} } while (0)

/* Older MinGW import libraries lack the Windows 8 activity routines. */
#ifdef __MINGW32__
static NTSTATUS (NTAPI *get_activity)(IRP *, GUID *);
static NTSTATUS (NTAPI *set_activity)(IRP *, const GUID *);
#else
#define get_activity IoGetActivityIdIrp
#define set_activity IoSetActivityIdIrp
#endif

static const GUID first = {0x63f2071f, 0xa57f, 0x4455, {0x83, 0x31, 0x17, 0x32, 0x19, 0x41, 0x5d, 0xf0}};
static const GUID second = {0xe9398180, 0x418f, 0x468d, {0x94, 0xfa, 0x32, 0x84, 0x1c, 0xb1, 0x22, 0xe9}};
static const GUID zero;

static BOOLEAN same(const GUID *a, const GUID *b)
{
    return RtlCompareMemory(a, b, sizeof(*a)) == sizeof(*a);
}

struct request
{
    IRP *irp;
    DEVICE_OBJECT *device;
    ULONG provider;
    BOOLEAN worker_ok, retained, completed;
};

static void NTAPI worker(void *arg)
{
    struct request *test = arg;
    GUID old = second, id;

    if (!EtwActivityIdControl(EVENT_ACTIVITY_CTRL_GET_SET_ID, &old))
    {
        test->worker_ok = !same(&first, &old) && !EtwActivityIdControl(EVENT_ACTIVITY_CTRL_GET_ID, &id) &&
                          same(&second, &id) && set_activity(test->irp, NULL) == STATUS_NOT_SUPPORTED &&
                          !get_activity(test->irp, &id) && same(&first, &id) && !PoGetSystemWake(test->irp) &&
                          IoWMIDeviceObjectToProviderId(test->device) == test->provider;
        if (EtwActivityIdControl(EVENT_ACTIVITY_CTRL_SET_ID, &old)) test->worker_ok = FALSE;
    }
    PsTerminateSystemThread(STATUS_SUCCESS);
}

static NTSTATUS NTAPI dispatch(DEVICE_OBJECT *device, IRP *irp)
{
    (void)device;
    if (IoGetCurrentIrpStackLocation(irp)->MajorFunction == IRP_MJ_DEVICE_CONTROL)
    {
        irp->IoStatus.Status = STATUS_SUCCESS;
        irp->IoStatus.Information = 0;
        IoCompleteRequest(irp, IO_NO_INCREMENT);
        return STATUS_SUCCESS;
    }
    IoMarkIrpPending(irp);
    return STATUS_PENDING;
}

static NTSTATUS NTAPI complete(DEVICE_OBJECT *device, IRP *irp, void *context)
{
    struct request *test = context;
    GUID id;

    test->retained = TRUE;
    test->completed = !device && irp == test->irp && irp->PendingReturned && PoGetSystemWake(irp) &&
                      !get_activity(irp, &id) && same(&second, &id);
    return STATUS_MORE_PROCESSING_REQUIRED;
}

static BOOLEAN check_requests(DEVICE_OBJECT *device)
{
    struct request test = {0};
    IO_STATUS_BLOCK iosb;
    OBJECT_ATTRIBUTES attr;
    IRP *other = NULL, *irp = NULL, *built;
    GUID id, saved, generated;
    BOOLEAN ok = FALSE;
    ULONG flags;
    HANDLE thread;
    KEVENT event;
    unsigned int i;
    struct { IRP irp; IO_STACK_LOCATION stack; ULONG guard; } local;

    if (EtwActivityIdControl(EVENT_ACTIVITY_CTRL_GET_ID, &saved)) return FALSE;
    test.device = device;
    test.provider = IoWMIDeviceObjectToProviderId(device);
    KeInitializeEvent(&event, NotificationEvent, FALSE);
    test.irp = built = IoBuildDeviceIoControlRequest(0, device, NULL, 0, NULL, 0, FALSE, &event, &iosb);
    other = IoAllocateIrp(9, FALSE);
    CHECK(built && other && get_activity(built, &id) == STATUS_NOT_FOUND && !PoGetSystemWake(built));
    local.guard = 0xcab005e;
    IoInitializeIrp(&local.irp, sizeof(IRP) + sizeof(IO_STACK_LOCATION), 1);
    CHECK(get_activity(&local.irp, &id) == STATUS_NOT_FOUND && !PoGetSystemWake(&local.irp));
    CHECK(local.guard == 0xcab005e);
    id = zero;
    CHECK(!EtwActivityIdControl(EVENT_ACTIVITY_CTRL_SET_ID, &id));
    CHECK(set_activity(built, NULL) == STATUS_NOT_SUPPORTED && get_activity(built, &id) == STATUS_NOT_FOUND);
    id = first;
    CHECK(!EtwActivityIdControl(EVENT_ACTIVITY_CTRL_SET_ID, &id) && same(&id, &first));
    CHECK(EtwActivityIdControl(~0u, &id) == STATUS_INVALID_PARAMETER && same(&id, &first));
    CHECK(!EtwActivityIdControl(EVENT_ACTIVITY_CTRL_CREATE_ID, &generated) && !same(&generated, &zero));
    CHECK(!set_activity(built, NULL) && !get_activity(built, &id) && same(&id, &first));
    CHECK(set_activity(other, NULL) == STATUS_NOT_SUPPORTED && get_activity(other, &id) == STATUS_NOT_FOUND);

    InitializeObjectAttributes(&attr, NULL, OBJ_KERNEL_HANDLE, NULL, NULL);
    CHECK(!PsCreateSystemThread(&thread, SYNCHRONIZE, &attr, NULL, NULL, worker, &test));
    CHECK(!ZwWaitForSingleObject(thread, FALSE, NULL));
    CHECK(!ZwClose(thread) && test.worker_ok);
    CHECK(!EtwActivityIdControl(EVENT_ACTIVITY_CTRL_CREATE_SET_ID, &id) && same(&id, &first));
    CHECK(!EtwActivityIdControl(EVENT_ACTIVITY_CTRL_GET_ID, &id) && !same(&id, &zero) &&
          !same(&id, &first) && !same(&id, &generated));
    generated = id;
    CHECK(!get_activity(built, &id) && same(&id, &first));
    CHECK(!set_activity(other, &zero) && !get_activity(other, &id) && same(&id, &zero));
    IoReuseIrp(other, STATUS_CANCELLED);
    CHECK(get_activity(other, &id) == STATUS_NOT_FOUND && other->IoStatus.Status == STATUS_CANCELLED);

    /* A freed address must never donate either annotation to a later IRP. */
    for (i = 0; i < 64; ++i)
    {
        CHECK((irp = IoAllocateIrp(1, FALSE)) != NULL);
        CHECK(get_activity(irp, &id) == STATUS_NOT_FOUND && !PoGetSystemWake(irp));
        CHECK(!set_activity(irp, &first));
        PoSetSystemWake(irp);
        CHECK(PoGetSystemWake(irp));
        IoFreeIrp(irp);
        irp = NULL;
    }

    /* Retain our own power request across unwind. The I/O manager owns built. */
    test.irp = irp = IoAllocateIrp(1, FALSE);
    CHECK(irp && !PoGetSystemWake(irp));
    irp->IoStatus.Status = STATUS_NOT_SUPPORTED;
    irp->Tail.Overlay.DriverContext[0] = &test;
    id = second;
    CHECK(!set_activity(irp, &id));
    id = zero;
    CHECK(!get_activity(irp, &id) && same(&id, &second));
    IoGetNextIrpStackLocation(irp)->MajorFunction = IRP_MJ_POWER;
    IoGetNextIrpStackLocation(irp)->MinorFunction = IRP_MN_WAIT_WAKE;
    IoSetCompletionRoutine(irp, complete, &test, TRUE, TRUE, TRUE);
    CHECK(PoCallDriver(device, irp) == STATUS_PENDING);
    flags = irp->Flags;
    PoSetSystemWake(irp);
    PoSetSystemWake(irp);
    CHECK(PoGetSystemWake(irp) && !PoGetSystemWake(other) && irp->Flags == flags);
    CHECK(irp->IoStatus.Status == STATUS_NOT_SUPPORTED && !set_activity(other, &generated));
    irp->IoStatus.Status = STATUS_SUCCESS;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    if (!test.retained) irp = NULL;
    CHECK(test.completed && PoGetSystemWake(irp) && irp->Tail.Overlay.DriverContext[0] == &test);
    IoReuseIrp(irp, STATUS_NOT_SUPPORTED);
    CHECK(!PoGetSystemWake(irp) && get_activity(irp, &id) == STATUS_NOT_FOUND);
    CHECK(!get_activity(other, &id) && same(&id, &generated));
    ok = TRUE;
done:
    if (irp) IoFreeIrp(irp);
    if (other) IoFreeIrp(other);
    if (built && (IoCallDriver(device, built) != STATUS_SUCCESS || iosb.Status != STATUS_SUCCESS)) ok = FALSE;
    if (EtwActivityIdControl(EVENT_ACTIVITY_CTRL_SET_ID, &saved) ||
        EtwActivityIdControl(EVENT_ACTIVITY_CTRL_GET_ID, &id) || !same(&saved, &id)) return FALSE;
    return ok;
}

static void NTAPI unload(DRIVER_OBJECT *driver)
{
    (void)driver;
}

NTSTATUS NTAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *path)
{
    DEVICE_OBJECT *a = NULL, *b = NULL;
    NTSTATUS status = STATUS_ASSERTION_FAILURE;
    ULONG one, two;
    (void)path;
#ifdef __MINGW32__
    UNICODE_STRING get = RTL_CONSTANT_STRING(L"IoGetActivityIdIrp"), set = RTL_CONSTANT_STRING(L"IoSetActivityIdIrp");
    get_activity = MmGetSystemRoutineAddress(&get);
    set_activity = MmGetSystemRoutineAddress(&set);
    if (!get_activity || !set_activity) return STATUS_PROCEDURE_NOT_FOUND;
#endif
    driver->DriverUnload = unload;
    driver->MajorFunction[IRP_MJ_POWER] = dispatch;
    driver->MajorFunction[IRP_MJ_DEVICE_CONTROL] = dispatch;
    CHECK(!IoCreateDevice(driver, 0, NULL, FILE_DEVICE_UNKNOWN, 0, FALSE, &a));
    CHECK(!IoCreateDevice(driver, 0, NULL, FILE_DEVICE_UNKNOWN, 0, FALSE, &b));
    a->Flags &= ~DO_DEVICE_INITIALIZING;
    b->Flags &= ~DO_DEVICE_INITIALIZING;
    one = IoWMIDeviceObjectToProviderId(a);
    two = IoWMIDeviceObjectToProviderId(b);
    CHECK(one && two && one != two && one == IoWMIDeviceObjectToProviderId(a));
#ifndef _WIN64
    CHECK(one == (ULONG_PTR)a && two == (ULONG_PTR)b);
#endif
    IoDeleteDevice(a);
    a = NULL;
    CHECK(two == IoWMIDeviceObjectToProviderId(b));
    CHECK(check_requests(b));
    DbgPrint("metadata probe: passed\n");
    status = STATUS_SUCCESS;
done:
    if (b) IoDeleteDevice(b);
    if (a) IoDeleteDevice(a);
    return status;
}

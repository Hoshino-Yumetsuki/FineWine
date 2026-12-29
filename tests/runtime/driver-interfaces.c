/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Exercise interface enumeration and notifications in a private host with two fictional PDOs.
 */
#ifdef __MINGW32__
#include <ntifs.h>
NTSTATUS NTAPI IoCreateDriver(UNICODE_STRING *, PDRIVER_INITIALIZE);
#else
#include <stdarg.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <windef.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntddk.h>
#endif

#ifndef DEVICE_INTERFACE_INCLUDE_NONACTIVE
#define DEVICE_INTERFACE_INCLUDE_NONACTIVE 1
#endif

static const GUID orchard = {0x5291dc53,0x8ca2,0x434e,{0xa4,0xdf,0x84,0x03,0xb5,0xfa,0x86,0x13}};
static const GUID unused = {0x468cd11a,0xd516,0x4bb3,{0xb1,0x96,0x68,0x23,0x74,0xbe,0x95,0x22}};
static DEVICE_OBJECT *devices[2];
static UNICODE_STRING links[3];

static NTSTATUS NTAPI query_id(DEVICE_OBJECT *device, IRP *irp)
{
    static const WCHAR hardware[] = L"ROOT\\OrchardBus";
    static const WCHAR instances[][5] = {L"0001", L"0002"};
    IO_STACK_LOCATION *stack = IoGetCurrentIrpStackLocation(irp);
    NTSTATUS status = STATUS_NOT_SUPPORTED;
    const WCHAR *value = NULL;
    SIZE_T bytes = 0;
    void *copy = NULL;

    if (stack->MinorFunction == IRP_MN_QUERY_ID)
    {
        if (stack->Parameters.QueryId.IdType == BusQueryDeviceID)
        {
            value = hardware;
            bytes = sizeof(hardware);
        }
        else if (stack->Parameters.QueryId.IdType == BusQueryInstanceID)
        {
            value = instances[device == devices[1]];
            bytes = sizeof(instances[0]);
        }
    }
    if (value)
    {
        if ((copy = ExAllocatePool(PagedPool, bytes)))
        {
            RtlCopyMemory(copy, value, bytes);
            status = STATUS_SUCCESS;
        }
        else status = STATUS_INSUFFICIENT_RESOURCES;
    }
    irp->IoStatus.Information = (ULONG_PTR)copy;
    irp->IoStatus.Status = status;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    return status;
}

/* Ignore enumeration order, but reject duplicates and extra or missing paths. */
static BOOLEAN matches(DEVICE_OBJECT *pdo, ULONG flags, unsigned int mask)
{
    WCHAR *list = NULL, *path;
    NTSTATUS status = IoGetDeviceInterfaces(&orchard, pdo, flags, &list);
    unsigned int i;
    BOOLEAN ok = FALSE;

    if (status || !list) return FALSE;
    for (path = list; *path; path += links[i].Length / sizeof(*path) + 1)
    {
        UNICODE_STRING name;
        RtlInitUnicodeString(&name, path);
        for (i = 0; i < 3; ++i)
            if ((mask & (1u << i)) && RtlEqualUnicodeString(&links[i], &name, TRUE)) break;
        if (i == 3) goto done;
        mask &= ~(1u << i);
    }
    ok = !mask;
done:
    ExFreePool(list);
    return ok;
}

static void NTAPI unload(DRIVER_OBJECT *driver)
{
    (void)driver;
}

#define CHECK(expr) do { if (!(expr)) { \
    DbgPrint("interfaces failed: line %u: %s\n", (unsigned int)__LINE__, #expr); \
    goto done; \
} } while (0)

static const GUID arrival = {0xcb3a4004,0x46f0,0x11d0,{0xb0,0x8f,0,0x60,0x97,0x13,5,0x3f}};
static const GUID removal = {0xcb3a4005,0x46f0,0x11d0,{0xb0,0x8f,0,0x60,0x97,0x13,5,0x3f}};
/* PRESENT reads the registry. Independently query the real NT alias while
 * each reference is the only active one, and after the last is withdrawn. */
static NTSTATUS (NTAPI *open_link)(HANDLE *, ACCESS_MASK, OBJECT_ATTRIBUTES *);
static NTSTATUS (NTAPI *query_link)(HANDLE, UNICODE_STRING *, ULONG *);

static BOOLEAN check_link(BOOLEAN present)
{
    UNICODE_STRING expected = RTL_CONSTANT_STRING(L"\\Device\\OrchardEast");
    WCHAR buffer[64];
    UNICODE_STRING target = {0, sizeof(buffer), buffer};
    OBJECT_ATTRIBUTES attr;
    NTSTATUS status;
    HANDLE handle;

    InitializeObjectAttributes(&attr, &links[0], OBJ_KERNEL_HANDLE | OBJ_CASE_INSENSITIVE, NULL, NULL);
    status = open_link(&handle, SYMBOLIC_LINK_QUERY, &attr);
    if (status) return !present && status == STATUS_OBJECT_NAME_NOT_FOUND;
    status = query_link(handle, &target, NULL);
    if (ZwClose(handle)) return FALSE;
    return present && !status && RtlEqualUnicodeString(&target, &expected, TRUE);
}

static NTSTATUS (NTAPI *unregister_ex)(void *);
static KIRQL (NTAPI *current_irql)(void);

struct listener
{
    void *cookie;
    KEVENT ready;
    unsigned int count, errors, sequence;
    BOOLEAN cancel, hold;
};

static struct listener replay, live, other, once, held, queued, failed;
static KEVENT release, started, returned;
static NTSTATUS canceled;

static NTSTATUS wait_event(KEVENT *event, ULONG ms)
{
    LARGE_INTEGER timeout;
    timeout.QuadPart = -(LONGLONG)ms * 10000;
    return KeWaitForSingleObject(event, Executive, KernelMode, FALSE, &timeout);
}

static NTSTATUS NTAPI changed(void *data, void *context)
{
    DEVICE_INTERFACE_CHANGE_NOTIFICATION *info = data;
    struct listener *listener = context;
    unsigned int i, code = 0;

    if (current_irql() == PASSIVE_LEVEL && info && info->Version == 1 && info->Size == sizeof(*info) &&
        RtlCompareMemory(&info->InterfaceClassGuid, &orchard, sizeof(GUID)) == sizeof(GUID) &&
        info->SymbolicLinkName && info->SymbolicLinkName->Buffer)
    {
        for (i = 0; i < 2; ++i)
            if (RtlEqualUnicodeString(info->SymbolicLinkName, &links[i], TRUE)) break;
        if (i < 2)
        {
            if (RtlCompareMemory(&info->Event, &arrival, sizeof(GUID)) == sizeof(GUID)) code = i + 1;
            if (RtlCompareMemory(&info->Event, &removal, sizeof(GUID)) == sizeof(GUID)) code = i + 3;
        }
    }
    if (!code || listener == &other) ++listener->errors;
    listener->sequence = (listener->sequence << 4) | code;
    ++listener->count;
    if (listener->cancel)
    {
        void *cookie = InterlockedExchangePointer(&listener->cookie, NULL);
        if (cookie && unregister_ex(cookie)) ++listener->errors;
    }
    KeSetEvent(&listener->ready, IO_NO_INCREMENT, FALSE);
    /* A bounded gate for the test only, never wait on the unregister thread. */
    if (listener->hold && wait_event(&release, 5000)) ++listener->errors;
    return STATUS_SUCCESS;
}

/* A failed child initializer cannot leave a callback in the shared host. */
static NTSTATUS NTAPI fail_child(DRIVER_OBJECT *driver, UNICODE_STRING *path)
{
    GUID class = orchard;
    void *cookie = NULL;

    (void)path;
    if (IoRegisterPlugPlayNotification(EventCategoryDeviceInterfaceChange, 0, &class, driver,
                                       changed, &failed, &cookie) || !cookie) return STATUS_ASSERTION_FAILURE;
    return STATUS_NOT_IMPLEMENTED;
}

static void NTAPI cancel_thread(void *context)
{
    KeSetEvent(&started, IO_NO_INCREMENT, FALSE);
    canceled = unregister_ex(context);
    KeSetEvent(&returned, IO_NO_INCREMENT, FALSE);
    PsTerminateSystemThread(STATUS_SUCCESS);
}

static BOOLEAN received(struct listener *listener, unsigned int sequence)
{
    return !wait_event(&listener->ready, 3000) && !listener->errors && listener->sequence == sequence;
}

static BOOLEAN notifications(DRIVER_OBJECT *driver)
{
    struct listener *listeners[] = {&replay, &live, &other, &once, &held, &queued, &failed};
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"\\Driver\\OrchardNotifyChild");
    IO_NOTIFICATION_EVENT_CATEGORY category = EventCategoryDeviceInterfaceChange;
    unsigned int i, active = 0;
    GUID class = orchard, different = unused;
    OBJECT_ATTRIBUTES attr;
    HANDLE thread = NULL;
    BOOLEAN ok = FALSE;
    void *bad = NULL;

    for (i = 0; i < sizeof(listeners) / sizeof(listeners[0]); ++i)
        KeInitializeEvent(&listeners[i]->ready, SynchronizationEvent, FALSE);
    KeInitializeEvent(&release, NotificationEvent, FALSE);
    KeInitializeEvent(&started, NotificationEvent, FALSE);
    KeInitializeEvent(&returned, NotificationEvent, FALSE);
    CHECK(IoRegisterPlugPlayNotification(category, 2, &class, driver, changed, &live, &bad) == STATUS_INVALID_PARAMETER && !bad);
    CHECK(IoRegisterPlugPlayNotification(category, 0, NULL, driver, changed, &live, &bad) == STATUS_INVALID_PARAMETER && !bad);
    CHECK(IoRegisterPlugPlayNotification(EventCategoryHardwareProfileChange, 0, NULL, driver, changed, &live, &bad) == STATUS_NOT_SUPPORTED && !bad);
    CHECK(IoRegisterPlugPlayNotification(EventCategoryTargetDeviceChange, 0, NULL, driver, changed, &live, &bad) == STATUS_INVALID_PARAMETER && !bad);
    CHECK(IoCreateDriver(&name, fail_child) == STATUS_NOT_IMPLEMENTED);
    CHECK(!IoSetDeviceInterfaceState(&links[0], TRUE));
    active = 1;
    CHECK(!IoRegisterPlugPlayNotification(category, PNPNOTIFY_DEVICE_INTERFACE_INCLUDE_EXISTING_INTERFACES,
                                         &class, driver, changed, &replay, &replay.cookie) && replay.cookie);
    CHECK(received(&replay, 1));
    CHECK(!IoRegisterPlugPlayNotification(category, 0, &class, driver, changed, &live, &live.cookie) && live.cookie);
    CHECK(!IoRegisterPlugPlayNotification(category, 0, &different, driver, changed, &other, &other.cookie) && other.cookie);
    once.cancel = TRUE;
    CHECK(!IoRegisterPlugPlayNotification(category, 0, &class, driver, changed, &once, &once.cookie) && once.cookie);
    class = unused;
    CHECK(IoSetDeviceInterfaceState(&links[0], TRUE) == STATUS_OBJECT_NAME_EXISTS);
    CHECK(!IoSetDeviceInterfaceState(&links[1], TRUE));
    active = 3;
    CHECK(received(&replay, 0x12) && received(&live, 2) && received(&once, 2) && !once.cookie);
    CHECK(!IoUnregisterPlugPlayNotification(replay.cookie));
    replay.cookie = NULL;
    held.hold = TRUE;
    class = orchard;
    CHECK(!IoRegisterPlugPlayNotification(category, 0, &class, driver, changed, &held, &held.cookie) && held.cookie);
    CHECK(!IoSetDeviceInterfaceState(&links[0], FALSE));
    active = 2;
    /* This host dispatches each change in registration order on one worker. */
    CHECK(received(&live, 0x23) && received(&held, 3));
    /* The held callback is still running. Queue a second change behind it,
     * then remove one subscriber while the live observer stays registered. */
    CHECK(!IoRegisterPlugPlayNotification(category, 0, &class, driver, changed, &queued, &queued.cookie) && queued.cookie);
    CHECK(!IoSetDeviceInterfaceState(&links[1], FALSE));
    active = 0;
    CHECK(!unregister_ex(queued.cookie));
    queued.cookie = NULL;
    InitializeObjectAttributes(&attr, NULL, OBJ_KERNEL_HANDLE, NULL, NULL);
    CHECK(!PsCreateSystemThread(&thread, SYNCHRONIZE, &attr, NULL, NULL, cancel_thread, held.cookie));
    /* Timing smoke check; started is signaled just before entering Ex. */
    CHECK(!wait_event(&started, 3000) && wait_event(&returned, 100) == STATUS_TIMEOUT);
    KeSetEvent(&release, IO_NO_INCREMENT, FALSE);
    CHECK(!wait_event(&returned, 3000) && !canceled);
    held.cookie = NULL;
    CHECK(received(&live, 0x234));
    CHECK(!IoSetDeviceInterfaceState(&links[0], TRUE));
    active = 1;
    CHECK(received(&live, 0x2341));
    /* Deleting a still-enabled PDO withdraws its link, but not the other PDO. */
    {
        DEVICE_OBJECT *pdo = IoGetDeviceAttachmentBaseRef(devices[0]);
        NTSTATUS status;
        CHECK(pdo == devices[0]);
        IoDeleteDevice(devices[0]);
        devices[0] = NULL;
        status = IoRegisterDeviceInterface(pdo, &orchard, NULL, NULL);
        ObDereferenceObject(pdo);
        CHECK(status == STATUS_DELETE_PENDING);
    }
    active = 0;
    CHECK(received(&live, 0x23413) && matches(NULL, 0, 0) && check_link(FALSE));
    CHECK(IoSetDeviceInterfaceState(&links[0], TRUE) == STATUS_OBJECT_NAME_NOT_FOUND);
    CHECK(matches(devices[1], DEVICE_INTERFACE_INCLUDE_NONACTIVE, 2));
    CHECK(!IoSetDeviceInterfaceState(&links[1], TRUE));
    active = 2;
    CHECK(received(&live, 0x234132) && matches(NULL, 0, 2));
    CHECK(!IoSetDeviceInterfaceState(&links[1], FALSE));
    active = 0;
    CHECK(received(&live, 0x2341324) && matches(NULL, 0, 0));
    CHECK(!unregister_ex(live.cookie));
    live.cookie = NULL;
    CHECK(!unregister_ex(other.cookie));
    other.cookie = NULL;
    CHECK(!other.count && !queued.count && !failed.count);
    CHECK(once.count == 1 && replay.count == 2 && live.count == 7 && held.count == 1 && !held.errors);
    ok = TRUE;
done:
    KeSetEvent(&release, IO_NO_INCREMENT, FALSE);
    if (thread)
    {
        if (ZwWaitForSingleObject(thread, FALSE, NULL)) ok = FALSE;
        if (ZwClose(thread)) ok = FALSE;
        if (!canceled) held.cookie = NULL;
    }
    if (bad) unregister_ex(bad);
    for (i = 0; i < sizeof(listeners) / sizeof(listeners[0]); ++i)
    {
        void *cookie = InterlockedExchangePointer(&listeners[i]->cookie, NULL);
        if (cookie && unregister_ex(cookie)) ok = FALSE;
    }
    for (i = 0; i < 2; ++i) if (active & (1u << i)) IoSetDeviceInterfaceState(&links[i], FALSE);
    if (ok) DbgPrint("notifications probe: passed\n");
    return ok;
}

NTSTATUS NTAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *path)
{
    UNICODE_STRING names[] = {RTL_CONSTANT_STRING(L"\\Device\\OrchardEast"), RTL_CONSTANT_STRING(L"\\Device\\OrchardWest")};
    WCHAR branch[] = {'B','r','a','n','c','h','!'};
    UNICODE_STRING ref = {6 * sizeof(WCHAR), sizeof(branch), branch};
    ULONG all = DEVICE_INTERFACE_INCLUDE_NONACTIVE;
    WCHAR *list = NULL;
    unsigned int i, active = 0;
    NTSTATUS status;
    UNICODE_STRING routine;

    (void)path;
    RtlInitUnicodeString(&routine, L"IoUnregisterPlugPlayNotificationEx");
    unregister_ex = MmGetSystemRoutineAddress(&routine);
    RtlInitUnicodeString(&routine, L"KeGetCurrentIrql");
    current_irql = MmGetSystemRoutineAddress(&routine);
    if (!unregister_ex) return STATUS_PROCEDURE_NOT_FOUND;
    RtlInitUnicodeString(&routine, L"ZwOpenSymbolicLinkObject");
    open_link = MmGetSystemRoutineAddress(&routine);
    RtlInitUnicodeString(&routine, L"ZwQuerySymbolicLinkObject");
    query_link = MmGetSystemRoutineAddress(&routine);
    if (!current_irql || !open_link || !query_link) return STATUS_ASSERTION_FAILURE;
    driver->DriverUnload = unload;
    driver->MajorFunction[IRP_MJ_PNP] = query_id;
    status = IoGetDeviceInterfaces(&unused, NULL, 0, &list);
    if (status) return status;
    status = STATUS_ASSERTION_FAILURE;
    CHECK(list && !*list);
    ExFreePool(list);
    list = NULL;
    CHECK(IoGetDeviceInterfaces(&orchard, NULL, 2, &list) == STATUS_INVALID_PARAMETER && !list);
    for (i = 0; i < 2; ++i)
    {
        CHECK(!IoCreateDevice(driver, 0, &names[i], FILE_DEVICE_UNKNOWN, 0, FALSE, &devices[i]));
        devices[i]->Flags &= ~DO_DEVICE_INITIALIZING;
        CHECK(IoGetDeviceInterfaces(&orchard, devices[i], 0, &list) == STATUS_INVALID_PARAMETER && !list);
        devices[i]->Flags |= DO_BUS_ENUMERATED_DEVICE;
        CHECK(!IoRegisterDeviceInterface(devices[i], &orchard, NULL, &links[i]));
    }
    CHECK(!IoRegisterDeviceInterface(devices[0], &orchard, &ref, &links[2]));
    CHECK(links[2].Length == links[0].Length + sizeof(WCHAR) + ref.Length &&
          links[2].Buffer[links[2].Length / sizeof(WCHAR) - 1] == 'h');
    CHECK(matches(NULL, 0, 0));
    CHECK(matches(NULL, all, 7));
    CHECK(matches(devices[0], all, 5));
    CHECK(matches(devices[1], all, 2));
    CHECK(!IoSetDeviceInterfaceState(&links[2], TRUE));
    active = 4;
    CHECK(matches(devices[0], 0, 4) && check_link(TRUE));
    /* A shared base alias must survive either disable order. */
    CHECK(!IoSetDeviceInterfaceState(&links[0], TRUE));
    active = 5;
    CHECK(matches(NULL, 0, 5));
    CHECK(!IoSetDeviceInterfaceState(&links[0], FALSE));
    active = 4;
    CHECK(matches(NULL, 0, 4) && check_link(TRUE));
    CHECK(!IoSetDeviceInterfaceState(&links[0], TRUE));
    active = 5;
    CHECK(!IoSetDeviceInterfaceState(&links[2], FALSE));
    active = 1;
    CHECK(matches(NULL, 0, 1) && check_link(TRUE));
    CHECK(!IoSetDeviceInterfaceState(&links[0], FALSE));
    active = 0;
    CHECK(check_link(FALSE));
    for (i = 0; i < 2; ++i)
    {
        CHECK(!IoSetDeviceInterfaceState(&links[i], TRUE));
        active |= 1u << i;
        CHECK(matches(NULL, 0, active));
        CHECK(matches(devices[0], 0, active & 1));
        CHECK(matches(devices[1], 0, active & 2));
    }
    for (i = 0; i < 2; ++i)
    {
        UNICODE_STRING enumerated;

        CHECK(!IoGetDeviceInterfaces(&orchard, devices[i], 0, &list) && list && *list);
        RtlInitUnicodeString(&enumerated, list);
        CHECK(RtlEqualUnicodeString(&links[i], &enumerated, TRUE));
        CHECK(!IoSetDeviceInterfaceState(&enumerated, FALSE));
        ExFreePool(list);
        list = NULL;
        active &= ~(1u << i);
        CHECK(matches(NULL, 0, active));
        CHECK(matches(NULL, all, 7));
    }
    CHECK(notifications(driver));
    status = STATUS_SUCCESS;
    DbgPrint("interfaces probe: passed\n");
done:
    if (list) ExFreePool(list);
    for (i = 0; i < 3; ++i)
    {
        if (active & (1u << i)) IoSetDeviceInterfaceState(&links[i], FALSE);
        if (links[i].Buffer) RtlFreeUnicodeString(&links[i]);
    }
    for (i = 0; i < 2; ++i) if (devices[i]) IoDeleteDevice(devices[i]);
    return status;
}

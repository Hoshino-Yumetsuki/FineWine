/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Build as separate client and provider images. Only the provider knows
 * the storage for its functions, structure sizes and per-client globals.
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
#include <wine/wdf.h>

#define CHECK(x) do { if (!(x)) { DbgPrint("split: failure line %u: %s\n", __LINE__, #x); \
                                  return STATUS_UNSUCCESSFUL; } } while (0)
#define KEY L"\\Registry\\Machine\\System\\CurrentControlSet\\Services\\"
#define COUNT_125 453
#define COUNT_131 458

C_ASSERT(sizeof(WDF_BIND_INFO2) == (sizeof(void *) == 8 ? 88 : 52));
NTSTATUS WINAPI WdfVersionBind(DRIVER_OBJECT *, UNICODE_STRING *, WDF_BIND_INFO *, void **);
NTSTATUS WINAPI WdfLdrDiagnosticsValueByNameAsULONG(UNICODE_STRING *, ULONG *);
NTSTATUS WINAPI WdfLdrQueryInterface(void *);

/* Independent layout for the interface supplied to WDF client entry glue. */
struct header { const GUID *type; ULONG size; };
struct loader
{
    struct header header;
    NTSTATUS (WINAPI *install)(WDF_LIBRARY_INFO *, UNICODE_STRING *, const UNICODE_STRING *);
    NTSTATUS (WINAPI *bind)(DRIVER_OBJECT *, UNICODE_STRING *, WDF_BIND_INFO *, void **);
    NTSTATUS (WINAPI *unbind)(UNICODE_STRING *, WDF_BIND_INFO *, void *);
    NTSTATUS (WINAPI *query)(UNICODE_STRING *, ULONG *);
};
static const GUID standard = {0x49215dff,0xf5ac,0x4901,{0x85,0x88,0xab,0x3d,0x54,0x0f,0x60,0x21}};
static struct loader loader = {{&standard, sizeof(loader)}};
C_ASSERT(sizeof(struct loader) == (sizeof(void *) == 8 ? 48 : 24));

struct observation { FILE_OBJECT *held; ULONG closed, unloaded; };

#ifdef PROVIDER
static BOOL commissioned, active;
static void *table[COUNT_125];
static SIZE_T sizes[] = {sizeof(ULONG), sizeof(void *)};

static DEVICE_OBJECT *control;
static FILE_OBJECT *opened;
static struct observation *observer;
static BOOL reject_create, reject_commission, reject_stop, bad_order;
static ULONG creates, cleanups, closes;
static HANDLE worker;

static NTSTATUS check_loader(void)
{
    static const GUID diagnostic = {0x55905ba4,0x1dd2,0x45d3,{0xab,0xea,0xf7,0xa8,0x70,0x11,0xd6,0x9f}};
    static const GUID unknown = {0};
    struct { struct header header; NTSTATUS (WINAPI *query)(UNICODE_STRING *, ULONG *); ULONG_PTR guard; }
        diag = {{&diagnostic, sizeof(diag)}, NULL, 0x12345678};
    struct loader bad = {{&unknown, sizeof(bad)}};
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"orchardnumber");
    ULONG value;

    CHECK(WdfLdrQueryInterface(NULL) == STATUS_INVALID_PARAMETER);
    CHECK(WdfLdrQueryInterface(&bad) == STATUS_NOINTERFACE && !bad.install);
    bad.header.type = NULL;
    CHECK(WdfLdrQueryInterface(&bad) == STATUS_INVALID_PARAMETER && !bad.install);
    bad.header.type = &standard;
    --bad.header.size;
    CHECK(WdfLdrQueryInterface(&bad) == STATUS_INVALID_PARAMETER && !bad.install && !bad.query);
    CHECK(!WdfLdrQueryInterface(&loader) && loader.install && loader.query && loader.bind && loader.unbind);
    diag.header.size = sizeof(diag) - sizeof(diag.guard) - 1;
    CHECK(WdfLdrQueryInterface(&diag) == STATUS_INVALID_PARAMETER && !diag.query);
    diag.header.size = sizeof(diag);
    CHECK(!WdfLdrQueryInterface(&diag) && diag.query && diag.guard == 0x12345678);
    CHECK(diag.header.size == sizeof(diag) && diag.header.type == &diagnostic);
    CHECK(!WdfLdrDiagnosticsValueByNameAsULONG(&name, &value) && value == 0x89abcdef);
    CHECK(!loader.query(&name, &value) && value == 0x89abcdef);
    CHECK(!diag.query(&name, &value) && value == 0x89abcdef);
    RtlInitUnicodeString(&name, L"OrchardBytes");
    CHECK(loader.query(&name, &value) == STATUS_OBJECT_TYPE_MISMATCH && !value);
    RtlInitUnicodeString(&name, L"OrchardAbsent");
    value = 17;
    CHECK(diag.query(&name, &value) == STATUS_OBJECT_NAME_NOT_FOUND && !value);
    CHECK(loader.query(&name, NULL) == STATUS_INVALID_PARAMETER);
    value = 17;
    CHECK(loader.query(NULL, &value) == STATUS_INVALID_PARAMETER && !value);
    name.MaximumLength = name.Length - 1;
    CHECK(loader.query(&name, &value) == STATUS_INVALID_PARAMETER);
    --name.Length;
    CHECK(loader.query(&name, &value) == STATUS_INVALID_PARAMETER);
    name.Length = 0;
    CHECK(loader.query(&name, &value) == STATUS_INVALID_PARAMETER);
    return STATUS_SUCCESS;
}

static void NTAPI finish_close(void *arg)
{
    IRP *irp = arg;
    irp->IoStatus.Status = STATUS_SUCCESS;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    PsTerminateSystemThread(STATUS_SUCCESS);
}

static BOOL joined(void)
{
    if (!worker || ZwWaitForSingleObject(worker, FALSE, NULL) || ZwClose(worker)) return FALSE;
    worker = NULL;
    return TRUE;
}

static NTSTATUS WINAPI dispatch(DEVICE_OBJECT *device, IRP *irp)
{
    IO_STACK_LOCATION *stack = IoGetCurrentIrpStackLocation(irp);
    FILE_OBJECT *file = stack->FileObject;
    NTSTATUS status = STATUS_SUCCESS;
    OBJECT_ATTRIBUTES attr;

    if (device != control || !file || file->DeviceObject != device || irp->RequestorMode != KernelMode ||
        file != irp->Tail.Overlay.OriginalFileObject) bad_order = TRUE;
    irp->IoStatus.Information = 0;
    switch (stack->MajorFunction)
    {
    case IRP_MJ_CREATE:
        ++creates;
        if (opened || file->FileName.Length || !file->ReadAccess || file->WriteAccess || !stack->Parameters.Create.SecurityContext ||
            stack->Parameters.Create.SecurityContext->DesiredAccess != FILE_READ_DATA) bad_order = TRUE;
        if (reject_create) status = STATUS_ACCESS_DENIED;
        else
        {
            opened = file;
            file->FsContext = &creates;
            irp->IoStatus.Information = FILE_OPENED;
        }
        break;
    case IRP_MJ_CLEANUP:
        ++cleanups;
        if (file != opened || file->FsContext != &creates || (file->Flags & FO_CLEANUP_COMPLETE)) bad_order = TRUE;
        break;
    case IRP_MJ_CLOSE:
        ++closes;
        if (file != opened || file->FsContext != &creates || commissioned || active ||
            !(file->Flags & FO_CLEANUP_COMPLETE)) bad_order = TRUE;
        opened = NULL;
        if (observer) ++observer->closed;
        InitializeObjectAttributes(&attr, NULL, OBJ_KERNEL_HANDLE, NULL, NULL);
        IoMarkIrpPending(irp);
        status = PsCreateSystemThread(&worker, SYNCHRONIZE, &attr, NULL, NULL, finish_close, irp);
        if (!status) return STATUS_PENDING;
        bad_order = TRUE;
        break;
    default:
        bad_order = TRUE;
        status = STATUS_INVALID_DEVICE_REQUEST;
    }
    irp->IoStatus.Status = status;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    return status;
}

static ULONG WINAPI invoke(void *globals, ULONG n, struct observation *seen)
{
    if (globals != &active || !active || !commissioned || !opened || bad_order) return 0;
    observer = seen;
    reject_stop = TRUE;
    ObfReferenceObject(opened);
    seen->held = opened;
    return n + 5;
}

static NTSTATUS WINAPI commission(void)
{
    CHECK(!commissioned && opened && !bad_order && (opened->Flags & FO_CLEANUP_COMPLETE));
    if (reject_commission) return STATUS_CANCELLED;
    commissioned = TRUE;
    return STATUS_SUCCESS;
}

static NTSTATUS WINAPI decommission(void)
{
    CHECK(commissioned && !active && opened && !bad_order && creates == 3 && cleanups == 2 && closes == 1);
    if (reject_stop)
    {
        reject_stop = FALSE;
        return STATUS_CANCELLED;
    }
    commissioned = FALSE;
    return STATUS_SUCCESS;
}

static NTSTATUS WINAPI add(WDF_BIND_INFO *info, void **globals, void **context)
{
    UNICODE_STRING name = RTL_CONSTANT_STRING(KEY L"OrchardSplitClient");
    struct { ULONG size; UNICODE_STRING *path; DRIVER_OBJECT *driver; } *data = *context;
    WDF_BIND_INFO2 *v2 = (WDF_BIND_INFO2 *)info;

    CHECK(!active && commissioned && info->Module && info->Size == sizeof(*v2));
    CHECK(data && data->size == sizeof(*data) && data->driver && data->path);
    CHECK(RtlEqualUnicodeString(data->path, &name, TRUE));
    CHECK(*v2->MinimumVersionRequired == 25);
    CHECK((info->Version.Minor == 25 && info->FuncCount == COUNT_125) ||
          (info->Version.Minor == 31 && info->FuncCount == COUNT_131));
    *v2->ClientVersionHigherThanFramework = info->Version.Minor > 25;
    *v2->FuncCountPtr = info->FuncCount = COUNT_125;
    *v2->StructCountPtr = sizeof(sizes) / sizeof(*sizes);
    *v2->StructTable = sizes;
    table[0] = table[COUNT_125 - 1] = invoke;
    *info->FuncTable = table;
    *globals = &active;
    active = TRUE;
    return STATUS_SUCCESS;
}

static NTSTATUS WINAPI drop(WDF_BIND_INFO *info, void *globals)
{
    CHECK(active && globals == &active && info->Module);
    active = FALSE;
    return STATUS_SUCCESS;
}

static void WINAPI unload(DRIVER_OBJECT *driver)
{
    BOOL done = joined();
    (void)driver;
    if (observer && done && !bad_order && !opened && closes == 2 && !commissioned) ++observer->unloaded;
    IoDeleteDevice(control);
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *path)
{
    WDF_LIBRARY_INFO library = {sizeof(library), commission, decommission, add, drop, {1,25,0}};
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"\\Device\\OrchardFrameworkControl");
    UNICODE_STRING root = RTL_CONSTANT_STRING(L"\\Device\\OrchardFrameworkControl\\");
    UNICODE_STRING child = RTL_CONSTANT_STRING(L"\\Device\\OrchardFrameworkControl\\Leaf");
    NTSTATUS status;

    CHECK(!check_loader());
    status = loader.install(&library, path, &name);
    CHECK(status == STATUS_OBJECT_NAME_NOT_FOUND && !creates && !commissioned);
    driver->DriverUnload = unload;
    driver->MajorFunction[IRP_MJ_CREATE] = dispatch;
    driver->MajorFunction[IRP_MJ_CLEANUP] = dispatch;
    driver->MajorFunction[IRP_MJ_CLOSE] = dispatch;
    CHECK(!IoCreateDevice(driver, 0, &name, FILE_DEVICE_UNKNOWN, 0, FALSE, &control));
    control->Flags &= ~DO_DEVICE_INITIALIZING;
    /* This control open resolves an object, not a driver file path. */
    CHECK(loader.install(&library, path, &child) == STATUS_OBJECT_NAME_NOT_FOUND && !creates);
    reject_create = TRUE;
    CHECK(loader.install(&library, path, &root) == STATUS_ACCESS_DENIED);
    CHECK(!bad_order && creates == 1 && !cleanups && !closes && !opened && !commissioned);
    reject_create = FALSE;
    reject_commission = TRUE;
    CHECK(loader.install(&library, path, &name) == STATUS_CANCELLED);
    CHECK(joined() && !bad_order && creates == 2 && cleanups == 1 && closes == 1 && !opened);
    reject_commission = FALSE;
    status = loader.install(&library, path, &name);
    if (status) IoDeleteDevice(control);
    return status;
}
#else
static void WINAPI unload(DRIVER_OBJECT *driver)
{
    (void)driver;
}
static void *table;
static ULONG minimum = 25, count, structs;
static SIZE_T *sizes;
static BOOLEAN higher;
static WDF_BIND_INFO2 info = {{sizeof(info), L"OrchardSplit", {1,25,0}, COUNT_125, &table, NULL},
                              &minimum, &higher, &count, &structs, &sizes};
typedef ULONG (WINAPI *invoke_t)(void *, ULONG, struct observation *);

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *path)
{
    UNICODE_STRING service = RTL_CONSTANT_STRING(KEY L"OrchardSplitProvider");
    void *globals = driver;
    NTSTATUS status;
    int i;

    driver->DriverUnload = unload;
    CHECK(!WdfLdrQueryInterface(&loader) && loader.bind && loader.unbind);
    for (i = 0; i < 3; ++i)
    {
        struct observation seen = {0};
        /* A newer target may use a 1.25 provider when the minimum allows it. */
        info.V1.Version.Minor = i == 1 ? 31 : 25;
        info.V1.FuncCount = i == 1 ? COUNT_131 : COUNT_125;
        higher = i != 1;
        count = structs = 0;
        globals = driver;
        table = NULL;
        sizes = NULL;
        status = loader.bind(driver, path, &info.V1, &globals);
        if (status)
        {
            /* The harness first withholds the mapping, then the provider PE. */
            CHECK(!i && !globals && !info.V1.Module && !table);
            return status;
        }
        CHECK(globals && table && higher == (i == 1));
        CHECK(info.V1.FuncCount == COUNT_125 && count == info.V1.FuncCount);
        CHECK(structs == 2 && sizes && sizes[0] == sizeof(ULONG) && sizes[1] == sizeof(void *));
        CHECK(ZwUnloadDriver(&service) == STATUS_DEVICE_BUSY);
        CHECK(((invoke_t)((void **)table)[count - 1])(globals, 37, &seen) == 42);
        CHECK(!loader.unbind(path, &info.V1, globals) && !info.V1.Module);
        CHECK(seen.held && ZwUnloadDriver(&service) == STATUS_DEVICE_BUSY && !seen.closed);
        ObDereferenceObject(seen.held);
        CHECK(ZwUnloadDriver(&service) == STATUS_CANCELLED && !seen.closed && !seen.unloaded);
        CHECK(!ZwUnloadDriver(&service));
        CHECK(seen.closed == 1 && seen.unloaded == 1);
        CHECK(ZwUnloadDriver(&service) == STATUS_OBJECT_NAME_NOT_FOUND);
    }
    /* Check version rejection after a successful load, so the first call
     * always tests the same 1.25 request, including on the two failed starts. */
    table = NULL;
    minimum = 26;
    CHECK(WdfVersionBind(driver, path, &info.V1, &globals) == STATUS_INVALID_PARAMETER && !globals);
    info.V1.Version.Minor = 26;
    CHECK(WdfVersionBind(driver, path, &info.V1, &globals) == STATUS_REVISION_MISMATCH && !globals);
    CHECK(!info.V1.Module && !table && !ZwUnloadDriver(&service));
    DbgPrint("split: 3 independent provider PE reloads and v2 calls passed (1.25/1.31/1.25)\n");
    return STATUS_SUCCESS;
}
#endif

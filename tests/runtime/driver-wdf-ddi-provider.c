/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Test only. The paired OrchardDdi client calls exactly five table entries.
 * Never register this sparse table for KmdfLibrary or a general KMDF client.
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

NTSTATUS WINAPI WdfRegisterLibrary(WDF_LIBRARY_INFO *, UNICODE_STRING *, const UNICODE_STRING *);

/* Independent of the client's public headers. */
struct driver
{
    DRIVER_OBJECT *wdm;
    UNICODE_STRING path;
};

struct globals
{
    struct driver *driver;
    ULONG flags, tag;
    CHAR name[32];
    BOOLEAN displace;
};

struct config
{
    ULONG size;
    void *add, *unload;
    ULONG flags, tag;
};

struct client
{
    struct globals pub;
    WDF_BIND_INFO *info;
    DRIVER_OBJECT *wdm;
    struct driver **slot;
};

C_ASSERT(sizeof(struct globals) == (sizeof(void *) == 8 ? 56 : 48));
C_ASSERT(sizeof(struct config) == (sizeof(void *) == 8 ? 32 : 20));

static int extension_id;
static LONG commissioned, clients;
#define POOL_TAG 0x69646446

static struct driver *WINAPI handle_from_driver(struct client *c, DRIVER_OBJECT *wdm)
{
    struct driver **slot;

    if (wdm != c->wdm || !c->slot) return NULL;
    slot = IoGetDriverObjectExtension(wdm, &extension_id);
    return slot && slot == c->slot && *slot == c->pub.driver ? *slot : NULL;
}

static NTSTATUS WINAPI create(struct client *c, DRIVER_OBJECT *wdm, const UNICODE_STRING *path,
                              void *attributes, const struct config *cfg, struct driver **out)
{
    unsigned int i, start, length;
    struct driver *driver;
    NTSTATUS status;

    if (!cfg || !path || !path->Buffer || !path->Length || path->Length % sizeof(WCHAR) ||
        path->Length > path->MaximumLength || wdm != c->wdm) return STATUS_INVALID_PARAMETER;
    if (cfg->size != sizeof(*cfg)) return STATUS_INFO_LENGTH_MISMATCH;
    if (c->slot) return STATUS_DRIVER_INTERNAL_ERROR;
    if (out) *out = NULL;
    /* Only a self-managed non-PnP driver with an explicit pool tag. */
    if (attributes || cfg->flags != 3 || cfg->add || cfg->unload || !cfg->tag || cfg->tag == 0x206b6444)
        return STATUS_NOT_SUPPORTED;
    length = path->Length / sizeof(WCHAR);
    for (start = length; start && path->Buffer[start - 1] != '\\'; --start) {}
    if (start == length) return STATUS_INVALID_PARAMETER;
    driver = ExAllocatePoolWithTag(NonPagedPool, sizeof(*driver), cfg->tag);
    if (!driver) return STATUS_INSUFFICIENT_RESOURCES;
    driver->wdm = wdm;
    status = RtlDuplicateUnicodeString(1, path, &driver->path);
    if (!status)
    {
        status = IoAllocateDriverObjectExtension(wdm, &extension_id, sizeof(*c->slot), (void **)&c->slot);
        if (status) RtlFreeUnicodeString(&driver->path);
    }
    if (status)
    {
        ExFreePoolWithTag(driver, cfg->tag);
        return status;
    }
    for (i = 0; i + start < length && i < sizeof(c->pub.name) - 1; ++i)
        c->pub.name[i] = (CHAR)path->Buffer[start + i];
    c->pub.flags = cfg->flags;
    c->pub.tag = cfg->tag;
    c->pub.driver = *c->slot = driver;
    if (out) *out = driver;
    return STATUS_SUCCESS;
}

static WCHAR *WINAPI get_path(struct client *c, struct driver *driver)
{
    return driver && driver == c->pub.driver ? driver->path.Buffer : NULL;
}

static DRIVER_OBJECT *WINAPI get_driver(struct client *c, struct driver *driver)
{
    return driver && driver == c->pub.driver ? driver->wdm : NULL;
}

static void WINAPI miniport_unload(struct client *c, struct driver *driver)
{
    if (!driver || driver != handle_from_driver(c, c->wdm)) return;
    /* The WDM callback belongs to the client. Retire the association,
     * not the binding or the WDM object's extension allocation. */
    *c->slot = c->pub.driver = NULL;
    RtlFreeUnicodeString(&driver->path);
    ExFreePoolWithTag(driver, c->pub.tag);
}

static void *table[453] = {
    [116] = create, [117] = get_path, [118] = get_driver,
    [120] = handle_from_driver, [201] = miniport_unload
};

static NTSTATUS WINAPI add(WDF_BIND_INFO *info, void **globals, void **context)
{
    struct { ULONG size; UNICODE_STRING *path; DRIVER_OBJECT *driver; } *data = *context;
    UNICODE_STRING expected = RTL_CONSTANT_STRING(L"OrchardDdi"), component;
    struct client *c;

    RtlInitUnicodeString(&component, info->Component);
    if (!RtlEqualUnicodeString(&component, &expected, FALSE) || info->Size != sizeof(*info) ||
        info->Version.Major != 1 || info->Version.Minor != 25 || info->Version.Build ||
        info->FuncCount != sizeof(table) / sizeof(*table)) return STATUS_REVISION_MISMATCH;
    if (!commissioned || !data || data->size != sizeof(*data) || !data->driver || !data->path ||
        !info->Module || *info->FuncTable) return STATUS_INVALID_DEVICE_STATE;
    c = ExAllocatePoolWithTag(NonPagedPool, sizeof(*c), POOL_TAG);
    if (!c) return STATUS_INSUFFICIENT_RESOURCES;
    RtlZeroMemory(c, sizeof(*c));
    c->wdm = data->driver;
    c->info = info;
    InterlockedIncrement(&clients);
    *info->FuncTable = table;
    *globals = &c->pub;
    return STATUS_SUCCESS;
}

static NTSTATUS WINAPI drop(WDF_BIND_INFO *info, void *globals)
{
    struct client *c = globals;
    if (!c || c->info != info || !info->Module) return STATUS_INVALID_DEVICE_STATE;
    if (c->pub.driver) miniport_unload(c, c->pub.driver);
    if (c->pub.driver) return STATUS_INVALID_DEVICE_STATE;
    *info->FuncTable = NULL;
    ExFreePoolWithTag(c, POOL_TAG);
    InterlockedDecrement(&clients);
    return STATUS_SUCCESS;
}

static NTSTATUS WINAPI commission(void)
{
    return InterlockedCompareExchange(&commissioned, 1, 0) ? STATUS_OBJECT_NAME_COLLISION : STATUS_SUCCESS;
}

static NTSTATUS WINAPI decommission(void)
{
    if (clients) return STATUS_DEVICE_BUSY;
    return InterlockedCompareExchange(&commissioned, 0, 1) == 1 ? STATUS_SUCCESS : STATUS_INVALID_DEVICE_STATE;
}

static void WINAPI unload(DRIVER_OBJECT *driver)
{
    (void)driver;
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *path)
{
    WDF_LIBRARY_INFO library = {sizeof(library), commission, decommission, add, drop, {1,25,0}};
    driver->DriverUnload = unload;
    return WdfRegisterLibrary(&library, path, NULL);
}

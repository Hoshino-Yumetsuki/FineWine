/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Client built against the public KMDF 1.25 inline functions. Supply our
 * own loader glue; the Microsoft driver entry library is not part of Wine.
 */
#include <stdarg.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <winternl.h>
#include <ddk/ntddk.h>
#include <sdkddkver.h>
#include <driverspecs.h>
#include <wine/wdf.h>

/* The full wdf.h umbrella pulls in unrelated WDK device headers. Use the
 * public DDI headers and the same table declarations as wdf.h instead. */
#include <wdftypes.h>
#include <wdfglobals.h>
#include <wdffuncenum.h>
#ifdef __i386__
/* Match the provider on x86 without changing the compiler's default ABI. */
#undef WDFAPI
#define WDFAPI __stdcall
#endif
#define WdfFunctions WdfFunctions_01025
typedef VOID (*WDFFUNC)(VOID);
PWDF_DRIVER_GLOBALS WdfDriverGlobals;
const WDFFUNC *WdfFunctions;
WDFFUNC WdfDriverMiniportUnloadOverride;
#include <wdfdriver.h>
#include <wdfminiport.h>

NTSTATUS WINAPI WdfVersionBind(DRIVER_OBJECT *, UNICODE_STRING *, WDF_BIND_INFO *, void **);
NTSTATUS WINAPI WdfVersionUnbind(UNICODE_STRING *, WDF_BIND_INFO *, void *);

#define CHECK(test) do { if (!(test)) { DbgPrint("ddi: line %u: %s\n", __LINE__, #test); \
                                       return STATUS_ASSERTION_FAILURE; } } while (0)
#define KEY L"\\Registry\\Machine\\System\\CurrentControlSet\\Services\\"

C_ASSERT(WdfFunctionTableNumEntries == 453);
C_ASSERT(WdfDriverCreateTableIndex == 116 && WdfDriverGetRegistryPathTableIndex == 117);
C_ASSERT(WdfDriverWdmGetDriverObjectTableIndex == 118 && WdfWdmDriverGetWdfDriverHandleTableIndex == 120);
C_ASSERT(WdfDriverMiniportUnloadTableIndex == 201);

static void *table;
static WDF_BIND_INFO binding = {sizeof(binding), L"OrchardDdi", {1,25,0}, WdfFunctionTableNumEntries, &table, NULL};
static BOOLEAN unloaded;

static void WINAPI unload(DRIVER_OBJECT *driver)
{
    (void)driver;
    unloaded = TRUE;
}

static NTSTATUS exercise(DRIVER_OBJECT *driver, const UNICODE_STRING *path, const UNICODE_STRING *provider)
{
    static const char name[] = "OrchardDdiClient";
    WDFDRIVER handle = NULL, duplicate = NULL;
    WDF_DRIVER_CONFIG config;
    WCHAR buffer[128];
    UNICODE_STRING input = {path->Length, path->Length, buffer};
    unsigned int i, length = path->Length / sizeof(WCHAR);
    const WCHAR *result;
    NTSTATUS status;

    CHECK(length && length < ARRAYSIZE(buffer));
    for (i = 0; i < length; ++i) buffer[i] = path->Buffer[i];
    buffer[length] = L'!'; /* No terminator in the counted input. */
    CHECK(binding.Module && WdfFunctions && WdfDriverGlobals && !WdfGetDriver());
    CHECK(binding.FuncCount == WdfFunctionTableNumEntries);
    for (i = 0; i < binding.FuncCount; ++i)
    {
        BOOLEAN used = i == WdfDriverCreateTableIndex || i == WdfDriverGetRegistryPathTableIndex ||
                       i == WdfDriverWdmGetDriverObjectTableIndex || i == WdfWdmDriverGetWdfDriverHandleTableIndex ||
                       i == WdfDriverMiniportUnloadTableIndex;
        CHECK((WdfFunctions[i] != NULL) == used);
    }
    /* The public wrapper calls an override, not the table directly. This
     * assignment is a property of this test, not a Windows stub emulation. */
    WdfDriverMiniportUnloadOverride = WdfFunctions[WdfDriverMiniportUnloadTableIndex];
    WDF_DRIVER_CONFIG_INIT(&config, WDF_NO_EVENT_CALLBACK);
    config.DriverPoolTag = 0x44504346;
    config.DriverInitFlags = WdfDriverInitNonPnpDriver;
    CHECK(WdfDriverCreate(driver, &input, NULL, &config, &handle) == STATUS_NOT_SUPPORTED);
    CHECK(!handle && !WdfGetDriver() && driver->DriverUnload == unload);
    config.DriverInitFlags |= WdfDriverInitNoDispatchOverride;
    status = WdfDriverCreate(driver, &input, WDF_NO_OBJECT_ATTRIBUTES, &config, &handle);
    if (status) return status;
    CHECK(handle && WdfGetDriver() == handle && WdfDriverWdmGetDriverObject(handle) == driver);
    CHECK(WdfWdmDriverGetWdfDriverHandle(driver) == handle);
    CHECK(WdfDriverGlobals->DriverFlags == config.DriverInitFlags && WdfDriverGlobals->DriverTag == config.DriverPoolTag);
    CHECK(!WdfDriverGlobals->DisplaceDriverUnload && driver->DriverUnload == unload && !unloaded);
    for (i = 0; i < sizeof(name); ++i) CHECK(WdfDriverGlobals->DriverName[i] == name[i]);
    buffer[0] ^= 1;
    result = WdfDriverGetRegistryPath(handle);
    CHECK(result && result != buffer && result != path->Buffer);
    for (i = 0; i < length; ++i) CHECK(result[i] == path->Buffer[i]);
    CHECK(!result[length]);
    buffer[0] = path->Buffer[0];
    CHECK(WdfDriverCreate(driver, &input, NULL, &config, &duplicate) == STATUS_DRIVER_INTERNAL_ERROR);
    CHECK(WdfGetDriver() == handle && WdfWdmDriverGetWdfDriverHandle(driver) == handle);
    CHECK(ZwUnloadDriver(provider) == STATUS_DEVICE_BUSY);
    WdfDriverMiniportUnload(handle);
    /* The test provider retires the association but not the binding. */
    CHECK(!WdfWdmDriverGetWdfDriverHandle(driver) && !unloaded && driver->DriverUnload == unload);
    CHECK(ZwUnloadDriver(provider) == STATUS_DEVICE_BUSY);
    return STATUS_SUCCESS;
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *path)
{
    UNICODE_STRING provider = RTL_CONSTANT_STRING(KEY L"OrchardDdiProvider");
    void *globals = NULL;
    NTSTATUS status;

    driver->DriverUnload = unload;
    status = WdfVersionBind(driver, path, &binding, &globals);
    if (status) return status;
    WdfDriverGlobals = globals;
    WdfFunctions = table;
    status = exercise(driver, path, &provider);
    CHECK(!WdfVersionUnbind(path, &binding, globals) && !binding.Module);
    WdfDriverMiniportUnloadOverride = NULL;
    WdfFunctions = NULL;
    WdfDriverGlobals = NULL;
    CHECK(!ZwUnloadDriver(&provider));
    return status;
}

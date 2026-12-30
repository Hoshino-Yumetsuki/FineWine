/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Non-PnP KMDF 1.33 client. Isolate library binding from driver creation,
 * devices and timers. Target == minimum, so the v1 bind layout suffices.
 */
#include <stdarg.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <winternl.h>
#include <ddk/ntddk.h>
#include <sdkddkver.h>
#include <driverspecs.h>
#include <wine/wdf.h>
#include <wdftypes.h>
#include <wdfglobals.h>
#include <wdffuncenum.h>

NTSTATUS WINAPI WdfVersionBind(DRIVER_OBJECT *, UNICODE_STRING *, WDF_BIND_INFO *, void **);
NTSTATUS WINAPI WdfVersionUnbind(UNICODE_STRING *, WDF_BIND_INFO *, void *);

C_ASSERT(sizeof(WDF_BIND_INFO) == 48 && WdfFunctionTableNumEntries == 458);
C_ASSERT(WdfDriverCreateTableIndex == 116 && WdfDeviceSetDeviceInterfaceStateExTableIndex == 457);

/* Since 1.15 the provider returns a table pointer, not a copy of the table. */
static void *slot;
static WDF_BIND_INFO binding = {sizeof(binding), L"KmdfLibrary", {1,33,0}, WdfFunctionTableNumEntries, &slot, NULL};

static void WINAPI unload(DRIVER_OBJECT *driver)
{
    (void)driver;
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *path)
{
    void *globals = driver;
    void **table;
    NTSTATUS status;
    BOOLEAN valid;

    driver->DriverUnload = unload;
    status = WdfVersionBind(driver, path, &binding, &globals);
    if (status)
    {
        DbgPrint("kmdf-bind133: WdfVersionBind failed %#lx\n", (ULONG)status);
        return status;
    }

    table = slot;
    valid = globals && globals != driver && binding.Module && binding.FuncTable == &slot &&
            binding.FuncCount == WdfFunctionTableNumEntries && table &&
            table[WdfDriverCreateTableIndex] && table[WdfDeviceSetDeviceInterfaceStateExTableIndex];

    /* Even a bad table must not leave a successful bind outstanding. */
    status = WdfVersionUnbind(path, &binding, globals);
    if (status) return status;
    return valid && !binding.Module ? STATUS_SUCCESS : STATUS_ASSERTION_FAILURE;
}

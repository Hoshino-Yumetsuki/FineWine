/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Public SCM configuration and deletion checks. Run only via multihost-checks.sh
 * in its disposable prefix. The driver needs a fresh host, but no device or I/O.
 */
#ifdef SERVICE_CONFIGURATION_KERNEL
#include <stdarg.h>
#include <ntstatus.h>
#include <windef.h>
#include <winternl.h>
#include <ddk/wdm.h>

static void WINAPI unload(DRIVER_OBJECT *driver)
{
    (void)driver;
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *registry)
{
    (void)registry;
    driver->DriverUnload = unload;
    return STATUS_SUCCESS;
}
#else
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <winsvc.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CONFIG_SERVICE L"FineWineConfig"
#define DRIVER_IMAGE L"C:\\windows\\system32\\drivers\\OrchardConfig.sys"
#define MISSING_IMAGE L"C:\\FineWineMissingService.exe"

static unsigned int checks, failures;

static BOOL private_prefix(void)
{
    const char *prefix = getenv("WINEPREFIX"), *expected = getenv("FINEWINE_TEST_PRIVATE_PREFIX");
    HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");

    /* Never start a real image, even when the SCM ignores a deletion mark. */
    return prefix && *prefix == '/' && expected && !strcmp(prefix, expected) &&
           ntdll && GetProcAddress(ntdll, "__finewine_get_version") && GetLogicalDrives() == (1u << 2) &&
           GetFileAttributesW(DRIVER_IMAGE) != INVALID_FILE_ATTRIBUTES &&
           GetFileAttributesW(MISSING_IMAGE) == INVALID_FILE_ATTRIBUTES && GetLastError() == ERROR_FILE_NOT_FOUND;
}

static void expect(const char *step, DWORD actual, DWORD expected)
{
    ++checks;
    if (actual == expected) return;
    ++failures;
    fprintf(stderr, "service-configuration: %s returned %lu, expected %lu\n", step, actual, expected);
}

#define result(call) ((call) ? ERROR_SUCCESS : GetLastError())

static SC_HANDLE create(SC_HANDLE scm, const WCHAR *name, DWORD access, DWORD type, DWORD start, const WCHAR *deps)
{
    SC_HANDLE service;

    service = CreateServiceW(scm, name, NULL, access | DELETE, type, start, SERVICE_ERROR_NORMAL,
                             type == SERVICE_KERNEL_DRIVER ? DRIVER_IMAGE : MISSING_IMAGE,
                             NULL, NULL, deps, NULL, NULL);
    if (!service)
    {
        fprintf(stderr, "service-configuration: CreateServiceW(%ls) failed: %lu\n", name, GetLastError());
        ++failures;
    }
    ++checks;
    return service;
}

static DWORD change(SC_HANDLE service, DWORD start, const WCHAR *deps)
{
    return result(ChangeServiceConfigW(service, SERVICE_NO_CHANGE, start, SERVICE_NO_CHANGE,
                                       NULL, NULL, NULL, deps, NULL, NULL, NULL));
}

/* QueryServiceConfigW does not yet return dependencies. Check the entire stored
 * MULTI_SZ, including order and both terminators. A cleared value must be absent. */
static void check_list(HKEY key, const char *step, const WCHAR *field, const WCHAR *want, DWORD bytes)
{
    WCHAR data[256];
    DWORD size = sizeof(data), type = 0;
    DWORD err = RegQueryValueExW(key, field, NULL, &type, (BYTE *)data, &size);

    ++checks;
    if (!want && err == ERROR_FILE_NOT_FOUND) return;
    if (want && !err && type == REG_MULTI_SZ && size == bytes && !memcmp(data, want, size)) return;
    ++failures;
    if (err)
        fprintf(stderr, "service-configuration: %s/%ls: RegQueryValueExW failed: %lu\n", step, field, err);
    else if (!want)
        fprintf(stderr, "service-configuration: %s/%ls: expected absent value\n", step, field);
    else
        fprintf(stderr, "service-configuration: %s/%ls: type %lu, size %lu, expected %lu matching MULTI_SZ bytes\n",
                step, field, type, size, bytes);
}

#define check_lists(key, step, services, groups) do { \
    check_list(key, step, L"DependOnService", services, sizeof(services)); \
    check_list(key, step, L"DependOnGroup", groups, sizeof(groups)); \
} while (0)

static void dependencies(SC_HANDLE scm)
{
    static const WCHAR mixed[] = L"OrchardA\0+OrchardRed\0OrchardB\0+OrchardBlue\0";
    static const WCHAR services[] = L"OrchardA\0OrchardB\0";
    static const WCHAR groups[] = L"OrchardRed\0OrchardBlue\0";
    static const WCHAR groups_in[] = L"+OrchardRed\0+OrchardBlue\0";
    SC_HANDLE service;
    HKEY key;
    DWORD err, start, type, size = sizeof(start);

    service = create(scm, CONFIG_SERVICE, SERVICE_CHANGE_CONFIG, SERVICE_WIN32_OWN_PROCESS, SERVICE_DEMAND_START, mixed);
    if (!service) return;
    err = RegOpenKeyExW(HKEY_LOCAL_MACHINE, L"SYSTEM\\CurrentControlSet\\Services\\" CONFIG_SERVICE,
                        0, KEY_QUERY_VALUE, &key);
    expect("open configuration key", err, 0);
    if (!err)
    {
        check_lists(key, "create", services, groups);
        expect("disable with NULL", change(service, SERVICE_DISABLED, NULL), 0);
        check_lists(key, "preserve mixed", services, groups);
        err = RegQueryValueExW(key, L"Start", NULL, &type, (BYTE *)&start, &size);
        expect("read Start", err, 0);
        if (!err)
        {
            expect("Start type", type, REG_DWORD);
            expect("Start size", size, sizeof(start));
            if (size == sizeof(start)) expect("Start value", start, SERVICE_DISABLED);
        }

        expect("replace with groups", change(service, SERVICE_NO_CHANGE, groups_in), 0);
        check_lists(key, "groups only", NULL, groups);
        expect("enable with NULL", change(service, SERVICE_DEMAND_START, NULL), 0);
        check_lists(key, "preserve groups", NULL, groups);
        expect("replace with services", change(service, SERVICE_NO_CHANGE, services), 0);
        check_lists(key, "services only", services, NULL);
        expect("NULL without other changes", change(service, SERVICE_NO_CHANGE, NULL), 0);
        check_lists(key, "preserve services", services, NULL);

        expect("replace both", change(service, SERVICE_NO_CHANGE, mixed), 0);
        check_lists(key, "replace mixed", services, groups);
        expect("reject boot start for Win32", change(service, SERVICE_BOOT_START, groups_in), ERROR_INVALID_PARAMETER);
        check_lists(key, "after rejection", services, groups);
        expect("NULL after rejection", change(service, SERVICE_NO_CHANGE, NULL), 0);
        check_lists(key, "preserve after rejection", services, groups);

        /* Reseed so that broken NULL handling cannot make the clear test pass. */
        expect("restore both", change(service, SERVICE_NO_CHANGE, mixed), 0);
        check_lists(key, "before clear", services, groups);
        expect("empty list", change(service, SERVICE_NO_CHANGE, L"\0"), 0);
        check_lists(key, "clear both", NULL, NULL);
        expect("NULL after clear", change(service, SERVICE_NO_CHANGE, NULL), 0);
        check_lists(key, "still clear", NULL, NULL);
        expect("restore groups", change(service, SERVICE_NO_CHANGE, groups_in), 0);
        expect("empty string", change(service, SERVICE_NO_CHANGE, L""), 0);
        check_lists(key, "clear groups", NULL, NULL);
        RegCloseKey(key);
    }
    expect("delete configuration service", result(DeleteService(service)), 0);
    CloseServiceHandle(service);
}

static void marked(SC_HANDLE scm, DWORD start)
{
    const WCHAR *name = start == SERVICE_DISABLED ? L"FineWineMarkedDisabled" : L"FineWineMarkedDemand";
    SC_HANDLE service, old, limited;
    DWORD err;

    service = create(scm, name, SERVICE_START, SERVICE_WIN32_OWN_PROCESS, start, NULL);
    if (!service) return;
    old = OpenServiceW(scm, name, SERVICE_START);
    expect("open second handle", result(old), 0);
    limited = OpenServiceW(scm, name, SERVICE_QUERY_STATUS);
    expect("open limited handle", result(limited), 0);
    if (start == SERVICE_DISABLED)
        expect("disabled before deletion", result(StartServiceW(service, 0, NULL)), ERROR_SERVICE_DISABLED);
    err = result(DeleteService(service));
    expect("mark for deletion", err, 0);
    if (!err)
    {
        expect(start == SERVICE_DISABLED ? "marked disabled" : "marked demand",
               result(StartServiceW(service, 0, NULL)), ERROR_SERVICE_MARKED_FOR_DELETE);
        if (limited) expect("access check first", result(StartServiceW(limited, 0, NULL)), ERROR_ACCESS_DENIED);
    }
    if (limited) CloseServiceHandle(limited);
    CloseServiceHandle(service);
    if (old)
    {
        if (!err)
            expect(start == SERVICE_DISABLED ? "last disabled handle" : "last demand handle",
                   result(StartServiceW(old, 0, NULL)), ERROR_SERVICE_MARKED_FOR_DELETE);
        CloseServiceHandle(old);
    }
}

static DWORD wait_state(SC_HANDLE service, DWORD wanted)
{
    SERVICE_STATUS status;
    DWORD start = GetTickCount();

    do
    {
        if (!QueryServiceStatus(service, &status)) return GetLastError();
        if (status.dwCurrentState == wanted) return ERROR_SUCCESS;
        Sleep(20);
    } while (GetTickCount() - start < 5000);
    return ERROR_TIMEOUT;
}

static void driver_host(SC_HANDLE scm)
{
    SERVICE_STATUS status;
    SC_HANDLE service;
    DWORD err;
    BOOL deleted = FALSE;

    /* No load order group: start a new winedevice, which the SCM itself marks
     * for deletion before its internal start. Only public starts must fail. */
    service = create(scm, L"FineWineConfigDriver", SERVICE_START | SERVICE_QUERY_STATUS | SERVICE_STOP,
                     SERVICE_KERNEL_DRIVER, SERVICE_DEMAND_START, NULL);
    if (!service) return;
    err = result(StartServiceW(service, 0, NULL));
    expect("start driver in temporary host", err, 0);
    if (!err)
    {
        expect("driver running", wait_state(service, SERVICE_RUNNING), 0);
        deleted = DeleteService(service);
        expect("mark running driver", result(deleted), 0);
        if (deleted) expect("marked running", result(StartServiceW(service, 0, NULL)), ERROR_SERVICE_MARKED_FOR_DELETE);
        expect("stop driver", result(ControlService(service, SERVICE_CONTROL_STOP, &status)), 0);
        expect("driver stopped", wait_state(service, SERVICE_STOPPED), 0);
    }
    if (!deleted) expect("delete driver", result(DeleteService(service)), 0);
    CloseServiceHandle(service);
}

int main(void)
{
    SC_HANDLE scm;

    if (!private_prefix())
    {
        fputs("service-configuration: requires the private C:-only FineWine prefix from multihost-checks.sh\n", stderr);
        return 2;
    }
    scm = OpenSCManagerW(NULL, NULL, SC_MANAGER_CONNECT | SC_MANAGER_CREATE_SERVICE);
    if (!scm)
    {
        fprintf(stderr, "service-configuration: OpenSCManagerW failed: %lu\n", GetLastError());
        return 1;
    }
    dependencies(scm);
    marked(scm, SERVICE_DEMAND_START);
    marked(scm, SERVICE_DISABLED);
    driver_host(scm);
    CloseServiceHandle(scm);
    printf("service-configuration: %u checks, %u failures\n", checks, failures);
    return !!failures;
}
#endif

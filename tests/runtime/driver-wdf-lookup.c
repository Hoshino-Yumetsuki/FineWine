/* SPDX-License-Identifier: LGPL-2.1-or-later */

#include <stdarg.h>
#include <string.h>
#include <wchar.h>

#include "ntstatus.h"
#define WIN32_NO_STATUS
#include "windef.h"
#include "winternl.h"
#include "ddk/wdm.h"

typedef void (*WDFFUNC)(void);

typedef struct
{
    ULONG Size;
    WCHAR *Component;
    struct { ULONG Major, Minor, Build; } Version;
    ULONG FuncCount;
    WDFFUNC *FuncTable;
    void *Module;
} WDF_BIND_INFO;

C_ASSERT(sizeof(WDF_BIND_INFO) == (sizeof(void *) == 8 ? 48 : 32));

DECLSPEC_IMPORT NTSTATUS WINAPI WdfVersionBind( DRIVER_OBJECT *driver, UNICODE_STRING *path,
                                               WDF_BIND_INFO *info, void **globals );

DECLSPEC_IMPORT NTSTATUS WINAPI WdfLdrDiagnosticsValueByNameAsULONG( UNICODE_STRING *name, ULONG *value );

/* These exports are private in Wine's import archive. */
static NTSTATUS (WINAPI *create_key)(HANDLE *, ACCESS_MASK, const OBJECT_ATTRIBUTES *, ULONG,
                                     const UNICODE_STRING *, ULONG, ULONG *);
static NTSTATUS (WINAPI *set_value)(HANDLE, const UNICODE_STRING *, ULONG, ULONG, const void *, ULONG);

static NTSTATUS check_hal_lookup( void )
{
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"KeQueryPerformanceCounter");
    /* Wine exports this only from hal.dll, with a scalar -ret64 return. */
    ULONGLONG (WINAPI *query_counter)(LARGE_INTEGER *);
    LARGE_INTEGER frequency = {0}, frequency2 = {0};
    ULONGLONG before, middle, after;

    query_counter = MmGetSystemRoutineAddress( &name );
    if (!query_counter)
    {
        DbgPrint( "wdf lookup: KeQueryPerformanceCounter not found\n" );
        return STATUS_PROCEDURE_NOT_FOUND;
    }
    before = query_counter( &frequency );
    middle = query_counter( NULL );
    after = query_counter( &frequency2 );
    if (before > middle || middle > after)
    {
        DbgPrint( "wdf lookup: performance counter went backwards\n" );
        return STATUS_ASSERTION_FAILURE;
    }
    if (frequency.QuadPart <= 0 || frequency.QuadPart != frequency2.QuadPart)
    {
        DbgPrint( "wdf lookup: performance counter frequency was nonpositive or changed\n" );
        return STATUS_ASSERTION_FAILURE;
    }

    RtlInitUnicodeString( &name, L"OrchardMissingHalRoutine" );
    if (MmGetSystemRoutineAddress( &name ))
    {
        DbgPrint( "wdf lookup: unexpected address for %ls\n", name.Buffer );
        return STATUS_ASSERTION_FAILURE;
    }
    return STATUS_SUCCESS;
}

static BOOL check_diagnostics( HANDLE kmdf )
{
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"Diagnostics");
    ULONGLONG data = 0x123456789abcdef0;
    OBJECT_ATTRIBUTES attr;
    HANDLE key;
    ULONG value = 7;
    BOOL ok;

    InitializeObjectAttributes( &attr, &name, OBJ_CASE_INSENSITIVE | OBJ_KERNEL_HANDLE, kmdf, NULL );
    if (create_key( &key, KEY_SET_VALUE, &attr, 0, NULL, REG_OPTION_NON_VOLATILE, NULL )) return FALSE;
    RtlInitUnicodeString( &name, L"OrchardDiagnostic" );
    ok = !set_value( key, &name, 0, REG_DWORD, &data, 2 ) &&
         WdfLdrDiagnosticsValueByNameAsULONG( &name, &value ) == STATUS_INFO_LENGTH_MISMATCH && !value &&
         !set_value( key, &name, 0, REG_DWORD, &data, sizeof(data) ) &&
         WdfLdrDiagnosticsValueByNameAsULONG( &name, &value ) == STATUS_BUFFER_OVERFLOW && !value &&
         !set_value( key, &name, 0, REG_DWORD, &data, sizeof(value) ) &&
         !WdfLdrDiagnosticsValueByNameAsULONG( &name, &value ) && value == (ULONG)data;
    ZwClose( key );
    return ok;
}

static NTSTATUS set_service( HANDLE key, ULONG type, const void *data, ULONG size )
{
    UNICODE_STRING name;

    RtlInitUnicodeString( &name, L"Service" );
    return set_value( key, &name, 0, type, data, size );
}

static BOOL check_bind( DRIVER_OBJECT *driver, UNICODE_STRING *path, const char *test,
                        WCHAR *component, NTSTATUS expected )
{
    WDFFUNC sentinel = NULL, *table = &sentinel;
    /* The v1 1.15 function table is returned through a pointer slot. */
    WDF_BIND_INFO info = { sizeof(info), component, {1, 15, 7}, 444, (WDFFUNC *)&table, NULL };
    void *globals = &info;
    NTSTATUS status;

    status = WdfVersionBind( driver, path, &info, &globals );
    if ((status == expected || (expected == STATUS_OBJECT_NAME_NOT_FOUND && status == STATUS_OBJECT_PATH_NOT_FOUND))
        && !globals && info.FuncTable == (WDFFUNC *)&table && table == &sentinel && !info.Module)
        return TRUE;

    DbgPrint( "wdf lookup: %s: got %#lx (expected %#lx), globals %p, FuncTable %p, slot %p, Module %p\n",
              test, (ULONG)status, (ULONG)expected, globals, (void *)info.FuncTable, (void *)table, info.Module );
    return FALSE;
}

static BOOL check_driver_keys( DRIVER_OBJECT *driver, UNICODE_STRING *path )
{
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"Parameters"), image;
    UNICODE_STRING value = RTL_CONSTANT_STRING(L"FineWineProbe");
    NTSTATUS (WINAPI *query)(HANDLE, const UNICODE_STRING *, KEY_VALUE_INFORMATION_CLASS, void *, ULONG, ULONG *);
    union { KEY_VALUE_PARTIAL_INFORMATION info; BYTE bytes[32]; } result;
    OBJECT_ATTRIBUTES attr;
    HANDLE service, key;
    ULONG data = 0xa1b2c3d4, size;
    BOOL ok;

    if (IoQueryFullDriverPath(driver, &image)) return FALSE;
    ok = image.Length >= sizeof(L".sys") && image.Length + sizeof(WCHAR) <= image.MaximumLength &&
         !image.Buffer[image.Length / sizeof(WCHAR)] &&
         !_wcsicmp(image.Buffer + image.Length / sizeof(WCHAR) - 4, L".sys");
    ExFreePool(image.Buffer);
    if (!ok || IoOpenDriverRegistryKey(driver, DriverRegKeyParameters, KEY_SET_VALUE, 0, &key) != STATUS_ACCESS_DENIED ||
        IoOpenDriverRegistryKey(driver, DriverRegKeyPersistentState, KEY_READ, 1, &key) != STATUS_INVALID_PARAMETER)
        return FALSE;
    InitializeObjectAttributes(&attr, path, OBJ_CASE_INSENSITIVE | OBJ_KERNEL_HANDLE, NULL, NULL);
    if (create_key(&service, KEY_CREATE_SUB_KEY, &attr, 0, NULL, REG_OPTION_NON_VOLATILE, NULL)) return FALSE;
    InitializeObjectAttributes(&attr, &name, OBJ_CASE_INSENSITIVE | OBJ_KERNEL_HANDLE, service, NULL);
    ok = !create_key(&key, KEY_SET_VALUE, &attr, 0, NULL, REG_OPTION_NON_VOLATILE, NULL);
    ZwClose(service);
    if (!ok) return FALSE;
    ok = !set_value(key, &value, 0, REG_DWORD, &data, sizeof(data));
    ZwClose(key);
    RtlInitUnicodeString(&name, L"ZwQueryValueKey");
    query = MmGetSystemRoutineAddress(&name);
    if (!ok || !query || IoOpenDriverRegistryKey(driver, DriverRegKeyParameters, KEY_QUERY_VALUE, 0, &key))
        return FALSE;
    ok = !query(key, &value, KeyValuePartialInformation, &result, sizeof(result), &size) &&
         result.info.Type == REG_DWORD && result.info.DataLength == sizeof(data) &&
         !memcmp(result.info.Data, &data, sizeof(data));
    ZwClose(key);
    if (!ok || IoOpenDriverRegistryKey(driver, DriverRegKeyPersistentState, KEY_QUERY_VALUE | KEY_SET_VALUE, 0, &key))
        return FALSE;
    ok = query(key, &value, KeyValuePartialInformation, &result, sizeof(result), &size) == STATUS_OBJECT_NAME_NOT_FOUND;
    ZwClose(key);
    return ok;
}

static void WINAPI unload( DRIVER_OBJECT *driver )
{
    (void)driver;
}

NTSTATUS WINAPI DriverEntry( DRIVER_OBJECT *driver, UNICODE_STRING *path )
{
    static WCHAR component[] = L"OrchardLookup";
    static const struct
    {
        const WCHAR *name;
        BOOL fallback;
    } keys[] =
    {
        { L"Wdf", FALSE }, { L"Kmdf", FALSE }, { component, TRUE },
        { L"Versions", FALSE }, { L"1", FALSE }, { L"15", TRUE }, { L"7", FALSE },
    };
    static const WCHAR missing_service[] = L"OrchardMissingWdfService";
    static const WCHAR embedded_nul[] = L"OrchardMissingWdfService\0junk";
    static const WCHAR forward_slash[] = L"Orchard/MissingWdfService";
    static const WCHAR backslash[] = L"Orchard\\MissingWdfService";
    static const struct
    {
        const char *name;
        ULONG type;
        const WCHAR *data;
        ULONG size;
    } cases[] =
    {
        { "embedded NUL", REG_SZ, embedded_nul, sizeof(embedded_nul) },
        { "unterminated", REG_SZ, missing_service, sizeof(missing_service) - sizeof(WCHAR) },
        { "empty", REG_SZ, L"", sizeof(L"") },
        { "forward slash", REG_SZ, forward_slash, sizeof(forward_slash) },
        { "backslash", REG_SZ, backslash, sizeof(backslash) },
        { "wrong type", REG_BINARY, missing_service, sizeof(missing_service) },
    };
    WCHAR absent[] = L"OrchardMissingLookup", invalid[] = L"OrchardLookup\\Versions";
    OBJECT_ATTRIBUTES attr;
    UNICODE_STRING name;
    HANDLE key, next;
    NTSTATUS status;
    ULONG i;
    BOOL passed;

    RtlInitUnicodeString( &name, L"ZwCreateKey" );
    create_key = MmGetSystemRoutineAddress( &name );
    RtlInitUnicodeString( &name, L"ZwSetValueKey" );
    set_value = MmGetSystemRoutineAddress( &name );
    if (!create_key || !set_value) return STATUS_PROCEDURE_NOT_FOUND;
    if ((status = check_hal_lookup())) return status;
    if (!check_driver_keys(driver, path)) return STATUS_ASSERTION_FAILURE;
    RtlInitUnicodeString( &name, L"\\Registry\\Machine\\System\\CurrentControlSet\\Control" );
    InitializeObjectAttributes( &attr, &name, OBJ_CASE_INSENSITIVE | OBJ_KERNEL_HANDLE, NULL, NULL );
    if ((status = ZwOpenKey( &key, KEY_CREATE_SUB_KEY, &attr )))
    {
        DbgPrint( "wdf lookup: opening Control failed, %#lx\n", (ULONG)status );
        return status;
    }
    for (i = 0; i < sizeof(keys) / sizeof(*keys); ++i)
    {
        RtlInitUnicodeString( &name, keys[i].name );
        InitializeObjectAttributes( &attr, &name, OBJ_CASE_INSENSITIVE | OBJ_KERNEL_HANDLE, key, NULL );
        status = create_key( &next, KEY_WRITE, &attr, 0, NULL, REG_OPTION_NON_VOLATILE, NULL );
        ZwClose( key );
        if (status)
        {
            DbgPrint( "wdf lookup: creating %ls failed, %#lx\n", keys[i].name, (ULONG)status );
            return status;
        }
        key = next;
        if (i == 1 && !check_diagnostics( key ))
        {
            ZwClose( key );
            DbgPrint( "wdf lookup: invalid or updated diagnostic DWORD was mishandled\n" );
            return STATUS_UNSUCCESSFUL;
        }
        /* Malformed leaf data must not fall back to a valid name for a missing service. */
        if (keys[i].fallback && (status = set_service( key, REG_SZ, missing_service, sizeof(missing_service) )))
        {
            ZwClose( key );
            DbgPrint( "wdf lookup: setting fallback at %ls failed, %#lx\n", keys[i].name, (ULONG)status );
            return status;
        }
    }

    passed = check_bind( driver, path, "absent component", absent, STATUS_OBJECT_NAME_NOT_FOUND );
    if (WdfVersionBind( driver, path, NULL, NULL ) != STATUS_INVALID_PARAMETER) passed = FALSE;
    {
        WDF_BIND_INFO bad = {0};
        void *globals = driver;
        if (WdfVersionBind( driver, path, &bad, &globals ) != STATUS_INVALID_PARAMETER || globals) passed = FALSE;
    }
    if (!check_bind( driver, path, "empty component", L"", STATUS_INVALID_PARAMETER )) passed = FALSE;
    if (!check_bind( driver, path, "component with backslash", invalid, STATUS_INVALID_PARAMETER )) passed = FALSE;
    for (i = 0; i < sizeof(cases) / sizeof(*cases); ++i)
    {
        status = set_service( key, cases[i].type, cases[i].data, cases[i].size );
        if (status)
        {
            DbgPrint( "wdf lookup: writing %s Service failed, %#lx\n", cases[i].name, (ULONG)status );
            passed = FALSE;
        }
        else if (!check_bind( driver, path, cases[i].name, component, STATUS_INVALID_PARAMETER )) passed = FALSE;
    }
    ZwClose( key );

    if (!passed) return STATUS_UNSUCCESSFUL;
    driver->DriverUnload = unload;
    DbgPrint( "wdf lookup: all failure cases passed\n" );
    return STATUS_SUCCESS;
}

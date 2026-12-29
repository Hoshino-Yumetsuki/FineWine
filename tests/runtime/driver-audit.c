/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Parameter construction only, in a disposable Wine driver host. No audit
 * events are submitted. Do not load this test in a Windows kernel.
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

#define COUNT(a) (sizeof(a) / sizeof((a)[0]))
#define CHECK(expr) do { if (!(expr)) { \
    DbgPrint("audit: line %u: %s\n", (unsigned int)__LINE__, #expr); \
    return STATUS_ASSERTION_FAILURE; \
} } while (0)

/* Use the toolchain's DDK, not a private copy of the ABI. */
C_ASSERT(SE_MAX_AUDIT_PARAMETERS == 32 && SE_MAX_GENERIC_AUDIT_PARAMETERS == 28);
C_ASSERT(sizeof(SE_ADT_PARAMETER_TYPE) == 4);
C_ASSERT(SeAdtParmTypeUlong == 3 && SeAdtParmTypeSid == 4 && SeAdtParmTypePtr == 11);
C_ASSERT(SeAdtParmTypeGuid == 13 && SeAdtParmTypeHexInt64 == 15 && SeAdtParmTypeLogonIdEx == 35);
C_ASSERT(FIELD_OFFSET(SE_ADT_PARAMETER_ARRAY_ENTRY, Length) == 4);
C_ASSERT(FIELD_OFFSET(SE_ADT_PARAMETER_ARRAY_ENTRY, Data) == 8);
C_ASSERT(FIELD_OFFSET(SE_ADT_PARAMETER_ARRAY_ENTRY, Address) == 8 + 2 * sizeof(void *));
C_ASSERT(sizeof(SE_ADT_PARAMETER_ARRAY_ENTRY) == (sizeof(void *) == 8 ? 32 : 20));
C_ASSERT(FIELD_OFFSET(SE_ADT_PARAMETER_ARRAY, ParameterCount) == 8);
C_ASSERT(FIELD_OFFSET(SE_ADT_PARAMETER_ARRAY, FlatSubCategoryId) == 16);
C_ASSERT(FIELD_OFFSET(SE_ADT_PARAMETER_ARRAY, Type) == 18);
C_ASSERT(FIELD_OFFSET(SE_ADT_PARAMETER_ARRAY, Flags) == 20);
C_ASSERT(FIELD_OFFSET(SE_ADT_PARAMETER_ARRAY, Parameters) == 24);
C_ASSERT(sizeof(SE_ADT_PARAMETER_ARRAY) == (sizeof(void *) == 8 ? 1048 : 664));

static struct guarded_array
{
    SE_ADT_PARAMETER_ARRAY_ENTRY before;
    SE_ADT_PARAMETER_ARRAY array;
    SE_ADT_PARAMETER_ARRAY_ENTRY after;
} actual, expected;

static BOOLEAN matches(void)
{
    return RtlCompareMemory(&actual, &expected, sizeof(actual)) == sizeof(actual);
}

/* Change only the expected slot. Check both words even for a short value. */
static BOOLEAN updated(ULONG index, SE_ADT_PARAMETER_TYPE type, ULONG length, ULONGLONG value, void *address)
{
    SE_ADT_PARAMETER_ARRAY_ENTRY *entry = &expected.array.Parameters[index];

    entry->Type = type;
    entry->Length = length;
    entry->Data[0] = (ULONG_PTR)value;
    entry->Data[1] = sizeof(void *) == 8 ? 0 : (ULONG)(value >> 32);
    entry->Address = address;
    return matches();
}

static BOOLEAN rejected(SE_ADT_PARAMETER_TYPE type, ULONG index, void *data, NTSTATUS status)
{
    return SeSetAuditParameter(&actual.array, type, index, data) == status && matches();
}

static void NTAPI unload(DRIVER_OBJECT *driver)
{
    (void)driver;
}

NTSTATUS NTAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *path)
{
    static const SE_ADT_PARAMETER_TYPE numbers[] = {SeAdtParmTypeUlong, SeAdtParmTypeHexUlong,
        SeAdtParmTypeUlongNoConv, SeAdtParmTypeMessage};
    static const SE_ADT_PARAMETER_TYPE times[] = {SeAdtParmTypeTime, SeAdtParmTypeDuration,
        SeAdtParmTypeDateTime, SeAdtParmTypeHexInt64};
    static const SE_ADT_PARAMETER_TYPE ids[] = {SeAdtParmTypeLuid, SeAdtParmTypeLogonId,
        SeAdtParmTypeLogonIdNoSid, SeAdtParmTypeLogonIdEx};
    static const SE_ADT_PARAMETER_TYPE empty[] = {SeAdtParmTypeNone, SeAdtParmTypeNoLogonId, SeAdtParmTypeNoUac};
    /* The borrowed objects have the same lifetime as the arrays. */
    static struct { SID base; ULONG extra; } sid = {{SID_REVISION, 2, {SECURITY_NT_AUTHORITY}, {32}}, 544};
    static SID single = {SID_REVISION, 1, {SECURITY_NT_AUTHORITY}, {18}};
    static GUID guid = {0x12345678, 0x9abc, 0xdef0, {1,2,3,4,5,6,7,8}};
    UNICODE_STRING text = RTL_CONSTANT_STRING(L"Orchard");
    SE_ADT_PARAMETER_ARRAY *array = &actual.array;
    const ULONG last = SE_MAX_AUDIT_PARAMETERS - 1;
    ULONG words[2] = {0, 0xfeedface};
    void *pointer = &guid;
    LARGE_INTEGER time;
    SID invalid = {0};
    LUID id;
    unsigned int i;

    (void)path;
    RtlFillMemory(&actual, sizeof(actual), 0xcc);
    array->ParameterCount = 0;
    array->Flags = SE_ADT_PARAMETER_WRITE_SYNCHRONOUS;
    expected = actual;

    /* Index is a slot, not an append operation or the generic event limit. */
    for (i = 0; i < COUNT(numbers); ++i)
    {
        words[0] = 0xf1234567;
        CHECK(SeSetAuditParameter(array, numbers[i], last, words) == STATUS_SUCCESS);
        words[0] = 0;
        CHECK(updated(last, numbers[i], 4, 0xf1234567, NULL));
    }
    array->ParameterCount = expected.array.ParameterCount = 1;
    CHECK(SeSetAuditParameter(array, SeAdtParmTypePtr, 0, &pointer) == STATUS_SUCCESS);
    pointer = NULL;
    CHECK(updated(0, SeAdtParmTypePtr, sizeof(pointer), (ULONG_PTR)&guid, NULL));
    CHECK(SeSetAuditParameter(array, SeAdtParmTypePtr, 0, &pointer) == STATUS_SUCCESS);
    CHECK(updated(0, SeAdtParmTypePtr, sizeof(pointer), 0, NULL));

    for (i = 0; i < COUNT(times); ++i)
    {
        time.QuadPart = 0x12345678abcdef01LL;
        CHECK(SeSetAuditParameter(array, times[i], 1, &time) == STATUS_SUCCESS);
        time.QuadPart = 0;
        CHECK(updated(1, times[i], 8, 0x12345678abcdef01ULL, NULL));
    }
    for (i = 0; i < COUNT(ids); ++i)
    {
        id.LowPart = 0x12345678;
        id.HighPart = -2;
        CHECK(SeSetAuditParameter(array, ids[i], 1, &id) == STATUS_SUCCESS);
        id.LowPart = id.HighPart = 0;
        CHECK(updated(1, ids[i], 8, 0xfffffffe12345678ULL, NULL));
    }
    /* The input can be part of the old slot. Snapshot it before clearing. */
    CHECK(SeSetAuditParameter(array, SeAdtParmTypeUlong, 1, array->Parameters[1].Data) == STATUS_SUCCESS);
    CHECK(updated(1, SeAdtParmTypeUlong, 4, 0x12345678, NULL));

    CHECK(SeSetAuditParameter(array, SeAdtParmTypeGuid, last, &guid) == STATUS_SUCCESS);
    CHECK(updated(last, SeAdtParmTypeGuid, sizeof(guid), 0, &guid));
    CHECK(SeSetAuditParameter(array, SeAdtParmTypeSid, 0, &sid.base) == STATUS_SUCCESS);
    CHECK(updated(0, SeAdtParmTypeSid, sizeof(sid), 0, &sid.base));
    CHECK(SeSetAuditParameter(array, SeAdtParmTypeLogonIdAsSid, 2, &single) == STATUS_SUCCESS);
    CHECK(updated(2, SeAdtParmTypeLogonIdAsSid, sizeof(single), 0, &single));
    guid.Data1 = 42;
    sid.base.SubAuthority[0] = 21;
    CHECK(((GUID *)array->Parameters[last].Address)->Data1 == 42);
    CHECK(((SID *)array->Parameters[0].Address)->SubAuthority[0] == 21);

    /* Reject a replacement without changing the old reference or its peers. */
    CHECK(SeSetAuditParameter(NULL, SeAdtParmTypeUlong, 0, words) == STATUS_INVALID_PARAMETER);
    CHECK(rejected(SeAdtParmTypeUlong, SE_MAX_AUDIT_PARAMETERS, words, STATUS_INVALID_PARAMETER));
    CHECK(rejected(SeAdtParmTypeUlong, ~0u, words, STATUS_INVALID_PARAMETER));
    CHECK(rejected(SeAdtParmTypeUlong, last, NULL, STATUS_INVALID_PARAMETER));
    CHECK(rejected(SeAdtParmTypeGuid, last, NULL, STATUS_INVALID_PARAMETER));
    CHECK(rejected((SE_ADT_PARAMETER_TYPE)-1, last, words, STATUS_INVALID_PARAMETER));
    CHECK(rejected((SE_ADT_PARAMETER_TYPE)36, last, words, STATUS_INVALID_PARAMETER));
    CHECK(rejected(SeAdtParmTypeString, last, &text, STATUS_NOT_SUPPORTED));
    CHECK(rejected(SeAdtParmTypeAccessMask, last, words, STATUS_NOT_SUPPORTED));
    CHECK(rejected(SeAdtParmTypeSid, last, &invalid, STATUS_INVALID_SID));
    invalid.Revision = SID_REVISION;
    invalid.SubAuthorityCount = SID_MAX_SUB_AUTHORITIES + 1;
    CHECK(rejected(SeAdtParmTypeLogonIdAsSid, last, &invalid, STATUS_INVALID_SID));
    array->Flags = expected.array.Flags = SE_ADT_PARAMETERS_SELF_RELATIVE;
    CHECK(rejected(SeAdtParmTypeGuid, last, &guid, STATUS_NOT_SUPPORTED));
    array->Flags = expected.array.Flags = 0;

    CHECK(SeSetAuditParameter(array, SeAdtParmTypeUlong, 0, &words[1]) == STATUS_SUCCESS);
    CHECK(updated(0, SeAdtParmTypeUlong, 4, 0xfeedface, NULL));
    for (i = 0; i < COUNT(empty); ++i)
    {
        CHECK(SeSetAuditParameter(array, empty[i], last, words) == STATUS_SUCCESS);
        CHECK(updated(last, empty[i], 0, 0, NULL));
    }
    CHECK(guid.Data1 == 42 && sid.base.SubAuthority[0] == 21);
    driver->DriverUnload = unload;
    return STATUS_SUCCESS;
}

/* SPDX-License-Identifier: LGPL-2.1-or-later
 * In a disposable Wine driver host, exercise registration only. Neither
 * callback should ever run. Do not load this test in a Windows kernel.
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

#define CHECK(expr) do { if (!(expr)) { \
    DbgPrint("bugcheck: line %u: %s\n", (unsigned int)__LINE__, #expr); \
    goto failed; \
} } while (0)

/* Compile against both Wine's DDK and the independent MinGW-w64 DDK. */
C_ASSERT(sizeof(KBUGCHECK_CALLBACK_REASON) == 4);
C_ASSERT(sizeof(KBUGCHECK_REASON_CALLBACK_RECORD) == (sizeof(void *) == 8 ? 48 : 28));
C_ASSERT(FIELD_OFFSET(KBUGCHECK_REASON_CALLBACK_RECORD, Entry) == 0);
C_ASSERT(FIELD_OFFSET(KBUGCHECK_REASON_CALLBACK_RECORD, CallbackRoutine) == 2 * sizeof(void *));
C_ASSERT(FIELD_OFFSET(KBUGCHECK_REASON_CALLBACK_RECORD, Component) == 3 * sizeof(void *));
C_ASSERT(FIELD_OFFSET(KBUGCHECK_REASON_CALLBACK_RECORD, Checksum) == 4 * sizeof(void *));
C_ASSERT(FIELD_OFFSET(KBUGCHECK_REASON_CALLBACK_RECORD, Reason) == 5 * sizeof(void *));
C_ASSERT(FIELD_OFFSET(KBUGCHECK_REASON_CALLBACK_RECORD, State) == 5 * sizeof(void *) + 4);
C_ASSERT(sizeof(((KBUGCHECK_REASON_CALLBACK_RECORD *)0)->State) == 1);
C_ASSERT(BufferEmpty == 0 && BufferInserted == 1 && KbCallbackSecondaryDumpData == 2);

static KBUGCHECK_REASON_CALLBACK_RECORD first, second;
static LONG called;

static void NTAPI callback(KBUGCHECK_CALLBACK_REASON reason, PKBUGCHECK_REASON_CALLBACK_RECORD record,
                           void *data, ULONG length)
{
    (void)reason; (void)record; (void)data; (void)length;
    InterlockedExchange(&called, 1);
}

static void NTAPI alternate(KBUGCHECK_CALLBACK_REASON reason, PKBUGCHECK_REASON_CALLBACK_RECORD record,
                            void *data, ULONG length)
{
    (void)reason; (void)record; (void)data; (void)length;
    InterlockedExchange(&called, 2);
}

static struct registration
{
    PKBUGCHECK_REASON_CALLBACK_ROUTINE routine;
    KBUGCHECK_CALLBACK_REASON reason;
    UCHAR component[16];
} registrations[] = {
    {callback,  KbCallbackSecondaryDumpData,          "Orchard"},
    {alternate, KbCallbackDumpIo,                     "OrchardIo"},
    {callback,  KbCallbackAddPages,                   "OrchardAdd"},
    {alternate, KbCallbackSecondaryMultiPartDumpData, "OrchardMulti"},
    {callback,  KbCallbackRemovePages,                "OrchardRemove"},
    {alternate, KbCallbackTriageDumpData,             "OrchardTriage"},
};
#define COUNT (sizeof(registrations) / sizeof(registrations[0]))

static BOOLEAN insert(KBUGCHECK_REASON_CALLBACK_RECORD *record, struct registration *reg)
{
    return KeRegisterBugCheckReasonCallback(record, reg->routine, reg->reason, reg->component);
}

static BOOLEAN matches(KBUGCHECK_REASON_CALLBACK_RECORD *record, struct registration *reg)
{
    return record->State == BufferInserted && record->CallbackRoutine == reg->routine &&
           record->Reason == reg->reason && record->Component == reg->component;
}

struct attempt
{
    KEVENT ready, *gate;
    HANDLE thread;
    struct registration *reg;
    NTSTATUS status;
    BOOLEAN won;
};

static void NTAPI worker(void *arg)
{
    struct attempt *a = arg;

    KeSetEvent(&a->ready, IO_NO_INCREMENT, FALSE);
    a->status = KeWaitForSingleObject(a->gate, Executive, KernelMode, FALSE, NULL);
    if (!a->status)
        a->won = a->reg ? insert(&first, a->reg) : KeDeregisterBugCheckReasonCallback(&first);
    PsTerminateSystemThread(a->status);
}

/* Release the contenders together. Even on partial creation join everyone
 * before reading the record, freeing the gate or returning from DriverEntry. */
static BOOLEAN race(BOOLEAN remove)
{
    struct attempt attempts[COUNT] = {0};
    unsigned int i, started, winners = 0, winner = 0;
    OBJECT_ATTRIBUTES attr;
    BOOLEAN ok = TRUE;
    KEVENT gate;

    InitializeObjectAttributes(&attr, NULL, OBJ_KERNEL_HANDLE, NULL, NULL);
    KeInitializeEvent(&gate, NotificationEvent, FALSE);
    for (started = 0; started < COUNT; ++started)
    {
        struct attempt *a = &attempts[started];
        a->gate = &gate;
        KeInitializeEvent(&a->ready, NotificationEvent, FALSE);
        if (!remove) a->reg = &registrations[started];
        if (PsCreateSystemThread(&a->thread, SYNCHRONIZE, &attr, NULL, NULL, worker, a)) break;
    }
    for (i = 0; i < started; ++i)
        if (KeWaitForSingleObject(&attempts[i].ready, Executive, KernelMode, FALSE, NULL)) ok = FALSE;
    KeSetEvent(&gate, IO_NO_INCREMENT, FALSE);
    for (i = 0; i < started; ++i)
    {
        if (ZwWaitForSingleObject(attempts[i].thread, FALSE, NULL)) ok = FALSE;
        if (ZwClose(attempts[i].thread) || attempts[i].status) ok = FALSE;
        if (attempts[i].won) { ++winners; winner = i; }
    }
    if (!ok || started != COUNT || winners != 1) return FALSE;
    return remove ? first.State == BufferEmpty : matches(&first, &registrations[winner]);
}

static void NTAPI unload(DRIVER_OBJECT *driver)
{
    (void)driver;
    KeDeregisterBugCheckReasonCallback(&second);
}

NTSTATUS NTAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *path)
{
    KBUGCHECK_REASON_CALLBACK_RECORD *record = &first, *peer = &second, copy;
    unsigned int i;

    (void)path;
    /* The initializer sets only State. Stale fields are not a registration. */
    record->State = 0xff;
    record->CallbackRoutine = alternate;
    KeInitializeCallbackRecord(record);
    KeInitializeCallbackRecord(peer);
    CHECK(record->State == BufferEmpty && record->CallbackRoutine == alternate);
    CHECK(!KeDeregisterBugCheckReasonCallback(record));
    /* Wine rejects system-reserved reasons without consuming the record. */
    CHECK(!KeRegisterBugCheckReasonCallback(record, callback, KbCallbackInvalid, registrations[0].component));
    CHECK(!KeRegisterBugCheckReasonCallback(record, callback, KbCallbackReserved1, registrations[0].component));
    /* The MinGW DDK stops at KbCallbackTriageDumpData, before KbCallbackReserved2. */
    CHECK(!KeRegisterBugCheckReasonCallback(record, callback, (KBUGCHECK_CALLBACK_REASON)(KbCallbackTriageDumpData + 1),
                                            registrations[0].component));
    CHECK(record->State == BufferEmpty && record->CallbackRoutine == alternate);

    CHECK(insert(record, &registrations[0]));
    CHECK(matches(record, &registrations[0]));
    CHECK(!insert(record, &registrations[0]));
    CHECK(!insert(record, &registrations[1]));
    CHECK(matches(record, &registrations[0]));
    /* Equal contents do not make this the original registration address. */
    copy = *record;
    CHECK(!KeDeregisterBugCheckReasonCallback(&copy));
    CHECK(insert(peer, &registrations[0]));
    CHECK(KeDeregisterBugCheckReasonCallback(record));
    CHECK(!KeDeregisterBugCheckReasonCallback(record));
    CHECK(matches(peer, &registrations[0]));

    /* Reuse the same storage without zeroing it or disturbing the peer. */
    for (i = 0; i < COUNT; ++i)
    {
        CHECK(insert(record, &registrations[i]));
        CHECK(matches(record, &registrations[i]));
        CHECK(KeDeregisterBugCheckReasonCallback(record));
        CHECK(record->State == BufferEmpty && !record->CallbackRoutine && !record->Component);
    }
    KeInitializeCallbackRecord(record);
    CHECK(race(FALSE));
    CHECK(race(TRUE));
    CHECK(!KeDeregisterBugCheckReasonCallback(record));
    CHECK(matches(peer, &registrations[0]));
    CHECK(KeDeregisterBugCheckReasonCallback(peer));
    CHECK(insert(peer, &registrations[1])); /* removed by DriverUnload */
    CHECK(!called);
    driver->DriverUnload = unload;
    return STATUS_SUCCESS;

failed:
    KeDeregisterBugCheckReasonCallback(record);
    KeDeregisterBugCheckReasonCallback(peer);
    return STATUS_ASSERTION_FAILURE;
}

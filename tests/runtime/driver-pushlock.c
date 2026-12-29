/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Self-contained WDM push lock probe. A failed check fails service startup.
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

enum mode { READER, WRITER };

static void (NTAPI *init_lock)(ULONG_PTR *);
static void (FASTCALL *acquire[2])(ULONG_PTR *, ULONG);
static BOOLEAN (FASTCALL *try_acquire[2])(ULONG_PTR *, ULONG);
static void (FASTCALL *release[2])(ULONG_PTR *, ULONG);

#ifdef EX_DEFAULT_PUSH_LOCK_FLAGS
/* Exercise the actual imports with the updated Wine DDK. */
C_ASSERT(sizeof(EX_PUSH_LOCK) == sizeof(void *));
#define DDI(name) name
#else
/* Older MinGW import libraries don't provide the *Ex entry points. */
static void *lookup(const WCHAR *name)
{
    UNICODE_STRING str;
    RtlInitUnicodeString(&str, name);
    return MmGetSystemRoutineAddress(&str);
}
#define DDI(name) lookup(L## #name)
#endif

struct contention
{
    ULONG_PTR left, lock, right;
    enum mode owner, waiter;
    KEVENT ready, entered;
    ULONG value;
    BOOLEAN worker_ok;
};

/* Do not return on failure with a live thread, a held lock or APCs disabled. */
#define EXPECT(expr) do { if (!(expr)) { \
    DbgPrint("pushlock: owner %u waiter %u line %u: %s\n", test->owner, test->waiter, __LINE__, #expr); \
    failed = TRUE; \
} } while (0)

static BOOLEAN in_critical_region(void)
{
    return KeAreApcsDisabled() && !KeAreAllApcsDisabled();
}

static void NTAPI contend(void *arg)
{
    struct contention *test = arg;
    BOOLEAN before = KeAreApcsDisabled(), failed = FALSE, got;

    KeEnterCriticalRegion();
    got = try_acquire[READER](&test->lock, 0);
    EXPECT(got == (test->owner == READER));
    EXPECT(in_critical_region());
    if (got) release[READER](&test->lock, 0);

    /* Dropping a second reader must not drop the first one's ownership. */
    got = try_acquire[WRITER](&test->lock, 0);
    EXPECT(!got);
    EXPECT(in_critical_region());
    if (got) release[WRITER](&test->lock, 0);

    KeSetEvent(&test->ready, IO_NO_INCREMENT, FALSE);
    acquire[test->waiter](&test->lock, 0);
    EXPECT(in_critical_region());
    if (test->owner == WRITER) EXPECT(test->value == 42);
    KeSetEvent(&test->entered, IO_NO_INCREMENT, FALSE);
    release[test->waiter](&test->lock, 0);
    EXPECT(in_critical_region());
    KeLeaveCriticalRegion();
    EXPECT(KeAreApcsDisabled() == before && !KeAreAllApcsDisabled());
    test->worker_ok = !failed;
    PsTerminateSystemThread(STATUS_SUCCESS);
}

static NTSTATUS wait_event(KEVENT *event, ULONG ms)
{
    LARGE_INTEGER timeout;
    timeout.QuadPart = -(LONGLONG)ms * 10000;
    return KeWaitForSingleObject(event, Executive, KernelMode, FALSE, &timeout);
}

static NTSTATUS test_pair(enum mode owner, enum mode waiter)
{
    struct contention data = {0}, *test = &data;
    BOOLEAN before = KeAreApcsDisabled(), failed = FALSE, got;
    OBJECT_ATTRIBUTES attr;
    ULONG_PTR other = 0;
    NTSTATUS status;
    HANDLE thread;

    test->owner = owner;
    test->waiter = waiter;
    test->left = test->lock = test->right = ~(ULONG_PTR)0;
    init_lock(&test->lock);
    EXPECT(!test->lock && test->left == ~(ULONG_PTR)0 && test->right == ~(ULONG_PTR)0);
    if (failed) return STATUS_ASSERTION_FAILURE;

    KeInitializeEvent(&test->ready, NotificationEvent, FALSE);
    KeInitializeEvent(&test->entered, NotificationEvent, FALSE);
    InitializeObjectAttributes(&attr, NULL, OBJ_KERNEL_HANDLE, NULL, NULL);
    KeEnterCriticalRegion();
    got = try_acquire[owner](&test->lock, 0);
    EXPECT(got == TRUE);
    if (!got)
    {
        KeLeaveCriticalRegion();
        return STATUS_ASSERTION_FAILURE;
    }
    EXPECT(in_critical_region());
    got = try_acquire[WRITER](&other, 0);
    EXPECT(got == TRUE);
    if (got) release[WRITER](&other, 0);

    status = PsCreateSystemThread(&thread, SYNCHRONIZE, &attr, NULL, NULL, contend, test);
    if (!status)
    {
        /* Start the exclusion interval only after the nonblocking probes. */
        EXPECT(!wait_event(&test->ready, 5000));
        if (owner == READER && waiter == READER) EXPECT(!wait_event(&test->entered, 5000));
        else EXPECT(wait_event(&test->entered, 50) == STATUS_TIMEOUT);
        if (owner == WRITER) test->value = 42;
    }
    release[owner](&test->lock, 0);
    EXPECT(in_critical_region());
    KeLeaveCriticalRegion();
    EXPECT(KeAreApcsDisabled() == before && !KeAreAllApcsDisabled());
    if (status) return status;

    EXPECT(!wait_event(&test->entered, 5000));
    /* Even on timeout, never unload the driver under a blocked worker. */
    EXPECT(!ZwWaitForSingleObject(thread, FALSE, NULL));
    EXPECT(!ZwClose(thread));
    EXPECT(test->worker_ok);

    /* Both owners must be gone, including after a contended handoff. */
    KeEnterCriticalRegion();
    got = try_acquire[WRITER](&test->lock, 0);
    EXPECT(got == TRUE);
    if (got) release[WRITER](&test->lock, 0);
    KeLeaveCriticalRegion();
    EXPECT(KeAreApcsDisabled() == before && !KeAreAllApcsDisabled());
    EXPECT(test->left == ~(ULONG_PTR)0 && test->right == ~(ULONG_PTR)0);
    return failed ? STATUS_ASSERTION_FAILURE : STATUS_SUCCESS;
}

static void NTAPI unload(DRIVER_OBJECT *driver)
{
    (void)driver;
}

NTSTATUS NTAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *registry)
{
    NTSTATUS status;
    (void)registry;

    init_lock = DDI(ExInitializePushLock);
    acquire[READER] = DDI(ExAcquirePushLockSharedEx);
    acquire[WRITER] = DDI(ExAcquirePushLockExclusiveEx);
    try_acquire[READER] = DDI(ExTryAcquirePushLockSharedEx);
    try_acquire[WRITER] = DDI(ExTryAcquirePushLockExclusiveEx);
    release[READER] = DDI(ExReleasePushLockSharedEx);
    release[WRITER] = DDI(ExReleasePushLockExclusiveEx);
    if (!init_lock || !acquire[READER] || !acquire[WRITER] || !try_acquire[READER] ||
        !try_acquire[WRITER] || !release[READER] || !release[WRITER]) return STATUS_PROCEDURE_NOT_FOUND;

    if ((status = test_pair(READER, READER))) return status;
    if ((status = test_pair(READER, WRITER))) return status;
    if ((status = test_pair(WRITER, READER))) return status;
    if ((status = test_pair(WRITER, WRITER))) return status;
    driver->DriverUnload = unload;
    return STATUS_SUCCESS;
}

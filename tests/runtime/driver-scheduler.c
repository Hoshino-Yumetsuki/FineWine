/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Check driver-visible processor groups, broadcasts, guarded regions and timers.
 * A failed invariant stops the service before the harness reports success.
 */
#ifdef __MINGW32__
#define SINGLE_GROUP_LEGACY_API 1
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

#define CHECK(expr) do { if (!(expr)) { DbgPrint("scheduler: line %u: %s\n", __LINE__, #expr); \
                                        return STATUS_ASSERTION_FAILURE; } } while (0)

static NTSTATUS (NTAPI *query_thread)(HANDLE, THREADINFOCLASS, void *, ULONG, ULONG *);
static NTSTATUS (NTAPI *set_thread)(HANDLE, THREADINFOCLASS, void *, ULONG);

#ifdef __MINGW32__
/* AMD64 DDK headers inline a privileged CR8 read. Use the exported DDI. */
static KIRQL (NTAPI *current_irql)(void);
#else
#define current_irql KeGetCurrentIrql
#endif

static KAFFINITY current_mask(void)
{
    GROUP_AFFINITY affinity;
    if (query_thread((HANDLE)(LONG_PTR)-2, ThreadGroupInformation, &affinity, sizeof(affinity), NULL) ||
        affinity.Group) return 0;
    return affinity.Mask;
}

struct broadcast
{
    HANDLE caller;
    LONG hits[8 * sizeof(KAFFINITY)];
    LONG errors;
};

static ULONG_PTR NTAPI visit_processor(ULONG_PTR context)
{
    struct broadcast *call = (struct broadcast *)context;
    PROCESSOR_NUMBER number;
    ULONG cpu = KeGetCurrentProcessorNumberEx(&number);

    if (cpu >= 8 * sizeof(KAFFINITY) || number.Group || number.Reserved || number.Number != cpu ||
        KeGetCurrentProcessorNumberEx(NULL) != cpu || current_irql() != IPI_LEVEL)
        InterlockedIncrement(&call->errors);
    else InterlockedIncrement(&call->hits[cpu]);
    return PsGetCurrentThreadId() == call->caller ? context ^ cpu : 0;
}

static ULONGLONG (NTAPI *query_interrupt)(void);

static NTSTATUS test_clocks(void)
{
    ULONGLONG (NTAPI *query_awake)(void);
    void (NTAPI *query_ticks)(LARGE_INTEGER *);
    void (NTAPI *resolution)(ULONG *, ULONG *, ULONG *);
    NTSTATUS (NTAPI *nt_resolution)(ULONG *, ULONG *, ULONG *);
    ULONG longest, shortest, current, nt_longest, nt_shortest, nt_current;
    ULONG increment = KeQueryTimeIncrement();
    ULONGLONG before, after, awake, initial;
    LARGE_INTEGER ticks, delay;
    UNICODE_STRING name;

    RtlInitUnicodeString(&name, L"KeQueryInterruptTime");
    query_interrupt = MmGetSystemRoutineAddress(&name);
    RtlInitUnicodeString(&name, L"KeQueryUnbiasedInterruptTime");
    query_awake = MmGetSystemRoutineAddress(&name);
    RtlInitUnicodeString(&name, L"KeQueryTickCount");
    query_ticks = MmGetSystemRoutineAddress(&name);
    RtlInitUnicodeString(&name, L"ExQueryTimerResolution");
    resolution = MmGetSystemRoutineAddress(&name);
    RtlInitUnicodeString(&name, L"ZwQueryTimerResolution");
    nt_resolution = MmGetSystemRoutineAddress(&name);
    CHECK(query_interrupt && query_awake && query_ticks && resolution && nt_resolution);
    CHECK(!nt_resolution(&nt_longest, &nt_shortest, &nt_current));
    resolution(&longest, &shortest, &current);
    CHECK(longest == nt_longest && shortest == nt_shortest && current == nt_current);
    CHECK(shortest && shortest <= current && current <= longest && increment);
    initial = query_awake();
    before = query_interrupt();
    delay.QuadPart = -500000;
    CHECK(!KeDelayExecutionThread(KernelMode, FALSE, &delay));
    awake = query_awake();
    after = query_interrupt();
    CHECK(initial && awake > initial && awake <= after && after > before);
    before = after;
    query_ticks(&ticks);
    after = query_interrupt();
    CHECK((ULONGLONG)ticks.QuadPart * increment <= after &&
          (ULONGLONG)ticks.QuadPart * increment + increment > before);
    return STATUS_SUCCESS;
}

static NTSTATUS test_processors(void)
{
    GROUP_AFFINITY original, inner, requested = {.Mask = 1}, invalid = {.Mask = 1, .Group = 1}, saved;
    ULONG count = KeQueryActiveProcessorCountEx(ALL_PROCESSOR_GROUPS), i, source;
    KAFFINITY mask = KeQueryGroupAffinity(0), before = current_mask();
    PROCESSOR_NUMBER number;

    CHECK(count && count <= 8 * sizeof(mask) && count == KeQueryActiveProcessorCountEx(0));
    CHECK(before && mask && mask == KeQueryActiveProcessors() && !KeQueryGroupAffinity(1));
    CHECK(!KeQueryGroupAffinity(ALL_PROCESSOR_GROUPS));
    for (i = 0; i < count; ++i)
    {
        CHECK(!KeGetProcessorNumberFromIndex(i, &number));
        CHECK(!number.Reserved && !number.Group && number.Number == i && (mask & ((KAFFINITY)1 << i)));
        CHECK(KeGetProcessorIndexFromNumber(&number) == i);
    }
    CHECK(KeGetProcessorNumberFromIndex(count, &number) == STATUS_INVALID_PARAMETER);
    CHECK(KeGetProcessorNumberFromIndex(~(ULONG)0, &number) == STATUS_INVALID_PARAMETER);
    number.Number = 0;
    number.Reserved = 1;
    CHECK(KeGetProcessorIndexFromNumber(&number) == INVALID_PROCESSOR_INDEX);
    number.Reserved = 0;
    number.Group = 1;
    CHECK(KeGetProcessorIndexFromNumber(&number) == INVALID_PROCESSOR_INDEX);
    number.Group = 0;
    number.Number = count;
    CHECK(KeGetProcessorIndexFromNumber(&number) == INVALID_PROCESSOR_INDEX);

    KeSetSystemGroupAffinityThread(&requested, &original);
    CHECK(!original.Mask && !original.Group && current_mask() == 1);
    saved = invalid;
    KeSetSystemGroupAffinityThread(&invalid, &saved);
    CHECK(!saved.Mask && !saved.Group && current_mask() == 1);
    invalid.Group = 0;
    invalid.Mask = 0;
    saved = requested;
    KeSetSystemGroupAffinityThread(&invalid, &saved);
    CHECK(!saved.Mask && current_mask() == 1);
    if (mask != ~(KAFFINITY)0)
    {
        invalid.Mask = ~mask | 1;
        KeSetSystemGroupAffinityThread(&invalid, &saved);
        CHECK(!saved.Mask && current_mask() == 1);
    }
    requested.Mask = mask;
    KeSetSystemGroupAffinityThread(&requested, &inner);
    CHECK(inner.Mask == 1 && !inner.Group && current_mask() == mask);
    CHECK(KeSetSystemAffinityThreadEx(1) == mask);
    KeRevertToUserAffinityThreadEx(mask);
    CHECK(current_mask() == mask);
    KeRevertToUserGroupAffinityThread(&inner);
    CHECK(current_mask() == 1);

    for (source = 0; source < count; source += count > 1 ? count - 1 : 1)
    {
        struct broadcast call = {0};
        ULONG_PTR context = (ULONG_PTR)&call;

        requested.Mask = (KAFFINITY)1 << source;
        KeSetSystemGroupAffinityThread(&requested, NULL);
        CHECK(current_mask() == requested.Mask && KeGetCurrentProcessorNumberEx(NULL) == source);
        call.caller = PsGetCurrentThreadId();
        CHECK(KeIpiGenericCall(visit_processor, context) == (context ^ source));
        CHECK(!call.errors && current_mask() == requested.Mask && current_irql() == PASSIVE_LEVEL);
        for (i = 0; i < 8 * sizeof(mask); ++i) CHECK(call.hits[i] == (i < count));
    }
    KeRevertToUserGroupAffinityThread(&original);
    CHECK(current_mask() == before);
    KeRevertToUserGroupAffinityThread(&inner);
    CHECK(current_mask() == before);

    if (count > 1)
    {
        GROUP_AFFINITY user = {.Mask = before == 1 ? 2 : 1};
        requested.Mask = mask;
        KeSetSystemGroupAffinityThread(&requested, &original);
        CHECK(!set_thread((HANDLE)(LONG_PTR)-2, ThreadGroupInformation, &user, sizeof(user)));
        CHECK(current_mask() == mask);
        KeRevertToUserGroupAffinityThread(&original);
        CHECK(current_mask() == user.Mask);
        user.Mask = before;
        CHECK(!set_thread((HANDLE)(LONG_PTR)-2, ThreadGroupInformation, &user, sizeof(user)));

        KeRevertToUserAffinityThreadEx(2);
        CHECK(!KeSetSystemAffinityThreadEx(0) && current_mask() == 2);
        KeRevertToUserAffinityThreadEx(2);
        CHECK(KeSetSystemAffinityThreadEx(1) == 2);
        CHECK(KeSetSystemAffinityThreadEx(~(KAFFINITY)0) == 1);
        KeRevertToUserAffinityThreadEx(~(KAFFINITY)0);
        CHECK(KeSetSystemAffinityThreadEx(1) == mask);
        KeRevertToUserAffinityThreadEx(0);
        CHECK(!KeSetSystemAffinityThreadEx(1));
        KeRevertToUserAffinityThread();
        CHECK(!KeSetSystemAffinityThreadEx(1));
        KeRevertToUserAffinityThread();
        CHECK(current_mask() == before);
    }
    return STATUS_SUCCESS;
}

struct contender
{
    KGUARDED_MUTEX mutex;
    BOOLEAN blocked, balanced, acquired;
};

static void NTAPI try_lock(void *arg)
{
    struct contender *test = arg;
    BOOLEAN before = KeAreApcsDisabled();
    test->blocked = !KeTryToAcquireGuardedMutex(&test->mutex);
    if (!test->blocked) KeReleaseGuardedMutex(&test->mutex);
    test->balanced = KeAreApcsDisabled() == before && !KeAreAllApcsDisabled();
    KeAcquireGuardedMutex(&test->mutex);
    test->acquired = KeAreApcsDisabled() && KeAreAllApcsDisabled();
    KeReleaseGuardedMutex(&test->mutex);
    test->balanced = test->balanced && KeAreApcsDisabled() == before && !KeAreAllApcsDisabled();
    PsTerminateSystemThread(STATUS_SUCCESS);
}

static NTSTATUS test_mutex(void)
{
    struct contender test = {0};
    BOOLEAN nested;
    OBJECT_ATTRIBUTES attr;
    KGUARDED_MUTEX other;
    LARGE_INTEGER delay;
    unsigned int i;
    HANDLE thread;

    CHECK(!KeAreApcsDisabled());
    KeInitializeGuardedMutex(&test.mutex);
    KeInitializeGuardedMutex(&other);
    KeEnterCriticalRegion();
    CHECK(KeAreApcsDisabled() && !KeAreAllApcsDisabled());
    CHECK(KeTryToAcquireGuardedMutex(&test.mutex));
    CHECK(KeAreAllApcsDisabled());
    InitializeObjectAttributes(&attr, NULL, OBJ_KERNEL_HANDLE, NULL, NULL);
    CHECK(!PsCreateSystemThread(&thread, SYNCHRONIZE, &attr, NULL, NULL, try_lock, &test));
    /* Wait for the blocking acquire to register before releasing. Join
     * even on timeout: the worker still holds the address of our stack. */
    delay.QuadPart = -10000;
    for (i = 0; i < 2000 && InterlockedCompareExchange(&test.mutex.Count, 0, 0) >= 0; ++i)
        KeDelayExecutionThread(KernelMode, FALSE, &delay);
    KeAcquireGuardedMutex(&other);
    KeReleaseGuardedMutex(&other);
    nested = KeAreAllApcsDisabled();
    KeReleaseGuardedMutex(&test.mutex);
    CHECK(!ZwWaitForSingleObject(thread, FALSE, NULL));
    CHECK(!ZwClose(thread) && i < 2000 && test.blocked && test.balanced && test.acquired);
    CHECK(nested && KeAreApcsDisabled() && !KeAreAllApcsDisabled());
    KeLeaveCriticalRegion();
    CHECK(KeTryToAcquireGuardedMutex(&test.mutex));
    CHECK(KeAreAllApcsDisabled() && KeAreApcsDisabled());
    KeReleaseGuardedMutex(&test.mutex);
    CHECK(!KeAreAllApcsDisabled() && !KeAreApcsDisabled());
    KeEnterGuardedRegion();
    KeAcquireGuardedMutexUnsafe(&other);
    KeReleaseGuardedMutexUnsafe(&other);
    CHECK(KeAreAllApcsDisabled());
    KeLeaveGuardedRegion();
    CHECK(!KeAreApcsDisabled());
    return STATUS_SUCCESS;
}

struct dpc_test
{
    KDPC first, second, removed;
    KEVENT ready;
    unsigned int order;
    BOOLEAN failed;
};

static void NTAPI visit_dpc(KDPC *dpc, void *context, void *arg1, void *arg2)
{
    struct dpc_test *test = context;
    if (arg1 != test || arg2 != dpc || dpc == &test->removed || current_irql() != DISPATCH_LEVEL ||
        !KeAreAllApcsDisabled()) test->failed = TRUE;
    test->order = 10 * test->order + (dpc == &test->first ? 1 : 2);
    if (test->order != 1) return;

    /* This callback owns the serial queue until it returns. */
    if (KeRemoveQueueDpc(dpc) || !KeInsertQueueDpc(&test->second, test, &test->second) ||
        KeInsertQueueDpc(&test->second, NULL, NULL) ||
        !KeInsertQueueDpc(&test->removed, test, &test->removed) ||
        !KeRemoveQueueDpc(&test->removed) || KeRemoveQueueDpc(&test->removed) ||
        !KeInsertQueueDpc(dpc, test, dpc)) test->failed = TRUE;
    KeSetEvent(&test->ready, IO_NO_INCREMENT, FALSE);
}

static void NTAPI timer_dpc(KDPC *dpc, void *context, void *arg1, void *arg2)
{
    struct dpc_test *test = context;
    if (current_irql() != DISPATCH_LEVEL || !KeAreAllApcsDisabled()) test->failed = TRUE;
    KeSetEvent(&test->ready, IO_NO_INCREMENT, FALSE);
}

#ifndef __MINGW32__
static void NTAPI broadcast_dpc(KDPC *dpc, void *context, void *done, void *barrier)
{
    LONG *visits = context;
    if (current_irql() == DISPATCH_LEVEL && dpc && dpc->DeferredContext == context &&
        dpc->DeferredRoutine == broadcast_dpc) InterlockedIncrement(visits);
    KeSignalCallDpcDone(done);
}
#endif

static NTSTATUS test_levels(void)
{
    struct dpc_test test = {0};
    KSPIN_LOCK spin = 0, queued = 0;
    KLOCK_QUEUE_HANDLE handle;
    FAST_MUTEX mutex;
    KTIMER timer;
    KIRQL old;
    LARGE_INTEGER due, timeout;
    NTSTATUS status;
#ifndef __MINGW32__
    LONG visits = 0;
    CHECK(KfRaiseIrql(APC_LEVEL) == PASSIVE_LEVEL && current_irql() == APC_LEVEL);
    CHECK(KfRaiseIrql(DISPATCH_LEVEL) == APC_LEVEL && current_irql() == DISPATCH_LEVEL);
    KfLowerIrql(APC_LEVEL);
    CHECK(current_irql() == APC_LEVEL && KeAreAllApcsDisabled());
    KfLowerIrql(PASSIVE_LEVEL);
    KeGenericCallDpc(broadcast_dpc, &visits);
    CHECK((ULONG)visits == KeQueryActiveProcessorCountEx(0));
#endif
    CHECK(current_irql() == PASSIVE_LEVEL && !KeAreAllApcsDisabled());
    ExInitializeFastMutex(&mutex);
    ExAcquireFastMutex(&mutex);
    CHECK(current_irql() == APC_LEVEL && KeAreAllApcsDisabled());
    KeAcquireSpinLock(&spin, &old);
    CHECK(old == APC_LEVEL && current_irql() == DISPATCH_LEVEL);
    KeAcquireInStackQueuedSpinLock(&queued, &handle);
    CHECK(handle.OldIrql == DISPATCH_LEVEL && current_irql() == DISPATCH_LEVEL);
    KeReleaseInStackQueuedSpinLock(&handle);
    CHECK(current_irql() == DISPATCH_LEVEL);
    KeReleaseSpinLock(&spin, old);
    CHECK(current_irql() == APC_LEVEL);
    ExReleaseFastMutex(&mutex);
    CHECK(!KeAreAllApcsDisabled() && current_irql() == PASSIVE_LEVEL);

    KeInitializeTimer(&timer);
    KeInitializeDpc(&test.first, timer_dpc, &test);
    KeInitializeEvent(&test.ready, NotificationEvent, FALSE);
    due.QuadPart = -10000;
    timeout.QuadPart = -50000000;
    CHECK(ExTryToAcquireFastMutex(&mutex));
    CHECK(!ExTryToAcquireFastMutex(&mutex) && current_irql() == APC_LEVEL);
    KeSetTimer(&timer, due, &test.first);
    status = KeWaitForSingleObject(&test.ready, Executive, KernelMode, FALSE, &timeout);
    KeCancelTimer(&timer);
    CHECK(current_irql() == APC_LEVEL);
    ExReleaseFastMutex(&mutex);
    KeFlushQueuedDpcs();
    CHECK(!status && !test.failed && current_irql() == PASSIVE_LEVEL);
    return STATUS_SUCCESS;
}

static NTSTATUS test_deferred_calls(void)
{
    struct dpc_test test = {0};
    LARGE_INTEGER timeout;
    NTSTATUS status;

    KeInitializeEvent(&test.ready, NotificationEvent, FALSE);
    KeInitializeDpc(&test.first, visit_dpc, &test);
    KeInitializeDpc(&test.second, visit_dpc, &test);
    KeInitializeDpc(&test.removed, visit_dpc, &test);
    CHECK(KeInsertQueueDpc(&test.first, &test, &test.first));
    timeout.QuadPart = -50000000;
    status = KeWaitForSingleObject(&test.ready, Executive, KernelMode, FALSE, &timeout);
    KeFlushQueuedDpcs();
    if (status) KeFlushQueuedDpcs(); /* also drain requeues if the first callback ran late */
    CHECK(!status && !test.failed && test.order == 121);
    CHECK(!KeRemoveQueueDpc(&test.first) && !KeRemoveQueueDpc(&test.second));
    return STATUS_SUCCESS;
}

/* Resolve the DDIs at entry so the same PE can diagnose older runtimes. */
static PEX_TIMER (NTAPI *sched_ex_allocate)(PEXT_CALLBACK, void *, ULONG);
static BOOLEAN (NTAPI *sched_ex_set)(PEX_TIMER, LONGLONG, LONGLONG, PEXT_SET_PARAMETERS);
static BOOLEAN (NTAPI *sched_ex_cancel)(PEX_TIMER, PEXT_CANCEL_PARAMETERS);
static BOOLEAN (NTAPI *sched_ex_delete)(PEX_TIMER, BOOLEAN, BOOLEAN, PEXT_DELETE_PARAMETERS);

/* Relative due times and waits in 100 ns units. FAR exceeds the harness timeout. */
#define SCHED_EX_TIMER_SOON (-10000LL)
#define SCHED_EX_TIMER_FAR (-600000000LL)
#define SCHED_EX_TIMER_PERIOD 500000LL
#define SCHED_EX_TIMER_TIMEOUT (-50000000LL)

static NTSTATUS sched_ex_wait(void *object, LONGLONG interval)
{
    LARGE_INTEGER timeout;

    timeout.QuadPart = interval;
    return KeWaitForSingleObject(object, Executive, KernelMode, FALSE, &timeout);
}

static BOOLEAN (NTAPI *set_window)(KTIMER *, LARGE_INTEGER, ULONG, ULONG, KDPC *);
static BOOLEAN (NTAPI *read_timer)(KTIMER *);

C_ASSERT(sizeof(KTIMER) == (sizeof(void *) == 8 ? 64 : 40));
C_ASSERT(FIELD_OFFSET(KTIMER, Period) == (sizeof(void *) == 8 ? 60 : 36));

struct window_test
{
    KTIMER timer;
    ULONG guard;
    KDPC tick, replaced;
    KEVENT ready;
    LONG count, errors;
};

static void NTAPI window_tick(KDPC *dpc, void *context, void *arg1, void *arg2)
{
    struct window_test *test = context;
    LARGE_INTEGER due;
    LONG n;

    if (dpc != &test->tick || current_irql() != DISPATCH_LEVEL || !read_timer(&test->timer))
        InterlockedIncrement(&test->errors);
    n = InterlockedIncrement(&test->count);
    if (n == 1)
    {
        /* An expired one-shot is no longer pending. Rearm from its DPC. */
        due.QuadPart = -100000;
        if (set_window(&test->timer, due, 50, 10, dpc)) InterlockedIncrement(&test->errors);
    }
    if (n == 3)
    {
        if (!KeCancelTimer(&test->timer)) InterlockedIncrement(&test->errors);
        KeSetEvent(&test->ready, IO_NO_INCREMENT, FALSE);
    }
}

static NTSTATUS test_coalescable_timer(void)
{
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"KeSetCoalescableTimer");
    struct window_test test = {0};
    LARGE_INTEGER due;
    BOOLEAN first, replaced, cancelled;
    LONG drained;
    NTSTATUS status;

    set_window = MmGetSystemRoutineAddress(&name);
    if (!set_window) return STATUS_PROCEDURE_NOT_FOUND;
    RtlInitUnicodeString(&name, L"KeReadStateTimer");
    read_timer = MmGetSystemRoutineAddress(&name);
    if (!read_timer) return STATUS_PROCEDURE_NOT_FOUND;

    test.guard = 0x1537cafe;
    KeInitializeTimer(&test.timer);
    KeInitializeDpc(&test.tick, window_tick, &test);
    KeInitializeDpc(&test.replaced, window_tick, &test);
    KeInitializeEvent(&test.ready, NotificationEvent, FALSE);
    due.QuadPart = -2500000;
    first = set_window(&test.timer, due, 0, 0, &test.replaced);
    due.QuadPart = -100000;
    replaced = set_window(&test.timer, due, 0, 32, &test.tick);
    status = sched_ex_wait(&test.ready, SCHED_EX_TIMER_TIMEOUT);
    cancelled = KeCancelTimer(&test.timer);
    KeFlushQueuedDpcs();
    /* Even on timeout a DPC might have rearmed the timer during the flush. */
    if (status) { KeCancelTimer(&test.timer); KeFlushQueuedDpcs(); }
    CHECK(!first && replaced && !status && !cancelled && !test.errors);
    /* A fourth periodic tick could already be queued. No tick may arrive
     * after the cancellation and flush have both completed. */
    drained = test.count;
    CHECK(drained >= 3 && test.timer.Period == 50 && test.guard == 0x1537cafe);
    CHECK(read_timer(&test.timer) && !sched_ex_wait(&test.timer, 0) && read_timer(&test.timer));

    /* Reset a signaled timer, cancel before expiry, then wait beyond both
     * the cancelled deadline and the original replaced deadline. */
    due.QuadPart = -1500000;
    first = KeSetTimerEx(&test.timer, due, 0, &test.replaced);
    cancelled = KeCancelTimer(&test.timer);
    status = sched_ex_wait(&test.timer, -3500000);
    KeFlushQueuedDpcs();
    CHECK(!first && cancelled && status == STATUS_TIMEOUT && !read_timer(&test.timer));
    CHECK(!test.errors && test.count == drained);

    /* No DPC: an absolute time in the past signals a synchronization timer once. */
    KeInitializeTimerEx(&test.timer, SynchronizationTimer);
    due.QuadPart = 1;
    first = set_window(&test.timer, due, 0, 0, NULL);
    cancelled = KeCancelTimer(&test.timer);
    CHECK(!first && !cancelled && read_timer(&test.timer));
    CHECK(!sched_ex_wait(&test.timer, 0) && !read_timer(&test.timer));
    CHECK(sched_ex_wait(&test.timer, 0) == STATUS_TIMEOUT);
    CHECK(test.guard == 0x1537cafe);
    return STATUS_SUCCESS;
}

/* Hold the host's serial DPC queue until the first tick has been published.
 * Cancelling a periodic timer removes future ticks, not the queued KDPC. */
struct queued_tick
{
    KTIMER timer;
    KDPC producer, tick;
    LONG calls;
    BOOLEAN cancelled, ready;
};

static void NTAPI queued_tick_proc(KDPC *dpc, void *context, void *arg1, void *arg2)
{
    struct queued_tick *test = context;
    if (test->ready && current_irql() == DISPATCH_LEVEL) InterlockedIncrement(&test->calls);
    else InterlockedExchange(&test->calls, -1);
}

static void NTAPI queue_tick(KDPC *dpc, void *context, void *arg1, void *arg2)
{
    struct queued_tick *test = context;
    LARGE_INTEGER due;

    due.QuadPart = 0;
    if (set_window(&test->timer, due, 60000, 0, &test->tick)) return;
    test->cancelled = KeCancelTimer(&test->timer);
    /* A second expiration of the same KDPC must not create a second entry. */
    if (KeSetTimer(&test->timer, due, &test->tick) || KeCancelTimer(&test->timer)) return;
    test->ready = !test->calls && read_timer(&test->timer);
}

static NTSTATUS test_queued_tick(void)
{
    struct queued_tick test = {0};

    KeInitializeTimer(&test.timer);
    KeInitializeDpc(&test.producer, queue_tick, &test);
    KeInitializeDpc(&test.tick, queued_tick_proc, &test);
    CHECK(KeInsertQueueDpc(&test.producer, NULL, NULL));
    KeFlushQueuedDpcs(); /* producer */
    KeCancelTimer(&test.timer);
    KeFlushQueuedDpcs(); /* timer DPC, including one queued after the first barrier */
    CHECK(test.cancelled && test.ready && test.calls == 1);
    return STATUS_SUCCESS;
}

static NTSTATUS check_waitable_ex_timer(PEX_TIMER timer, ULONG flags)
{
    LARGE_INTEGER timeout;
    KEVENT peer;
    void *objects[] = {&peer, timer};

    KeInitializeEvent(&peer, SynchronizationEvent, FALSE);
    CHECK(sched_ex_wait(timer, 0) == STATUS_TIMEOUT);
    CHECK(!sched_ex_cancel(timer, NULL));
    CHECK(!sched_ex_set(timer, SCHED_EX_TIMER_FAR, 0, NULL));
    CHECK(sched_ex_cancel(timer, NULL));
    CHECK(!sched_ex_cancel(timer, NULL));
    CHECK(sched_ex_wait(timer, 0) == STATUS_TIMEOUT);

    CHECK(!sched_ex_set(timer, SCHED_EX_TIMER_FAR, 0, NULL));
    CHECK(sched_ex_set(timer, SCHED_EX_TIMER_SOON, 0, NULL));
    timeout.QuadPart = SCHED_EX_TIMER_TIMEOUT;
    CHECK(KeWaitForMultipleObjects(2, objects, WaitAny, Executive, KernelMode, FALSE, &timeout, NULL) == STATUS_WAIT_1);
    CHECK(!sched_ex_cancel(timer, NULL));
    CHECK(sched_ex_wait(timer, 0) == (flags ? STATUS_SUCCESS : STATUS_TIMEOUT));
    KeSetEvent(&peer, IO_NO_INCREMENT, FALSE);
    CHECK(!sched_ex_set(timer, 0, 0, NULL));
    timeout.QuadPart = SCHED_EX_TIMER_TIMEOUT;
    CHECK(KeWaitForMultipleObjects(2, objects, WaitAll, Executive, KernelMode, FALSE, &timeout, NULL) == STATUS_SUCCESS);
    CHECK(!KeReadStateEvent(&peer));
    CHECK(sched_ex_wait(timer, 0) == (flags ? STATUS_SUCCESS : STATUS_TIMEOUT));
    CHECK(!sched_ex_set(timer, SCHED_EX_TIMER_FAR, 0, NULL));
    CHECK(sched_ex_wait(timer, 0) == STATUS_TIMEOUT);
    return STATUS_SUCCESS;
}

static NTSTATUS test_waitable_ex_timer(ULONG flags)
{
    PEX_TIMER timer = sched_ex_allocate(NULL, NULL, flags);
    BOOLEAN canceled;
    NTSTATUS status;

    if (!timer) return STATUS_INSUFFICIENT_RESOURCES;
    status = check_waitable_ex_timer(timer, flags);
    canceled = sched_ex_delete(timer, TRUE, FALSE, NULL);
    if (status) return status;
    CHECK(canceled);
    return STATUS_SUCCESS;
}

struct sched_ex_timer_test
{
    PEX_TIMER timer;
    KEVENT ready, drained;
    KSPIN_LOCK lock;
    KDPC tail;
    LONG failed;
    unsigned int calls;
    BOOLEAN rearm, stopping;
};

/* DriverEntry runs the callback probes serially. Don't lend them its stack. */
static struct sched_ex_timer_test sched_ex_test;

static void NTAPI sched_ex_dpc_tail(KDPC *dpc, void *context, void *arg1, void *arg2)
{
    KeSetEvent(context, IO_NO_INCREMENT, FALSE);
}

static void NTAPI sched_ex_expired(PEX_TIMER timer, void *context)
{
    struct sched_ex_timer_test *test = &sched_ex_test;
    KIRQL irql = current_irql();

    if (context != test || timer != test->timer || irql != DISPATCH_LEVEL || !KeAreAllApcsDisabled())
    {
        InterlockedIncrement(&test->failed);
        if (irql <= DISPATCH_LEVEL) KeSetEvent(&test->ready, IO_NO_INCREMENT, FALSE);
        return;
    }

    KeAcquireSpinLockAtDpcLevel(&test->lock);
    ++test->calls;
    if (test->rearm && !test->stopping)
    {
        if (test->calls == 1) sched_ex_set(timer, SCHED_EX_TIMER_SOON, 0, NULL);
        if (test->calls == 2)
        {
            sched_ex_delete(timer, TRUE, FALSE, NULL);
            test->stopping = TRUE;
            /* Queue on this CPU so the marker runs after self-deletion. */
            if (!KeInsertQueueDpc(&test->tail, NULL, NULL)) InterlockedIncrement(&test->failed);
        }
    }
    if (test->calls == 2) KeSetEvent(&test->ready, IO_NO_INCREMENT, FALSE);
    KeReleaseSpinLockFromDpcLevel(&test->lock);
}

static NTSTATUS test_ex_timer_callbacks(BOOLEAN rearm)
{
    struct sched_ex_timer_test *test = &sched_ex_test;
    BOOLEAN was_set, self_deleted, drained;
    NTSTATUS status;
    KIRQL old;

    memset(test, 0, sizeof(*test));
    test->rearm = rearm;
    KeInitializeSpinLock(&test->lock);
    KeInitializeEvent(&test->ready, NotificationEvent, FALSE);
    KeInitializeEvent(&test->drained, NotificationEvent, FALSE);
    KeInitializeDpc(&test->tail, sched_ex_dpc_tail, &test->drained);
    if (!(test->timer = sched_ex_allocate(sched_ex_expired, test, 0))) return STATUS_INSUFFICIENT_RESOURCES;
    was_set = sched_ex_set(test->timer, SCHED_EX_TIMER_SOON, rearm ? 0 : SCHED_EX_TIMER_PERIOD, NULL);
    status = sched_ex_wait(&test->ready, SCHED_EX_TIMER_TIMEOUT);

    /* Also on timeout, exclude a rearm or self-delete before taking ownership
     * of the timer. Do not wait for the callback while holding its lock. */
    KeAcquireSpinLock(&test->lock, &old);
    self_deleted = test->stopping;
    test->stopping = TRUE;
    KeReleaseSpinLock(&test->lock, old);
    if (!self_deleted) sched_ex_delete(test->timer, TRUE, TRUE, NULL);
    KeFlushQueuedDpcs();

    drained = !self_deleted || KeReadStateEvent(&test->drained);
    if (!drained)
    {
        /* Don't leave the marker queued if the flush returned too early. */
        if (sched_ex_wait(&test->drained, SCHED_EX_TIMER_TIMEOUT)) KeRemoveQueueDpc(&test->tail);
        KeFlushQueuedDpcs();
    }
    CHECK(drained);
    CHECK(!was_set);
    CHECK(status == STATUS_SUCCESS);
    CHECK(!test->failed);
    if (rearm) CHECK(self_deleted && test->calls == 2);
    else CHECK(test->calls >= 2);
    return STATUS_SUCCESS;
}

/* Hold the host's DPC queue with the producer itself. Observe both expirations
 * with zero-time polls at DISPATCH_LEVEL; never block waiting for another DPC. */
struct queued_expirations
{
    PEX_TIMER timer;
    KDPC producer, marker;
    unsigned int order, signals, deleted;
    BOOLEAN failed;
};

static void NTAPI record_expiration(PEX_TIMER timer, void *context)
{
    struct queued_expirations *test = context;
    if (timer != test->timer || current_irql() != DISPATCH_LEVEL) test->failed = TRUE;
    test->order = test->order * 10 + 1;
}

static void NTAPI record_marker(KDPC *dpc, void *context, void *arg1, void *arg2)
{
    struct queued_expirations *test = context;
    test->order = test->order * 10 + 2;
}

static void NTAPI record_deletion(void *context)
{
    struct queued_expirations *test = context;
    if (current_irql() != DISPATCH_LEVEL || test->order != 121) test->failed = TRUE;
    ++test->deleted;
}

static void NTAPI queue_expirations(KDPC *dpc, void *context, void *arg1, void *arg2)
{
    struct queued_expirations *test = context;
    ULONGLONG start = query_interrupt();
    NTSTATUS status;

    while (test->signals < 2)
    {
        /* An absolute due time in the past. The prior set must have expired. */
        if (sched_ex_set(test->timer, 1, 0, NULL)) return;
        do
        {
            status = sched_ex_wait(test->timer, 0);
            if (query_interrupt() - start > 10000000) return;
        } while (status == STATUS_TIMEOUT);
        if (status) return;
        if (++test->signals == 1 && !KeInsertQueueDpc(&test->marker, NULL, NULL)) return;
    }
}

static NTSTATUS test_queued_expirations(void)
{
    EXT_DELETE_PARAMETERS cleanup = {0};
    struct queued_expirations test = {0};
    BOOLEAN cancelled;
    unsigned int order;

    if (!(test.timer = sched_ex_allocate(record_expiration, &test, 0))) return STATUS_INSUFFICIENT_RESOURCES;
    cleanup.DeleteCallback = record_deletion;
    cleanup.DeleteContext = &test;
    KeInitializeDpc(&test.producer, queue_expirations, &test);
    KeInitializeDpc(&test.marker, record_marker, &test);
    KeInsertQueueDpc(&test.producer, NULL, NULL);
    KeFlushQueuedDpcs(); /* producer */
    KeFlushQueuedDpcs(); /* both expirations and the intervening marker */
    order = test.order;
    cancelled = sched_ex_delete(test.timer, TRUE, TRUE, &cleanup);
    CHECK(test.signals == 2);
    CHECK(order == 121);
    CHECK(!cancelled && !test.failed && test.deleted == 1);
    return STATUS_SUCCESS;
}

static NTSTATUS test_ex_timers(void)
{
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"ExAllocateTimer");
    NTSTATUS status;

    sched_ex_allocate = MmGetSystemRoutineAddress(&name);
    RtlInitUnicodeString(&name, L"ExSetTimer");
    sched_ex_set = MmGetSystemRoutineAddress(&name);
    RtlInitUnicodeString(&name, L"ExCancelTimer");
    sched_ex_cancel = MmGetSystemRoutineAddress(&name);
    RtlInitUnicodeString(&name, L"ExDeleteTimer");
    sched_ex_delete = MmGetSystemRoutineAddress(&name);
    if (!sched_ex_allocate || !sched_ex_set || !sched_ex_cancel || !sched_ex_delete)
        return STATUS_PROCEDURE_NOT_FOUND;

    if ((status = test_waitable_ex_timer(0))) return status;
    if ((status = test_waitable_ex_timer(EX_TIMER_NOTIFICATION))) return status;
    if ((status = test_queued_expirations())) return status;
    if ((status = test_ex_timer_callbacks(FALSE))) return status;
    return test_ex_timer_callbacks(TRUE);
}

static void NTAPI unload(DRIVER_OBJECT *driver)
{
    (void)driver;
}

NTSTATUS NTAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *registry)
{
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"ZwQueryInformationThread");
    NTSTATUS status;

    (void)registry;
    query_thread = MmGetSystemRoutineAddress(&name);
    RtlInitUnicodeString(&name, L"ZwSetInformationThread");
    set_thread = MmGetSystemRoutineAddress(&name);
    if (!query_thread || !set_thread) return STATUS_PROCEDURE_NOT_FOUND;
#ifdef __MINGW32__
    RtlInitUnicodeString(&name, L"KeGetCurrentIrql");
    current_irql = MmGetSystemRoutineAddress(&name);
    if (!current_irql) return STATUS_PROCEDURE_NOT_FOUND;
#endif
    if ((status = test_clocks())) return status;
    if ((status = test_levels())) return status;
    if ((status = test_processors())) return status;
    if ((status = test_mutex())) return status;
    if ((status = test_deferred_calls())) return status;
    if ((status = test_coalescable_timer())) return status;
    if ((status = test_queued_tick())) return status;
    if ((status = test_ex_timers())) return status;
    driver->DriverUnload = unload;
    return STATUS_SUCCESS;
}

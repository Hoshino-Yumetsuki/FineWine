/* SPDX-License-Identifier: LGPL-2.1-or-later
 * OrchardFexProbe, AMD64 Wine only. Call once at PASSIVE_LEVEL in DriverEntry,
 * before publishing the device. Count is a Wine invariant, not a WDM contract.
 */
#ifndef ORCHARD_FEX_X64_MUTEX_H
#define ORCHARD_FEX_X64_MUTEX_H

#include <ntddk.h>

struct orchard_mutex_test
{
    KGUARDED_MUTEX mutex;
    void (FASTCALL *release)(PKGUARDED_MUTEX);
    BOOLEAN (FASTCALL *try_acquire)(PKGUARDED_MUTEX);
#ifdef ORCHARD_FEX_MUTEX_CONTENTION
    NTSTATUS (NTAPI *delay)(KPROCESSOR_MODE, BOOLEAN, PLARGE_INTEGER);
    NTSTATUS (NTAPI *terminate)(NTSTATUS);
    volatile LONG phase;
    NTSTATUS owner_status;
#endif
};

#define ORCHARD_MUTEX_DDI(dest, name) do { \
    UNICODE_STRING symbol = RTL_CONSTANT_STRING(L## #name); \
    (dest) = MmGetSystemRoutineAddress(&symbol); \
    if (!(dest)) { DbgPrint("OrchardFexProbe: missing " #name "\n"); missing = TRUE; } \
} while (0)

#ifdef ORCHARD_FEX_MUTEX_CONTENTION
/* Isolated probe builds only, with an external host timeout. KeAcquire has
 * no cancel operation. Only the caller can block on it, never the worker. */
enum orchard_mutex_phase { ORCHARD_STARTING, ORCHARD_HELD, ORCHARD_RELEASING, ORCHARD_ABORT };

static NTSTATUS orchard_mutex_wait(struct orchard_mutex_test *test, volatile LONG *word, LONG wanted)
{
    LARGE_INTEGER tick;
    unsigned int i;

    tick.QuadPart = -10000; /* one millisecond per poll */
    for (i = 0; i < 2000; ++i)
    {
        if (InterlockedCompareExchange(&test->phase, 0, 0) == ORCHARD_ABORT) return STATUS_ASSERTION_FAILURE;
        if (InterlockedCompareExchange(word, 0, 0) == wanted) return STATUS_SUCCESS;
        if (test->delay(KernelMode, FALSE, &tick) != STATUS_SUCCESS) return STATUS_UNSUCCESSFUL;
    }
    return STATUS_IO_TIMEOUT;
}

static void NTAPI orchard_mutex_owner(void *arg)
{
    struct orchard_mutex_test *test = arg;

    test->owner_status = STATUS_ASSERTION_FAILURE;
    if (test->try_acquire(&test->mutex))
    {
        if (InterlockedCompareExchange(&test->phase, ORCHARD_HELD, ORCHARD_STARTING) == ORCHARD_STARTING)
        {
            /* Do not release on a mere 'about to acquire' notification. Wine
             * decrements Count from zero to -1 when it registers the waiter. */
            test->owner_status = orchard_mutex_wait(test, &test->mutex.Count, -1);
            if (!test->owner_status) InterlockedExchange(&test->phase, ORCHARD_RELEASING);
        }
        test->release(&test->mutex);
    }
    if (test->owner_status) InterlockedExchange(&test->phase, ORCHARD_ABORT);
    test->terminate(test->owner_status);
}

static NTSTATUS orchard_mutex_contend(struct orchard_mutex_test *test, void (FASTCALL *acquire)(PKGUARDED_MUTEX))
{
    NTSTATUS (NTAPI *create)(PHANDLE, ULONG, POBJECT_ATTRIBUTES, HANDLE, PCLIENT_ID, PKSTART_ROUTINE, PVOID);
    NTSTATUS (NTAPI *wait)(HANDLE, BOOLEAN, PLARGE_INTEGER);
    NTSTATUS (NTAPI *close_thread)(HANDLE);
    BOOLEAN missing = FALSE;
    OBJECT_ATTRIBUTES attr;
    NTSTATUS status, joined;
    LARGE_INTEGER limit;
    HANDLE thread;

    ORCHARD_MUTEX_DDI(create, PsCreateSystemThread);
    ORCHARD_MUTEX_DDI(test->terminate, PsTerminateSystemThread);
    ORCHARD_MUTEX_DDI(test->delay, KeDelayExecutionThread);
    ORCHARD_MUTEX_DDI(wait, ZwWaitForSingleObject);
    ORCHARD_MUTEX_DDI(close_thread, ZwClose);
    if (missing) return STATUS_PROCEDURE_NOT_FOUND;

    InitializeObjectAttributes(&attr, NULL, OBJ_KERNEL_HANDLE, NULL, NULL);
    status = create(&thread, SYNCHRONIZE, &attr, NULL, NULL, orchard_mutex_owner, test);
    if (status) return status;
    status = orchard_mutex_wait(test, &test->phase, ORCHARD_HELD);
    if (!status)
    {
        if (test->try_acquire(&test->mutex))
        {
            test->release(&test->mutex);
            status = STATUS_ASSERTION_FAILURE;
        }
        else if (test->mutex.Count != 0) status = STATUS_ASSERTION_FAILURE;
        else
        {
            acquire(&test->mutex);
            if (test->phase != ORCHARD_RELEASING || test->mutex.Count != 0) status = STATUS_ASSERTION_FAILURE;
            test->release(&test->mutex);
        }
    }
    if (status) InterlockedExchange(&test->phase, ORCHARD_ABORT);

    /* Never return stack storage or unload code while the worker can use it.
     * A timeout is a failure, not permission to detach or kill the thread. */
    limit.QuadPart = -50000000;
    joined = wait(thread, FALSE, &limit);
    if (joined != STATUS_SUCCESS)
    {
        DbgPrint("OrchardFexProbe: guarded mutex worker join failed (%#lx), draining\n", joined);
        status = joined == STATUS_TIMEOUT ? STATUS_IO_TIMEOUT : STATUS_UNSUCCESSFUL;
        while (wait(thread, FALSE, NULL) != STATUS_SUCCESS) test->delay(KernelMode, FALSE, &limit);
    }
    if (close_thread(thread)) return STATUS_UNSUCCESSFUL;
    if (test->owner_status) return test->owner_status;
    return status;
}
#endif

static NTSTATUS test_guarded_mutex(void)
{
    struct orchard_mutex_test test = {0};
    void (FASTCALL *initialize)(PKGUARDED_MUTEX);
    void (FASTCALL *acquire)(PKGUARDED_MUTEX);
    BOOLEAN missing = FALSE, recursive, valid;

    ORCHARD_MUTEX_DDI(initialize, KeInitializeGuardedMutex);
    ORCHARD_MUTEX_DDI(acquire, KeAcquireGuardedMutex);
    ORCHARD_MUTEX_DDI(test.release, KeReleaseGuardedMutex);
    ORCHARD_MUTEX_DDI(test.try_acquire, KeTryToAcquireGuardedMutex);
    if (missing) return STATUS_PROCEDURE_NOT_FOUND;

    initialize(&test.mutex);
    if (test.mutex.Count != FM_LOCK_BIT) goto failed;
    acquire(&test.mutex);
    valid = test.mutex.Count == 0;
    recursive = test.try_acquire(&test.mutex);
    valid = valid && !recursive && test.mutex.Count == 0;
    if (recursive) test.release(&test.mutex);
    test.release(&test.mutex);
    if (!valid || test.mutex.Count != FM_LOCK_BIT) goto failed;

#ifdef ORCHARD_FEX_MUTEX_CONTENTION
    NTSTATUS status = orchard_mutex_contend(&test, acquire);
    if (status)
    {
        DbgPrint("OrchardFexProbe: guarded mutex contention failed (%#lx)\n", status);
        return status;
    }
#endif
    if (test.mutex.Count != FM_LOCK_BIT || !test.try_acquire(&test.mutex)) goto failed;
    valid = test.mutex.Count == 0;
    test.release(&test.mutex);
    if (valid && test.mutex.Count == FM_LOCK_BIT) return STATUS_SUCCESS;

failed:
    DbgPrint("OrchardFexProbe: guarded mutex exclusion or count failed (count %ld)\n", test.mutex.Count);
    return STATUS_ASSERTION_FAILURE;
}

#undef ORCHARD_MUTEX_DDI
#endif

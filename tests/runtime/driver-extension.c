/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Per-driver extension storage, including referenced but unregistered objects.
 */
#ifdef __MINGW32__
#include <ntifs.h>
NTSTATUS NTAPI IoCreateDriver(UNICODE_STRING *, PDRIVER_INITIALIZE);
void NTAPI IoDeleteDriver(DRIVER_OBJECT *);
#else
#include <stdarg.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <windef.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntddk.h>
#endif

#define CHECK(x) do { if (!(x)) { DbgPrint("extension: line %u: %s\n", __LINE__, #x); \
                                  return STATUS_ASSERTION_FAILURE; } } while (0)
#define WORKERS 8

struct attempt
{
    DRIVER_OBJECT *driver;
    KEVENT *gate;
    HANDLE thread;
    NTSTATUS status;
    void *allocated, *found;
};

static int key;
static DRIVER_OBJECT *child;
static BOOLEAN fail_entry;

static void NTAPI allocate(void *arg)
{
    struct attempt *a = arg;

    a->status = KeWaitForSingleObject(a->gate, Executive, KernelMode, FALSE, NULL);
    if (!a->status)
    {
        a->allocated = a;
        a->status = IoAllocateDriverObjectExtension(a->driver, &key, sizeof(void *), &a->allocated);
        a->found = IoGetDriverObjectExtension(a->driver, &key);
    }
    PsTerminateSystemThread(a->status);
}

static NTSTATUS race(DRIVER_OBJECT *driver)
{
    struct attempt attempts[WORKERS] = {0};
    unsigned int i, started, winners = 0;
    OBJECT_ATTRIBUTES attr;
    BOOLEAN joined = TRUE;
    KEVENT gate;
    void **slot;

    InitializeObjectAttributes(&attr, NULL, OBJ_KERNEL_HANDLE, NULL, NULL);
    KeInitializeEvent(&gate, NotificationEvent, FALSE);
    for (started = 0; started < WORKERS; ++started)
    {
        struct attempt *a = &attempts[started];
        a->driver = driver;
        a->gate = &gate;
        a->status = STATUS_PENDING;
        if (PsCreateSystemThread(&a->thread, SYNCHRONIZE, &attr, NULL, NULL, allocate, a)) break;
    }
    KeSetEvent(&gate, IO_NO_INCREMENT, FALSE);
    for (i = 0; i < started; ++i)
    {
        if (ZwWaitForSingleObject(attempts[i].thread, FALSE, NULL)) joined = FALSE;
        if (ZwClose(attempts[i].thread)) joined = FALSE;
    }
    CHECK(joined && started == WORKERS);
    slot = IoGetDriverObjectExtension(driver, &key);
    CHECK(slot && !*slot);
    for (i = 0; i < started; ++i)
    {
        struct attempt *a = &attempts[i];
        CHECK(a->found == slot);
        if (a->status == STATUS_SUCCESS)
        {
            CHECK(a->allocated == slot);
            ++winners;
        }
        else CHECK(a->status == STATUS_OBJECT_NAME_COLLISION && !a->allocated);
    }
    CHECK(winners == 1);
    *slot = driver;
    return STATUS_SUCCESS;
}

static NTSTATUS NTAPI init_child(DRIVER_OBJECT *driver, UNICODE_STRING *path)
{
    void *value;
    (void)path;
    CHECK(!IoGetDriverObjectExtension(driver, &key));
    CHECK(!IoAllocateDriverObjectExtension(driver, &key, sizeof(void *), &value));
    CHECK(value && !*(void **)value);
    *(void **)value = driver;
    ObfReferenceObject(driver);
    child = driver;
    return fail_entry ? STATUS_CANCELLED : STATUS_SUCCESS;
}

static BOOLEAN has_slot(DRIVER_OBJECT *driver)
{
    void **slot = IoGetDriverObjectExtension(driver, &key);
    return slot && *slot == driver;
}

static NTSTATUS reuse_name(DRIVER_OBJECT *parent)
{
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"\\Driver\\OrchardExtensionChild");
    DRIVER_OBJECT *old[3] = {0};
    NTSTATUS status = STATUS_ASSERTION_FAILURE, result;
    unsigned int i, j;

    for (i = 0; i < 3; ++i)
    {
        child = NULL;
        fail_entry = i == 1;
        result = IoCreateDriver(&name, init_child);
        old[i] = child;
        if (!result && child) IoDeleteDriver(child);
        if (!child || result != (fail_entry ? STATUS_CANCELLED : STATUS_SUCCESS)) goto done;
        for (j = 0; j <= i; ++j)
            if (!has_slot(old[j]) || (j < i && old[j] == child)) goto done;
        if (!has_slot(parent)) goto done;
    }
    status = STATUS_SUCCESS;

done:
    for (i = 0; i < 3; ++i) if (old[i]) ObDereferenceObjectDeferDelete(old[i]);
    return status;
}

static void NTAPI unload(DRIVER_OBJECT *driver)
{
    (void)driver;
}

NTSTATUS NTAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *path)
{
    void *data = driver, *other;
    unsigned char *bytes;
    unsigned int i;
    NTSTATUS status;

    (void)path;
    CHECK(!IoGetDriverObjectExtension(driver, NULL));
    status = IoAllocateDriverObjectExtension(driver, NULL, 100, &data);
    if (status) return status;
    CHECK(data && !((ULONG_PTR)data % MEMORY_ALLOCATION_ALIGNMENT));
    CHECK(data == IoGetDriverObjectExtension(driver, NULL));
    bytes = data;
    for (i = 0; i < 100; ++i) CHECK(!bytes[i]);
    bytes[0] = 41;
    bytes[99] = 42;
    other = data;
    CHECK(IoAllocateDriverObjectExtension(driver, NULL, 1, &other) == STATUS_OBJECT_NAME_COLLISION);
    CHECK(!other && !IoGetDriverObjectExtension(driver, (void *)1));
    CHECK(!IoAllocateDriverObjectExtension(driver, (void *)1, 7, &other));
    CHECK(other && other != data && other == IoGetDriverObjectExtension(driver, (void *)1));
#ifndef _WIN64
    other = driver;
    CHECK(IoAllocateDriverObjectExtension(driver, (void *)2, ~(ULONG)0, &other) == STATUS_INSUFFICIENT_RESOURCES);
    CHECK(!other && !IoGetDriverObjectExtension(driver, (void *)2));
#endif
    CHECK(!race(driver));
    CHECK(!reuse_name(driver));
    CHECK(data == IoGetDriverObjectExtension(driver, NULL) && bytes[0] == 41 && bytes[99] == 42);
    driver->DriverUnload = unload;
    return STATUS_SUCCESS;
}

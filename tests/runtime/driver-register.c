/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Native driver registration probe. Only run in a disposable Wine prefix.
 * Service startup fails on any assertion.
 */

#include <stdarg.h>
#include <windef.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntddk.h>
#include <ddk/ntifs.h>

#define CHECK(expr) do { if (!(expr)) { \
    DbgPrint("driver-register: line %u: %s\n", (unsigned int)__LINE__, #expr); \
    goto done; \
} } while (0)

struct registration_test
{
    KEVENT duplicate_done;
    HANDLE thread;
    NTSTATUS duplicate_status, event_status;
    DRIVER_OBJECT *first, *duplicate, *failed, *retry;
};

/* IoCreateDriver's initialization callback has no caller context. */
static struct registration_test *test;

static NTSTATUS reference_driver(UNICODE_STRING *name, DRIVER_OBJECT **driver)
{
    void *object = NULL;
    NTSTATUS status;

    status = ObReferenceObjectByName(name, OBJ_CASE_INSENSITIVE, NULL, 0, NULL, KernelMode, NULL, &object);
    *driver = object;
    return status;
}

static BOOL name_is_absent(UNICODE_STRING *name)
{
    DRIVER_OBJECT *driver;
    NTSTATUS status = reference_driver(name, &driver);

    if (status < 0 && !driver) return TRUE;
    DbgPrint("driver-register: expected no name, lookup returned %#lx (%p)\n", status, driver);
    if (NT_SUCCESS(status) && driver) ObDereferenceObject(driver);
    return FALSE;
}

static NTSTATUS WINAPI initialize_duplicate(DRIVER_OBJECT *driver, UNICODE_STRING *registry)
{
    (void)registry;
    ObfReferenceObject(driver);
    test->duplicate = driver;
    DbgPrint("driver-register: duplicate initialization callback ran\n");
    return STATUS_ACCESS_DENIED;
}

static void WINAPI create_duplicate(void *arg)
{
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"\\Driver\\oRCHARDsEEDLINGrEGISTRATION");
    struct registration_test *state = arg;

    state->duplicate_status = IoCreateDriver(&name, initialize_duplicate);
    KeSetEvent(&state->duplicate_done, IO_NO_INCREMENT, FALSE);
    PsTerminateSystemThread(STATUS_SUCCESS);
}

static NTSTATUS WINAPI initialize_first(DRIVER_OBJECT *driver, UNICODE_STRING *registry)
{
    LARGE_INTEGER timeout;
    OBJECT_ATTRIBUTES attr;
    HANDLE thread;
    NTSTATUS status;

    (void)registry;
    test->first = driver;
    InitializeObjectAttributes(&attr, NULL, OBJ_KERNEL_HANDLE, NULL, NULL);
    status = PsCreateSystemThread(&thread, SYNCHRONIZE, &attr, NULL, NULL, create_duplicate, test);
    if (status) return status;
    test->thread = thread;

    /* The contender must finish IoCreateDriver before this callback returns.
     * On timeout return anyway so DriverEntry can join outside the callback. */
    timeout.QuadPart = -5 * 10000000LL;
    test->event_status = KeWaitForSingleObject(&test->duplicate_done, Executive, KernelMode, FALSE, &timeout);
    return STATUS_SUCCESS;
}

static NTSTATUS WINAPI initialize_failure(DRIVER_OBJECT *driver, UNICODE_STRING *registry)
{
    (void)registry;
    ObfReferenceObject(driver);
    test->failed = driver;
    return STATUS_CANCELLED;
}

static NTSTATUS WINAPI initialize_retry(DRIVER_OBJECT *driver, UNICODE_STRING *registry)
{
    (void)registry;
    test->retry = driver;
    return STATUS_SUCCESS;
}

static void WINAPI unload(DRIVER_OBJECT *driver)
{
    (void)driver; /* DriverEntry tears down all test registrations. */
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *registry)
{
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"\\Driver\\OrchardSeedlingRegistration");
    UNICODE_STRING alias = RTL_CONSTANT_STRING(L"\\Driver\\oRCHARDsEEDLINGrEGISTRATION");
    DRIVER_OBJECT *first = NULL, *first_ref = NULL, *failed = NULL, *retry = NULL, *retry_ref = NULL;
    NTSTATUS status = STATUS_ASSERTION_FAILURE, create_status, lookup_status, wait_status, close_status;
    struct registration_test state = {0};

    (void)registry;
    test = &state;
    KeInitializeEvent(&state.duplicate_done, NotificationEvent, FALSE);
    create_status = IoCreateDriver(&name, initialize_first);
    if (NT_SUCCESS(create_status)) first = state.first;
    if (state.thread)
    {
        wait_status = ZwWaitForSingleObject(state.thread, FALSE, NULL);
        close_status = ZwClose(state.thread);
        CHECK(wait_status == STATUS_SUCCESS && close_status == STATUS_SUCCESS);
    }
    CHECK(create_status == STATUS_SUCCESS && first && state.thread);
    if (state.event_status)
        DbgPrint("driver-register: duplicate completion wait returned %#lx\n", state.event_status);
    CHECK(state.event_status == STATUS_SUCCESS);

    lookup_status = reference_driver(&alias, &first_ref);
    if (!NT_SUCCESS(lookup_status))
    {
        first_ref = NULL;
        DbgPrint("driver-register: original name lost after duplicate attempt: %#lx\n", lookup_status);
    }
    if (state.duplicate_status != STATUS_OBJECT_NAME_COLLISION)
        DbgPrint("driver-register: duplicate create returned %#lx, expected STATUS_OBJECT_NAME_COLLISION\n",
                 state.duplicate_status);
    CHECK(state.duplicate_status == STATUS_OBJECT_NAME_COLLISION);
    CHECK(!state.duplicate);
    CHECK(lookup_status == STATUS_SUCCESS && first_ref == first);

    IoDeleteDriver(first);
    first = NULL;
    CHECK(name_is_absent(&alias));

    create_status = IoCreateDriver(&name, initialize_failure);
    if (NT_SUCCESS(create_status)) failed = state.failed;
    CHECK(create_status == STATUS_CANCELLED);
    CHECK(state.failed && state.failed != first_ref);
    CHECK(name_is_absent(&name));

    create_status = IoCreateDriver(&name, initialize_retry);
    if (NT_SUCCESS(create_status)) retry = state.retry;
    CHECK(create_status == STATUS_SUCCESS && retry);
    lookup_status = reference_driver(&name, &retry_ref);
    if (!NT_SUCCESS(lookup_status)) retry_ref = NULL;
    CHECK(lookup_status == STATUS_SUCCESS && retry_ref == retry);

    /* A name can be reused while references to its prior objects are live. */
    CHECK(retry_ref != first_ref && retry_ref != state.failed);
    CHECK(RtlEqualUnicodeString(&first_ref->DriverName, &name, FALSE));
    CHECK(RtlEqualUnicodeString(&state.failed->DriverName, &name, FALSE));
    IoDeleteDriver(retry);
    retry = NULL;
    CHECK(name_is_absent(&name));
    CHECK(RtlEqualUnicodeString(&retry_ref->DriverName, &name, FALSE));

    driver->DriverUnload = unload;
    status = STATUS_SUCCESS;

done:
    if (retry) IoDeleteDriver(retry);
    if (failed) IoDeleteDriver(failed);
    if (state.duplicate && state.duplicate != first && NT_SUCCESS(state.duplicate_status))
        IoDeleteDriver(state.duplicate);
    if (first) IoDeleteDriver(first);
    if (retry_ref) ObDereferenceObject(retry_ref);
    if (state.duplicate) ObDereferenceObject(state.duplicate);
    if (state.failed) ObDereferenceObject(state.failed);
    if (first_ref) ObDereferenceObject(first_ref);
    test = NULL;
    return status;
}

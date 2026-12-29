/* SPDX-License-Identifier: LGPL-2.1-or-later
 * One image, four services. Only the controller is started by the SCM.
 * A provider named before both clients must still be unloaded last.
 */
#include <stdarg.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <windef.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntddk.h>
#include <wine/wdf.h>

#define KEY L"\\Registry\\Machine\\System\\CurrentControlSet\\Services\\"
#define REQUIRE(x) do { if (!(x)) { DbgPrint("driver-wdf: assertion at line %u: %s\n", __LINE__, #x); \
                                    return STATUS_ASSERTION_FAILURE; } } while (0)

NTSTATUS WINAPI WdfRegisterLibrary(WDF_LIBRARY_INFO *, UNICODE_STRING *, const UNICODE_STRING *);
NTSTATUS WINAPI WdfVersionBind(DRIVER_OBJECT *, UNICODE_STRING *, WDF_BIND_INFO *, void **);
NTSTATUS WINAPI WdfVersionUnbind(UNICODE_STRING *, WDF_BIND_INFO *, void *);

static UNICODE_STRING provider = RTL_CONSTANT_STRING(KEY L"OrchardLibrary");
static UNICODE_STRING first = RTL_CONSTANT_STRING(KEY L"OrchardUser1");
static UNICODE_STRING second = RTL_CONSTANT_STRING(KEY L"OrchardUser2");
static void *modern[444], *legacy[438], *slot;
static WDF_BIND_INFO indirect = {sizeof(indirect), L"OrchardBinding", {1,15,7}, 444, &slot, NULL};
static WDF_BIND_INFO direct = {sizeof(direct), L"OrchardBinding", {1,13,0}, 438, legacy, NULL};
static struct client
{
    DRIVER_OBJECT *driver;
    WDF_BIND_INFO *info;
    UNICODE_STRING *path;
    void *globals;
    BOOL registered;
} clients[] = {{NULL, &indirect, &first, NULL, FALSE}, {NULL, &direct, &second, NULL, FALSE}};

static unsigned int commissions, decommissions, registrations, removals, unloads;
static BOOL commissioned, finished, errors, gate, reject_unbind, reject_stop;
static enum { NORMAL, NO_LIBRARY, FAIL_COMMISSION, FAIL_PROVIDER, FAIL_REGISTER, FAIL_CLIENT,
              TERMINAL, FAIL_ENTRY_CLEANUP } mode;
static KEVENT entered, resume;
static NTSTATUS worker_result;

typedef ULONG (WINAPI *test_function)(struct client *, ULONG);
static ULONG WINAPI test_call(struct client *client, ULONG value)
{
    if (!commissioned || !client->registered) return 0;
    return value + (client == clients ? 1 : 2);
}

static NTSTATUS WINAPI commission(void)
{
    REQUIRE(!commissioned);
    ++commissions;
    if (mode == FAIL_COMMISSION) return STATUS_ACCESS_DENIED;
    commissioned = TRUE;
    return STATUS_SUCCESS;
}

static NTSTATUS WINAPI decommission(void)
{
    REQUIRE(commissioned && registrations == removals);
    if (reject_stop) return STATUS_CANCELLED;
    commissioned = FALSE;
    ++decommissions;
    return STATUS_SUCCESS;
}

static NTSTATUS WINAPI register_client(WDF_BIND_INFO *info, void **globals, void **context)
{
    struct { ULONG size; UNICODE_STRING *path; DRIVER_OBJECT *driver; } *data = *context;
    struct client *client = info == &indirect ? &clients[0] : &clients[1];
    LARGE_INTEGER timeout;

    REQUIRE(commissioned && data && data->size == sizeof(*data) && data->driver == client->driver);
    REQUIRE(data->path && RtlEqualUnicodeString(data->path, client->path, TRUE));
    REQUIRE(info == client->info && info->Module && !client->registered);
    if (mode == FAIL_REGISTER) return STATUS_ACCESS_DENIED;
    if (gate)
    {
        timeout.QuadPart = -50000000;
        KeSetEvent(&entered, IO_NO_INCREMENT, FALSE);
        REQUIRE(!KeWaitForSingleObject(&resume, Executive, KernelMode, FALSE, &timeout));
    }
    if (info == &indirect)
    {
        REQUIRE(info->FuncCount == 444 && info->FuncTable == &slot);
        modern[0] = modern[443] = test_call;
        *info->FuncTable = modern;
    }
    else
    {
        REQUIRE(info->FuncCount == 438 && info->FuncTable == legacy);
        info->FuncTable[0] = info->FuncTable[437] = test_call;
    }
    *globals = client;
    *context = client->driver;
    client->registered = TRUE;
    ++registrations;
    return STATUS_SUCCESS;
}

static NTSTATUS WINAPI unregister_client(WDF_BIND_INFO *info, void *globals)
{
    struct client *client = info == &indirect ? &clients[0] : &clients[1];

    REQUIRE(commissioned && client == globals && client->registered && info->Module);
    if (reject_unbind) return STATUS_CANCELLED;
    REQUIRE(WdfVersionUnbind(client->path, info, globals) == STATUS_DEVICE_BUSY);
    client->registered = FALSE;
    ++removals;
    return STATUS_SUCCESS;
}

static void WINAPI unload_provider(DRIVER_OBJECT *driver)
{
    UNICODE_STRING marker = RTL_CONSTANT_STRING(L"\\??\\C:\\OrchardBinding.done");
    OBJECT_ATTRIBUTES attr;
    IO_STATUS_BLOCK io;
    HANDLE file;

    (void)driver;
    if (commissioned || registrations != removals) errors = TRUE;
    ++unloads;
    if (!finished || errors || commissions != 5 || decommissions != 4 || registrations != 5 ||
        removals != 5 || unloads != 4 || direct.Module || indirect.Module) return;
    InitializeObjectAttributes(&attr, &marker, OBJ_KERNEL_HANDLE | OBJ_CASE_INSENSITIVE, NULL, NULL);
    if (!ZwCreateFile(&file, GENERIC_WRITE | SYNCHRONIZE, &attr, &io, NULL, FILE_ATTRIBUTE_NORMAL,
                      0, FILE_CREATE, FILE_NON_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT, NULL, 0))
        ZwClose(file);
}

static NTSTATUS start_provider(DRIVER_OBJECT *driver, UNICODE_STRING *path)
{
    WDF_LIBRARY_INFO library = {sizeof(library), commission, decommission, register_client, unregister_client,
                                {1,15,0}};
    NTSTATUS status;

    driver->DriverUnload = unload_provider;
    if (mode == NO_LIBRARY) return STATUS_SUCCESS;
    REQUIRE(WdfRegisterLibrary(&library, &first, NULL) == STATUS_INVALID_DEVICE_STATE);
    status = WdfRegisterLibrary(&library, path, NULL);
    if (status) return status;
    REQUIRE(WdfRegisterLibrary(&library, path, NULL) == STATUS_OBJECT_NAME_COLLISION);
    library.LibraryRegisterClient = NULL;
    return mode == FAIL_PROVIDER ? STATUS_CANCELLED : STATUS_SUCCESS;
}

static void WINAPI unload_client(DRIVER_OBJECT *driver)
{
    struct client *client = driver == clients[0].driver ? &clients[0] : &clients[1];
    if (!client->registered || client->driver != driver || !commissioned) errors = TRUE;
    /* One client explicitly unbinds. The loader must release the other one. */
    if (mode != TERMINAL && client == clients && WdfVersionUnbind(client->path, client->info, client->globals))
        errors = TRUE;
}

static NTSTATUS start_client(DRIVER_OBJECT *driver, UNICODE_STRING *path, struct client *client)
{
    WDF_BIND_INFO *info = client->info;
    void *other = driver;
    NTSTATUS status;
    test_function call;

    client->driver = driver;
    client->globals = driver;
    status = WdfVersionBind(driver, path, info, &client->globals);
    if (status)
    {
        REQUIRE(!client->globals && !info->Module);
        return status;
    }
    REQUIRE(client->globals == client && info->Module && client->registered);
    REQUIRE(WdfVersionBind(driver, path, info, &other) == STATUS_OBJECT_NAME_COLLISION && !other);
    REQUIRE(WdfVersionUnbind(path, info, driver) == STATUS_NOT_FOUND);
    call = client == clients ? ((void **)slot)[443] : legacy[437];
    REQUIRE(call && call(client->globals, 40) == (client == clients ? 41 : 42));
    driver->DriverUnload = unload_client;
    if (mode == FAIL_ENTRY_CLEANUP && client == clients) return STATUS_ACCESS_DENIED;
    return mode == FAIL_CLIENT ? STATUS_CANCELLED : STATUS_SUCCESS;
}

static void NTAPI load_worker(void *arg)
{
    worker_result = ZwLoadDriver(arg);
    PsTerminateSystemThread(STATUS_SUCCESS);
}

static BOOL race_registration(void)
{
    NTSTATUS status, stop = STATUS_UNSUCCESSFUL;
    OBJECT_ATTRIBUTES attr;
    LARGE_INTEGER timeout;
    HANDLE thread;

    gate = TRUE;
    worker_result = STATUS_PENDING;
    KeInitializeEvent(&entered, NotificationEvent, FALSE);
    KeInitializeEvent(&resume, NotificationEvent, FALSE);
    InitializeObjectAttributes(&attr, NULL, OBJ_KERNEL_HANDLE, NULL, NULL);
    if (PsCreateSystemThread(&thread, SYNCHRONIZE, &attr, NULL, NULL, load_worker, &first)) return FALSE;
    timeout.QuadPart = -50000000;
    status = KeWaitForSingleObject(&entered, Executive, KernelMode, FALSE, &timeout);
    if (!status) stop = ZwUnloadDriver(&provider);
    KeSetEvent(&resume, IO_NO_INCREMENT, FALSE);
    if (ZwWaitForSingleObject(thread, FALSE, NULL)) status = STATUS_UNSUCCESSFUL;
    ZwClose(thread);
    gate = FALSE;
    return !status && !worker_result && stop == STATUS_DEVICE_BUSY;
}

static void WINAPI unload_controller(DRIVER_OBJECT *driver)
{
    (void)driver;
    finished = TRUE;
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *path)
{
    UNICODE_STRING terminal = RTL_CONSTANT_STRING(KEY L"OrchardTerminal");
    UNICODE_STRING rollback = RTL_CONSTANT_STRING(KEY L"OrchardRollback");

    if (RtlEqualUnicodeString(path, &provider, TRUE)) return start_provider(driver, path);
    if (RtlEqualUnicodeString(path, &first, TRUE)) return start_client(driver, path, &clients[0]);
    if (RtlEqualUnicodeString(path, &second, TRUE)) return start_client(driver, path, &clients[1]);
    driver->DriverUnload = unload_controller;
    if (RtlEqualUnicodeString(path, &terminal, TRUE) || RtlEqualUnicodeString(path, &rollback, TRUE))
    {
        if (RtlEqualUnicodeString(path, &rollback, TRUE))
        {
            /* Failed entry returns its own error. The automatic unbind also
             * fails, so the SCM must record the irreversible cleanup error. */
            mode = FAIL_ENTRY_CLEANUP;
            reject_unbind = TRUE;
            REQUIRE(ZwLoadDriver(&first) == STATUS_ACCESS_DENIED);
            reject_unbind = FALSE;
            REQUIRE(!ZwLoadDriver(&second));
        }
        else
        {
            mode = TERMINAL;
            REQUIRE(!ZwLoadDriver(&first) && !ZwLoadDriver(&second));
            reject_unbind = TRUE;
            REQUIRE(ZwUnloadDriver(&first) == STATUS_CANCELLED);
            reject_unbind = FALSE;
        }
        /* A failed final cleanup must prevent both retry and name reuse. */
        REQUIRE(ZwLoadDriver(&first) == STATUS_DRIVER_FAILED_PRIOR_UNLOAD);
        REQUIRE(ZwUnloadDriver(&first) == STATUS_DRIVER_FAILED_PRIOR_UNLOAD);
        REQUIRE(WdfVersionUnbind(&first, &indirect, clients[0].globals) == STATUS_DRIVER_FAILED_PRIOR_UNLOAD);
        REQUIRE(!ZwUnloadDriver(&second) && removals == 1 && !direct.Module);
        REQUIRE(ZwUnloadDriver(&provider) == STATUS_DEVICE_BUSY && commissioned);
        REQUIRE(indirect.Module && clients[0].registered && !errors);
        DbgPrint("driver-wdf: final unbind failure blocked reuse without stopping sibling\n");
        return STATUS_SUCCESS;
    }
    mode = FAIL_COMMISSION;
    REQUIRE(ZwLoadDriver(&first) == STATUS_ACCESS_DENIED && commissions == 1 && !decommissions);
    mode = FAIL_PROVIDER;
    REQUIRE(ZwLoadDriver(&first) == STATUS_CANCELLED && commissions == 2 && decommissions == 1);
    mode = NO_LIBRARY;
    REQUIRE(ZwLoadDriver(&first) == STATUS_INVALID_DEVICE_STATE && !registrations);
    REQUIRE(!ZwUnloadDriver(&provider) && unloads == 1);
    mode = FAIL_REGISTER;
    REQUIRE(ZwLoadDriver(&first) == STATUS_ACCESS_DENIED && !registrations && commissioned);
    REQUIRE(!ZwUnloadDriver(&provider) && decommissions == 2 && unloads == 2);
    mode = FAIL_CLIENT;
    REQUIRE(ZwLoadDriver(&first) == STATUS_CANCELLED && registrations == 1 && removals == 1);
    mode = NORMAL;
    REQUIRE(race_registration());
    REQUIRE(!ZwLoadDriver(&second) && registrations == 3 && indirect.Module == direct.Module);
    REQUIRE(ZwUnloadDriver(&provider) == STATUS_DEVICE_BUSY);
    reject_unbind = TRUE;
    REQUIRE(WdfVersionUnbind(&first, &indirect, clients[0].globals) == STATUS_CANCELLED);
    reject_unbind = FALSE;
    REQUIRE(indirect.Module && !ZwUnloadDriver(&first) && !indirect.Module && removals == 2);
    REQUIRE(WdfVersionUnbind(&first, &indirect, clients[0].globals) == STATUS_NOT_FOUND);
    REQUIRE(ZwUnloadDriver(&provider) == STATUS_DEVICE_BUSY);
    REQUIRE(!ZwUnloadDriver(&second) && !direct.Module && removals == 3);
    reject_stop = TRUE;
    REQUIRE(ZwUnloadDriver(&provider) == STATUS_CANCELLED && commissioned);
    reject_stop = FALSE;
    REQUIRE(!ZwUnloadDriver(&provider) && !commissioned && unloads == 3);
    REQUIRE(!ZwLoadDriver(&first) && !ZwLoadDriver(&second) && !errors && registrations == 5);
    DbgPrint("driver-wdf: provider rollback, two client tables, callback race and retry passed\n");
    return STATUS_SUCCESS;
}

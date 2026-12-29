/* SPDX-License-Identifier: LGPL-2.1-or-later
 * ARM64 Wine fixture, one client in a disposable prefix. The driver never
 * waits: a separate control file owns the one deferred CREATE. Its CLEANUP
 * also drains the request if the client fails or exits before releasing it.
 */
#if !defined(__aarch64__) && !defined(_M_ARM64)
#error This probe is for native ARM64 only.
#endif
#include <stdarg.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#ifdef DRIVER_OPEN_LIFETIME_KERNEL
#include <windef.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntifs.h>
#else
#include <windows.h>
#include <winternl.h>
#include <winioctl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#endif

#define TARGET L"\\Device\\OrchardOpenLifetime"
#define CONTROL L"\\Device\\OrchardOpenLifetimeControl"
#define HOLD_NAME L"\\Hold"
#define DENY_NAME L"\\Deny"
#define INSPECT CTL_CODE(FILE_DEVICE_UNKNOWN, 0x820, METHOD_BUFFERED, FILE_READ_ACCESS)
#define FINISH  CTL_CODE(FILE_DEVICE_UNKNOWN, 0x821, METHOD_BUFFERED, FILE_READ_ACCESS)

struct counts
{
    ULONG tid, cancelled, accepted, rejected, cleanups, closes, errors;
};

#ifdef DRIVER_OPEN_LIFETIME_KERNEL
static DEVICE_OBJECT *target, *control;
static FILE_OBJECT *controller;
static HANDLE owner;
static IRP *held;
static struct counts state;

static NTSTATUS complete(IRP *irp, NTSTATUS status, ULONG_PTR information)
{
    irp->IoStatus.Status = status;
    irp->IoStatus.Information = information;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    return status;
}

/* This CREATE models an operation already committed by the device. There is
 * deliberately no cancel routine competing to complete it. IoCancelIrp sets
 * Cancel; the control request can observe that flag before the late success.
 * The Wine device pump serializes dispatch. Never complete under the lock. */
static NTSTATUS release_create(NTSTATUS status)
{
    IRP *irp = held;
    if (!irp) return STATUS_INVALID_DEVICE_STATE;
    held = NULL;
    state.tid = 0;
    if (!status) ++state.accepted;
    complete(irp, status, status ? 0 : FILE_CREATED);
    return STATUS_SUCCESS;
}

static NTSTATUS WINAPI dispatch(DEVICE_OBJECT *device, IRP *irp)
{
    IO_STACK_LOCATION *stack = IoGetCurrentIrpStackLocation(irp);
    FILE_OBJECT *file = stack->FileObject;
    KIRQL irql;

    if (device == control)
    {
        switch (stack->MajorFunction)
        {
        case IRP_MJ_CREATE:
            if (controller) return complete(irp, STATUS_DEVICE_BUSY, 0);
            state = (struct counts){0};
            owner = PsGetCurrentThreadProcessId();
            controller = file;
            return complete(irp, STATUS_SUCCESS, FILE_OPENED);
        case IRP_MJ_CLEANUP:
            if (file == controller)
            {
                controller = NULL;
                if (held) release_create(STATUS_CANCELLED);
            }
            break;
        case IRP_MJ_DEVICE_CONTROL:
            if (file != controller || owner != PsGetCurrentThreadProcessId())
                return complete(irp, STATUS_ACCESS_DENIED, 0);
            switch (stack->Parameters.DeviceIoControl.IoControlCode)
            {
            case INSPECT:
                if (!irp->AssociatedIrp.SystemBuffer || stack->Parameters.DeviceIoControl.OutputBufferLength < sizeof(state))
                    return complete(irp, STATUS_BUFFER_TOO_SMALL, 0);
                IoAcquireCancelSpinLock(&irql);
                state.cancelled = held && held->Cancel;
                IoReleaseCancelSpinLock(irql);
                *(struct counts *)irp->AssociatedIrp.SystemBuffer = state;
                return complete(irp, STATUS_SUCCESS, sizeof(state));
            case FINISH:
                return complete(irp, release_create(STATUS_SUCCESS), 0);
            default:
                return complete(irp, STATUS_INVALID_DEVICE_REQUEST, 0);
            }
        }
        return complete(irp, STATUS_SUCCESS, 0);
    }

    switch (stack->MajorFunction)
    {
    case IRP_MJ_CREATE:
    {
        UNICODE_STRING hold, deny;
        if (!controller || owner != PsGetCurrentThreadProcessId())
            return complete(irp, STATUS_DEVICE_NOT_READY, 0);
        RtlInitUnicodeString(&hold, HOLD_NAME);
        RtlInitUnicodeString(&deny, DENY_NAME);
        if (RtlEqualUnicodeString(&file->FileName, &hold, FALSE))
        {
            if (held) return complete(irp, STATUS_DEVICE_BUSY, 0);
            state.tid = HandleToULong(PsGetCurrentThreadId());
            IoMarkIrpPending(irp);
            held = irp;
            return STATUS_PENDING;
        }
        if (RtlEqualUnicodeString(&file->FileName, &deny, FALSE))
        {
            /* The other completion path: already finished at dispatch return. */
            ++state.rejected;
            IoMarkIrpPending(irp);
            complete(irp, STATUS_DEVICE_NOT_READY, 0);
            return STATUS_PENDING;
        }
        if (file->FileName.Length) return complete(irp, STATUS_OBJECT_NAME_NOT_FOUND, 0);
        ++state.accepted;
        return complete(irp, STATUS_SUCCESS, FILE_CREATED);
    }
    case IRP_MJ_CLEANUP:
        if (++state.cleanups > state.accepted) ++state.errors;
        break;
    case IRP_MJ_CLOSE:
        if (++state.closes > state.cleanups || !(file->Flags & FO_CLEANUP_COMPLETE)) ++state.errors;
        break;
    default:
        return complete(irp, STATUS_INVALID_DEVICE_REQUEST, 0);
    }
    return complete(irp, STATUS_SUCCESS, 0);
}

static void WINAPI unload(DRIVER_OBJECT *driver)
{
    (void)driver;
    if (held) release_create(STATUS_CANCELLED);
    if (control) IoDeleteDevice(control);
    if (target) IoDeleteDevice(target);
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *path)
{
    UNICODE_STRING name;
    NTSTATUS status;

    (void)path;
    driver->DriverUnload = unload;
    driver->MajorFunction[IRP_MJ_CREATE] = driver->MajorFunction[IRP_MJ_CLEANUP] =
        driver->MajorFunction[IRP_MJ_CLOSE] = driver->MajorFunction[IRP_MJ_DEVICE_CONTROL] = dispatch;
    RtlInitUnicodeString(&name, TARGET);
    status = IoCreateDevice(driver, 0, &name, FILE_DEVICE_UNKNOWN, FILE_DEVICE_SECURE_OPEN, TRUE, &target);
    if (status) return status;
    RtlInitUnicodeString(&name, CONTROL);
    status = IoCreateDevice(driver, 0, &name, FILE_DEVICE_UNKNOWN, 0, FALSE, &control);
    if (status) { IoDeleteDevice(target); return status; }
    target->Flags &= ~DO_DEVICE_INITIALIZING;
    control->Flags &= ~DO_DEVICE_INITIALIZING;
    return STATUS_SUCCESS;
}
#else
#define TIMEOUT_MS 4000
#define CHILD_TIMEOUT_MS 30000
#define STOP_CODE 0x260
#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "driver-open-lifetime: line %u: %s\n", \
    (unsigned int)__LINE__, #expr); goto done; } } while (0)

/* Keep the output storage alive even after the opening thread exits. */
static IO_STATUS_BLOCK worker_io;
static HANDLE worker_file;
static LONG returned;

static NTSTATUS open_file(const WCHAR *path, ULONG disposition, ULONG attributes, HANDLE *file, IO_STATUS_BLOCK *io)
{
    OBJECT_ATTRIBUTES attr;
    UNICODE_STRING name;
    RtlInitUnicodeString(&name, path);
    InitializeObjectAttributes(&attr, &name, OBJ_CASE_INSENSITIVE | attributes, NULL, NULL);
    io->Status = STATUS_PENDING;
    io->Information = ~(ULONG_PTR)0;
    return NtCreateFile(file, GENERIC_READ | SYNCHRONIZE, &attr, io, NULL, 0, FILE_SHARE_READ | FILE_SHARE_WRITE,
                        disposition, FILE_SYNCHRONOUS_IO_NONALERT, NULL, 0);
}

static DWORD WINAPI open_thread(void *unused)
{
    (void)unused;
    open_file(TARGET HOLD_NAME, FILE_OPEN_IF, OBJ_INHERIT, &worker_file, &worker_io);
    InterlockedExchange(&returned, 1);
    return 1;
}

/* A completed INSPECT is a round trip through the same request pump, not
 * a sleep-based guess that the CREATE dispatch has returned STATUS_PENDING. */
static BOOL observe(HANDLE ctl, DWORD tid, ULONG cancelled, ULONG closed, ULONG rejected)
{
    struct counts s = {0};
    DWORD size, start = GetTickCount();
    do
    {
        if (!DeviceIoControl(ctl, INSPECT, NULL, 0, &s, sizeof(s), &size, NULL) || size != sizeof(s)) break;
        if (s.errors || (s.tid && s.tid != tid) || s.cleanups > closed || s.closes > closed) break;
        if (s.tid == tid && s.cancelled == cancelled && s.accepted == closed && s.rejected == rejected &&
            s.cleanups == closed && s.closes == closed) return TRUE;
        Sleep(10);
    } while (GetTickCount() - start < TIMEOUT_MS);
    fprintf(stderr, "driver-open-lifetime: tid %lu cancel %lu accepted/rejected %lu/%lu cleanup/close %lu/%lu errors %lu\n",
            s.tid, s.cancelled, s.accepted, s.rejected, s.cleanups, s.closes, s.errors);
    return FALSE;
}

/* Inherit normally, without a handle allow-list: filtering down to the event
 * would hide an accidentally inheritable provisional CREATE handle. */
static BOOL start_child(HANDLE stop, PROCESS_INFORMATION *child)
{
    WCHAR path[MAX_PATH], cmd[MAX_PATH + 64];
    STARTUPINFOW si = {0};
    DWORD len = GetModuleFileNameW(NULL, path, ARRAYSIZE(path));
    int n;

    if (!len || len >= ARRAYSIZE(path)) return FALSE;
    n = swprintf(cmd, ARRAYSIZE(cmd), L"\"%ls\" --wait %llu", path, (unsigned long long)(ULONG_PTR)stop);
    if (n < 0 || (size_t)n >= ARRAYSIZE(cmd)) return FALSE;
    si.cb = sizeof(si);
    return CreateProcessW(path, cmd, NULL, NULL, TRUE, 0, NULL, NULL, &si, child);
}

static BOOL stop_child(HANDLE stop, PROCESS_INFORMATION *child)
{
    BOOL ok = SetEvent(stop);
    DWORD code, wait = WaitForSingleObject(child->hProcess, TIMEOUT_MS);

    if (wait == WAIT_TIMEOUT)
    {
        /* Last resort only for the exact child handle returned by CreateProcessW. */
        ok = FALSE;
        TerminateProcess(child->hProcess, STOP_CODE);
        wait = WaitForSingleObject(child->hProcess, TIMEOUT_MS);
    }
    if (wait != WAIT_OBJECT_0 || !GetExitCodeProcess(child->hProcess, &code) || code) ok = FALSE;
    if (!CloseHandle(child->hThread)) ok = FALSE;
    if (!CloseHandle(child->hProcess)) ok = FALSE;
    if (!ok) fprintf(stderr, "driver-open-lifetime: child did not exit normally after signal\n");
    return ok;
}

int main(int argc, char **argv)
{
    SECURITY_ATTRIBUTES sa = {sizeof(sa), NULL, TRUE};
    PROCESS_INFORMATION child = {0};
    HANDLE ctl = NULL, thread = NULL, file = NULL, stop = NULL;
    IO_STATUS_BLOCK io, snapshot;
    DWORD tid, code, size, flags;
    BOOL started = FALSE, joined = FALSE, passed = FALSE, drained;
    NTSTATUS status;

    /* No device access or handle enumeration in the child. All inherited
     * handles stay live until process exit, including any leaked file. */
    if (argc != 1)
    {
        char *end;
        if (argc != 3 || strcmp(argv[1], "--wait")) return 2;
        stop = (HANDLE)(ULONG_PTR)strtoull(argv[2], &end, 10);
        if (!stop || *end) return 2;
        return WaitForSingleObject(stop, CHILD_TIMEOUT_MS) == WAIT_OBJECT_0 ? 0 : 2;
    }

    CHECK(!open_file(CONTROL, FILE_OPEN, 0, &ctl, &io) && ctl);
    CHECK((stop = CreateEventW(&sa, TRUE, FALSE, NULL)) != NULL);
    CHECK((thread = CreateThread(NULL, 0, open_thread, NULL, 0, &tid)) != NULL);
    CHECK(tid && tid != GetCurrentThreadId() && observe(ctl, tid, FALSE, 0, 0));
    CHECK(start_child(stop, &child));
    started = TRUE;
    CHECK(open_file(TARGET, FILE_OPEN_IF, 0, &file, &io) == STATUS_ACCESS_DENIED && !file);
    /* Only our own CreateThread handle, while the driver's gate is closed. */
    CHECK(WaitForSingleObject(child.hProcess, 0) == WAIT_TIMEOUT);
    CHECK(WaitForSingleObject(thread, 0) == WAIT_TIMEOUT);
    CHECK(TerminateThread(thread, STOP_CODE));
    CHECK(WaitForSingleObject(thread, TIMEOUT_MS) == WAIT_OBJECT_0);
    joined = TRUE;
    CHECK(GetExitCodeThread(thread, &code) && code == STOP_CODE && !returned && !worker_file);
    snapshot = worker_io;
    CHECK(observe(ctl, tid, TRUE, 0, 0));
    CHECK(WaitForSingleObject(child.hProcess, 0) == WAIT_TIMEOUT);
    CHECK(DeviceIoControl(ctl, FINISH, NULL, 0, NULL, 0, &size, NULL));
    /* Even if CLEANUP/CLOSE time out, try the exclusive reopen while the
     * child still holds its inherited handles, for a direct negative control. */
    drained = observe(ctl, 0, FALSE, 1, 0);
    CHECK(WaitForSingleObject(child.hProcess, 0) == WAIT_TIMEOUT);
    status = open_file(TARGET, FILE_OPEN_IF, OBJ_INHERIT, &file, &io);
    if (status) fprintf(stderr, "driver-open-lifetime: exclusive reopen with live child returned %#lx\n", status);
    CHECK(drained && !status && file && !io.Status && io.Information == FILE_CREATED);
    CHECK(GetHandleInformation(file, &flags) && (flags & HANDLE_FLAG_INHERIT));
    CHECK(!NtClose(file));
    file = NULL;
    CHECK(observe(ctl, 0, FALSE, 2, 0));
    CHECK(open_file(TARGET DENY_NAME, FILE_OPEN, 0, &file, &io) == STATUS_DEVICE_NOT_READY);
    CHECK(io.Status == STATUS_DEVICE_NOT_READY && !file);
    CHECK(observe(ctl, 0, FALSE, 2, 1));
    CHECK(!open_file(TARGET, FILE_OPEN_IF, 0, &file, &io) && file && !io.Status && io.Information == FILE_CREATED);
    CHECK(GetHandleInformation(file, &flags) && !(flags & HANDLE_FLAG_INHERIT));
    CHECK(!NtClose(file));
    file = NULL;
    CHECK(observe(ctl, 0, FALSE, 3, 1));
    CHECK(WaitForSingleObject(child.hProcess, 0) == WAIT_TIMEOUT);
    CHECK(!worker_file && worker_io.Status == snapshot.Status && worker_io.Information == snapshot.Information);
    passed = TRUE;
done:
    if (file && NtClose(file)) passed = FALSE;
    if (ctl && NtClose(ctl)) passed = FALSE; /* abort any still-held CREATE before joining */
    if (started && !stop_child(stop, &child)) passed = FALSE;
    if (stop && !CloseHandle(stop)) passed = FALSE;
    if (thread)
    {
        if (!joined) joined = WaitForSingleObject(thread, TIMEOUT_MS) == WAIT_OBJECT_0;
        if (!joined) fprintf(stderr, "driver-open-lifetime: worker did not drain\n");
        if (!CloseHandle(thread) || !joined) passed = FALSE;
        if (joined && worker_file && NtClose(worker_file)) passed = FALSE;
    }
    if (!passed) return 1;
    puts("driver-open-lifetime: pending inheritance isolation, thread exit, late success, rejected open and reopen flags passed");
    return 0;
}
#endif

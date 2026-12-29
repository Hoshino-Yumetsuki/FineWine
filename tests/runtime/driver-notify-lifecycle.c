/* SPDX-License-Identifier: LGPL-2.1-or-later
 * ARM64 FineWine only. Build DRIVER_NOTIFY_LIFECYCLE_KERNEL as a native DLL
 * and stage two copies as OrchardNotifyA.sys and OrchardNotifyB.sys. Run the
 * console build (advapi32) as C:\notify-lifecycle.exe without arguments.
 * The runner supplies a fresh C-only WINEPREFIX, the same absolute path in
 * FINEWINE_TEST_PRIVATE_PREFIX, and disables Dock names, presence and icons.
 * Exit codes: 0 passed, 1 failed checks, 2 unsafe environment or setup error.
 *
 * The child never opens either device. One child lives and dies without any
 * target lookup. For the next, sample BOTH hosts before probing either one:
 * constructing an object on first lookup can itself deliver a create callback.
 */
#ifdef DRIVER_NOTIFY_LIFECYCLE_KERNEL
#include <stdarg.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <windef.h>
#include <winbase.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntifs.h>
#else
#include <windows.h>
#include <winioctl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#endif

#define SERVICE_A L"FineWineNotifyA"
#define SERVICE_B L"FineWineNotifyB"
#define DEVICE_A L"OrchardNotifyA"
#define DEVICE_B L"OrchardNotifyB"
#define NOTIFY_IOCTL CTL_CODE(FILE_DEVICE_UNKNOWN, 0x800, METHOD_BUFFERED, FILE_READ_ACCESS | FILE_WRITE_ACCESS)

enum operation { ARM, SAMPLE, LOOKUP, FINISH };
struct request
{
    ULONG op, parent, creator_tid, child, first, worker;
};

struct counts { ULONG create, exit; };
struct report
{
    struct counts process, legacy, first, worker;
    ULONG host, faults, status;
};

enum fault
{
    BAD_ORDER = 1, BAD_CALLBACK_OBJECT = 2, TOO_MANY_THREADS = 4,
    BAD_PROCESS = 8, BAD_FIRST = 16, BAD_WORKER = 32, BAD_REFERENCE = 64, BAD_LIFETIME = 128,
    BAD_INFO_SIZE = 256, BAD_CREATOR = 512, BAD_EXIT_INFO = 1024, BAD_LEGACY_PARENT = 2048
};

#ifdef DRIVER_NOTIFY_LIFECYCLE_KERNEL
#define SERVICE_KEY L"\\Registry\\Machine\\System\\CurrentControlSet\\Services\\"
NTSTATUS WINAPI PsRemoveCreateThreadNotifyRoutine(PCREATE_THREAD_NOTIFY_ROUTINE);
NTSTATUS WINAPI PsGetProcessExitStatus(PEPROCESS);
NTSTATUS WINAPI ZwQueryInformationProcess(HANDLE, PROCESSINFOCLASS, void *, ULONG, ULONG *);

static UNICODE_STRING link;
static ULONG host, parent, creator_tid;
static BOOL process_registered, legacy_registered, thread_registered;
static KSPIN_LOCK lock;
static struct
{
    ULONG child, first, worker, faults;
    PEPROCESS notified;
    struct counts process, legacy;
    /* A callback can precede CreateProcess/CreateThread returning the ID.
     * Keep only this child's candidates; report only the two confirmed IDs. */
    struct { ULONG tid; struct counts counts; } threads[8];
} watch;
/* Only the single synchronous controller touches the lookup references. */
static PEPROCESS held;
static PETHREAD held_first, held_worker;
static ULONG lookup_faults;

static void record(struct counts *c, BOOLEAN create)
{
    if (create) ++c->create;
    else
    {
        if (!c->create) watch.faults |= BAD_ORDER;
        ++c->exit;
    }
}

/* Either process callback can arrive first, even before the first SAMPLE.
 * Bind on a matching create, but count the two streams independently. */
static void WINAPI legacy_notify(HANDLE ppid, HANDLE pid, BOOLEAN create)
{
    KIRQL irql;

    KeAcquireSpinLock(&lock, &irql);
    if (create && ppid == ULongToHandle(parent) && !watch.child) watch.child = HandleToULong(pid);
    if (pid && pid == ULongToHandle(watch.child))
    {
        if (ppid != ULongToHandle(parent)) watch.faults |= BAD_LEGACY_PARENT;
        record(&watch.legacy, create);
    }
    KeReleaseSpinLock(&lock, irql);
}

static void WINAPI process_notify(PEPROCESS process, HANDLE pid, PS_CREATE_NOTIFY_INFO *info)
{
    BOOL valid_size = info && info->Size == sizeof(*info);
    BOOL match = valid_size && info->ParentProcessId == ULongToHandle(parent);
    BOOL valid_creator = match && info->CreatingThreadId.UniqueProcess == ULongToHandle(parent) &&
                         info->CreatingThreadId.UniqueThread == ULongToHandle(creator_tid);
    PEPROCESS pin = NULL;
    KIRQL irql;

    /* The controller starts exactly one child per registration. Never inspect
     * image names, command lines or the identities of unrelated processes. */
    if (match && process)
    {
        ObfReferenceObject(process);
        pin = process;
    }
    KeAcquireSpinLock(&lock, &irql);
    if (match && !watch.child) watch.child = HandleToULong(pid);
    if (pid && pid == ULongToHandle(watch.child))
    {
        if (info)
        {
            /* Only the first Ex call may carry info. Count an exit only on
             * NULL, independently of when legacy reports its exit. */
            if (watch.process.create) watch.faults |= BAD_EXIT_INFO;
            if (!valid_size) watch.faults |= BAD_INFO_SIZE;
            else if (!valid_creator) watch.faults |= BAD_CREATOR;
            if (!watch.notified)
            {
                watch.notified = pin;
                pin = NULL;
            }
        }
        if (!process || process != watch.notified) watch.faults |= BAD_CALLBACK_OBJECT;
        record(&watch.process, info != NULL);
    }
    KeReleaseSpinLock(&lock, irql);
    if (pin) ObDereferenceObject(pin);
}

static void WINAPI thread_notify(HANDLE pid, HANDLE tid, BOOLEAN create)
{
    KIRQL irql;
    unsigned int i;

    KeAcquireSpinLock(&lock, &irql);
    if (pid && pid == ULongToHandle(watch.child) && tid &&
        (!watch.worker || tid == ULongToHandle(watch.first) || tid == ULongToHandle(watch.worker)))
    {
        for (i = 0; i < ARRAYSIZE(watch.threads); ++i)
        {
            if (!watch.threads[i].tid) watch.threads[i].tid = HandleToULong(tid);
            if (tid != ULongToHandle(watch.threads[i].tid)) continue;
            record(&watch.threads[i].counts, create);
            break;
        }
        if (i == ARRAYSIZE(watch.threads)) watch.faults |= TOO_MANY_THREADS;
    }
    KeReleaseSpinLock(&lock, irql);
}

static NTSTATUS unregister_callbacks(void)
{
    NTSTATUS status = STATUS_SUCCESS, ret;

    if (thread_registered && !(status = PsRemoveCreateThreadNotifyRoutine(thread_notify)))
        thread_registered = FALSE;
    if (legacy_registered)
    {
        ret = PsSetCreateProcessNotifyRoutine(legacy_notify, TRUE);
        if (ret) status = ret;
        else legacy_registered = FALSE;
    }
    if (process_registered)
    {
        ret = PsSetCreateProcessNotifyRoutineEx(process_notify, TRUE);
        if (ret) status = ret;
        else process_registered = FALSE;
    }
    return status;
}

static void release_threads(void)
{
    if (held_first) ObDereferenceObject(held_first);
    if (held_worker) ObDereferenceObject(held_worker);
    held_first = held_worker = NULL;
}

static void release_references(void)
{
    release_threads();
    if (watch.notified) ObDereferenceObject(watch.notified);
    if (held) ObDereferenceObject(held);
    held = NULL;
    parent = creator_tid = lookup_faults = 0;
    RtlZeroMemory(&watch, sizeof(watch));
}

static NTSTATUS arm(ULONG owner, ULONG tid)
{
    NTSTATUS status;

    if (parent) return STATUS_INVALID_DEVICE_STATE;
    if (!tid) return STATUS_INVALID_PARAMETER;
    parent = owner;
    creator_tid = tid;
    if ((status = PsSetCreateProcessNotifyRoutineEx(process_notify, FALSE))) goto failed;
    process_registered = TRUE;
    if ((status = PsSetCreateProcessNotifyRoutine(legacy_notify, FALSE))) goto failed;
    legacy_registered = TRUE;
    if ((status = PsSetCreateThreadNotifyRoutine(thread_notify))) goto failed;
    thread_registered = TRUE;
    return STATUS_SUCCESS;

failed:
    if (!unregister_callbacks()) release_references();
    return status;
}

static PETHREAD lookup_thread(ULONG tid)
{
    PETHREAD thread;

    if (PsLookupThreadByThreadId(ULongToHandle(tid), &thread)) return NULL;
    return thread;
}

static BOOL check_thread(PETHREAD thread, ULONG tid, ULONG pid)
{
    return thread && PsGetThreadId(thread) == ULongToHandle(tid) &&
           PsGetThreadProcessId(thread) == ULongToHandle(pid) && held && PsGetThreadProcess(thread) == held;
}

static void lookup(const struct request *in)
{
    PEPROCESS first, second;

    /* These calls can reenter callbacks. No watch lock across lookup,
     * status queries, reference changes or notification removal. */
    if (PsLookupProcessByProcessId(ULongToHandle(in->child), &first)) lookup_faults |= BAD_PROCESS;
    else
    {
        held = first;
        if (PsLookupProcessByProcessId(ULongToHandle(in->child), &second)) lookup_faults |= BAD_REFERENCE;
        else
        {
            if (second != held) lookup_faults |= BAD_REFERENCE;
            ObDereferenceObject(second);
        }
    }
    held_first = lookup_thread(in->first);
    held_worker = lookup_thread(in->worker);
}

/* PsGetProcessExitStatus can cache a final value. Prove that the remaining
 * reference still names the same server object, not just a readable copy. */
static BOOL check_lifetime(ULONG pid, ULONG exit_status)
{
    PROCESS_BASIC_INFORMATION64 info;
    HANDLE handle;
    void *again;
    BOOL ok = FALSE;

    C_ASSERT(sizeof(info) == sizeof(PROCESS_BASIC_INFORMATION));
    if (ObOpenObjectByPointer(held, OBJ_KERNEL_HANDLE, NULL, PROCESS_QUERY_LIMITED_INFORMATION,
                              NULL, KernelMode, &handle)) return FALSE;
    if (!ZwQueryInformationProcess(handle, ProcessBasicInformation, &info, sizeof(info), NULL) &&
        info.UniqueProcessId == pid && info.InheritedFromUniqueProcessId == parent &&
        (ULONG)info.ExitStatus == exit_status && !ObReferenceObjectByHandle(handle, 0, NULL, KernelMode, &again, NULL))
    {
        ok = again == held;
        ObDereferenceObject(again);
    }
    return !ZwClose(handle) && ok;
}

static NTSTATUS control(IRP *irp, IO_STACK_LOCATION *stack)
{
    struct report *out = irp->AssociatedIrp.SystemBuffer;
    PEPROCESS caller = IoGetRequestorProcess(irp), notified;
    struct request in;
    unsigned int i;
    NTSTATUS status;
    KIRQL irql;

    if (stack->Parameters.DeviceIoControl.IoControlCode != NOTIFY_IOCTL) return STATUS_INVALID_DEVICE_REQUEST;
    if (!out || stack->Parameters.DeviceIoControl.InputBufferLength != sizeof(in) ||
        stack->Parameters.DeviceIoControl.OutputBufferLength != sizeof(*out)) return STATUS_INFO_LENGTH_MISMATCH;
    RtlCopyMemory(&in, out, sizeof(in));
    RtlZeroMemory(out, sizeof(*out));
    out->host = host;
    if (!caller || !in.parent || PsGetProcessId(caller) != ULongToHandle(in.parent)) return STATUS_ACCESS_DENIED;
    if (in.op == ARM) return arm(in.parent, in.creator_tid);
    if (parent != in.parent || !in.child || in.child == parent || !in.first || in.worker == in.first ||
        in.op > FINISH) return STATUS_INVALID_PARAMETER;

    /* Bind PROCESS_INFORMATION while suspended, then the worker on arrival.
     * LOOKUP may only use IDs already supplied in a lookup-free SAMPLE. */
    KeAcquireSpinLock(&lock, &irql);
    if (in.op == SAMPLE)
    {
        if (!watch.child) watch.child = in.child;
        if (!watch.first) watch.first = in.first;
        if (!watch.worker) watch.worker = in.worker;
    }
    status = watch.child == in.child && watch.first == in.first && watch.worker == in.worker ?
             STATUS_SUCCESS : STATUS_INVALID_PARAMETER;
    KeReleaseSpinLock(&lock, irql);
    if (status) return status;
    if (in.op == LOOKUP)
    {
        if (held || held_first || held_worker || !in.worker) return STATUS_INVALID_DEVICE_STATE;
        lookup(&in);
    }
    if (in.op == FINISH && (status = unregister_callbacks())) return status;

    /* Recheck the original references after each exit, never look up a dead
     * ID. Drop both before testing the last process reference at FINISH. */
    if (held || in.op == LOOKUP)
    {
        if (!check_thread(held_first, in.first, in.child)) lookup_faults |= BAD_FIRST;
        if (!check_thread(held_worker, in.worker, in.child)) lookup_faults |= BAD_WORKER;
    }
    if (in.op == FINISH) release_threads();

    KeAcquireSpinLock(&lock, &irql);
    out->process = watch.process;
    out->legacy = watch.legacy;
    for (i = 0; i < ARRAYSIZE(watch.threads); ++i)
    {
        if (watch.threads[i].tid == in.first) out->first = watch.threads[i].counts;
        if (watch.threads[i].tid == in.worker) out->worker = watch.threads[i].counts;
    }
    notified = watch.notified;
    out->faults = watch.faults | lookup_faults;
    KeReleaseSpinLock(&lock, irql);

    if (notified && (PsGetProcessId(notified) != ULongToHandle(in.child) ||
                     PsGetProcessInheritedFromUniqueProcessId(notified) != ULongToHandle(parent) ||
                     (held && notified != held)))
        out->faults |= BAD_CALLBACK_OBJECT;
    if (in.op == FINISH && notified)
    {
        watch.notified = NULL;
        ObDereferenceObject(notified);
    }
    if (held)
    {
        if (PsGetProcessId(held) != ULongToHandle(in.child) ||
            PsGetProcessInheritedFromUniqueProcessId(held) != ULongToHandle(parent)) out->faults |= BAD_REFERENCE;
        out->status = PsGetProcessExitStatus(held);
        if (in.op == FINISH && !check_lifetime(in.child, out->status)) out->faults |= BAD_LIFETIME;
    }
    if (in.op == FINISH) release_references();
    return STATUS_SUCCESS;
}

static NTSTATUS WINAPI dispatch(DEVICE_OBJECT *device, IRP *irp)
{
    IO_STACK_LOCATION *stack = IoGetCurrentIrpStackLocation(irp);
    NTSTATUS status = STATUS_SUCCESS;
    (void)device;

    irp->IoStatus.Information = 0;
    if (stack->MajorFunction == IRP_MJ_DEVICE_CONTROL)
    {
        if (!(status = control(irp, stack))) irp->IoStatus.Information = sizeof(struct report);
    }
    else if (stack->MajorFunction == IRP_MJ_CLEANUP && !(status = unregister_callbacks()))
        release_references();
    irp->IoStatus.Status = status;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    return status;
}

static void WINAPI unload(DRIVER_OBJECT *driver)
{
    if (!unregister_callbacks()) release_references();
    IoDeleteSymbolicLink(&link);
    IoDeleteDevice(driver->DeviceObject);
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *key)
{
    UNICODE_STRING a = RTL_CONSTANT_STRING(SERVICE_KEY SERVICE_A), b = RTL_CONSTANT_STRING(SERVICE_KEY SERVICE_B);
    UNICODE_STRING name;
    DEVICE_OBJECT *device;
    NTSTATUS status;
    BOOL is_a = RtlEqualUnicodeString(key, &a, TRUE);

    if (!is_a && !RtlEqualUnicodeString(key, &b, TRUE)) return STATUS_INVALID_PARAMETER;
    RtlInitUnicodeString(&name, is_a ? L"\\Device\\" DEVICE_A : L"\\Device\\" DEVICE_B);
    RtlInitUnicodeString(&link, is_a ? L"\\DosDevices\\" DEVICE_A : L"\\DosDevices\\" DEVICE_B);
    host = HandleToULong(PsGetCurrentProcessId());
    KeInitializeSpinLock(&lock);
    driver->DriverUnload = unload;
    driver->MajorFunction[IRP_MJ_CREATE] = driver->MajorFunction[IRP_MJ_CLEANUP] =
    driver->MajorFunction[IRP_MJ_CLOSE] = driver->MajorFunction[IRP_MJ_DEVICE_CONTROL] = dispatch;
    status = IoCreateDevice(driver, 0, &name, FILE_DEVICE_UNKNOWN, FILE_DEVICE_SECURE_OPEN, TRUE, &device);
    if (status) return status;
    if ((status = IoCreateSymbolicLink(&link, &name))) IoDeleteDevice(device);
    else device->Flags &= ~DO_DEVICE_INITIALIZING;
    return status;
}
#else
#define CONTROLLER L"C:\\notify-lifecycle.exe"
#define DRIVER_DIR L"C:\\windows\\system32\\drivers\\"
#define TIMEOUT 12000
#define WORKER_EXIT 0x37
#define CHILD_EXIT 0x59

struct driver
{
    char label;
    const WCHAR *name, *image, *path;
    SC_HANDLE service;
    BOOL started;
    HANDLE device, process;
    DWORD pid;
    struct report before;
};

static struct driver drivers[] =
{
    {.label = 'A', .name = SERVICE_A, .image = DRIVER_DIR DEVICE_A L".sys", .path = L"\\\\.\\" DEVICE_A},
    {.label = 'B', .name = SERVICE_B, .image = DRIVER_DIR DEVICE_B L".sys", .path = L"\\\\.\\" DEVICE_B}
};
static unsigned int failures;

static BOOL disabled(const char *name)
{
    const char *value = getenv(name);
    return value && !strcmp(value, "0");
}

static BOOL private_prefix(void)
{
    const WCHAR *prefix = _wgetenv(L"WINEPREFIX"), *expected = _wgetenv(L"FINEWINE_TEST_PRIVATE_PREFIX");
    const WCHAR *config = _wgetenv(L"WINECONFIGDIR");
    HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
    WCHAR image[MAX_PATH];
    DWORD len;
    unsigned int i;

    if (!ntdll || !GetProcAddress(ntdll, "__finewine_get_version") || !prefix || *prefix != '/' ||
        !prefix[1] || !expected || wcscmp(prefix, expected) || GetLogicalDrives() != (1u << 2) ||
        !disabled("FINEWINE_DOCK_NAMES") || !disabled("FINEWINE_GAME_PRESENCE") ||
        !disabled("FINEWINE_BUNDLE_ICONS")) return FALSE;
    /* In a C:-only prefix the configuration directory itself has no DOS
     * mapping. Match the runtime's NT name, not just two caller variables. */
    if (!config || wcsncmp(config, L"\\??\\unix", 8)) return FALSE;
    config += 8;
    for (; *prefix; ++prefix, ++config)
        if (*config != (*prefix == '/' ? '\\' : *prefix)) return FALSE;
    if (*config) return FALSE;
    len = GetModuleFileNameW(NULL, image, ARRAYSIZE(image));
    if (!len || len >= ARRAYSIZE(image) || lstrcmpiW(image, CONTROLLER)) return FALSE;
    for (i = 0; i < ARRAYSIZE(drivers); ++i)
    {
        DWORD attr = GetFileAttributesW(drivers[i].image);
        if (attr == INVALID_FILE_ATTRIBUTES || (attr & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)))
            return FALSE;
    }
    return TRUE;
}

static BOOL failed(const char *step, DWORD error)
{
    fprintf(stderr, "driver-notify-lifecycle: %s failed (%lu)\n", step, error);
    return FALSE;
}

static BOOL wait_service(struct driver *d, DWORD state)
{
    SERVICE_STATUS s;
    DWORD start = GetTickCount();

    do
    {
        if (!QueryServiceStatus(d->service, &s)) return failed("QueryServiceStatus", GetLastError());
        if (s.dwCurrentState == state && s.dwServiceType == SERVICE_KERNEL_DRIVER && !s.dwWin32ExitCode)
            return TRUE;
        if (s.dwCurrentState == SERVICE_STOPPED) return failed("driver state", s.dwWin32ExitCode);
        Sleep(20);
    } while (GetTickCount() - start < 5000);
    return failed("driver state", ERROR_TIMEOUT);
}

static BOOL start_driver(SC_HANDLE scm, struct driver *d)
{
    DWORD access = SERVICE_START | SERVICE_STOP | SERVICE_QUERY_STATUS | DELETE;

    /* A distinct load-order group selects a separate winedevice host. Never
     * reuse, open or delete a pre-existing service, even in this prefix. */
    d->service = CreateServiceW(scm, d->name, NULL, access, SERVICE_KERNEL_DRIVER, SERVICE_DEMAND_START,
                                SERVICE_ERROR_NORMAL, d->image, d->name, NULL, NULL, NULL, NULL);
    if (!d->service) return failed("CreateService", GetLastError());
    if (!StartServiceW(d->service, 0, NULL)) return failed("StartService", GetLastError());
    d->started = TRUE;
    if (!wait_service(d, SERVICE_RUNNING)) return FALSE;
    d->device = CreateFileW(d->path, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, 0, NULL);
    return d->device != INVALID_HANDLE_VALUE || failed("open test device", GetLastError());
}

static BOOL stop_driver(struct driver *d)
{
    SERVICE_STATUS s;
    BOOL ok = TRUE;
    DWORD code;

    if (!d->service) return TRUE;
    if (d->device && d->device != INVALID_HANDLE_VALUE) CloseHandle(d->device);
    if (d->started)
    {
        if (!ControlService(d->service, SERVICE_CONTROL_STOP, &s)) ok = failed("STOP", GetLastError());
        else if (!wait_service(d, SERVICE_STOPPED)) ok = FALSE;
        if (d->process && (WaitForSingleObject(d->process, 10000) != WAIT_OBJECT_0 ||
                           !GetExitCodeProcess(d->process, &code) || code)) ok = failed("host exit", ERROR_GEN_FAILURE);
    }
    if (d->process) CloseHandle(d->process);
    if (!DeleteService(d->service)) ok = failed("DeleteService", GetLastError());
    CloseServiceHandle(d->service);
    d->service = NULL;
    return ok;
}

static BOOL exchange(struct driver *d, struct request *in, enum operation op, struct report *out)
{
    static const char *names[] = {"arm", "sample", "lookup", "unregister"};
    DWORD size;

    in->op = op;
    if (!DeviceIoControl(d->device, NOTIFY_IOCTL, in, sizeof(*in), out, sizeof(*out), &size, NULL))
    {
        fprintf(stderr, "driver-notify-lifecycle: %c %s IOCTL failed (%lu)\n", d->label, names[op], GetLastError());
        return FALSE;
    }
    if (size != sizeof(*out) || !out->host || out->host == in->parent)
        return failed("driver reply", ERROR_INVALID_DATA);
    /* Use the PID captured at DriverEntry, not the IRP's current process.
     * This also avoids enumerating any other hosts or processes. */
    if (!d->process)
    {
        d->pid = out->host;
        d->process = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, d->pid);
        if (!d->process) return failed("open test host", GetLastError());
    }
    if (out->host != d->pid || WaitForSingleObject(d->process, 0) != WAIT_TIMEOUT)
        return failed("live test host", ERROR_INVALID_DATA);
    return TRUE;
}

/* Unnamed, inherited objects only. The controller can inspect the first
 * thread alone, then both live threads, then the first after joining the worker. */
struct channel
{
    HANDLE ready, advance;
    DWORD child, first, worker;
};

static BOOL rendezvous(struct channel *c)
{
    return SetEvent(c->ready) && WaitForSingleObject(c->advance, TIMEOUT) == WAIT_OBJECT_0;
}

static DWORD WINAPI worker_main(void *arg)
{
    struct channel *c = arg;
    c->worker = GetCurrentThreadId();
    return rendezvous(c) ? WORKER_EXIT : 2;
}

static int child_main(HANDLE mapping)
{
    struct channel *c = MapViewOfFile(mapping, FILE_MAP_WRITE, 0, 0, sizeof(*c));
    HANDLE worker;
    DWORD code;

    if (!c || c->child != GetCurrentProcessId() || c->first != GetCurrentThreadId()) return 2;
    if (!rendezvous(c)) return 2;
    worker = CreateThread(NULL, 0, worker_main, c, 0, NULL);
    if (!worker || WaitForSingleObject(worker, TIMEOUT) != WAIT_OBJECT_0 ||
        !GetExitCodeThread(worker, &code) || code != WORKER_EXIT) return 2;
    CloseHandle(worker);
    return rendezvous(c) ? CHILD_EXIT : 2;
}

enum stage { INITIAL, LIVE, PROBED, WORKER_GONE, CHILD_GONE, RELEASED };

static void check_result(struct driver *d, const struct report *r, BOOL probe, enum stage stage)
{
    static const char *names[] = {"first-live", "before-lookup", "after-lookup", "worker-exit",
                                  "child-exit", "unregister"};
    ULONG exited = stage >= CHILD_GONE;
    BOOL ok = !r->faults && r->process.create == 1 && r->first.create == 1 && r->worker.create == (stage >= LIVE) &&
              r->legacy.create == r->process.create && r->legacy.exit == r->process.exit &&
              r->process.exit == exited && r->first.exit == exited && r->worker.exit == (stage >= WORKER_GONE);

    printf("driver-notify-lifecycle: %s %c %s process=%lu/%lu first=%lu/%lu worker=%lu/%lu faults=%#lx",
           probe ? "probe" : "passive", d->label, names[stage], r->process.create, r->process.exit,
           r->first.create, r->first.exit, r->worker.create, r->worker.exit, r->faults);
    printf(" legacy=%lu/%lu", r->legacy.create, r->legacy.exit);
    if (stage == INITIAL)
        printf(" ex-size/creator=%s", r->process.create == 1 && !(r->faults & (BAD_INFO_SIZE | BAD_CREATOR)) ?
               "ok" : "unconfirmed");
    if (stage == CHILD_GONE)
        printf(" exit-info=%s", r->process.exit == 1 && !(r->faults & BAD_EXIT_INFO) ? "NULL" : "unconfirmed");
    if (stage == LIVE) d->before = *r;
    if (stage == PROBED)
    {
        BOOL p = !d->before.process.create && r->process.create;
        BOOL f = !d->before.first.create && r->first.create;
        BOOL w = !d->before.worker.create && r->worker.create;
        BOOL legacy = !d->before.legacy.create && r->legacy.create;
        printf(" lookup-only=%d/%d/%d legacy-lookup-only=%d", p, f, w, legacy);
        if (p || f || w || legacy) ok = FALSE;
    }
    if (probe && stage >= PROBED)
    {
        if (stage == PROBED) printf(" identity=%s", r->faults || !r->process.create ? "unconfirmed" : "ok");
        if (stage == WORKER_GONE || stage == CHILD_GONE)
            printf(" held-threads=%s", (r->faults & (BAD_FIRST | BAD_WORKER | BAD_PROCESS)) ? "FAIL" : "ok");
        if (stage == RELEASED) printf(" lifetime=%s", (r->faults & (BAD_LIFETIME | BAD_PROCESS)) ? "FAIL" : "ok");
        printf(" held-status=%#lx", r->status);
        if (r->status != (exited ? CHILD_EXIT : STILL_ACTIVE)) ok = FALSE;
    }
    puts(ok ? " ok" : " FAIL");
    if (!ok) ++failures;
}

static BOOL checkpoint(struct request *in, BOOL probe, enum stage stage)
{
    struct report r[ARRAYSIZE(drivers)];
    DWORD start = GetTickCount();
    unsigned int i;
    BOOL ready;

    /* Allow queued notifications to arrive, with one deadline for both
     * hosts. A missed checkpoint stays failed even if lookup fills it in. */
    for (;;)
    {
        ready = TRUE;
        for (i = 0; i < ARRAYSIZE(drivers); ++i)
        {
            if (!exchange(&drivers[i], in, stage == PROBED ? LOOKUP : SAMPLE, &r[i])) return FALSE;
            if (stage <= LIVE && (!r[i].process.create || !r[i].legacy.create || !r[i].first.create)) ready = FALSE;
            if (stage == LIVE && !r[i].worker.create) ready = FALSE;
            if (stage == WORKER_GONE && !r[i].worker.exit) ready = FALSE;
            if (stage == CHILD_GONE && (!r[i].process.exit || !r[i].legacy.exit || !r[i].first.exit)) ready = FALSE;
        }
        if (ready || GetTickCount() - start >= 1500) break;
        Sleep(20);
    }
    for (i = 0; i < ARRAYSIZE(drivers); ++i) check_result(&drivers[i], &r[i], probe, stage);
    return TRUE;
}

static BOOL wait_ready(HANDLE ready, HANDLE process)
{
    HANDLE waits[] = {process, ready};
    DWORD wait = WaitForMultipleObjects(ARRAYSIZE(waits), waits, FALSE, TIMEOUT);
    return wait == WAIT_OBJECT_0 + 1 || failed("child rendezvous", wait);
}

static BOOL run_round(BOOL probe)
{
    SECURITY_ATTRIBUTES sa = {sizeof(sa), NULL, TRUE};
    /* This controller thread calls CreateProcessW itself, with no parent override. */
    struct request in = {.parent = GetCurrentProcessId(), .creator_tid = GetCurrentThreadId()};
    PROCESS_INFORMATION pi = {0};
    STARTUPINFOW si = {0};
    struct channel *c = NULL;
    HANDLE mapping = NULL;
    struct report r;
    WCHAR cmd[80];
    DWORD code, first_code;
    unsigned int i;
    BOOL ok = FALSE;

    for (i = 0; i < ARRAYSIZE(drivers); ++i)
        if (!exchange(&drivers[i], &in, ARM, &r)) return FALSE;
    if (drivers[0].pid == drivers[1].pid) return failed("distinct driver hosts", ERROR_INVALID_DATA);
    printf("driver-notify-lifecycle: %s two distinct hosts registered process-ex, legacy and thread callbacks; "
           "creator=%lu/%lu\n", probe ? "probe" : "passive", in.parent, in.creator_tid);

    mapping = CreateFileMappingW(INVALID_HANDLE_VALUE, &sa, PAGE_READWRITE, 0, sizeof(*c), NULL);
    if (!mapping) return failed("CreateFileMapping", GetLastError());
    c = MapViewOfFile(mapping, FILE_MAP_WRITE, 0, 0, sizeof(*c));
    if (!c || !(c->ready = CreateEventW(&sa, FALSE, FALSE, NULL)) ||
        !(c->advance = CreateEventW(&sa, FALSE, FALSE, NULL))) goto win_error;
    swprintf(cmd, ARRAYSIZE(cmd), L"notify-lifecycle.exe --child %lu", HandleToULong(mapping));
    si.cb = sizeof(si);
    if (!CreateProcessW(CONTROLLER, cmd, NULL, NULL, TRUE, CREATE_SUSPENDED, NULL, NULL, &si, &pi)) goto win_error;
    in.child = c->child = pi.dwProcessId;
    in.first = c->first = pi.dwThreadId;
    for (i = 0; i < ARRAYSIZE(drivers); ++i)
        if (!exchange(&drivers[i], &in, SAMPLE, &r)) goto done;
    if (ResumeThread(pi.hThread) == (DWORD)-1) goto win_error;
    if (!wait_ready(c->ready, pi.hProcess) || !checkpoint(&in, probe, INITIAL)) goto done;
    if (!SetEvent(c->advance)) goto win_error;
    if (!wait_ready(c->ready, pi.hProcess)) goto done;
    in.worker = c->worker;
    if (!in.worker || in.worker == in.first)
    {
        failed("worker identity", ERROR_INVALID_DATA);
        goto done;
    }
    if (!checkpoint(&in, probe, LIVE) || (probe && !checkpoint(&in, probe, PROBED))) goto done;
    if (!SetEvent(c->advance)) goto win_error;
    if (!wait_ready(c->ready, pi.hProcess) || !checkpoint(&in, probe, WORKER_GONE)) goto done;
    if (!SetEvent(c->advance)) goto win_error;
    if (WaitForSingleObject(pi.hProcess, TIMEOUT) != WAIT_OBJECT_0)
    {
        failed("child exit", ERROR_TIMEOUT);
        goto done;
    }
    if (!GetExitCodeProcess(pi.hProcess, &code) || !GetExitCodeThread(pi.hThread, &first_code)) goto win_error;
    if (code != CHILD_EXIT || first_code != CHILD_EXIT)
    {
        fprintf(stderr, "driver-notify-lifecycle: unexpected child/first exit codes %lu/%lu\n", code, first_code);
        ++failures;
    }
    /* Query the retained kernel references only after closing BOTH original
     * handles. No post-mortem ID lookup can substitute a different object. */
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    pi.hThread = pi.hProcess = NULL;
    if (!checkpoint(&in, probe, CHILD_GONE)) goto done;
    for (i = 0; i < ARRAYSIZE(drivers); ++i)
    {
        if (!exchange(&drivers[i], &in, FINISH, &r)) goto done;
        check_result(&drivers[i], &r, probe, RELEASED);
        /* B's last read must survive A's complete shutdown and the drop of
         * B's own callback reference, with only B's lookup reference left. */
        if (probe && !stop_driver(&drivers[i])) goto done;
    }
    ok = TRUE;
    goto done;

win_error:
    failed("child setup or synchronization", GetLastError());
done:
    if (pi.hProcess)
    {
        if (WaitForSingleObject(pi.hProcess, 0) == WAIT_TIMEOUT)
        {
            TerminateProcess(pi.hProcess, 2);
            WaitForSingleObject(pi.hProcess, TIMEOUT);
        }
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
    }
    if (c)
    {
        if (c->ready) CloseHandle(c->ready);
        if (c->advance) CloseHandle(c->advance);
        UnmapViewOfFile(c);
    }
    CloseHandle(mapping);
    return ok;
}

int main(int argc, char **argv)
{
    SC_HANDLE scm;
    BOOL ok;
    unsigned int i;

    if (!private_prefix())
    {
        fputs("driver-notify-lifecycle: requires a private C-only FineWine test prefix\n", stderr);
        return 2;
    }
    if (argc == 3 && !strcmp(argv[1], "--child"))
    {
        char *end;
        ULONG handle = strtoul(argv[2], &end, 10);
        return handle && !*end ? child_main(ULongToHandle(handle)) : 2;
    }
    if (argc != 1) return 2;
    setvbuf(stdout, NULL, _IONBF, 0);
    scm = OpenSCManagerW(NULL, NULL, SC_MANAGER_CONNECT | SC_MANAGER_CREATE_SERVICE);
    if (!scm)
    {
        failed("OpenSCManager", GetLastError());
        return 2;
    }
    ok = start_driver(scm, &drivers[0]) && start_driver(scm, &drivers[1]) && run_round(FALSE) && run_round(TRUE);
    for (i = 0; i < ARRAYSIZE(drivers); ++i)
        if (!stop_driver(&drivers[i])) ok = FALSE;
    CloseServiceHandle(scm);
    if (!ok) return 2;
    printf("driver-notify-lifecycle: %s (%u failed checks), hosts stopped and services deleted\n",
           failures ? "FAIL" : "PASS", failures);
    return !!failures;
}
#endif

/* SPDX-License-Identifier: LGPL-2.1-or-later
 * ARM64 FineWine, one disposable C:-only prefix, no arguments:
 *   DRIVER_NOTIFY_REENTRY_DRIVER      native DLL (-lntoskrnl -lwinecrt0)
 *       C:\windows\system32\drivers\driver-notify-reentry.sys
 *   DRIVER_NOTIFY_REENTRY_CONTROLLER  console (-ladvapi32)
 *       C:\driver-notify-reentry.exe (also the child)
 * Use the private environment from multihost-checks.sh. Exit 0: pass,
 * 1: failed check or timeout, 2: unsafe environment or setup/teardown error.
 */
#if !defined(__aarch64__) && !defined(_M_ARM64)
#error This test requires native ARM64.
#endif
#if defined(DRIVER_NOTIFY_REENTRY_DRIVER) == defined(DRIVER_NOTIFY_REENTRY_CONTROLLER)
#error Select exactly one reentry build.
#endif
#ifdef DRIVER_NOTIFY_REENTRY_DRIVER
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

#define SERVICE L"FineWineNotifyReentry"
#define CONTROL L"OrchardNotifyReentryControl"
#define REQUEST(n) CTL_CODE(FILE_DEVICE_UNKNOWN, n, METHOD_BUFFERED, FILE_READ_ACCESS | FILE_WRITE_ACCESS)
#define ARM    REQUEST(0x800)
#define SAMPLE REQUEST(0x801)
#define FINISH REQUEST(0x802)

enum phase { WAITING, OPENING, CREATED, CLOSING, CLEANED, CLOSED, PASSED, BROKEN };
struct report { ULONG child, phase; };

#ifdef DRIVER_NOTIFY_REENTRY_DRIVER
static UNICODE_STRING link = RTL_CONSTANT_STRING(L"\\DosDevices\\" CONTROL);
static UNICODE_STRING target_name = RTL_CONSTANT_STRING(L"\\Device\\OrchardNotifyReentryTarget");
static DEVICE_OBJECT *control, *target;
static HANDLE host, parent, creator, opener;
static FILE_OBJECT *opened;
static BOOL registered;
static KEVENT closed;
static KSPIN_LOCK lock;
static struct report result;

/* One arm, one creating thread, one child. Its notification can precede
 * CreateProcessW returning, so the controller verifies the observed PID.
 * Never hold the state lock across I/O, a wait, or callback removal. */
static void WINAPI process_notify(PEPROCESS process, HANDLE pid, PS_CREATE_NOTIFY_INFO *info)
{
    LARGE_INTEGER timeout = {.QuadPart = -5000LL * 10000};
    IO_STATUS_BLOCK io = {.Status = STATUS_PENDING};
    OBJECT_ATTRIBUTES attr;
    HANDLE file = NULL, tid;
    NTSTATUS status;
    KIRQL irql;

    if (!info || info->Size != sizeof(*info) || info->ParentProcessId != parent ||
        info->CreatingThreadId.UniqueProcess != parent || info->CreatingThreadId.UniqueThread != creator) return;
    if (!pid || pid == parent || !process || PsGetProcessId(process) != pid) return;
    tid = PsGetCurrentThreadId();
    KeAcquireSpinLock(&lock, &irql);
    if (result.phase != WAITING)
    {
        result.phase = BROKEN;
        KeReleaseSpinLock(&lock, irql);
        return;
    }
    result.child = HandleToULong(pid);
    result.phase = OPENING;
    opener = tid;
    KeReleaseSpinLock(&lock, irql);

    /* This must block on a real CREATE in this same host. No helper thread,
     * local file-object constructor, or direct call to the dispatch routine. */
    InitializeObjectAttributes(&attr, &target_name, OBJ_KERNEL_HANDLE | OBJ_CASE_INSENSITIVE, NULL, NULL);
    status = ZwOpenFile(&file, GENERIC_READ | SYNCHRONIZE, &attr, &io, FILE_SHARE_READ,
                        FILE_NON_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT);
    if (!status && file)
    {
        KeAcquireSpinLock(&lock, &irql);
        result.phase = result.phase == CREATED && !io.Status && io.Information == FILE_OPENED ? CLOSING : BROKEN;
        KeReleaseSpinLock(&lock, irql);
        /* ZwClose can return before the last two IRPs. Require both to have
         * run while the notification is still on the stack. */
        if (!(status = ZwClose(file)))
            status = KeWaitForSingleObject(&closed, Executive, KernelMode, FALSE, &timeout);
    }
    KeAcquireSpinLock(&lock, &irql);
    result.phase = !status && file && result.phase == CLOSED ? PASSED : BROKEN;
    KeReleaseSpinLock(&lock, irql);
}

static NTSTATUS disarm(void)
{
    NTSTATUS status = STATUS_SUCCESS;
    if (registered && !(status = PsSetCreateProcessNotifyRoutineEx(process_notify, TRUE))) registered = FALSE;
    return status;
}

/* Only the exclusive control file can register or sample. Derive both IDs
 * from the arming IRP; there is no user-supplied PID or path to operate on. */
static NTSTATUS command(IRP *irp, IO_STACK_LOCATION *stack)
{
    ULONG code = stack->Parameters.DeviceIoControl.IoControlCode;
    struct report *out = irp->AssociatedIrp.SystemBuffer;
    PETHREAD thread = irp->Tail.Overlay.Thread;
    HANDLE caller;
    NTSTATUS status;
    KIRQL irql;

    if (!out || stack->Parameters.DeviceIoControl.InputBufferLength ||
        stack->Parameters.DeviceIoControl.OutputBufferLength != sizeof(*out)) return STATUS_INFO_LENGTH_MISMATCH;
    if (!thread || !(caller = PsGetThreadProcessId(thread)) || caller == host) return STATUS_ACCESS_DENIED;
    if (code == ARM)
    {
        if (parent) return STATUS_INVALID_DEVICE_STATE;
        if (!(creator = PsGetThreadId(thread))) return STATUS_ACCESS_DENIED;
        parent = caller;
        if ((status = PsSetCreateProcessNotifyRoutineEx(process_notify, FALSE))) return status;
        registered = TRUE;
    }
    else
    {
        if (!registered || caller != parent) return STATUS_ACCESS_DENIED;
        if (code == FINISH)
        {
            if ((status = disarm())) return status;
        }
        else if (code != SAMPLE) return STATUS_INVALID_DEVICE_REQUEST;
    }
    KeAcquireSpinLock(&lock, &irql);
    *out = result;
    KeReleaseSpinLock(&lock, irql);
    irp->IoStatus.Information = sizeof(*out);
    return STATUS_SUCCESS;
}

/* Each transition is accepted exactly once, on the same FILE_OBJECT. The
 * control handle's own CREATE/CLEANUP/CLOSE must never contribute. */
static NTSTATUS target_request(IRP *irp, IO_STACK_LOCATION *stack)
{
    FILE_OBJECT *file = stack->FileObject;
    PETHREAD thread = irp->Tail.Overlay.Thread;
    UCHAR major = stack->MajorFunction;
    HANDLE tid = NULL;
    NTSTATUS status = STATUS_SUCCESS;
    KIRQL irql;

    if (major == IRP_MJ_CREATE && thread && PsGetThreadProcessId(thread) == host) tid = PsGetThreadId(thread);
    KeAcquireSpinLock(&lock, &irql);
    if (!file || file != irp->Tail.Overlay.OriginalFileObject || file->DeviceObject != target)
        status = STATUS_INVALID_PARAMETER;
    else if (major == IRP_MJ_CREATE && result.phase == OPENING && tid && tid == opener &&
             (file->Flags & FO_SYNCHRONOUS_IO) && (stack->Parameters.Create.Options & FILE_SYNCHRONOUS_IO_NONALERT))
    {
        opened = file;
        result.phase = CREATED;
        irp->IoStatus.Information = FILE_OPENED;
    }
    else if (major == IRP_MJ_CLEANUP && file == opened && result.phase == CLOSING) result.phase = CLEANED;
    else if (major == IRP_MJ_CLOSE && file == opened && result.phase == CLEANED && (file->Flags & FO_CLEANUP_COMPLETE))
    {
        opened = NULL;
        result.phase = CLOSED;
    }
    else status = STATUS_INVALID_DEVICE_STATE;
    if (status) result.phase = BROKEN;
    KeReleaseSpinLock(&lock, irql);
    return status;
}

static NTSTATUS WINAPI dispatch(DEVICE_OBJECT *device, IRP *irp)
{
    IO_STACK_LOCATION *stack = IoGetCurrentIrpStackLocation(irp);
    UCHAR major = stack->MajorFunction;
    NTSTATUS status = STATUS_SUCCESS;

    irp->IoStatus.Information = 0;
    if (device == target) status = target_request(irp, stack);
    else if (major == IRP_MJ_DEVICE_CONTROL) status = command(irp, stack);
    else if (major == IRP_MJ_CREATE) irp->IoStatus.Information = FILE_OPENED;
    else if (major == IRP_MJ_CLEANUP) status = disarm();
    irp->IoStatus.Status = status;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    if (device == target && major == IRP_MJ_CLOSE) KeSetEvent(&closed, IO_NO_INCREMENT, FALSE);
    return status;
}

static void WINAPI unload(DRIVER_OBJECT *driver)
{
    (void)driver;
    disarm();
    IoDeleteSymbolicLink(&link);
    IoDeleteDevice(control);
    IoDeleteDevice(target);
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *key)
{
    UNICODE_STRING service = RTL_CONSTANT_STRING(L"\\Registry\\Machine\\System\\CurrentControlSet\\Services\\" SERVICE);
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"\\Device\\" CONTROL);
    NTSTATUS status;

    if (!RtlEqualUnicodeString(key, &service, TRUE)) return STATUS_INVALID_PARAMETER;
    host = PsGetCurrentProcessId();
    KeInitializeSpinLock(&lock);
    KeInitializeEvent(&closed, NotificationEvent, FALSE);
    driver->DriverUnload = unload;
    driver->MajorFunction[IRP_MJ_CREATE] = driver->MajorFunction[IRP_MJ_CLEANUP] =
    driver->MajorFunction[IRP_MJ_CLOSE] = driver->MajorFunction[IRP_MJ_DEVICE_CONTROL] = dispatch;
    status = IoCreateDevice(driver, 0, &target_name, FILE_DEVICE_UNKNOWN, FILE_DEVICE_SECURE_OPEN, TRUE, &target);
    if (status) return status;
    status = IoCreateDevice(driver, 0, &name, FILE_DEVICE_UNKNOWN, FILE_DEVICE_SECURE_OPEN, TRUE, &control);
    if (!status && (status = IoCreateSymbolicLink(&link, &name))) IoDeleteDevice(control);
    if (status) IoDeleteDevice(target);
    else
    {
        target->Flags &= ~DO_DEVICE_INITIALIZING;
        control->Flags &= ~DO_DEVICE_INITIALIZING;
    }
    return status;
}
#else
#define CONTROLLER L"C:\\driver-notify-reentry.exe"
#define IMAGE L"C:\\windows\\system32\\drivers\\driver-notify-reentry.sys"
#define TIMEOUT 8000
#define CHILD_EXIT 0x59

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
    DWORD len, attr;

    /* Test for the FineWine marker only; never call a private export. */
    if (!ntdll || !GetProcAddress(ntdll, "__finewine_get_version") || !prefix || *prefix != '/' ||
        !prefix[1] || !expected || wcscmp(prefix, expected) || GetLogicalDrives() != (1u << 2) ||
        !disabled("FINEWINE_DOCK_NAMES") || !disabled("FINEWINE_GAME_PRESENCE") ||
        !disabled("FINEWINE_BUNDLE_ICONS") || !config || wcsncmp(config, L"\\??\\unix", 8)) return FALSE;
    config += 8;
    for (; *prefix; ++prefix, ++config)
        if (*config != (*prefix == '/' ? '\\' : *prefix)) return FALSE;
    if (*config) return FALSE;
    len = GetModuleFileNameW(NULL, image, ARRAYSIZE(image));
    if (!len || len >= ARRAYSIZE(image) || lstrcmpiW(image, CONTROLLER)) return FALSE;
    attr = GetFileAttributesW(IMAGE);
    return attr != INVALID_FILE_ATTRIBUTES && !(attr & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT));
}

static BOOL exchange(HANDLE device, DWORD code, struct report *out)
{
    DWORD bytes;
    return DeviceIoControl(device, code, NULL, 0, out, sizeof(*out), &bytes, NULL) && bytes == sizeof(*out);
}

static BOOL probe(HANDLE device)
{
    SECURITY_ATTRIBUTES sa = {sizeof(sa), NULL, TRUE};
    PROCESS_INFORMATION pi = {0};
    STARTUPINFOW si = {0};
    HANDLE ready = CreateEventW(&sa, FALSE, FALSE, NULL), release = NULL, waits[2];
    DWORD start, code;
    WCHAR cmd[96];
    struct report r;
    BOOL ok = FALSE;

    if (!ready || !(release = CreateEventW(&sa, FALSE, FALSE, NULL))) goto done;
    swprintf(cmd, ARRAYSIZE(cmd), L"driver-notify-reentry.exe --child %lu %lu",
             HandleToULong(ready), HandleToULong(release));
    si.cb = sizeof(si);
    if (!exchange(device, ARM, &r) || r.phase != WAITING || r.child) goto done;
    if (!CreateProcessW(CONTROLLER, cmd, NULL, NULL, TRUE, 0, NULL, NULL, &si, &pi)) goto done;
    waits[0] = pi.hProcess;
    waits[1] = ready;
    if (WaitForMultipleObjects(2, waits, FALSE, TIMEOUT) != WAIT_OBJECT_0 + 1) goto done;

    /* The child's readiness alone says nothing about asynchronous delivery. */
    start = GetTickCount();
    do
    {
        if (!exchange(device, SAMPLE, &r) || r.phase == BROKEN || (r.child && r.child != pi.dwProcessId)) goto done;
        if (r.phase == PASSED)
        {
            ok = exchange(device, FINISH, &r) && r.phase == PASSED && r.child == pi.dwProcessId;
            break;
        }
        Sleep(10);
    } while (GetTickCount() - start < TIMEOUT);

done:
    if (pi.hProcess)
    {
        if (!SetEvent(release) || WaitForSingleObject(pi.hProcess, TIMEOUT) != WAIT_OBJECT_0)
        {
            TerminateProcess(pi.hProcess, 2);
            WaitForSingleObject(pi.hProcess, TIMEOUT);
            ok = FALSE;
        }
        if (!GetExitCodeProcess(pi.hProcess, &code) || code != CHILD_EXIT) ok = FALSE;
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
    }
    if (ready) CloseHandle(ready);
    if (release) CloseHandle(release);
    return ok;
}

static BOOL wait_service(SC_HANDLE service, DWORD state)
{
    SERVICE_STATUS s;
    DWORD start = GetTickCount();
    do
    {
        if (!QueryServiceStatus(service, &s) || s.dwServiceType != SERVICE_KERNEL_DRIVER) return FALSE;
        if (s.dwCurrentState == state) return !s.dwWin32ExitCode;
        if (s.dwCurrentState == SERVICE_STOPPED) return FALSE;
        Sleep(20);
    } while (GetTickCount() - start < 5000);
    return FALSE;
}

static BOOL stop_service(SC_HANDLE service)
{
    SERVICE_STATUS s;
    DWORD start = GetTickCount();

    /* The control file's final CLOSE can still be queued after CloseHandle. */
    while (!ControlService(service, SERVICE_CONTROL_STOP, &s))
    {
        if (GetLastError() != ERROR_BUSY || GetTickCount() - start >= 1000) return FALSE;
        Sleep(10);
    }
    return wait_service(service, SERVICE_STOPPED);
}

static DWORD WINAPI run(void *unused)
{
    SC_HANDLE scm, service;
    BOOL started, running;
    HANDLE device;
    DWORD ret = 2;
    (void)unused;

    /* A fresh service and its own load-order group. Never adopt an existing
     * service, even if the driver path happens to match. */
    scm = OpenSCManagerW(NULL, NULL, SC_MANAGER_CONNECT | SC_MANAGER_CREATE_SERVICE);
    if (!scm) return 2;
    service = CreateServiceW(scm, SERVICE, NULL, SERVICE_START | SERVICE_STOP | SERVICE_QUERY_STATUS | DELETE,
                             SERVICE_KERNEL_DRIVER, SERVICE_DEMAND_START, SERVICE_ERROR_NORMAL, IMAGE,
                             SERVICE, NULL, NULL, NULL, NULL);
    CloseServiceHandle(scm);
    if (!service) return 2;
    started = StartServiceW(service, 0, NULL);
    running = started && wait_service(service, SERVICE_RUNNING);
    /* Mark our service for deletion before risking a blocked pump. Keep
     * this handle for STOP and the final state check. */
    if (DeleteService(service) && running)
    {
        device = CreateFileW(L"\\\\.\\" CONTROL, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, 0, NULL);
        if (device != INVALID_HANDLE_VALUE)
        {
            ret = probe(device) ? 0 : 1;
            if (!CloseHandle(device)) ret = 2;
        }
    }
    if (started && !stop_service(service)) ret = 2;
    CloseServiceHandle(service);
    return ret;
}

int main(int argc, char **argv)
{
    HANDLE thread;
    DWORD code = 2;

    if (!private_prefix())
    {
        if (argc == 1) puts("driver-notify-reentry: unsafe environment");
        return 2;
    }
    if (argc == 4 && !strcmp(argv[1], "--child"))
    {
        char *end;
        ULONG ready = strtoul(argv[2], &end, 10), release;
        if (!ready || *end) return 2;
        release = strtoul(argv[3], &end, 10);
        if (!release || *end || ready == release || !SetEvent(ULongToHandle(ready))) return 2;
        return WaitForSingleObject(ULongToHandle(release), 2 * TIMEOUT) == WAIT_OBJECT_0 ? CHILD_EXIT : 2;
    }
    if (argc != 1) return 2;

    /* A synchronous IOCTL itself may never return on a broken pump. Bound
     * the whole controller independently, not just the polling loops. */
    setvbuf(stdout, NULL, _IONBF, 0);
    thread = CreateThread(NULL, 0, run, NULL, 0, NULL);
    if (thread)
    {
        if (WaitForSingleObject(thread, 35000) != WAIT_OBJECT_0)
        {
            puts("driver-notify-reentry: FAIL (timeout)");
            TerminateProcess(GetCurrentProcess(), 1);
            return 1;
        }
        if (!GetExitCodeThread(thread, &code)) code = 2;
        CloseHandle(thread);
    }
    puts(!code ? "driver-notify-reentry: PASS" : code == 1 ? "driver-notify-reentry: FAIL" :
         "driver-notify-reentry: setup or teardown failed");
    return code;
}
#endif

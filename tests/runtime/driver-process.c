/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Compare the requesting process and its own debug child in one IRP. */
#if defined(DRIVER_PROCESS_KERNEL) && defined(__MINGW32__)
#include <ntifs.h>
HANDLE NTAPI PsGetProcessInheritedFromUniqueProcessId(PEPROCESS);
#else
#include <stdarg.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#ifdef DRIVER_PROCESS_KERNEL
#include <windef.h>
#include <winbase.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntifs.h>
#else
#include <windows.h>
#include <winioctl.h>
#include <winternl.h>
#include <stdio.h>
#include <string.h>
#include <wchar.h>
#endif
#endif

#define PROCESS_IOCTL CTL_CODE(FILE_DEVICE_UNKNOWN, 0x800, METHOD_BUFFERED, FILE_ANY_ACCESS)

/* Fixed wire layout. Zero-extend the WOW64 PEB, but sign-extend Wine's
 * pointer-sized debug indicator so -1 compares equal across bitness. */
struct process_state
{
    ULONG pid, host_bits;
    ULONGLONG wow64;
    LONGLONG debug_port;
};

struct process_pair
{
    struct process_state parent, child;
};

#ifdef DRIVER_PROCESS_KERNEL
static UNICODE_STRING link = RTL_CONSTANT_STRING(L"\\DosDevices\\OrchardProcess");
PVOID NTAPI PsGetProcessDebugPort(PEPROCESS);
#ifdef _WIN64
PVOID NTAPI PsGetProcessWow64Process(PEPROCESS);
#endif

static void query_process(PEPROCESS process, struct process_state *state)
{
    state->pid = (ULONG)(ULONG_PTR)PsGetProcessId(process);
    state->host_bits = sizeof(void *) * 8;
#ifdef _WIN64
    state->wow64 = (ULONG_PTR)PsGetProcessWow64Process(process);
#else
    state->wow64 = 0;
#endif
    state->debug_port = (LONG_PTR)PsGetProcessDebugPort(process);
}

static NTSTATUS query_pair(IRP *irp, IO_STACK_LOCATION *stack)
{
    struct process_pair *pair = irp->AssociatedIrp.SystemBuffer;
    PEPROCESS parent = IoGetRequestorProcess(irp), child;
    NTSTATUS status;

    if (stack->Parameters.DeviceIoControl.IoControlCode != PROCESS_IOCTL)
        return STATUS_INVALID_DEVICE_REQUEST;
    if (!pair || stack->Parameters.DeviceIoControl.InputBufferLength != sizeof(*pair) ||
        stack->Parameters.DeviceIoControl.OutputBufferLength != sizeof(*pair))
        return STATUS_INFO_LENGTH_MISMATCH;
    if (!parent || !pair->child.pid) return STATUS_INVALID_PARAMETER;
    status = PsLookupProcessByProcessId((HANDLE)(ULONG_PTR)pair->child.pid, &child);
    if (status) return status;
    if (PsGetProcessInheritedFromUniqueProcessId(child) != PsGetProcessId(parent))
        status = STATUS_ACCESS_DENIED;
    else
    {
        query_process(parent, &pair->parent);
        query_process(child, &pair->child);
    }
    ObDereferenceObject(child);
    return status;
}

static NTSTATUS NTAPI dispatch(DEVICE_OBJECT *device, IRP *irp)
{
    IO_STACK_LOCATION *stack = IoGetCurrentIrpStackLocation(irp);
    NTSTATUS status = STATUS_SUCCESS;
    (void)device;

    irp->IoStatus.Information = 0;
    if (stack->MajorFunction == IRP_MJ_DEVICE_CONTROL)
    {
        status = query_pair(irp, stack);
        if (!status) irp->IoStatus.Information = sizeof(struct process_pair);
    }
    irp->IoStatus.Status = status;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    return status;
}

static void NTAPI unload(DRIVER_OBJECT *driver)
{
    IoDeleteSymbolicLink(&link);
    IoDeleteDevice(driver->DeviceObject);
}

NTSTATUS NTAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *key)
{
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"\\Device\\OrchardProcess");
    DEVICE_OBJECT *device;
    NTSTATUS status;
    (void)key;

    driver->DriverUnload = unload;
    driver->MajorFunction[IRP_MJ_CREATE] = driver->MajorFunction[IRP_MJ_CLEANUP] =
    driver->MajorFunction[IRP_MJ_CLOSE] = driver->MajorFunction[IRP_MJ_DEVICE_CONTROL] = dispatch;
    status = IoCreateDevice(driver, 0, &name, FILE_DEVICE_UNKNOWN, FILE_DEVICE_SECURE_OPEN, FALSE, &device);
    if (status) return status;
    if ((status = IoCreateSymbolicLink(&link, &name))) IoDeleteDevice(device);
    else device->Flags &= ~DO_DEVICE_INITIALIZING;
    return status;
}
#else
static BOOL check_process(const struct process_state *state, HANDLE process, DWORD pid,
                          BOOL child, BOOL expect_wow64)
{
    ULONG_PTR wow64 = 0, port;
    NTSTATUS status;

    /* Use the original Win32 handles, not the driver's process objects. */
    status = NtQueryInformationProcess(process, ProcessDebugPort, &port, sizeof(port), NULL);
    if (status)
    {
        printf("ProcessDebugPort for pid %lu failed: %#lx\n", pid, status);
        return FALSE;
    }
    if (state->host_bits == 64 &&
        (status = NtQueryInformationProcess(process, ProcessWow64Information, &wow64, sizeof(wow64), NULL)))
    {
        printf("ProcessWow64Information for pid %lu failed: %#lx\n", pid, status);
        return FALSE;
    }
    /* A WOW64 caller sees only the low 32 bits of the PEB in FineWine's
     * address window. The ARM64 parent checks its i386 child's full value. */
    if (state->pid != pid || !!port != child || state->debug_port != (LONG_PTR)port ||
        (state->host_bits == 64 && (!!wow64 != expect_wow64 || (ULONG_PTR)state->wow64 != wow64)))
    {
        printf("%s: pid %lu/%lu, WOW64 %#llx/%#llx, debug port %lld/%lld (driver/NT, host %lu-bit)\n",
               child ? "child" : "parent", state->pid, pid, state->wow64, (ULONGLONG)wow64,
               state->debug_port, (LONGLONG)(LONG_PTR)port, state->host_bits);
        return FALSE;
    }
    return TRUE;
}

static BOOL check_pair(HANDLE device, const PROCESS_INFORMATION *pi, BOOL wow64_child)
{
    struct process_pair input = {0}, result = {0};
    DWORD size;

    input.child.pid = pi->dwProcessId;
    if (!DeviceIoControl(device, PROCESS_IOCTL, &input, sizeof(input), &result, sizeof(result), &size, NULL))
    {
        printf("Process IOCTL for child %lu failed: %lu\n", pi->dwProcessId, GetLastError());
        return FALSE;
    }
    if (size != sizeof(result) || result.parent.host_bits != result.child.host_bits ||
        (result.parent.host_bits != 32 && result.parent.host_bits != 64))
    {
        printf("Invalid process reply: %lu bytes, host bits %lu/%lu\n", size,
               result.parent.host_bits, result.child.host_bits);
        return FALSE;
    }
    if (!check_process(&result.parent, GetCurrentProcess(), GetCurrentProcessId(), FALSE, sizeof(void *) == 4) ||
        !check_process(&result.child, pi->hProcess, pi->dwProcessId, TRUE, wow64_child)) return FALSE;
    if (result.parent.host_bits == 64)
        printf("WOW64 parent=%d child=%d, ", !!result.parent.wow64, !!result.child.wow64);
    return TRUE;
}

static BOOL run_child(HANDLE device, const PROCESS_INFORMATION *pi, BOOL wow64_child)
{
    /* One budget for the whole debug loop, below driver-checks.sh's 45s
     * watchdog. A slow event gets the remaining time, not a fresh deadline. */
    const DWORD timeout = 30000;
    DWORD start = GetTickCount(), count = 0, last = 0;
    DEBUG_EVENT event;
    BOOL created = FALSE, checked = FALSE;

    for (;;)
    {
        DWORD status = DBG_CONTINUE, elapsed = GetTickCount() - start;
        if (elapsed >= timeout || !WaitForDebugEvent(&event, timeout - elapsed))
        {
            DWORD error = elapsed >= timeout ? ERROR_SEM_TIMEOUT : GetLastError();
            printf("WaitForDebugEvent pid %lu failed: %lu after %lu ms, %lu events, last=%lu, checked=%d\n",
                   pi->dwProcessId, error, GetTickCount() - start, count, last, checked);
            return FALSE;
        }
        ++count;
        last = event.dwDebugEventCode;
        if (event.dwProcessId != pi->dwProcessId)
        {
            printf("Unexpected debug event %lu for pid %lu, expected %lu\n", last, event.dwProcessId, pi->dwProcessId);
            return FALSE;
        }
        switch (event.dwDebugEventCode)
        {
        case CREATE_PROCESS_DEBUG_EVENT:
            if (event.u.CreateProcessInfo.hFile) CloseHandle(event.u.CreateProcessInfo.hFile);
            if (created)
            {
                printf("Duplicate CREATE_PROCESS_DEBUG_EVENT for pid %lu\n", pi->dwProcessId);
                return FALSE;
            }
            created = TRUE;
            /* The child is alive and stopped at creation, with a real debug port. */
            checked = check_pair(device, pi, wow64_child);
            break;
        case LOAD_DLL_DEBUG_EVENT:
            if (event.u.LoadDll.hFile) CloseHandle(event.u.LoadDll.hFile);
            break;
        case EXCEPTION_DEBUG_EVENT:
            if (event.u.Exception.ExceptionRecord.ExceptionCode != (DWORD)EXCEPTION_BREAKPOINT &&
                event.u.Exception.ExceptionRecord.ExceptionCode != (DWORD)STATUS_WX86_BREAKPOINT)
                status = DBG_EXCEPTION_NOT_HANDLED;
            break;
        }
        if (!ContinueDebugEvent(event.dwProcessId, event.dwThreadId, status))
        {
            printf("ContinueDebugEvent pid %lu tid %lu event %lu failed: %lu\n",
                   event.dwProcessId, event.dwThreadId, last, GetLastError());
            return FALSE;
        }
        if (event.dwDebugEventCode == EXIT_PROCESS_DEBUG_EVENT)
        {
            if (!created || event.u.ExitProcess.dwExitCode)
                printf("Debug child %lu exited with %#lx after %lu events, saw CREATE=%d\n",
                       pi->dwProcessId, event.u.ExitProcess.dwExitCode, count, created);
            return checked && !event.u.ExitProcess.dwExitCode;
        }
    }
}

int main(int argc, char **argv)
{
    WCHAR path[MAX_PATH], cmd[] = L"driver-process --child";
    STARTUPINFOW si = {0};
    PROCESS_INFORMATION pi;
    HANDLE device;
    BOOL ok = FALSE, wow64_child = sizeof(void *) == 4;
    DWORD len;

    if (argc == 2 && !strcmp(argv[1], "--child")) return 0;
    /* Keep client diagnostics in the runner log even when Wine traces go to stderr. */
    setvbuf(stdout, NULL, _IONBF, 0);
    len = GetModuleFileNameW(NULL, path, MAX_PATH);
    if (!len || len >= MAX_PATH)
    {
        printf("GetModuleFileNameW failed: length %lu, error %lu\n", len, GetLastError());
        return 1;
    }
    if (argc == 2 && !strcmp(argv[1], "--wow64-child"))
    {
        /* Only the other self-built fixture next to this executable. */
        static const WCHAR child[] = L"process-i386.exe";
        WCHAR *slash = wcsrchr(path, '\\');
        if (!slash || (slash + 1 - path) + ARRAYSIZE(child) > MAX_PATH)
        {
            printf("Cannot form the i386 child path\n");
            return 1;
        }
        memcpy(slash + 1, child, sizeof(child));
        wow64_child = TRUE;
    }
    else if (argc != 1)
    {
        printf("Expected no arguments or --wow64-child\n");
        return 2;
    }
    device = CreateFileW(L"\\\\.\\OrchardProcess", GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, 0, NULL);
    if (device == INVALID_HANDLE_VALUE)
    {
        printf("Opening OrchardProcess failed: %lu\n", GetLastError());
        return 1;
    }
    si.cb = sizeof(si);
    if (CreateProcessW(path, cmd, NULL, NULL, FALSE, DEBUG_ONLY_THIS_PROCESS, NULL, NULL, &si, &pi))
    {
        ok = run_child(device, &pi, wow64_child);
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
    }
    else printf("Creating debug child (WOW64=%d) failed: %lu\n", wow64_child, GetLastError());
    CloseHandle(device);
    if (ok) printf("debug port parent=0 child=1 passed\n");
    return !ok;
}
#endif

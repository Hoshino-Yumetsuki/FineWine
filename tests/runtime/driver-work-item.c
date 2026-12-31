/* SPDX-License-Identifier: LGPL-2.1-or-later
 * A single, input-free IOCTL in a disposable AMD64 Wine driver host.
 * Build both images with driver-work-item-build.sh. With --token the same
 * controller and driver lifecycle run only the primary-token probe.
 */
#if !defined(FINEWINE_FEX_X64_TEST) || !defined(__x86_64__) || defined(_M_ARM64EC)
#error This fixture requires an AMD64 Wine test build
#endif
#ifdef DRIVER_WORK_ITEM_KERNEL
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
#include "driver-test-target.h"
#endif

#define PROBE CTL_CODE(FILE_DEVICE_UNKNOWN, 0x800, METHOD_BUFFERED, FILE_READ_ACCESS | FILE_WRITE_ACCESS)
#ifdef DRIVER_TOKEN
#define SERVICE L"FineWineToken"
#define FIXTURE "driver-token"
struct report { ULONG host; LONG failure; };
#else
#define SERVICE L"FineWineWorkItem"
#define FIXTURE "driver-work-item"
struct report
{
    ULONG host, caller, tid[3], pid[3], irql[3];
    LONG calls, freed, failure;
};
#endif

#ifdef DRIVER_WORK_ITEM_KERNEL
#define EXPECT(expr) do { if (!(expr)) InterlockedCompareExchange(&result.failure, __LINE__, 0); } while (0)
static UNICODE_STRING link = RTL_CONSTANT_STRING(L"\\DosDevices\\" SERVICE);
static struct report result;
static LONG started;

#ifdef DRIVER_TOKEN
#include "driver-token.h"

static NTSTATUS probe(DRIVER_OBJECT *driver, struct report *out)
{
    (void)driver;
    if (InterlockedExchange(&started, 1)) return STATUS_INVALID_DEVICE_STATE;
    *out = result;
    return STATUS_SUCCESS;
}
#else
extern DECLSPEC_IMPORT PEPROCESS PsInitialSystemProcess;

C_ASSERT(sizeof(WORK_QUEUE_ITEM) == 32);
C_ASSERT(FIELD_OFFSET(WORK_QUEUE_ITEM, WorkerRoutine) == 16);
C_ASSERT(FIELD_OFFSET(WORK_QUEUE_ITEM, Parameter) == 24);

#define TAG 0x6b725746 /* FWrk */
static WORK_QUEUE_ITEM *item;
static KEVENT entered, release, done[3];
static LONG cookie;
static volatile LONG queued;

static NTSTATUS wait_event(KEVENT *event, ULONG ms)
{
    LARGE_INTEGER timeout = {.QuadPart = -(LONGLONG)ms * 10000};
    return KeWaitForSingleObject(event, Executive, KernelMode, FALSE, &timeout);
}

static void observe(unsigned int i)
{
    PETHREAD thread = PsGetCurrentThread();
    PEPROCESS process = PsGetCurrentThreadProcess();
    HANDLE tid = PsGetCurrentThreadId(), pid = PsGetCurrentThreadProcessId();

    result.tid[i] = HandleToULong(tid);
    result.pid[i] = HandleToULong(pid);
    result.irql[i] = KeGetCurrentIrql();
    EXPECT(result.irql[i] == PASSIVE_LEVEL);
    EXPECT(thread && tid && PsGetThreadId(thread) == tid && result.tid[i] != result.caller);
    EXPECT(thread && PsIsSystemThread(thread) && PsGetThreadProcessId(thread) == pid);
    EXPECT(process && process == PsInitialSystemProcess && process == PsGetCurrentProcess());
    EXPECT(process && pid && pid == PsGetProcessId(process) && pid == PsGetCurrentProcessId());
    EXPECT(ExGetPreviousMode() == KernelMode && !PsGetCurrentThreadTeb());
    /* A pool may reuse the previous worker, but not recurse on its stack. */
    if (i && result.tid[i] == result.tid[i - 1]) EXPECT(wait_event(&done[i - 1], 0) == STATUS_SUCCESS);
}

static void WINAPI finish(void *arg)
{
    LONG n = InterlockedIncrement(&result.calls);
    EXPECT(n == 3);
    if (n != 3) return;
    observe(2);
    EXPECT(!arg && item->WorkerRoutine == finish && !item->Parameter);
    ExFreePoolWithTag(item, TAG);
    InterlockedIncrement(&result.freed);
    KeSetEvent(&done[2], IO_NO_INCREMENT, FALSE);
}

static void WINAPI work(void *arg)
{
    LONG n = InterlockedIncrement(&result.calls);
    EXPECT((n == 1 || n == 2) && n == queued);
    if (n > 2 || n != queued) return;
    observe(n - 1);
    EXPECT(arg == &cookie && item->Parameter == arg && item->WorkerRoutine == work);
    if (n == 1)
    {
        EXPECT(cookie == 0x1234);
        KeSetEvent(&entered, IO_NO_INCREMENT, FALSE);
        if (!result.failure) EXPECT(wait_event(&release, 5000) == STATUS_SUCCESS);
    }
    EXPECT(cookie == 0x5678);
    if (result.failure) ExFreePoolWithTag(item, TAG);
    else
    {
        /* First resubmit the dequeued item unchanged. Then reuse the same
         * storage with a different routine and a deliberately NULL argument.
         * The next callback can free it before ExQueueWorkItem returns. */
        if (n == 2) ExInitializeWorkItem(item, finish, NULL);
        InterlockedIncrement(&queued);
        ExQueueWorkItem(item, n == 1 ? CriticalWorkQueue : DelayedWorkQueue);
    }
    KeSetEvent(&done[n - 1], IO_NO_INCREMENT, FALSE);
}

static NTSTATUS probe(DRIVER_OBJECT *driver, struct report *out)
{
    PDRIVER_UNLOAD unload = driver->DriverUnload;
    KIRQL old;
    LONG i;

    if (InterlockedExchange(&started, 1) || KeGetCurrentIrql() != PASSIVE_LEVEL) return STATUS_INVALID_DEVICE_STATE;
    if (!(item = ExAllocatePoolWithTag(NonPagedPool, sizeof(*item), TAG))) return STATUS_INSUFFICIENT_RESOURCES;
    result.caller = HandleToULong(PsGetCurrentThreadId());
    KeInitializeEvent(&entered, NotificationEvent, FALSE);
    KeInitializeEvent(&release, NotificationEvent, FALSE);
    for (i = 0; i < 3; ++i) KeInitializeEvent(&done[i], NotificationEvent, FALSE);
    cookie = 0x1234;
    ExInitializeWorkItem(item, work, &cookie);
    /* A lost callback must fail the test, not leave a pending reference to
     * a stack/IRP buffer or let STOP unmap its code. Only rearm after drain. */
    driver->DriverUnload = NULL;
    queued = 1;
    old = KfRaiseIrql(DISPATCH_LEVEL);
    EXPECT(old == PASSIVE_LEVEL && KeGetCurrentIrql() == DISPATCH_LEVEL);
    ExQueueWorkItem(item, DelayedWorkQueue);
    EXPECT(KeGetCurrentIrql() == DISPATCH_LEVEL);
    KeLowerIrql(old);
    EXPECT(KeGetCurrentIrql() == PASSIVE_LEVEL);

    /* Only the submitter, after the enqueue has returned, can open the gate. */
    EXPECT(wait_event(&entered, 5000) == STATUS_SUCCESS);
    EXPECT(result.calls == 1 && wait_event(&done[0], 0) == STATUS_TIMEOUT);
    cookie = 0x5678;
    KeSetEvent(&release, IO_NO_INCREMENT, FALSE);
    for (i = 0; i < queued; ++i)
        if (wait_event(&done[i], 5000) != STATUS_SUCCESS) return STATUS_IO_TIMEOUT;
    driver->DriverUnload = unload;
    EXPECT(queued == 3 && result.calls == 3 && result.freed == 1);
    *out = result;
    return STATUS_SUCCESS;
}
#endif

static NTSTATUS WINAPI dispatch(DEVICE_OBJECT *device, IRP *irp)
{
    IO_STACK_LOCATION *stack = IoGetCurrentIrpStackLocation(irp);
    NTSTATUS status = STATUS_SUCCESS;
    irp->IoStatus.Information = 0;
    if (stack->MajorFunction == IRP_MJ_CREATE) irp->IoStatus.Information = FILE_OPENED;
    if (stack->MajorFunction == IRP_MJ_DEVICE_CONTROL)
    {
        if (stack->Parameters.DeviceIoControl.IoControlCode != PROBE) status = STATUS_INVALID_DEVICE_REQUEST;
        else if (stack->Parameters.DeviceIoControl.InputBufferLength || !irp->AssociatedIrp.SystemBuffer ||
                 stack->Parameters.DeviceIoControl.OutputBufferLength != sizeof(struct report))
            status = STATUS_INFO_LENGTH_MISMATCH;
        else if (!(status = probe(device->DriverObject, irp->AssociatedIrp.SystemBuffer)))
            irp->IoStatus.Information = sizeof(struct report);
    }
    irp->IoStatus.Status = status;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    return status;
}

static void WINAPI unload(DRIVER_OBJECT *driver)
{
    IoDeleteSymbolicLink(&link);
    IoDeleteDevice(driver->DeviceObject);
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *key)
{
    UNICODE_STRING service = RTL_CONSTANT_STRING(L"\\Registry\\Machine\\System\\CurrentControlSet\\Services\\" SERVICE);
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"\\Device\\" SERVICE);
    DEVICE_OBJECT *device;
    NTSTATUS status;

    if (!RtlEqualUnicodeString(key, &service, TRUE)) return STATUS_INVALID_PARAMETER;
    result.host = HandleToULong(PsGetCurrentProcessId());
#ifdef DRIVER_TOKEN
    /* Use the local driver host, not the IOCTL requestor or a work queue. */
    test_primary_token();
#endif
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
#define CONTROLLER L"C:\\" FIXTURE L".exe"
#define IMAGE L"C:\\windows\\system32\\drivers\\" FIXTURE L".sys"

static BOOL wait_service(SC_HANDLE service, DWORD state)
{
    SERVICE_STATUS s;
    DWORD start = GetTickCount();
    do
    {
        if (!QueryServiceStatus(service, &s) || s.dwServiceType != SERVICE_KERNEL_DRIVER) return FALSE;
        if (s.dwCurrentState == state) return !s.dwWin32ExitCode && !s.dwServiceSpecificExitCode;
        if (s.dwCurrentState == SERVICE_STOPPED) return FALSE;
        Sleep(20);
    } while (GetTickCount() - start < 5000);
    return FALSE;
}

static BOOL stop_service(SC_HANDLE service)
{
    SERVICE_STATUS s;
    DWORD start = GetTickCount();
    /* The final CLOSE can still be queued after CloseHandle. */
    while (!ControlService(service, SERVICE_CONTROL_STOP, &s))
    {
        if (GetLastError() != ERROR_BUSY || GetTickCount() - start >= 2000) return FALSE;
        Sleep(10);
    }
    return wait_service(service, SERVICE_STOPPED);
}

static BOOL exercise(HANDLE device, HANDLE *host)
{
    struct report r;
    DWORD bytes;
    if (!DeviceIoControl(device, PROBE, NULL, 0, &r, sizeof(r), &bytes, NULL) || bytes != sizeof(r)) return FALSE;
#ifdef DRIVER_TOKEN
    if (r.failure) fprintf(stderr, "driver-token: check failed at line %ld\n", r.failure);
    if (!r.host || r.host == GetCurrentProcessId() || r.failure) return FALSE;
#else
    DWORD i;
    printf("driver-work-item: host=%lu caller=%lu callbacks=%ld freed=%ld failure_line=%ld\n",
           r.host, r.caller, r.calls, r.freed, r.failure);
    for (i = 0; i < 3; ++i)
        printf("worker[%lu] tid=%lu pid=%lu irql=%lu\n", i, r.tid[i], r.pid[i], r.irql[i]);
    if (!r.host || r.host == GetCurrentProcessId() || r.caller != GetCurrentThreadId() ||
        r.failure || r.calls != 3 || r.freed != 1) return FALSE;
    for (i = 0; i < 3; ++i)
        if (!r.tid[i] || r.tid[i] == r.caller || !r.pid[i] || r.pid[i] != r.pid[0] || r.irql[i]) return FALSE;
#endif
    *host = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, r.host);
    return *host && WaitForSingleObject(*host, 0) == WAIT_TIMEOUT;
}

int main(int argc, char **argv)
{
    SC_HANDLE scm, service;
    HANDLE device, host = NULL;
    BOOL started, ok = FALSE;
    DWORD code;
    (void)argv;
    if (argc != 1 || !driver_test_private_prefix(CONTROLLER) || !driver_test_file(IMAGE)) return 2;
    scm = OpenSCManagerW(NULL, NULL, SC_MANAGER_CONNECT | SC_MANAGER_CREATE_SERVICE);
    if (!scm) return 2;
    service = CreateServiceW(scm, SERVICE, NULL, SERVICE_START | SERVICE_STOP | SERVICE_QUERY_STATUS | DELETE,
                             SERVICE_KERNEL_DRIVER, SERVICE_DEMAND_START, SERVICE_ERROR_NORMAL, IMAGE,
                             SERVICE, NULL, NULL, NULL, NULL);
    CloseServiceHandle(scm);
    if (!service) return 2;
    started = StartServiceW(service, 0, NULL);
    if (started && wait_service(service, SERVICE_RUNNING))
    {
        device = CreateFileW(L"\\\\.\\" SERVICE, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, 0, NULL);
        if (device != INVALID_HANDLE_VALUE)
        {
            ok = exercise(device, &host);
            if (!CloseHandle(device)) ok = FALSE;
        }
    }
    if (!ok) fprintf(stderr, FIXTURE ": start or probe failed (error %lu)\n", GetLastError());
    if (started && !stop_service(service)) ok = FALSE;
    if (host)
    {
        if (WaitForSingleObject(host, 10000) != WAIT_OBJECT_0 || !GetExitCodeProcess(host, &code) || code) ok = FALSE;
        CloseHandle(host);
    }
    if (!DeleteService(service)) ok = FALSE;
    CloseServiceHandle(service);
    if (!ok) return 1;
    puts(FIXTURE ": PASS (stopped, host exited 0, service deleted)");
    return 0;
}
#endif

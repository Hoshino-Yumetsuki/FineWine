/* SPDX-License-Identifier: LGPL-2.1-or-later
 * MinGW AMD64: define ORCHARD_FEX_DRIVER for orchardfex.sys, otherwise build
 * the controller. Only run inside the dedicated FEX Darwin prefix (Z: is the userspace root).
 */
#if !defined(__x86_64__) || defined(__arm64ec__) || defined(_M_ARM64EC)
#error This probe requires an AMD64 target
#endif

#ifdef ORCHARD_FEX_DRIVER
#include <ntddk.h>
#include <ntimage.h>
#include "fex-x64-mutex.h"
#else
#include <windows.h>
#include <winioctl.h>
#include <stdio.h>
#endif

#define PROBE_IOCTL CTL_CODE(FILE_DEVICE_UNKNOWN, 0x800, METHOD_BUFFERED, FILE_READ_ACCESS | FILE_WRITE_ACCESS)
#define PROBE_KEY 0x4f524348u

enum { PLAIN, CHPE, UNVERIFIED };
struct image { USHORT machine, kind; };
struct packet
{
    ULONG challenge, answer, pointer_bytes;
    struct image driver, kernel;
};

#ifdef ORCHARD_FEX_DRIVER

/* Exported by ntoskrnl, but absent from MinGW's DDK declarations. */
NTKERNELAPI PVOID NTAPI RtlPcToFileHeader(PVOID pc, PVOID *base);
NTKERNELAPI PIMAGE_NT_HEADERS NTAPI RtlImageNtHeader(PVOID base);

static UNICODE_STRING link = RTL_CONSTANT_STRING(L"\\DosDevices\\OrchardFexProbe");
static struct image driver_image, kernel_image;

/* Only inspect the two loader-owned images, never an address from the IOCTL.
 * MinGW's DDK load-config structure predates these PE32+ fields. */
static struct image inspect(PVOID base, PVOID pc, ULONG expected_size)
{
    enum { DVRT = 0xc0, CHPE_POINTER = 0xc8, DVRT_SECTION = 0xe4 };
    struct image result = {0, UNVERIFIED};
    const IMAGE_NT_HEADERS64 *nt;
    const IMAGE_DATA_DIRECTORY *dir;
    const UCHAR *cfg;
    ULONG size, length;
    ULONGLONG value;
    USHORT section;

    if (!base || !(nt = RtlImageNtHeader(base)) || nt->Signature != IMAGE_NT_SIGNATURE ||
        nt->FileHeader.SizeOfOptionalHeader < sizeof(nt->OptionalHeader) ||
        nt->OptionalHeader.Magic != IMAGE_NT_OPTIONAL_HDR64_MAGIC) return result;
    size = nt->OptionalHeader.SizeOfImage;
    if ((expected_size && expected_size != size) || (ULONG_PTR)pc - (ULONG_PTR)base >= size ||
        nt->OptionalHeader.NumberOfRvaAndSizes <= IMAGE_DIRECTORY_ENTRY_LOAD_CONFIG) return result;
    result.machine = nt->FileHeader.Machine;
    dir = &nt->OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_LOAD_CONFIG];
    if (dir->Size || dir->VirtualAddress)
    {
        if (!dir->VirtualAddress || dir->VirtualAddress >= size || dir->Size < sizeof(length) ||
            dir->Size > size - dir->VirtualAddress) return result;
        cfg = (const UCHAR *)base + dir->VirtualAddress;
        RtlCopyMemory(&length, cfg, sizeof(length));
        if (length < sizeof(length) || length > dir->Size) return result;
        if (dir->Size > DVRT)
        {
            if (length < CHPE_POINTER + sizeof(value)) return result;
            RtlCopyMemory(&value, cfg + CHPE_POINTER, sizeof(value));
            if (value) { result.kind = CHPE; return result; }
            /* A dynamic relocation table alone does not prove ARM64X. */
            RtlCopyMemory(&value, cfg + DVRT, sizeof(value));
            if (value) return result;
            if (dir->Size > DVRT_SECTION)
            {
                if (length < DVRT_SECTION + sizeof(section)) return result;
                RtlCopyMemory(&section, cfg + DVRT_SECTION, sizeof(section));
                if (section) return result;
            }
        }
    }
    result.kind = PLAIN;
    return result;
}

static NTSTATUS NTAPI dispatch(DEVICE_OBJECT *device, IRP *irp)
{
    IO_STACK_LOCATION *stack = IoGetCurrentIrpStackLocation(irp);
    struct packet *p = irp->AssociatedIrp.SystemBuffer;
    NTSTATUS status = STATUS_SUCCESS;

    (void)device;
    irp->IoStatus.Information = 0;
    if (stack->MajorFunction == IRP_MJ_DEVICE_CONTROL)
    {
        if (stack->Parameters.DeviceIoControl.IoControlCode != PROBE_IOCTL)
            status = STATUS_INVALID_DEVICE_REQUEST;
        else if (!p || stack->Parameters.DeviceIoControl.InputBufferLength != sizeof(*p) ||
                 stack->Parameters.DeviceIoControl.OutputBufferLength != sizeof(*p))
            status = STATUS_INVALID_BUFFER_SIZE;
        else
        {
            p->answer = p->challenge ^ PROBE_KEY;
            p->pointer_bytes = sizeof(PVOID);
            p->driver = driver_image;
            p->kernel = kernel_image;
            irp->IoStatus.Information = sizeof(*p);
        }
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

NTSTATUS NTAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *registry)
{
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"\\Device\\OrchardFexProbe");
    UNICODE_STRING routine = RTL_CONSTANT_STRING(L"IoCreateDevice");
    PVOID pc = MmGetSystemRoutineAddress(&routine), kernel = NULL;
    DEVICE_OBJECT *device;
    NTSTATUS status;

    (void)registry;
    /* Resolve the actual kernel export, not a compiler-generated import thunk. */
    if (!pc || !RtlPcToFileHeader(pc, &kernel) || kernel == driver->DriverStart)
        return STATUS_INVALID_IMAGE_FORMAT;
    driver_image = inspect(driver->DriverStart, (PVOID)DriverEntry, driver->DriverSize);
    kernel_image = inspect(kernel, pc, 0);
    status = test_guarded_mutex();
    if (status != STATUS_SUCCESS) return status;
    driver->DriverUnload = unload;
    driver->MajorFunction[IRP_MJ_CREATE] = dispatch;
    driver->MajorFunction[IRP_MJ_CLEANUP] = dispatch;
    driver->MajorFunction[IRP_MJ_CLOSE] = dispatch;
    driver->MajorFunction[IRP_MJ_DEVICE_CONTROL] = dispatch;
    status = IoCreateDevice(driver, 0, &name, FILE_DEVICE_UNKNOWN, FILE_DEVICE_SECURE_OPEN, FALSE, &device);
    if (!NT_SUCCESS(status)) return status;
    status = IoCreateSymbolicLink(&link, &name);
    if (NT_SUCCESS(status)) device->Flags &= ~DO_DEVICE_INITIALIZING;
    else IoDeleteDevice(device);
    return status;
}

#else

static const WCHAR path[] = L"C:\\windows\\system32\\drivers\\orchardfex.sys";

static BOOL failed(const char *step)
{
    fprintf(stderr, "OrchardFexProbe: %s failed: %lu\n", step, GetLastError());
    return FALSE;
}

static BOOL wait_state(SC_HANDLE service, DWORD target)
{
    SERVICE_STATUS s;
    DWORD start = GetTickCount();
    do
    {
        if (!QueryServiceStatus(service, &s)) return failed("QueryServiceStatus");
        if (s.dwCurrentState == target) return TRUE;
        if (s.dwCurrentState == SERVICE_STOPPED) break;
        Sleep(50);
    } while (GetTickCount() - start < 10000);
    fprintf(stderr, "OrchardFexProbe: state %lu, expected %lu, exit %lu/%lu\n",
            s.dwCurrentState, target, s.dwWin32ExitCode, s.dwServiceSpecificExitCode);
    return FALSE;
}

/* During initial boot SCM serializes driver starts with auto-start services. */
static BOOL start_probe(SC_HANDLE service)
{
    DWORD start = GetTickCount();
    while (!StartServiceW(service, 0, NULL))
    {
        DWORD error = GetLastError();
        if (error != ERROR_SERVICE_DATABASE_LOCKED || GetTickCount() - start >= 30000)
        {
            SetLastError(error);
            return failed("StartService");
        }
        Sleep(200);
    }
    return TRUE;
}

static BOOL exchange(void)
{
    struct packet in = {.challenge = (GetTickCount() ^ GetCurrentProcessId()) | 1u}, out = {0};
    DWORD bytes = 0;
    HANDLE device = CreateFileW(L"\\\\.\\OrchardFexProbe", GENERIC_READ | GENERIC_WRITE,
                                0, NULL, OPEN_EXISTING, 0, NULL);
    BOOL ok;

    if (device == INVALID_HANDLE_VALUE) return failed("CreateFile");
    ok = DeviceIoControl(device, PROBE_IOCTL, &in, sizeof(in), &out, sizeof(out), &bytes, NULL);
    if (!ok) failed("DeviceIoControl");
    if (!CloseHandle(device)) return failed("CloseHandle");
    if (!ok) return FALSE;
    printf("bytes=%lu answer=%#lx pointer_bytes=%lu driver=%#x/%u ntoskrnl=%#x/%u "
           "(0=plain 1=CHPE 2=unverified)\n", bytes, out.answer, out.pointer_bytes,
           out.driver.machine, out.driver.kind, out.kernel.machine, out.kernel.kind);
    return bytes == sizeof(out) && out.challenge == in.challenge && out.answer == (in.challenge ^ PROBE_KEY) &&
           out.pointer_bytes == 8 && out.driver.machine == IMAGE_FILE_MACHINE_AMD64 &&
           out.kernel.machine == IMAGE_FILE_MACHINE_AMD64 && out.driver.kind == PLAIN && out.kernel.kind == PLAIN;
}

int main(void)
{
    const DWORD access = SERVICE_START | SERVICE_STOP | SERVICE_QUERY_STATUS | DELETE;
    SC_HANDLE scm, service;
    SERVICE_STATUS s;
    static const WCHAR expected[] = L"\\??\\Z:\\home\\user\\prefix";
    WCHAR opt[2], prefix[ARRAYSIZE(expected)];
    DWORD attrs, drives = GetLogicalDrives();
    BOOL ok = FALSE;

    if (GetEnvironmentVariableW(L"FINEWINE_FEX_TEST", opt, 2) != 1 || opt[0] != L'1' ||
        GetEnvironmentVariableW(L"WINECONFIGDIR", prefix, ARRAYSIZE(prefix)) != ARRAYSIZE(expected) - 1 ||
        _wcsicmp(prefix, expected) || drives != ((1u << 2) | (1u << 25)) ||
        GetFileAttributesW(L"Z:\\opt\\wine\\bin\\wineserver") == INVALID_FILE_ATTRIBUTES)
    {
        fprintf(stderr, "Requires the private FEX test prefix (logical drives: %#lx)\n", drives);
        return 2;
    }
    attrs = GetFileAttributesW(path);
    if (attrs == INVALID_FILE_ATTRIBUTES || (attrs & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)))
    {
        fputs("Expected a regular C:\\windows\\system32\\drivers\\orchardfex.sys\n", stderr);
        return 2;
    }
    scm = OpenSCManagerW(NULL, NULL, SC_MANAGER_CREATE_SERVICE);
    if (!scm) { failed("OpenSCManager"); return 1; }
    service = CreateServiceW(scm, L"OrchardFexProbe", NULL, access, SERVICE_KERNEL_DRIVER,
                             SERVICE_DEMAND_START, SERVICE_ERROR_NORMAL, path, NULL, NULL, NULL, NULL, NULL);
    if (!service) failed("CreateService"); /* Never open or delete a pre-existing service. */
    else
    {
        if (start_probe(service))
        {
            ok = wait_state(service, SERVICE_RUNNING) && exchange();
            if (!ControlService(service, SERVICE_CONTROL_STOP, &s)) ok = failed("ControlService(STOP)");
            else if (!wait_state(service, SERVICE_STOPPED)) ok = FALSE;
        }
        if (!DeleteService(service)) ok = failed("DeleteService");
        CloseServiceHandle(service);
    }
    CloseServiceHandle(scm);
    puts(ok ? "OrchardFexProbe: PASS" : "OrchardFexProbe: FAIL");
    return ok ? 0 : 1;
}
#endif

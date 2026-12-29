/* SPDX-License-Identifier: LGPL-2.1-or-later
 * ARM64 FineWine only, in a fresh C-only prefix (see driver-notify-lifecycle.c).
 * DRIVER_IMAGE_NOTIFY_KERNEL: native DLL staged as OrchardImage.sys in drivers.
 * Otherwise: C:\image-notify.exe (-mconsole -ladvapi32), no arguments.
 * Build driver-image-library.c with -shared as C:\OrchardImageTest.dll.
 * Exit codes: 0 passed, 1 failed checks, 2 unsafe environment or setup error.
 *
 * Only the controller opens the device. The child holds a non-executable
 * image view, then loads the same DLL normally with two, one and zero
 * registrations. Neither IPC channel carries raw image addresses or paths.
 */
#include <stdarg.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#ifdef DRIVER_IMAGE_NOTIFY_KERNEL
#include <windef.h>
#include <winbase.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntifs.h>
#else
#include <windows.h>
#include <winternl.h>
#include <psapi.h>
#include <winioctl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#endif

#if !defined(__aarch64__) || defined(__arm64ec__)
#error This probe is for native ARM64 FineWine only
#endif

#define SERVICE L"FineWineImageNotify"
#define DEVICE L"OrchardImage"
#define TEST_EXE L"image-notify.exe"
#define TEST_DLL L"OrchardImageTest.dll"
#define IMAGE_IOCTL CTL_CODE(FILE_DEVICE_UNKNOWN, 0x800, METHOD_BUFFERED, FILE_READ_ACCESS | FILE_WRITE_ACCESS)

enum operation { ARM, BIND, SAMPLE, REPEAT, REMOVE };
struct request
{
    ULONG op, parent, child;
    ULONGLONG salt;
};

struct image { ULONGLONG tag, size; };
struct hit
{
    ULONG pid, count, user_count;
    /* Two deliveries for the first load, one for the next. Count any
     * excess too, without retaining unbounded per-callback data. */
    struct image images[3];
};
struct report
{
    ULONG host;
    NTSTATUS status;
    struct hit exe, dll;
};

/* A per-run equality tag, not a security boundary. The xor shifts and odd
 * multiplier preserve distinctions across all 64 bits. Never log the tag. */
static ULONGLONG base_tag(const void *base, ULONGLONG salt)
{
    ULONGLONG x = (ULONG_PTR)base ^ salt;
    x = (x ^ (x >> 32)) * 0x9e3779b97f4a7c15ULL;
    return x ^ (x >> 31);
}

#ifdef DRIVER_IMAGE_NOTIFY_KERNEL
static UNICODE_STRING link = RTL_CONSTANT_STRING(L"\\DosDevices\\" DEVICE);
static KSPIN_LOCK lock;
static ULONG host, parent, registrations;
static struct
{
    ULONGLONG salt;
    ULONG child;
    struct hit exe, dll;
} watch;

/* FullImageName is counted, not necessarily terminated. Compare just the
 * final component, never a suffix of a longer name. */
static BOOL basename_is(const UNICODE_STRING *name, const UNICODE_STRING *wanted)
{
    UNICODE_STRING leaf;
    ULONG start;

    if (!name || !name->Buffer || name->Length % sizeof(WCHAR) || name->Length < wanted->Length ||
        name->Length > name->MaximumLength) return FALSE;
    start = (name->Length - wanted->Length) / sizeof(WCHAR);
    if (start && name->Buffer[start - 1] != '\\' && name->Buffer[start - 1] != '/') return FALSE;
    leaf.Buffer = name->Buffer + start;
    leaf.Length = leaf.MaximumLength = wanted->Length;
    return RtlEqualUnicodeString(&leaf, wanted, TRUE);
}

static void WINAPI image_notify(UNICODE_STRING *name, HANDLE pid, IMAGE_INFO *info)
{
    static const UNICODE_STRING exe = RTL_CONSTANT_STRING(TEST_EXE), dll = RTL_CONSTANT_STRING(TEST_DLL);
    ULONG child, id = HandleToULong(pid);
    struct hit *hit;
    KIRQL irql;

    if (!id || id == parent || id == host || pid != ULongToHandle(id)) return;
    /* Reject other PIDs before touching the name once bound. Keep the
     * Unicode comparison outside the lock and recheck the binding below. */
    KeAcquireSpinLock(&lock, &irql);
    child = watch.child;
    KeReleaseSpinLock(&lock, irql);
    if (child && child != id) return;
    if (basename_is(name, &exe)) hit = &watch.exe;
    else if (child && basename_is(name, &dll)) hit = &watch.dll;
    else return;

    /* The EXE can be queued before CreateProcess returns, even suspended.
     * Keep one exact-name candidate until BIND confirms the child's ID.
     * Never gate on registrations: a callback after removal must still count. */
    KeAcquireSpinLock(&lock, &irql);
    if ((!watch.child || watch.child == id) && (!hit->pid || hit->pid == id))
    {
        hit->pid = id;
        if (hit->count < ARRAYSIZE(hit->images) && info)
        {
            struct image *image = &hit->images[hit->count];
            if (info->ImageBase) image->tag = base_tag(info->ImageBase, watch.salt);
            image->size = info->ImageSize;
            if (!info->SystemModeImage) ++hit->user_count;
        }
        ++hit->count;
    }
    KeReleaseSpinLock(&lock, irql);
}

static NTSTATUS remove_one(void)
{
    /* Even with a zero balance, test the real API's not-found response. */
    NTSTATUS status = PsRemoveLoadImageNotifyRoutine(image_notify);
    if (!status && registrations) --registrations;
    if (status == STATUS_PROCEDURE_NOT_FOUND) registrations = 0;
    return status;
}

static NTSTATUS unregister_callbacks(void)
{
    NTSTATUS status;
    while (registrations)
        if ((status = remove_one())) return status;
    return STATUS_SUCCESS;
}

static NTSTATUS control(IRP *irp, IO_STACK_LOCATION *stack)
{
    struct report *out = irp->AssociatedIrp.SystemBuffer;
    struct request in;
    KIRQL irql;
    NTSTATUS status;

    if (stack->Parameters.DeviceIoControl.IoControlCode != IMAGE_IOCTL) return STATUS_INVALID_DEVICE_REQUEST;
    if (!out || stack->Parameters.DeviceIoControl.InputBufferLength != sizeof(in) ||
        stack->Parameters.DeviceIoControl.OutputBufferLength != sizeof(*out)) return STATUS_INFO_LENGTH_MISMATCH;
    RtlCopyMemory(&in, out, sizeof(in));
    RtlZeroMemory(out, sizeof(*out));
    if (!in.parent || IoGetRequestorProcessId(irp) != in.parent) return STATUS_ACCESS_DENIED;
    out->host = host;
    if (in.op == ARM)
    {
        if (parent || in.child || !in.salt) return STATUS_INVALID_DEVICE_STATE;
        parent = in.parent;
        watch.salt = in.salt;
        status = PsSetLoadImageNotifyRoutine(image_notify);
        if (!status) ++registrations;
        return status;
    }
    if (in.parent != parent || in.salt != watch.salt || !in.child || in.child == parent || in.child == host ||
        in.op > REMOVE) return STATUS_INVALID_PARAMETER;
    if (in.op == BIND)
    {
        PEPROCESS process;
        BOOL ours;

        /* Only accept the controller's direct child. No lookup from the
         * callback, no enumeration and no handles to read another address space. */
        if (!registrations || watch.child) return STATUS_INVALID_DEVICE_STATE;
        if ((status = PsLookupProcessByProcessId(ULongToHandle(in.child), &process))) return status;
        ours = PsGetProcessInheritedFromUniqueProcessId(process) == ULongToHandle(parent);
        ObDereferenceObject(process);
        if (!ours) return STATUS_ACCESS_DENIED;
        KeAcquireSpinLock(&lock, &irql);
        watch.child = in.child;
        if (watch.exe.pid != in.child) RtlZeroMemory(&watch.exe, sizeof(watch.exe));
        KeReleaseSpinLock(&lock, irql);
        return STATUS_SUCCESS;
    }
    if (watch.child != in.child) return STATUS_INVALID_DEVICE_STATE;
    /* Return the actual NTSTATUS independently of transport success. Neither
     * registration nor removal may hold the lock taken by image_notify. */
    if (in.op == REPEAT)
    {
        if (registrations != 1) return STATUS_INVALID_DEVICE_STATE;
        out->status = PsSetLoadImageNotifyRoutine(image_notify);
        if (!out->status) ++registrations;
    }
    else if (in.op == REMOVE) out->status = remove_one();
    KeAcquireSpinLock(&lock, &irql);
    out->exe = watch.exe;
    out->dll = watch.dll;
    KeReleaseSpinLock(&lock, irql);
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
    {
        parent = 0;
        RtlZeroMemory(&watch, sizeof(watch));
    }
    irp->IoStatus.Status = status;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    return status;
}

static void WINAPI unload(DRIVER_OBJECT *driver)
{
    unregister_callbacks();
    IoDeleteSymbolicLink(&link);
    IoDeleteDevice(driver->DeviceObject);
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *key)
{
    UNICODE_STRING expected = RTL_CONSTANT_STRING(
        L"\\Registry\\Machine\\System\\CurrentControlSet\\Services\\" SERVICE);
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"\\Device\\" DEVICE);
    DEVICE_OBJECT *device;
    NTSTATUS status;

    if (!RtlEqualUnicodeString(key, &expected, TRUE)) return STATUS_INVALID_PARAMETER;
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
#define CONTROLLER L"C:\\" TEST_EXE
#define LIBRARY L"C:\\" TEST_DLL
#define DRIVER L"C:\\windows\\system32\\drivers\\" DEVICE L".sys"
#define TIMEOUT 12000
#define CHILD_EXIT 0x59

static SC_HANDLE service;
static BOOL started;
static HANDLE device = INVALID_HANDLE_VALUE, host_process;
static DWORD host;
static unsigned int failures;

static BOOL disabled(const char *name)
{
    const char *value = getenv(name);
    return value && !strcmp(value, "0");
}

static BOOL private_prefix(void)
{
    static const WCHAR *const files[] = {CONTROLLER, DRIVER, LIBRARY};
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
    if (!config || wcsncmp(config, L"\\??\\unix", 8)) return FALSE;
    config += 8;
    for (; *prefix; ++prefix, ++config)
        if (*config != (*prefix == '/' ? '\\' : *prefix)) return FALSE;
    if (*config) return FALSE;
    len = GetModuleFileNameW(NULL, image, ARRAYSIZE(image));
    if (!len || len >= ARRAYSIZE(image) || lstrcmpiW(image, CONTROLLER)) return FALSE;
    for (i = 0; i < ARRAYSIZE(files); ++i)
    {
        DWORD attr = GetFileAttributesW(files[i]);
        if (attr == INVALID_FILE_ATTRIBUTES || (attr & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)))
            return FALSE;
    }
    return TRUE;
}

static BOOL failed(const char *step, DWORD error)
{
    fprintf(stderr, "driver-image-notify: %s failed (%lu)\n", step, error);
    return FALSE;
}

static BOOL wait_service(DWORD state)
{
    SERVICE_STATUS s;
    DWORD start = GetTickCount();

    do
    {
        if (!QueryServiceStatus(service, &s)) return failed("QueryServiceStatus", GetLastError());
        if (s.dwCurrentState == state && s.dwServiceType == SERVICE_KERNEL_DRIVER && !s.dwWin32ExitCode)
            return TRUE;
        if (s.dwCurrentState == SERVICE_STOPPED) return failed("driver state", s.dwWin32ExitCode);
        Sleep(20);
    } while (GetTickCount() - start < 5000);
    return failed("driver state", ERROR_TIMEOUT);
}

static BOOL start_driver(SC_HANDLE scm)
{
    DWORD access = SERVICE_START | SERVICE_STOP | SERVICE_QUERY_STATUS | DELETE;

    /* Fresh service and its own host group. Never open a pre-existing service. */
    service = CreateServiceW(scm, SERVICE, NULL, access, SERVICE_KERNEL_DRIVER, SERVICE_DEMAND_START,
                             SERVICE_ERROR_NORMAL, DRIVER, SERVICE, NULL, NULL, NULL, NULL);
    if (!service) return failed("CreateService", GetLastError());
    if (!StartServiceW(service, 0, NULL)) return failed("StartService", GetLastError());
    started = TRUE;
    if (!wait_service(SERVICE_RUNNING)) return FALSE;
    device = CreateFileW(L"\\\\.\\" DEVICE, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, 0, NULL);
    return device != INVALID_HANDLE_VALUE || failed("open device", GetLastError());
}

static BOOL stop_driver(void)
{
    SERVICE_STATUS s;
    BOOL ok = TRUE;
    DWORD code;

    if (!service) return TRUE;
    if (device != INVALID_HANDLE_VALUE) CloseHandle(device);
    if (started)
    {
        if (!ControlService(service, SERVICE_CONTROL_STOP, &s)) ok = failed("STOP", GetLastError());
        else if (!wait_service(SERVICE_STOPPED)) ok = FALSE;
        if (host_process && (WaitForSingleObject(host_process, 10000) != WAIT_OBJECT_0 ||
                             !GetExitCodeProcess(host_process, &code) || code))
            ok = failed("host exit", ERROR_GEN_FAILURE);
    }
    if (host_process) CloseHandle(host_process);
    if (!DeleteService(service)) ok = failed("DeleteService", GetLastError());
    CloseServiceHandle(service);
    return ok;
}

static BOOL exchange(struct request *in, enum operation op, struct report *out)
{
    static const char *const names[] = {"register", "bind child", "sample", "repeat", "remove"};
    DWORD size;

    in->op = op;
    if (!DeviceIoControl(device, IMAGE_IOCTL, in, sizeof(*in), out, sizeof(*out), &size, NULL))
        return failed(names[op], GetLastError());
    if (size != sizeof(*out) || !out->host || out->host == in->parent || out->host == in->child)
        return failed("distinct driver host", ERROR_INVALID_DATA);
    if (op == ARM)
    {
        host = out->host;
        host_process = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, host);
        if (!host_process) return failed("open test host", GetLastError());
    }
    if (host != out->host || WaitForSingleObject(host_process, 0) != WAIT_TIMEOUT)
        return failed("live driver host", ERROR_INVALID_DATA);
    return TRUE;
}

/* Only anonymous, inherited synchronization objects; no device in the child. */
struct channel
{
    HANDLE ready, advance;
    ULONG child, map_error;
    ULONGLONG salt;
    struct image exe, dll;
};

static BOOL rendezvous(struct channel *c)
{
    return SetEvent(c->ready) && WaitForSingleObject(c->advance, TIMEOUT) == WAIT_OBJECT_0;
}

static const IMAGE_NT_HEADERS64 *pe_headers(const void *base, SIZE_T available)
{
    const IMAGE_DOS_HEADER *dos = base;
    const IMAGE_NT_HEADERS64 *nt;

    if (available < sizeof(*dos) + sizeof(*nt) || dos->e_magic != IMAGE_DOS_SIGNATURE ||
        dos->e_lfanew < (LONG)sizeof(*dos) || (DWORD)dos->e_lfanew > available - sizeof(*nt)) return NULL;
    nt = (const void *)((const BYTE *)base + dos->e_lfanew);
    if (nt->Signature != IMAGE_NT_SIGNATURE || nt->FileHeader.Machine != IMAGE_FILE_MACHINE_ARM64 ||
        nt->OptionalHeader.Magic != IMAGE_NT_OPTIONAL_HDR64_MAGIC) return NULL;
    return nt;
}

static BOOL inspect(HMODULE module, const WCHAR *path, ULONGLONG salt, struct image *out)
{
    const IMAGE_NT_HEADERS64 *nt;
    MODULEINFO info;
    WCHAR actual[MAX_PATH];
    DWORD len;

    if (!module || !GetModuleInformation(GetCurrentProcess(), module, &info, sizeof(info)) ||
        info.lpBaseOfDll != module) return FALSE;
    nt = pe_headers(module, info.SizeOfImage);
    if (!nt || nt->OptionalHeader.SizeOfImage != info.SizeOfImage) return FALSE;
    len = GetModuleFileNameW(module, actual, ARRAYSIZE(actual));
    if (!len || len >= ARRAYSIZE(actual) || lstrcmpiW(actual, path)) return FALSE;
    out->tag = base_tag(module, salt);
    out->size = info.SizeOfImage;
    return TRUE;
}

/* SEC_IMAGE_NO_EXECUTE must not invoke load-image callbacks. A failed
 * section/view creation is a failed check, not evidence of silence. */
static BOOL no_execute_view(struct channel *c)
{
    const IMAGE_NT_HEADERS64 *nt;
    MEMORY_BASIC_INFORMATION mbi;
    HANDLE file, section = NULL;
    void *view = NULL;
    BOOL ok;

    file = CreateFileW(LIBRARY, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, 0, NULL);
    if (file != INVALID_HANDLE_VALUE)
        section = CreateFileMappingW(file, NULL, PAGE_READONLY | SEC_IMAGE_NO_EXECUTE, 0, 0, NULL);
    if (section) view = MapViewOfFile(section, FILE_MAP_READ, 0, 0, 0);
    if (!view)
    {
        c->map_error = GetLastError();
        if (!c->map_error) c->map_error = ERROR_GEN_FAILURE;
    }
    else if (VirtualQuery(view, &mbi, sizeof(mbi)) != sizeof(mbi) || mbi.AllocationBase != view ||
             mbi.State != MEM_COMMIT || mbi.Type != MEM_IMAGE || !(nt = pe_headers(view, mbi.RegionSize)) ||
             !(nt->FileHeader.Characteristics & IMAGE_FILE_DLL) || GetModuleHandleW(TEST_DLL))
        c->map_error = ERROR_BAD_EXE_FORMAT;
    else c->map_error = ERROR_SUCCESS;

    ok = rendezvous(c); /* Keep the actual view alive during the first sample. */
    if (view && !UnmapViewOfFile(view)) ok = FALSE;
    if (section) CloseHandle(section);
    if (file != INVALID_HANDLE_VALUE) CloseHandle(file);
    return ok && rendezvous(c); /* Still no LoadLibrary until the next sample. */
}

static int child_main(HANDLE mapping)
{
    struct channel *c = MapViewOfFile(mapping, FILE_MAP_WRITE, 0, 0, sizeof(*c));
    DWORD (WINAPI *probe)(void);
    HMODULE module;
    unsigned int i;

    if (!c || c->child != GetCurrentProcessId() || !c->salt || GetModuleHandleW(TEST_DLL) ||
        !inspect(GetModuleHandleW(NULL), CONTROLLER, c->salt, &c->exe) || !rendezvous(c)) return 2;
    if (!no_execute_view(c)) return 2;
    for (i = 0; i < 3; ++i)
    {
        module = LoadLibraryW(LIBRARY);
        if (!inspect(module, LIBRARY, c->salt, &c->dll)) return 2;
        probe = (void *)GetProcAddress(module, "OrchardImageProbe");
        if (!probe || probe() != 0x4f524348 || !rendezvous(c)) return 2;
        /* A second LoadLibrary of a still-resident DLL would test nothing. */
        if (!FreeLibrary(module) || GetModuleHandleW(TEST_DLL)) return 2;
    }
    return CHILD_EXIT;
}

static BOOL wait_ready(struct channel *c, HANDLE process, const char *stage)
{
    HANDLE waits[] = {process, c->ready};
    DWORD wait = WaitForMultipleObjects(ARRAYSIZE(waits), waits, FALSE, TIMEOUT);
    return wait == WAIT_OBJECT_0 + 1 || failed(stage, wait);
}

static BOOL advance_to(struct channel *c, HANDLE process, const char *stage)
{
    if (!SetEvent(c->advance)) return failed("advance child", GetLastError());
    return wait_ready(c, process, stage);
}

static BOOL sample(struct request *in, struct report *r, ULONG dll_total)
{
    DWORD start = GetTickCount();

    /* Do not hold up the host's queue inside an IOCTL. Keep the child at
     * its barrier while giving each expected notification time to arrive. */
    for (;;)
    {
        if (!exchange(in, SAMPLE, r)) return FALSE;
        if ((dll_total ? r->dll.count >= dll_total : r->exe.count != 0) || GetTickCount() - start >= 1500)
            return TRUE;
        Sleep(20);
    }
}

static void check_hits(const char *what, const struct hit *hit, const struct image *image, DWORD pid,
                       ULONG first, ULONG total)
{
    BOOL id = hit->pid == pid, base = TRUE, size = TRUE, user = hit->user_count == total;
    BOOL ok;
    ULONG i;

    /* Each delivery must match the child at this load, not a previous base. */
    for (i = first; i < total; ++i)
    {
        if (hit->images[i].tag != image->tag) base = FALSE;
        if (hit->images[i].size != image->size) size = FALSE;
    }
    ok = hit->count == total && id && base && size && user;
    printf("driver-image-notify: %s basename-hits=%lu expected=%lu", what, hit->count, total);
    if (hit->count) printf(" pid-match=%d base-match=%d size-match=%d user-mode=%d", id, base, size, user);
    puts(ok ? " ok" : " FAIL");
    if (!ok) ++failures;
}

static void check_status(const char *what, NTSTATUS actual, NTSTATUS expected)
{
    printf("driver-image-notify: %s status=%#lx %s\n", what, (ULONG)actual, actual == expected ? "ok" : "FAIL");
    if (actual != expected) ++failures;
}

static BOOL run_test(void)
{
    SECURITY_ATTRIBUTES sa = {sizeof(sa), NULL, TRUE};
    struct request in = {.parent = GetCurrentProcessId()};
    PROCESS_INFORMATION pi = {0};
    STARTUPINFOW si = {0};
    struct channel *c = NULL;
    struct report before, current, removed, after;
    LARGE_INTEGER stamp;
    HANDLE mapping = NULL;
    WCHAR cmd[80];
    DWORD code, i;
    BOOL ok = FALSE, quiet, unchanged;

    if (!QueryPerformanceCounter(&stamp)) return failed("clock", GetLastError());
    in.salt = stamp.QuadPart | 1;
    mapping = CreateFileMappingW(INVALID_HANDLE_VALUE, &sa, PAGE_READWRITE, 0, sizeof(*c), NULL);
    if (!mapping) return failed("CreateFileMapping", GetLastError());
    c = MapViewOfFile(mapping, FILE_MAP_WRITE, 0, 0, sizeof(*c));
    if (!c || !(c->ready = CreateEventW(&sa, FALSE, FALSE, NULL)) ||
        !(c->advance = CreateEventW(&sa, FALSE, FALSE, NULL))) goto win_error;
    c->salt = in.salt;
    swprintf(cmd, ARRAYSIZE(cmd), TEST_EXE L" --child %lu", HandleToULong(mapping));
    si.cb = sizeof(si);
    if (!exchange(&in, ARM, &before)) goto done;
    if (!CreateProcessW(CONTROLLER, cmd, NULL, NULL, TRUE, CREATE_SUSPENDED, NULL, NULL, &si, &pi)) goto win_error;
    in.child = c->child = pi.dwProcessId;
    if (!exchange(&in, BIND, &before)) goto done;
    if (ResumeThread(pi.hThread) == (DWORD)-1) goto win_error;
    if (!wait_ready(c, pi.hProcess, "child startup")) goto done;
    puts("driver-image-notify: registered in separate host, child ready before DLL load");
    if (!sample(&in, &before, 0)) goto done;
    check_hits("child EXE", &before.exe, &c->exe, in.child, 0, 1);
    printf("driver-image-notify: before load DLL hits=%lu %s\n", before.dll.count, before.dll.count ? "FAIL" : "ok");
    if (before.dll.count) ++failures;

    /* As in ntoskrnl's test_load_driver, the same function can occupy two
     * slots. Repeat only after the EXE observation; no replay is expected. */
    if (!exchange(&in, REPEAT, &current)) goto done;
    check_status("duplicate registration", current.status, STATUS_SUCCESS);

    /* Both samples follow the map on the host queue, the second also follows
     * the unmap. The child cannot race either one with an executable load. */
    if (!advance_to(c, pi.hProcess, "map non-executable view") || !exchange(&in, SAMPLE, &current) ||
        !advance_to(c, pi.hProcess, "unmap non-executable view") || !exchange(&in, SAMPLE, &after)) goto done;
    quiet = !c->map_error && !current.dll.count && !after.dll.count;
    printf("driver-image-notify: SEC_IMAGE_NO_EXECUTE map-error=%lu DLL hits=%lu/%lu %s\n",
           c->map_error, current.dll.count, after.dll.count, quiet ? "ok" : "FAIL");
    if (!quiet) ++failures;

    /* Counts never reset. The two fresh loads must add exactly 2, then 1.
     * Remove one registration while the corresponding DLL is still loaded. */
    for (i = 0; i < 2; ++i)
    {
        if (!advance_to(c, pi.hProcess, "child DLL load") || !sample(&in, &current, 2 + i)) goto done;
        check_hits(i ? "DLL after one removal" : "DLL registered twice", &current.dll, &c->dll,
                   in.child, i ? 2 : 0, 2 + i);
        if (!exchange(&in, REMOVE, &removed)) goto done;
        check_status(i ? "second removal" : "first removal", removed.status, STATUS_SUCCESS);
        if (removed.exe.count != before.exe.count || removed.dll.count != current.dll.count)
        {
            puts("driver-image-notify: unexpected late or duplicate callback before removal FAIL");
            ++failures;
        }
    }

    if (!advance_to(c, pi.hProcess, "child DLL reload") || !exchange(&in, SAMPLE, &after)) goto done;
    if (!SetEvent(c->advance)) goto win_error;
    if (WaitForSingleObject(pi.hProcess, TIMEOUT) != WAIT_OBJECT_0)
    {
        failed("child exit", ERROR_TIMEOUT);
        goto done;
    }
    if (!GetExitCodeProcess(pi.hProcess, &code)) goto win_error;
    if (code != CHILD_EXIT)
    {
        failed("child checks", code);
        goto done;
    }
    /* Both samples are queued after the real reload, one while mapped and
     * one after exit. The callback's PID/name filter stays intact throughout. */
    unchanged = after.exe.count == removed.exe.count && after.dll.count == removed.dll.count;
    if (!exchange(&in, SAMPLE, &after)) goto done;
    unchanged = unchanged && after.exe.count == removed.exe.count && after.dll.count == removed.dll.count;
    printf("driver-image-notify: DLL after both removals hits=%lu->%lu %s\n", removed.dll.count, after.dll.count,
           !unchanged ? "FAIL" : removed.dll.count == 3 ? "unchanged" : "no positive control");
    if (!unchanged) ++failures;
    /* Check the empty list only after the final real reload, so this call
     * cannot hide a registration left behind by either successful removal. */
    if (!exchange(&in, REMOVE, &after)) goto done;
    check_status("extra removal", after.status, STATUS_PROCEDURE_NOT_FOUND);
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

    if (!private_prefix())
    {
        fputs("driver-image-notify: requires a private C-only FineWine test prefix\n", stderr);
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
    ok = start_driver(scm) && run_test();
    if (!stop_driver()) ok = FALSE;
    CloseServiceHandle(scm);
    if (!ok) return 2;
    printf("driver-image-notify: %s (%u failed checks), host stopped and service deleted\n",
           failures ? "FAIL" : "PASS", failures);
    return !!failures;
}
#endif

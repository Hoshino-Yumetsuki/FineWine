/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Query an open file through its driver. The returned name differs from the
 * CREATE suffix, including when a worker completes the IRP. Dedicated mode
 * cases check the synchronous file flags at both CREATE and QUERY. Other
 * suffixes select the expected CREATE parameters and completion result. */
#if defined(DRIVER_QUERY_KERNEL) && defined(__MINGW32__)
#include <ntifs.h>
#else
#include <stdarg.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#ifdef DRIVER_QUERY_KERNEL
#include <windef.h>
#include <winbase.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntifs.h>
#else
#include <windows.h>
#include <winternl.h>
#include <stdio.h>
#include <string.h>
#endif
#endif

#define BASE L"\\Device\\OrchardNames"
#define CANONICAL L"\\RePlY\\\x03a9"
#define HEADER FIELD_OFFSET(FILE_NAME_INFORMATION, FileName)
#define DOS_NAME L"\\\\.\\OrchardNames"
#define SYNC_OPTIONS (FILE_SYNCHRONOUS_IO_NONALERT | FILE_SYNCHRONOUS_IO_ALERT)
#define SYNC_NAME L"\\Sync"
#define ASYNC_NAME L"\\Async"
#define ALERT_NAME L"\\Alertable"
#define ABI_NAME L"\\CreateAbi"
#define PENDING_ABI_NAME L"\\PendingCreateAbi"

/* MinGW's DDK omits bit 15. Exercise both sides of the USHORT boundary. */
#ifndef FILE_ATTRIBUTE_INTEGRITY_STREAM
#define FILE_ATTRIBUTE_INTEGRITY_STREAM 0x00008000
#endif
#define CREATE_OPTIONS (FILE_NON_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT)

/* The OPEN_IF requests differ only in name. Check both the final status
 * and the creation result, including informational success. */
static const struct create_case
{
    const WCHAR *suffix;
    ULONG disposition, options, attributes;
    ULONG_PTR information;
    enum { complete_now, complete_exists, pending_inline, complete_later, reject_later } completion;
} create_cases[] = {
    {L"\\CreateNew", FILE_CREATE, CREATE_OPTIONS | FILE_SEQUENTIAL_ONLY,
     FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_TEMPORARY, FILE_CREATED, complete_now},
    {L"\\OpenIfNew", FILE_OPEN_IF, CREATE_OPTIONS, FILE_ATTRIBUTE_ARCHIVE, FILE_CREATED, complete_now},
    {L"\\OpenIfExisting", FILE_OPEN_IF, CREATE_OPTIONS, FILE_ATTRIBUTE_ARCHIVE, FILE_OPENED, complete_now},
    {L"\\OpenIfNameExists", FILE_OPEN_IF, CREATE_OPTIONS, FILE_ATTRIBUTE_ARCHIVE, FILE_OPENED, complete_exists},
    {L"\\OpenExisting", FILE_OPEN, CREATE_OPTIONS | FILE_OPEN_REPARSE_POINT | FILE_RANDOM_ACCESS,
     FILE_ATTRIBUTE_VIRTUAL | FILE_ATTRIBUTE_INTEGRITY_STREAM | FILE_ATTRIBUTE_HIDDEN, FILE_OPENED, complete_now},
    {L"\\OverwriteIf", FILE_OVERWRITE_IF, CREATE_OPTIONS | FILE_WRITE_THROUGH,
     FILE_ATTRIBUTE_ARCHIVE | FILE_ATTRIBUTE_NOT_CONTENT_INDEXED, FILE_OVERWRITTEN, complete_now},
    {L"\\Overwrite", FILE_OVERWRITE, FILE_NON_DIRECTORY_FILE, FILE_ATTRIBUTE_NORMAL, FILE_OVERWRITTEN, complete_now},
    {L"\\Supersede", FILE_SUPERSEDE, CREATE_OPTIONS, FILE_ATTRIBUTE_SYSTEM, FILE_SUPERSEDED, complete_now},
    {L"\\PendingCreate", FILE_CREATE, CREATE_OPTIONS, FILE_ATTRIBUTE_TEMPORARY, FILE_CREATED, complete_later},
    {L"\\InlineCreate", FILE_CREATE, CREATE_OPTIONS, FILE_ATTRIBUTE_TEMPORARY, FILE_CREATED, pending_inline},
    {L"\\RejectedCreate", FILE_CREATE, CREATE_OPTIONS, FILE_ATTRIBUTE_TEMPORARY, 0, reject_later},
    /* Synthetic ABI probes only, not Windows file creation results. */
    {ABI_NAME, FILE_OPEN, CREATE_OPTIONS, 0, (ULONG_PTR)0x1234567887654321ULL, complete_now},
    {PENDING_ABI_NAME, FILE_OPEN, CREATE_OPTIONS, 0, (ULONG_PTR)0xfedcba980badcafeULL, complete_later},
};

#ifdef DRIVER_QUERY_KERNEL
/* Also build the negative control with Wine headers predating these flags. */
#ifndef FO_SYNCHRONOUS_IO
#define FO_SYNCHRONOUS_IO 0x00000002
#endif
#ifndef FO_ALERTABLE_IO
#define FO_ALERTABLE_IO 0x00000004
#endif
#define SYNC_FLAGS (FO_SYNCHRONOUS_IO | FO_ALERTABLE_IO)

static UNICODE_STRING link = RTL_CONSTANT_STRING(L"\\DosDevices\\OrchardNames");
/* A rejected CREATE has no CLEANUP or CLOSE to reap its worker. */
static HANDLE rejected_worker;

static BOOL named(const FILE_OBJECT *file, const WCHAR *value)
{
    UNICODE_STRING name;
    RtlInitUnicodeString(&name, value);
    return RtlEqualUnicodeString(&file->FileName, &name, FALSE);
}

static NTSTATUS finish(IRP *irp, NTSTATUS status, ULONG_PTR information)
{
    irp->IoStatus.Status = status;
    irp->IoStatus.Information = information;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    return status;
}

static NTSTATUS reply(IRP *irp)
{
    IO_STACK_LOCATION *stack = IoGetCurrentIrpStackLocation(irp);
    FILE_OBJECT *file = stack->FileObject;
    FILE_NAME_INFORMATION *info = irp->AssociatedIrp.SystemBuffer;
    ULONG len = stack->Parameters.QueryFile.Length;
    ULONG bytes = sizeof(CANONICAL) - sizeof(WCHAR);

    if (!file->FileName.Length) return finish(irp, STATUS_INVALID_DEVICE_REQUEST, 0);
    if (named(file, L"\\Unimplemented")) return finish(irp, STATUS_NOT_IMPLEMENTED, 0);
    if (named(file, L"\\Parameter")) return finish(irp, STATUS_INVALID_PARAMETER, 0);
    if (named(file, L"\\Denied")) return finish(irp, STATUS_ACCESS_DENIED, 0);
    if (named(file, L"\\Type")) return finish(irp, STATUS_OBJECT_TYPE_MISMATCH, 0);
    if (named(file, L"\\PendingError")) return finish(irp, STATUS_UNSUCCESSFUL, 0);
    if (!info || len < sizeof(*info)) return finish(irp, STATUS_INFO_LENGTH_MISMATCH, 0);
    if (named(file, ABI_NAME) || named(file, PENDING_ABI_NAME))
    {
        /* Report the producer width independently of the CREATE result. */
        info->FileNameLength = sizeof(WCHAR);
        info->FileName[0] = sizeof(ULONG_PTR) == 4 ? L'4' : L'8';
        return finish(irp, STATUS_SUCCESS, HEADER + sizeof(WCHAR));
    }
    if (named(file, L"\\Empty"))
    {
        info->FileNameLength = 0;
        return finish(irp, STATUS_SUCCESS, HEADER);
    }
    if (named(file, L"\\TooLarge") || named(file, L"\\PendingLarge"))
    {
        /* The caller's allocation, not a changed stack length, bounds the reply. */
        stack->Parameters.QueryFile.Length += sizeof(WCHAR);
        return finish(irp, STATUS_SUCCESS, len + sizeof(WCHAR));
    }
    if (file->FsContext2)
    {
        const ULONG *expected = file->FsContext2;
        if ((file->Flags & SYNC_FLAGS) != *expected) return finish(irp, STATUS_ASSERTION_FAILURE, 0);
    }
    else if (!named(file, L"\\Alias") && !named(file, L"\\Pending")) return finish(irp, STATUS_ASSERTION_FAILURE, 0);
    /* Query from the pump and from its worker. Neither may queue an IRP
     * back to this host. The object manager still knows the device name. */
    {
        union { OBJECT_NAME_INFORMATION name; UCHAR raw[256]; } u;
        UNICODE_STRING base = RTL_CONSTANT_STRING(BASE);
        ULONG used = 0;
        NTSTATUS status = ObQueryNameString(file, &u.name, sizeof(u), &used);

        if (status) return finish(irp, status, 0);
        if (used != sizeof(u.name) + sizeof(BASE) || !RtlEqualUnicodeString(&u.name.Name, &base, FALSE))
            return finish(irp, STATUS_ASSERTION_FAILURE, 0);
        used = 0;
        status = ObQueryNameString(file, &u.name, 0, &used);
        if (status != STATUS_INFO_LENGTH_MISMATCH || used != sizeof(u.name) + sizeof(BASE))
            return finish(irp, STATUS_ASSERTION_FAILURE, 0);
    }
    info->FileNameLength = bytes;
    len = min(len - HEADER, bytes);
    memcpy(info->FileName, CANONICAL, len);
    return finish(irp, len == bytes ? STATUS_SUCCESS : STATUS_BUFFER_OVERFLOW, HEADER + len);
}

static void NTAPI worker(void *arg)
{
    IRP *irp = arg;
    LARGE_INTEGER delay;
    delay.QuadPart = -50000;
    KeDelayExecutionThread(KernelMode, FALSE, &delay);
    if (IoGetCurrentIrpStackLocation(irp)->MajorFunction == IRP_MJ_CREATE)
    {
        const struct create_case *test = irp->Tail.Overlay.DriverContext[0];
        NTSTATUS status = test->completion == reject_later ? STATUS_OBJECT_NAME_COLLISION : STATUS_SUCCESS;
        finish(irp, status, test->information);
    }
    else reply(irp);
    PsTerminateSystemThread(STATUS_SUCCESS);
}

static BOOL reap(HANDLE *thread)
{
    if (!*thread) return TRUE;
    if (ZwWaitForSingleObject(*thread, FALSE, NULL) || ZwClose(*thread)) return FALSE;
    *thread = NULL;
    return TRUE;
}

static NTSTATUS pend(HANDLE *thread, IRP *irp)
{
    OBJECT_ATTRIBUTES attr;
    NTSTATUS status;

    InitializeObjectAttributes(&attr, NULL, OBJ_KERNEL_HANDLE, NULL, NULL);
    IoMarkIrpPending(irp);
    status = PsCreateSystemThread(thread, SYNCHRONIZE, &attr, NULL, NULL, worker, irp);
    if (status) finish(irp, status, 0);
    return STATUS_PENDING;
}

static NTSTATUS WINAPI dispatch(DEVICE_OBJECT *device, IRP *irp)
{
    IO_STACK_LOCATION *stack = IoGetCurrentIrpStackLocation(irp);
    FILE_OBJECT *file = stack->FileObject;

    if (!file || file->DeviceObject != device || file != irp->Tail.Overlay.OriginalFileObject)
        return finish(irp, STATUS_ASSERTION_FAILURE, 0);
    /* Reap the previous worker even if CLEANUP follows CREATE immediately. */
    if (!reap(&file->FsContext)) return finish(irp, STATUS_ASSERTION_FAILURE, 0);
    if (stack->MajorFunction == IRP_MJ_CREATE)
    {
        /* The suffix identifies the caller's intent independently of what
         * reached the CREATE stack. Recheck the same file on the next query. */
        static struct { const WCHAR *suffix; ULONG options, flags; } modes[] = {
            {SYNC_NAME, FILE_SYNCHRONOUS_IO_NONALERT, FO_SYNCHRONOUS_IO},
            {ASYNC_NAME, 0, 0},
            {ALERT_NAME, FILE_SYNCHRONOUS_IO_ALERT, FO_SYNCHRONOUS_IO | FO_ALERTABLE_IO},
        };
        unsigned int i;

        for (i = 0; i < ARRAYSIZE(create_cases); ++i)
        {
            const struct create_case *test = &create_cases[i];
            if (!named(file, test->suffix)) continue;
            if ((stack->Parameters.Create.Options >> 24) != test->disposition)
                return finish(irp, STATUS_INVALID_PARAMETER_8, 0);
            if ((stack->Parameters.Create.Options & 0x00ffffff) != test->options)
                return finish(irp, STATUS_INVALID_PARAMETER_9, 0);
            if (!stack->Parameters.Create.SecurityContext ||
                stack->Parameters.Create.SecurityContext->FullCreateOptions != test->options)
                return finish(irp, STATUS_ASSERTION_FAILURE, 0);
            if (stack->Parameters.Create.FileAttributes != (USHORT)test->attributes)
                return finish(irp, STATUS_INVALID_PARAMETER_6, 0);
            if (test->completion == complete_exists)
                return finish(irp, STATUS_OBJECT_NAME_EXISTS, test->information);
            if (test->completion == pending_inline)
            {
                /* Completion wins the race with the dispatch return. */
                IoMarkIrpPending(irp);
                finish(irp, STATUS_SUCCESS, test->information);
                return STATUS_PENDING;
            }
            if (test->completion == complete_later || test->completion == reject_later)
            {
                HANDLE *thread = test->completion == reject_later ? &rejected_worker : &file->FsContext;
                if (test->completion == reject_later && !reap(thread))
                    return finish(irp, STATUS_ASSERTION_FAILURE, 0);
                irp->Tail.Overlay.DriverContext[0] = (void *)test;
                return pend(thread, irp);
            }
            return finish(irp, STATUS_SUCCESS, test->information);
        }
        for (i = 0; i < ARRAYSIZE(modes); ++i)
        {
            if (!named(file, modes[i].suffix)) continue;
            if ((stack->Parameters.Create.Options & SYNC_OPTIONS) != modes[i].options)
                return finish(irp, STATUS_INVALID_PARAMETER, 0);
            if ((file->Flags & SYNC_FLAGS) != modes[i].flags)
                return finish(irp, STATUS_ASSERTION_FAILURE, 0);
            file->FsContext2 = &modes[i].flags;
            break;
        }
        return finish(irp, STATUS_SUCCESS, FILE_OPENED);
    }
    if (stack->MajorFunction != IRP_MJ_QUERY_INFORMATION) return finish(irp, STATUS_SUCCESS, 0);
    if (irp->RequestorMode != UserMode || stack->Parameters.QueryFile.FileInformationClass != FileNameInformation)
        return finish(irp, STATUS_ASSERTION_FAILURE, 0);
    if (!named(file, L"\\Pending") && !named(file, L"\\PendingError") && !named(file, L"\\PendingLarge"))
        return reply(irp);
    return pend(&file->FsContext, irp);
}

static void WINAPI unload(DRIVER_OBJECT *driver)
{
    reap(&rejected_worker);
    IoDeleteSymbolicLink(&link);
    IoDeleteDevice(driver->DeviceObject);
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *key)
{
    UNICODE_STRING name = RTL_CONSTANT_STRING(BASE);
    DEVICE_OBJECT *device;
    NTSTATUS status;
    (void)key;
    driver->DriverUnload = unload;
    driver->MajorFunction[IRP_MJ_CREATE] = driver->MajorFunction[IRP_MJ_CLEANUP] =
    driver->MajorFunction[IRP_MJ_CLOSE] = driver->MajorFunction[IRP_MJ_QUERY_INFORMATION] = dispatch;
    status = IoCreateDevice(driver, 0, &name, FILE_DEVICE_UNKNOWN, FILE_DEVICE_SECURE_OPEN, FALSE, &device);
    if (status) return status;
    if ((status = IoCreateSymbolicLink(&link, &name))) IoDeleteDevice(device);
    else device->Flags &= ~DO_DEVICE_INITIALIZING;
    return status;
}
#else
static int failed;
#define CHECK(x) do { if (!(x)) { printf("line %u failed: %s\n", __LINE__, #x); ++failed; } } while (0)

static void check_file(HANDLE h, ULONG len, NTSTATUS expected)
{
    union { FILE_NAME_INFORMATION info; BYTE raw[512]; } u;
    IO_STATUS_BLOCK io;
    NTSTATUS status;
    ULONG bytes = sizeof(CANONICAL) - sizeof(WCHAR);

    memset(&io, 0xcc, sizeof(io));
    memset(&u, 0xcc, sizeof(u));
    status = NtQueryInformationFile(h, &io, &u, len, FileNameInformation);
    if (status != expected) printf("file len %lu got %#lx expected %#lx\n", len, status, expected);
    CHECK(status == expected);
    if (status == STATUS_SUCCESS || status == STATUS_BUFFER_OVERFLOW)
    {
        ULONG copied = min(len - HEADER, bytes);
        CHECK(io.Status == status && io.Information == HEADER + copied);
        CHECK(u.info.FileNameLength == bytes && !memcmp(u.info.FileName, CANONICAL, copied));
        CHECK(u.raw[HEADER + copied] == 0xcc);
    }
    CHECK(u.raw[len] == 0xcc);
}

static void check_mode_handle(HANDLE h, ULONG expected)
{
    FILE_MODE_INFORMATION info;
    IO_STATUS_BLOCK io;
    NTSTATUS status;

    /* FileModeInformation comes from the server, FileNameInformation from
     * the driver. Both must agree with the mode requested by this client. */
    status = NtQueryInformationFile(h, &io, &info, sizeof(info), FileModeInformation);
    CHECK(!status && !io.Status && io.Information == sizeof(info) && (info.Mode & SYNC_OPTIONS) == expected);
    check_file(h, 256, STATUS_SUCCESS);
    CHECK(CloseHandle(h));
}

static void check_open_modes(void)
{
    static const struct { const WCHAR *dos, *nt; ULONG options; } modes[] = {
        {DOS_NAME SYNC_NAME, BASE SYNC_NAME, FILE_SYNCHRONOUS_IO_NONALERT},
        {DOS_NAME ASYNC_NAME, BASE ASYNC_NAME, 0},
        {NULL, BASE ALERT_NAME, FILE_SYNCHRONOUS_IO_ALERT},
    };
    const DWORD share = FILE_SHARE_READ | FILE_SHARE_WRITE;
    const ACCESS_MASK access = GENERIC_READ | SYNCHRONIZE;
    unsigned int i;

    for (i = 0; i < ARRAYSIZE(modes); ++i)
    {
        UNICODE_STRING name;
        OBJECT_ATTRIBUTES attr;
        IO_STATUS_BLOCK io;
        NTSTATUS status;
        ULONG options = FILE_NON_DIRECTORY_FILE | modes[i].options;
        HANDLE h;

        if (modes[i].dos)
        {
            h = CreateFileW(modes[i].dos, GENERIC_READ, share, NULL, OPEN_EXISTING,
                            modes[i].options ? 0 : FILE_FLAG_OVERLAPPED, NULL);
            if (h == INVALID_HANDLE_VALUE)
            {
                printf("CreateFileW %ls error %lu\n", modes[i].dos, GetLastError());
                ++failed;
            }
            else check_mode_handle(h, modes[i].options);
        }

        RtlInitUnicodeString(&name, modes[i].nt);
        InitializeObjectAttributes(&attr, &name, OBJ_CASE_INSENSITIVE, NULL, NULL);
        status = NtOpenFile(&h, access, &attr, &io, share, options);
        if (status) { printf("NtOpenFile %ls status %#lx\n", modes[i].nt, status); ++failed; }
        else check_mode_handle(h, modes[i].options);
        status = NtCreateFile(&h, access, &attr, &io, NULL, 0, share, FILE_OPEN, options, NULL, 0);
        if (status) { printf("NtCreateFile %ls status %#lx\n", modes[i].nt, status); ++failed; }
        else check_mode_handle(h, modes[i].options);
    }
}

static BOOL driver_is_32bit(HANDLE h)
{
    FILE_NAME_INFORMATION width = {0};
    IO_STATUS_BLOCK io = {0};
    NTSTATUS status = NtQueryInformationFile(h, &io, &width, sizeof(width), FileNameInformation);

    CHECK(!status && !io.Status && io.Information == HEADER + sizeof(WCHAR) &&
          width.FileNameLength == sizeof(WCHAR) && (width.FileName[0] == L'4' || width.FileName[0] == L'8'));
    return width.FileName[0] == L'4';
}

static void check_create_dispositions(void)
{
    const ULONG share = FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE;
    unsigned int i;

    for (i = 0; i < ARRAYSIZE(create_cases); ++i)
    {
        const struct create_case *test = &create_cases[i];
        ACCESS_MASK access = GENERIC_READ | GENERIC_WRITE | SYNCHRONIZE;
        NTSTATUS expected_status = test->completion == complete_exists ? STATUS_OBJECT_NAME_EXISTS : STATUS_SUCCESS;
        ULONG_PTR information = test->information;
        WCHAR path[96] = BASE;
        UNICODE_STRING name;
        OBJECT_ATTRIBUTES attr;
        IO_STATUS_BLOCK io;
        NTSTATUS status;
        HANDLE h = NULL;
        BOOL valid;

        if (test->disposition == FILE_SUPERSEDE) access |= DELETE;
        lstrcatW(path, test->suffix);
        RtlInitUnicodeString(&name, path);
        InitializeObjectAttributes(&attr, &name, OBJ_CASE_INSENSITIVE, NULL, NULL);
        memset(&io, 0xcc, sizeof(io)); /* FILE_SUPERSEDED is a real zero result. */
        status = NtCreateFile(&h, access, &attr, &io, NULL, test->attributes, share,
                              test->disposition, test->options, NULL, 0);
        valid = h && h != INVALID_HANDLE_VALUE;
        if (test->completion == reject_later)
        {
            if (status != STATUS_OBJECT_NAME_COLLISION || h)
            {
                printf("NtCreateFile %ls status %#lx handle %s, expected collision without a handle\n",
                       path, status, h ? "returned" : "absent");
                ++failed;
            }
            if (valid) CHECK(CloseHandle(h));
            continue;
        }
        /* The table is already narrowed to the client's ULONG_PTR. A 32-bit
         * driver also limits a 64-bit client to the zero-extended low 32 bits. */
        if (valid && !status && (!lstrcmpW(test->suffix, ABI_NAME) || !lstrcmpW(test->suffix, PENDING_ABI_NAME)) &&
            driver_is_32bit(h)) information = (ULONG)information;
        if (!valid || status != expected_status || io.Status != expected_status || io.Information != information)
        {
            printf("NtCreateFile %ls status %#lx io %#lx/%#llx handle %s expected %#lx/%#llx\n", path, status,
                   io.Status, (unsigned long long)io.Information, valid ? "valid" : "invalid",
                   expected_status, (unsigned long long)information);
            ++failed;
        }
        if (valid) CHECK(CloseHandle(h));

        if (test->disposition == FILE_OPEN_IF)
        {
            DWORD error, expected = test->information == FILE_OPENED ? ERROR_ALREADY_EXISTS : ERROR_SUCCESS;
            lstrcpyW(path, DOS_NAME);
            lstrcatW(path, test->suffix);
            SetLastError(0xdeadbeef);
            h = CreateFileW(path, GENERIC_READ | GENERIC_WRITE, share, NULL, OPEN_ALWAYS, test->attributes, NULL);
            error = GetLastError();
            valid = h && h != INVALID_HANDLE_VALUE;
            if (!valid || error != expected)
            {
                printf("CreateFileW %ls OPEN_ALWAYS handle %s error %lu expected %lu\n",
                       path, valid ? "valid" : "invalid", error, expected);
                ++failed;
            }
            if (valid) CHECK(CloseHandle(h));
        }
    }
}

static void check_object(HANDLE h, ULONG len, NTSTATUS expected, const WCHAR *value)
{
    union { OBJECT_NAME_INFORMATION info; BYTE raw[512]; } u;
    ULONG used = 0xcccccccc;
    UNICODE_STRING *name = &u.info.Name;
    NTSTATUS status;

    memset(&u, 0xcc, sizeof(u));
    status = NtQueryObject(h, ObjectNameInformation, &u, len, &used);
    if (status != expected) printf("object len %lu got %#lx expected %#lx, required %lu\n", len, status, expected, used);
    CHECK(status == expected);
    if (value)
    {
        ULONG size = lstrlenW(value) * sizeof(WCHAR);
        CHECK(used == sizeof(u.info) + size + sizeof(WCHAR));
        if (len >= sizeof(u.info) + sizeof(WCHAR))
        {
            ULONG copied = min(size, (len - sizeof(u.info) - sizeof(WCHAR)) & ~1u);
            CHECK(name->Buffer == (WCHAR *)(&u.info + 1) && name->Length == copied &&
                  name->MaximumLength == copied + sizeof(WCHAR) && !memcmp(name->Buffer, value, copied) &&
                  !name->Buffer[copied / sizeof(WCHAR)]);
        }
        else
        {
            ULONG i;
            for (i = 0; i < len; ++i) CHECK(u.raw[i] == 0xcc);
        }
    }
    CHECK(u.raw[len] == 0xcc);
}

static void check_empty(HANDLE h)
{
    FILE_NAME_INFORMATION info;
    IO_STATUS_BLOCK io;
    NTSTATUS status;

    memset(&info, 0xcc, sizeof(info));
    memset(&io, 0xcc, sizeof(io));
    status = NtQueryInformationFile(h, &io, &info, sizeof(info), FileNameInformation);
    CHECK(status == STATUS_SUCCESS && io.Status == status && io.Information == HEADER);
    CHECK(!info.FileNameLength && info.FileName[0] == 0xcccc);
    check_object(h, sizeof(OBJECT_NAME_INFORMATION) + sizeof(BASE), STATUS_SUCCESS, BASE);
}

int main(void)
{
    static const struct { const WCHAR *suffix; NTSTATUS file, object; } cases[] = {
        {L"\\Alias", STATUS_SUCCESS, STATUS_SUCCESS}, {L"\\Pending", STATUS_SUCCESS, STATUS_SUCCESS},
        {L"", STATUS_INVALID_DEVICE_REQUEST, STATUS_SUCCESS}, {L"\\Unimplemented", STATUS_NOT_IMPLEMENTED, STATUS_SUCCESS},
        {L"\\Parameter", STATUS_INVALID_PARAMETER, STATUS_SUCCESS}, {L"\\Denied", STATUS_ACCESS_DENIED, STATUS_ACCESS_DENIED},
        {L"\\Type", STATUS_OBJECT_TYPE_MISMATCH, STATUS_OBJECT_TYPE_MISMATCH},
        {L"\\PendingError", STATUS_UNSUCCESSFUL, STATUS_UNSUCCESSFUL},
        {L"\\TooLarge", STATUS_INVALID_BUFFER_SIZE, STATUS_INVALID_BUFFER_SIZE},
        {L"\\PendingLarge", STATUS_INVALID_BUFFER_SIZE, STATUS_INVALID_BUFFER_SIZE},
        {L"\\Empty", STATUS_SUCCESS, STATUS_SUCCESS},
    };
    const ULONG header = sizeof(OBJECT_NAME_INFORMATION), need = header + sizeof(BASE CANONICAL);
    unsigned int mode, i;

    check_open_modes();
    check_create_dispositions();
    for (mode = 0; mode < 2; ++mode)
    for (i = 0; i < ARRAYSIZE(cases); ++i)
    {
        WCHAR path[96] = DOS_NAME;
        HANDLE h;
        lstrcatW(path, cases[i].suffix);
        h = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_EXISTING,
                        mode ? FILE_FLAG_OVERLAPPED : 0, NULL);
        if (h == INVALID_HANDLE_VALUE) { printf("open %ls error %lu\n", path, GetLastError()); return 2; }
        if (!lstrcmpW(cases[i].suffix, L"\\Empty"))
        {
            check_empty(h);
            CHECK(CloseHandle(h));
            continue;
        }
        check_file(h, 256, cases[i].file);
        check_object(h, 256, cases[i].object, cases[i].object ? NULL : cases[i].file ? BASE : BASE CANONICAL);
        if (!cases[i].file)
        {
            check_file(h, sizeof(FILE_NAME_INFORMATION) - 1, STATUS_INFO_LENGTH_MISMATCH);
            check_file(h, sizeof(FILE_NAME_INFORMATION), STATUS_BUFFER_OVERFLOW);
            check_file(h, sizeof(FILE_NAME_INFORMATION) + 1, STATUS_BUFFER_OVERFLOW);
            check_object(h, need + 1, STATUS_SUCCESS, BASE CANONICAL);
            check_object(h, need, STATUS_SUCCESS, BASE CANONICAL);
            check_object(h, need - 1, STATUS_BUFFER_OVERFLOW, BASE CANONICAL);
            check_object(h, header + sizeof(WCHAR), STATUS_BUFFER_OVERFLOW, BASE CANONICAL);
            check_object(h, need - sizeof(WCHAR), STATUS_BUFFER_OVERFLOW, BASE CANONICAL);
            check_object(h, header + 6, STATUS_BUFFER_OVERFLOW, BASE CANONICAL);
            check_object(h, header + 1, STATUS_BUFFER_OVERFLOW, BASE CANONICAL);
            check_object(h, header, STATUS_BUFFER_OVERFLOW, BASE CANONICAL);
            check_object(h, header - 1, STATUS_INFO_LENGTH_MISMATCH, BASE CANONICAL);
            check_object(h, 0, STATUS_INFO_LENGTH_MISMATCH, BASE CANONICAL);
        }
        CHECK(CloseHandle(h));
    }
    printf("driver-query: %u-bit %u failures\n", (unsigned int)(sizeof(void *) * 8), failed);
    return !!failed;
}
#endif

/* SPDX-License-Identifier: LGPL-2.1-or-later */
#define TEST_GUID L"{54d9db73-90fd-482f-8eb1-1f7b6904cf86}"
#define GUID_DEVICE L"\\Device\\" TEST_GUID
#define GUID_GLOBAL L"\\DosDevices\\Global\\" TEST_GUID
#define ALIAS_LEAF L"{206ea973-3e27-4b6a-9209-8d4a562a49d9}"
#define GUID_ALIAS L"\\DosDevices\\" ALIAS_LEAF
#define FIXED_SUFFIX L"\\MiXeD\\\x03a9"
#define GUID_LEAF L"\\Leaf\x4e2d"
#define INSPECT_TAIL CTL_CODE(FILE_DEVICE_UNKNOWN, 0x820, METHOD_BUFFERED, FILE_READ_ACCESS)
#define WRITE_TAIL CTL_CODE(FILE_DEVICE_UNKNOWN, 0x821, METHOD_BUFFERED, FILE_WRITE_ACCESS)
#define COUNT_CREATES CTL_CODE(FILE_DEVICE_UNKNOWN, 0x822, METHOD_BUFFERED, FILE_READ_ACCESS)
enum { TAIL_ROOT = 1, TAIL_FIXED, TAIL_CHILD };

#ifdef DRIVER_SECURITY_KERNEL
#include <stdarg.h>
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <windef.h>
#include <winternl.h>
#include <winioctl.h>
#include <ddk/ntifs.h>

static const GUID test_class = {0x6ecfc647, 0x9129, 0x4f16, {0x90,0x39,0xcc,0xe1,0x15,0x4d,0x05,0xb4}};
static const GUID invalid_class = {0x6ecfc648, 0x9129, 0x4f16, {0x90,0x39,0xcc,0xe1,0x15,0x4d,0x05,0xb4}};
static const struct { const WCHAR *name, *link; } devices[] =
{
    {L"\\Device\\OrchardRead", L"\\DosDevices\\OrchardRead"},
    {L"\\Device\\OrchardClosed", L"\\DosDevices\\OrchardClosed"},
    {L"\\Device\\OrchardSingle", L"\\DosDevices\\OrchardSingle"},
    {L"\\Device\\OrchardRef", L"\\DosDevices\\OrchardFixed"},
};
static UNICODE_STRING links[ARRAYSIZE(devices) + 2]; /* Two links for the GUID device. */
static DEVICE_OBJECT *fixed_device, *guid_device;
static unsigned int installed;
static LONG guid_creates;

/* Identify the resolved, counted name at CREATE. CONTROL must see the same
 * file context and exact UTF-16 tail, not the spelling used to open it. */
static NTSTATUS check_tail(IRP *irp, IO_STACK_LOCATION *stack, ULONG_PTR *info)
{
    static struct { const WCHAR *name; ULONG id; } tails[] =
    {
        {L"", TAIL_ROOT}, {FIXED_SUFFIX, TAIL_FIXED}, {FIXED_SUFFIX GUID_LEAF, TAIL_CHILD}
    };
    FILE_OBJECT *file = stack->FileObject;
    UNICODE_STRING expected;
    unsigned int i;

    if (file->DeviceObject != guid_device || file != irp->Tail.Overlay.OriginalFileObject ||
        file->FileName.Length > file->FileName.MaximumLength || (file->FileName.Length && !file->FileName.Buffer))
        return STATUS_ASSERTION_FAILURE;
    for (i = 0; i < ARRAYSIZE(tails); ++i)
    {
        RtlInitUnicodeString(&expected, tails[i].name);
        if (RtlEqualUnicodeString(&file->FileName, &expected, FALSE)) break;
    }
    if (i == ARRAYSIZE(tails)) return STATUS_OBJECT_NAME_NOT_FOUND;
    if (stack->MajorFunction == IRP_MJ_CREATE)
        file->FsContext = &tails[i];
    else
    {
        ULONG code = stack->Parameters.DeviceIoControl.IoControlCode;
        if (file->FsContext != &tails[i] || !file->ReadAccess || file->WriteAccess)
            return STATUS_ASSERTION_FAILURE;
        if (code != INSPECT_TAIL && code != COUNT_CREATES) return STATUS_INVALID_DEVICE_REQUEST;
        if (stack->Parameters.DeviceIoControl.OutputBufferLength < sizeof(ULONG)) return STATUS_BUFFER_TOO_SMALL;
        if (!irp->AssociatedIrp.SystemBuffer) return STATUS_ASSERTION_FAILURE;
        *(ULONG *)irp->AssociatedIrp.SystemBuffer = code == INSPECT_TAIL ? tails[i].id :
                                                   (ULONG)InterlockedCompareExchange(&guid_creates, 0, 0);
        *info = sizeof(ULONG);
    }
    return STATUS_SUCCESS;
}

static NTSTATUS WINAPI complete(DEVICE_OBJECT *dev, IRP *irp)
{
    IO_STACK_LOCATION *stack = IoGetCurrentIrpStackLocation(irp);
    NTSTATUS status = STATUS_SUCCESS;
    ULONG_PTR info = 0;

    if (dev == guid_device && stack->MajorFunction == IRP_MJ_CREATE) InterlockedIncrement(&guid_creates);
    if ((dev->Flags & DO_DEVICE_INITIALIZING) || !stack->FileObject) status = STATUS_ASSERTION_FAILURE;
    else if (stack->MajorFunction == IRP_MJ_CREATE)
    {
        IO_SECURITY_CONTEXT *security = stack->Parameters.Create.SecurityContext;
        if (!security || !security->AccessState || !stack->FileObject->ReadAccess || stack->FileObject->WriteAccess ||
            !(security->DesiredAccess & FILE_READ_DATA) || (security->DesiredAccess & (MAXIMUM_ALLOWED | FILE_WRITE_DATA)) ||
            security->AccessState->PreviouslyGrantedAccess != security->DesiredAccess)
            status = STATUS_ASSERTION_FAILURE;
        else if (dev == fixed_device)
        {
            UNICODE_STRING fixed, child;
            const UNICODE_STRING *name = &stack->FileObject->FileName;

            RtlInitUnicodeString(&fixed, FIXED_SUFFIX);
            RtlInitUnicodeString(&child, FIXED_SUFFIX L"\\Leaf");
            if (!RtlEqualUnicodeString(name, &fixed, FALSE) && !RtlEqualUnicodeString(name, &child, FALSE))
                status = STATUS_OBJECT_NAME_NOT_FOUND;
        }
        else if (dev == guid_device) status = check_tail(irp, stack, &info);
        if (!status) info = FILE_OPENED;
    }
    else if (stack->MajorFunction == IRP_MJ_DEVICE_CONTROL)
        status = dev == guid_device ? check_tail(irp, stack, &info) : STATUS_INVALID_DEVICE_REQUEST;
    irp->IoStatus.Status = status;
    irp->IoStatus.Information = info;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    return status;
}

static NTSTATUS publish_link(const WCHAR *name, UNICODE_STRING *target)
{
    NTSTATUS status;

    if (installed == ARRAYSIZE(links)) return STATUS_ASSERTION_FAILURE;
    RtlInitUnicodeString(&links[installed], name);
    if (!(status = IoCreateSymbolicLink(&links[installed], target))) ++installed;
    return status;
}

static void WINAPI unload(DRIVER_OBJECT *driver)
{
    while (installed) IoDeleteSymbolicLink(&links[--installed]);
    while (driver->DeviceObject) IoDeleteDevice(driver->DeviceObject);
}

NTSTATUS WINAPI DriverEntry(DRIVER_OBJECT *driver, UNICODE_STRING *path)
{
    static WCHAR invalid[] = L"D:P(A;;GR;;;WD)\0(A;;GW;;;WD)";
    UNICODE_STRING acl, name;
    DEVICE_OBJECT *device = (void *)1;
    NTSTATUS status;
    unsigned int i;

    (void)path;
    driver->DriverUnload = unload;
    driver->MajorFunction[IRP_MJ_CREATE] = driver->MajorFunction[IRP_MJ_CLEANUP] =
        driver->MajorFunction[IRP_MJ_CLOSE] = driver->MajorFunction[IRP_MJ_DEVICE_CONTROL] = complete;
    RtlInitUnicodeString(&name, devices[0].name);
    acl.Buffer = invalid;
    acl.MaximumLength = acl.Length = sizeof(invalid) - sizeof(WCHAR);
    status = IoCreateDeviceSecure(driver, 0, &name, FILE_DEVICE_UNKNOWN, 0, FALSE, &acl, NULL, &device);
    if (status != STATUS_INVALID_PARAMETER || device) goto failed;
    RtlInitUnicodeString(&acl, L"D:P(A;;GR;;;WD)unexpected");
    if (IoCreateDeviceSecure(driver, 0, &name, FILE_DEVICE_UNKNOWN, 0, FALSE, &acl, NULL, &device) !=
        STATUS_INVALID_SECURITY_DESCR || device) goto failed;
    RtlInitUnicodeString(&acl, L"D:P");
    if (IoCreateDeviceSecure(driver, 0, NULL, FILE_DEVICE_UNKNOWN, 0, FALSE, &acl, NULL, &device) !=
        STATUS_INVALID_PARAMETER || device) goto failed;
    if (IoCreateDeviceSecure(driver, 0, NULL, FILE_DEVICE_UNKNOWN, FILE_AUTOGENERATED_DEVICE_NAME, FALSE,
                             &acl, NULL, &device)) goto failed;
    if (!(device->Flags & DO_DEVICE_INITIALIZING)) goto failed;
    IoDeleteDevice(device);
    RtlInitUnicodeString(&acl, L"D:P(A;;GA;;;WD)");
    if (!IoCreateDeviceSecure(driver, 0, &name, FILE_DEVICE_UNKNOWN, 0, FALSE, &acl, &invalid_class, &device) || device)
        goto failed;
    for (i = 0; i < ARRAYSIZE(devices); ++i)
    {
        RtlInitUnicodeString(&acl, i == 1 ? L"D:P" : i == 2 ? L"D:P(A;;GA;;;WD)" : L"D:P(A;;0x80000000;;;WD)");
        RtlInitUnicodeString(&name, devices[i].name);
        status = IoCreateDeviceSecure(driver, 0, &name, FILE_DEVICE_UNKNOWN, 0, FALSE, &acl,
                                      i == 2 ? &test_class : NULL, &device);
        if (status || !(device->Flags & DO_DEVICE_INITIALIZING) || !!(device->Flags & DO_EXCLUSIVE) != (i == 2))
            goto failed;
        if (i == 2 && (device->DeviceType != FILE_DEVICE_NETWORK || device->Characteristics != FILE_DEVICE_SECURE_OPEN))
            goto failed;
        if (i == 3)
        {
            /* The target, not the caller, supplies the first part of FileName. */
            fixed_device = device;
            RtlInitUnicodeString(&name, L"\\Device\\OrchardRef" FIXED_SUFFIX);
        }
        if (publish_link(devices[i].link, &name)) goto failed;
        device->Flags &= ~DO_DEVICE_INITIALIZING;
    }

    RtlInitUnicodeString(&acl, L"D:P(A;;GR;;;WD)");
    RtlInitUnicodeString(&name, GUID_DEVICE);
    if (IoCreateDeviceSecure(driver, 0, &name, FILE_DEVICE_UNKNOWN, FILE_DEVICE_SECURE_OPEN, FALSE,
                             &acl, NULL, &guid_device) || publish_link(GUID_GLOBAL, &name)) goto failed;
    /* The second link traverses the first and contributes its own tail. */
    RtlInitUnicodeString(&name, GUID_GLOBAL FIXED_SUFFIX);
    if (publish_link(GUID_ALIAS, &name)) goto failed;
    guid_device->Flags &= ~DO_DEVICE_INITIALIZING;
    return STATUS_SUCCESS;
failed:
    unload(driver);
    return STATUS_ASSERTION_FAILURE;
}
#else
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <windows.h>
#include <winioctl.h>
#include <winternl.h>
#include <sddl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static BOOL configure_class(const WCHAR *path, BOOL truncated)
{
    PSECURITY_DESCRIPTOR descriptor;
    DWORD exclusive = 1, type = FILE_DEVICE_NETWORK, flags = FILE_DEVICE_SECURE_OPEN, size;
    HKEY key;
    BOOL ok;

    if (RegCreateKeyExW(HKEY_LOCAL_MACHINE, path, 0, NULL, 0, KEY_SET_VALUE, NULL, &key, NULL)) return FALSE;
    ok = ConvertStringSecurityDescriptorToSecurityDescriptorW(L"D:P(A;;GR;;;WD)", SDDL_REVISION_1, &descriptor, &size);
    if (ok)
    {
        ok = !RegSetValueExW(key, L"Exclusive", 0, REG_DWORD, (BYTE *)&exclusive, sizeof(exclusive)) &&
             !RegSetValueExW(key, L"DeviceType", 0, REG_DWORD, (BYTE *)&type, sizeof(type)) &&
             !RegSetValueExW(key, L"DeviceCharacteristics", 0, REG_DWORD, (BYTE *)&flags, sizeof(flags)) &&
             !RegSetValueExW(key, L"Security", 0, REG_BINARY, descriptor, size - truncated);
        LocalFree(descriptor);
    }
    RegCloseKey(key);
    return ok;
}

static BOOL expect(const WCHAR *name, DWORD access, DWORD error, HANDLE *keep)
{
    HANDLE handle = CreateFileW(name, access, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_EXISTING, 0, NULL);
    DWORD actual = handle == INVALID_HANDLE_VALUE ? GetLastError() : ERROR_SUCCESS;
    if (actual != error) printf("device security: %ls access %#lx got %lu expected %lu\n", name, access, actual, error);
    if (keep) *keep = handle;
    else if (handle != INVALID_HANDLE_VALUE) CloseHandle(handle);
    return actual == error;
}

/* GLOBAL?? keeps the lookup in Wine's object namespace. OBJ_OPENLINK
 * prevents following a mapping even if it appears between the two calls. */
static BOOL check_missing_drive(void)
{
    WCHAR path[] = L"\\GLOBAL??\\X:", letter;
    UNICODE_STRING name;
    OBJECT_ATTRIBUTES attr;
    IO_STATUS_BLOCK io;
    NTSTATUS status;
    HANDLE handle;

    RtlInitUnicodeString(&name, path);
    InitializeObjectAttributes(&attr, &name, OBJ_CASE_INSENSITIVE | OBJ_OPENLINK, NULL, NULL);
    for (letter = 'Y'; letter >= 'D'; --letter)
    {
        path[ARRAYSIZE(path) - 3] = letter;
        status = NtOpenSymbolicLinkObject(&handle, GENERIC_READ, &attr);
        if (!status) NtClose(handle);
        if (status != STATUS_OBJECT_NAME_NOT_FOUND) continue;

        status = NtOpenFile(&handle, SYNCHRONIZE, &attr, &io, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, 0);
        if (!status) NtClose(handle);
        if (status != STATUS_OBJECT_NAME_NOT_FOUND) printf("driver-security: missing drive returned %#lx\n", status);
        return status == STATUS_OBJECT_NAME_NOT_FOUND;
    }
    puts("driver-security: no confirmed missing drive letter");
    return FALSE;
}

/* All four object-manager spellings must reach the same live directory
 * and link. A different spelling must not grant additional rights. */
static BOOL check_namespaces(const WCHAR *leaf, const WCHAR *device)
{
    static const WCHAR *dirs[] = {L"\\??", L"\\DosDevices", L"\\DosDevices\\Global", L"\\GLOBAL??"};
    UNICODE_STRING name, expected, target = {0};
    HANDLE first = NULL, first_link = NULL, dir, link, file;
    OBJECT_ATTRIBUTES attr;
    IO_STATUS_BLOCK io;
    NTSTATUS status;
    WCHAR buf[64];
    unsigned int i;
    BOOL ok = TRUE;

    RtlInitUnicodeString(&expected, device);
    for (i = 0; i < ARRAYSIZE(dirs); ++i)
    {
        RtlInitUnicodeString(&name, dirs[i]);
        InitializeObjectAttributes(&attr, &name, OBJ_CASE_INSENSITIVE, NULL, NULL);
        if ((status = NtOpenDirectoryObject(&dir, GENERIC_READ, &attr)))
        {
            printf("device security: directory %ls returned %#lx\n", dirs[i], status);
            ok = FALSE;
            continue;
        }
        if (!first) first = dir;
        else if (NtCompareObjects(first, dir)) ok = FALSE;

        RtlInitUnicodeString(&name, leaf);
        attr.RootDirectory = dir;
        if (NtOpenSymbolicLinkObject(&link, GENERIC_READ, &attr)) ok = FALSE;
        else
        {
            target.Buffer = buf;
            target.MaximumLength = sizeof(buf);
            if (NtQuerySymbolicLinkObject(link, &target, NULL) || !RtlEqualUnicodeString(&target, &expected, FALSE))
                ok = FALSE;
            if (!first_link) first_link = link;
            else
            {
                if (NtCompareObjects(first_link, link)) ok = FALSE;
                NtClose(link);
            }
        }
        if (NtOpenFile(&file, GENERIC_READ, &attr, &io, FILE_SHARE_READ | FILE_SHARE_WRITE, 0)) ok = FALSE;
        else NtClose(file);
        status = NtOpenFile(&file, GENERIC_WRITE, &attr, &io, FILE_SHARE_READ | FILE_SHARE_WRITE, 0);
        if (!status) NtClose(file);
        if (status != STATUS_ACCESS_DENIED) ok = FALSE;
        if (dir != first) NtClose(dir);
    }
    if (first_link) NtClose(first_link);
    if (first) NtClose(first);
    if (!ok) printf("driver-security: DOS directory, link or relative open mismatch for %ls\n", leaf);
    return ok;
}

static BOOL native_open(const WCHAR *path, ACCESS_MASK access, NTSTATUS expected, HANDLE *keep)
{
    IO_STATUS_BLOCK io = { .Status = STATUS_PENDING };
    OBJECT_ATTRIBUTES attr;
    UNICODE_STRING name;
    NTSTATUS status;
    HANDLE file = NULL;

    RtlInitUnicodeString(&name, path);
    InitializeObjectAttributes(&attr, &name, OBJ_CASE_INSENSITIVE, NULL, NULL);
    status = NtCreateFile(&file, access | SYNCHRONIZE, &attr, &io, NULL, 0, FILE_SHARE_READ | FILE_SHARE_WRITE,
                          FILE_OPEN, FILE_SYNCHRONOUS_IO_NONALERT, NULL, 0);
    if (status != expected || (status && file) ||
        (!status && (!file || file == INVALID_HANDLE_VALUE || io.Status || io.Information != FILE_OPENED)))
    {
        printf("driver-security: %ls access %#lx CREATE %#lx expected %#lx, iosb %#lx/%llu handle %s\n",
               path, access, status, expected, io.Status, (unsigned long long)io.Information, file ? "set" : "absent");
        if (file && file != INVALID_HANDLE_VALUE) NtClose(file);
        return FALSE;
    }
    if (keep) *keep = file;
    return TRUE;
}

static BOOL check_guid_paths(void)
{
    static const struct { const WCHAR *path; ULONG tail; } cases[] =
    {
        {GUID_DEVICE, TAIL_ROOT},
        {GUID_GLOBAL, TAIL_ROOT},
        {L"\\DosDevices\\" TEST_GUID, TAIL_ROOT},
        {L"\\??\\" TEST_GUID, TAIL_ROOT},
        {L"\\??\\Global\\" TEST_GUID, TAIL_ROOT},
        {L"\\GLOBAL??\\" TEST_GUID, TAIL_ROOT},
        {GUID_DEVICE FIXED_SUFFIX GUID_LEAF, TAIL_CHILD},
        {GUID_GLOBAL FIXED_SUFFIX GUID_LEAF, TAIL_CHILD},
        {GUID_ALIAS, TAIL_FIXED},
        {GUID_ALIAS GUID_LEAF, TAIL_CHILD},
    };
    unsigned int i;

    if (!check_namespaces(TEST_GUID, GUID_DEVICE) ||
        !native_open(GUID_GLOBAL FIXED_SUFFIX L"\\Leaf\x4e2e", GENERIC_READ, STATUS_OBJECT_NAME_NOT_FOUND, NULL) ||
        !native_open(GUID_ALIAS L"\\leaf\x4e2d", GENERIC_READ, STATUS_OBJECT_NAME_NOT_FOUND, NULL)) return FALSE;
    for (i = 0; i < ARRAYSIZE(cases); ++i)
    {
        NTSTATUS denied, status, closed, stale, again;
        IO_STATUS_BLOCK io = { .Status = STATUS_PENDING }, unused;
        ULONG tail = 0, dummy;
        HANDLE file;

        if (!native_open(cases[i].path, GENERIC_WRITE, STATUS_ACCESS_DENIED, NULL) ||
            !native_open(cases[i].path, GENERIC_READ, STATUS_SUCCESS, &file)) return FALSE;
        denied = NtDeviceIoControlFile(file, NULL, NULL, NULL, &unused, WRITE_TAIL, NULL, 0, &dummy, sizeof(dummy));
        status = NtDeviceIoControlFile(file, NULL, NULL, NULL, &io, INSPECT_TAIL, NULL, 0, &tail, sizeof(tail));
        /* No intervening opens that could recycle this handle value. */
        closed = NtClose(file);
        stale = NtDeviceIoControlFile(file, NULL, NULL, NULL, &unused, INSPECT_TAIL, NULL, 0, &dummy, sizeof(dummy));
        again = NtClose(file);
        if (denied != STATUS_ACCESS_DENIED || status || io.Status || io.Information != sizeof(tail) ||
            tail != cases[i].tail || closed || stale != STATUS_INVALID_HANDLE || again != STATUS_INVALID_HANDLE)
        {
            printf("driver-security: %ls write/read CONTROL %#lx/%#lx iosb %#lx/%llu tail %lu expected %lu, "
                   "close/stale/reclose %#lx/%#lx/%#lx\n", cases[i].path, denied, status, io.Status,
                   (unsigned long long)io.Information, tail, cases[i].tail, closed, stale, again);
            return FALSE;
        }
    }
    return TRUE;
}

/* Neither permanent nor open-if. Closing our handle removes only our own link. */
static NTSTATUS temporary_link(const WCHAR *path, const WCHAR *target, HANDLE *link)
{
    UNICODE_STRING name, dest;
    OBJECT_ATTRIBUTES attr;

    RtlInitUnicodeString(&name, path);
    RtlInitUnicodeString(&dest, target);
    InitializeObjectAttributes(&attr, &name, OBJ_CASE_INSENSITIVE, NULL, NULL);
    return NtCreateSymbolicLinkObject(link, GENERIC_READ, &attr, &dest);
}

static BOOL read_word(HANDLE file, DWORD code, DWORD *value)
{
    DWORD size;
    return DeviceIoControl(file, code, NULL, 0, value, sizeof(*value), &size, NULL) && size == sizeof(*value);
}

/* Use one already-open observer: a failed lookup and a rejected CREATE can
 * return the same NTSTATUS. Never reconstruct a native status from LastError. */
static BOOL probe_path(HANDLE observer, HANDLE dir, const char *label, const WCHAR *path, DWORD expected)
{
    DWORD before, after, tail = 0, error;
    HANDLE file = NULL;
    BOOL ok;

    if (!read_word(observer, COUNT_CREATES, &before)) return FALSE;
    if (path[0] == '\\' && path[1] == '\\')
    {
        file = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_EXISTING, 0, NULL);
        ok = file != INVALID_HANDLE_VALUE;
        error = ok ? ERROR_SUCCESS : GetLastError();
        printf("%s Win32=%lu", label, error);
    }
    else
    {
        IO_STATUS_BLOCK io = { .Status = STATUS_PENDING };
        OBJECT_ATTRIBUTES attr;
        UNICODE_STRING name;
        NTSTATUS status;

        RtlInitUnicodeString(&name, path);
        InitializeObjectAttributes(&attr, &name, OBJ_CASE_INSENSITIVE, dir, NULL);
        status = NtCreateFile(&file, GENERIC_READ | SYNCHRONIZE, &attr, &io, NULL, 0,
                              FILE_SHARE_READ | FILE_SHARE_WRITE, FILE_OPEN, FILE_SYNCHRONOUS_IO_NONALERT, NULL, 0);
        printf("%s NT=%08lx iosb=%08lx/%llu", label, status, io.Status, (unsigned long long)io.Information);
        ok = !status && file && file != INVALID_HANDLE_VALUE && !io.Status && io.Information == FILE_OPENED;
    }
    if (ok) ok = read_word(file, INSPECT_TAIL, &tail) && tail == expected;
    if (file && file != INVALID_HANDLE_VALUE && NtClose(file)) ok = FALSE;
    if (!read_word(observer, COUNT_CREATES, &after)) { puts(" counter unavailable"); return FALSE; }
    if (after - before != 1) ok = FALSE;
    printf(" creates=%lu tail=%lu/%lu %s\n", after - before, tail, expected, ok ? "PASS" : "FAIL");
    return ok;
}

static BOOL check_drive_paths(HANDLE observer)
{
    static const struct { const char *label; const WCHAR *path; DWORD tail; } cases[] =
    {
        {"driver-security: drive global root", L"\\GLOBAL??\\R:", TAIL_ROOT},
        {"driver-security: drive short root", L"\\??\\R:", TAIL_ROOT},
        {"driver-security: drive DOS root", L"\\DosDevices\\R:", TAIL_ROOT},
        {"driver-security: drive global child", L"\\GLOBAL??\\R:" FIXED_SUFFIX GUID_LEAF, TAIL_CHILD},
        {"driver-security: drive short child", L"\\??\\R:" FIXED_SUFFIX GUID_LEAF, TAIL_CHILD},
        {"driver-security: drive DOS child", L"\\DosDevices\\R:" FIXED_SUFFIX GUID_LEAF, TAIL_CHILD},
        {"driver-security: drive Global alias child", L"\\??\\Global\\R:" FIXED_SUFFIX GUID_LEAF, TAIL_CHILD},
    };
    DWORD drives = GetLogicalDrives();
    WCHAR buf[128];
    NTSTATUS status;
    HANDLE link;
    BOOL ok = TRUE;
    unsigned int i;

    if (!drives || (drives & (1u << ('R' - 'A'))) || QueryDosDeviceW(L"R:", buf, ARRAYSIZE(buf)) ||
        GetLastError() != ERROR_FILE_NOT_FOUND)
    {
        puts("driver-security: drive SKIP: R: not confirmed free");
        return TRUE;
    }
    status = temporary_link(L"\\GLOBAL??\\R:", GUID_DEVICE, &link);
    if (status == STATUS_OBJECT_NAME_COLLISION) { puts("driver-security: drive SKIP: R: in use"); return TRUE; }
    if (status) { printf("driver-security: drive link NT=%08lx\n", status); return FALSE; }
    for (i = 0; i < ARRAYSIZE(cases); ++i)
        if (!probe_path(observer, NULL, cases[i].label, cases[i].path, cases[i].tail)) ok = FALSE;
    /* Refusal by the device is different from a missing drive. Neither a
     * rejected access nor a missing link may enter the driver's CREATE. */
    {
        DWORD before, rejected, after;
        if (!read_word(observer, COUNT_CREATES, &before) ||
            !native_open(L"\\??\\R:" FIXED_SUFFIX GUID_LEAF, GENERIC_WRITE, STATUS_ACCESS_DENIED, NULL) ||
            !read_word(observer, COUNT_CREATES, &rejected) || rejected != before ||
            !native_open(L"\\??\\R:\\Wrong\\Tail", GENERIC_READ, STATUS_OBJECT_NAME_NOT_FOUND, NULL) ||
            !read_word(observer, COUNT_CREATES, &after) || after != before + 1) ok = FALSE;
        if (NtClose(link)) return FALSE;
        if (!read_word(observer, COUNT_CREATES, &before) ||
            !native_open(L"\\??\\R:" FIXED_SUFFIX GUID_LEAF, GENERIC_READ, STATUS_OBJECT_PATH_NOT_FOUND, NULL) ||
            !read_word(observer, COUNT_CREATES, &after) || before != after) ok = FALSE;
    }
    return ok;
}

/* Opt-in only, in the runner's fresh prefix with no Unix R: mapping. */
static int check_path_variants(void)
{
    static const struct { const char *label; const WCHAR *path; } cases[] =
    {
        {"driver-security: dot", L"\\\\.\\" ALIAS_LEAF GUID_LEAF},
        {"driver-security: extended", L"\\\\?\\" ALIAS_LEAF GUID_LEAF},
        {"driver-security: Global", L"\\\\.\\Global\\" ALIAS_LEAF GUID_LEAF},
        {"driver-security: GLOBALROOT DOS", L"\\\\?\\GLOBALROOT\\GLOBAL??\\" ALIAS_LEAF GUID_LEAF},
        {"driver-security: GLOBALROOT device", L"\\\\?\\GLOBALROOT" GUID_DEVICE FIXED_SUFFIX GUID_LEAF},
    };
    const char *prefix = getenv("WINEPREFIX"), *guard = getenv("FINEWINE_TEST_PRIVATE_PREFIX");
    UNICODE_STRING name = RTL_CONSTANT_STRING(L"\\GLOBAL??");
    OBJECT_ATTRIBUTES attr;
    HANDLE observer, dir, chain;
    NTSTATUS status;
    unsigned int i;
    BOOL ok = TRUE;

    if (!prefix || *prefix != '/' || !prefix[1] || !guard || strcmp(prefix, guard) || !(GetLogicalDrives() & (1u << 2)))
    {
        puts("driver-security: private test prefix required");
        return 2;
    }
    if (!native_open(GUID_DEVICE, GENERIC_READ, STATUS_SUCCESS, &observer)) return 1;
    for (i = 0; i < ARRAYSIZE(cases); ++i)
        if (!probe_path(observer, NULL, cases[i].label, cases[i].path, TAIL_CHILD)) ok = FALSE;
    InitializeObjectAttributes(&attr, &name, OBJ_CASE_INSENSITIVE, NULL, NULL);
    if ((status = NtOpenDirectoryObject(&dir, GENERIC_READ, &attr)))
    {
        printf("driver-security: directory NT=%08lx\n", status);
        ok = FALSE;
    }
    else
    {
        if (!probe_path(observer, dir, "driver-security: relative", ALIAS_LEAF GUID_LEAF, TAIL_CHILD)) ok = FALSE;
        if (NtClose(dir)) ok = FALSE;
    }
    /* Inner alias adds FIXED_SUFFIX; this outer alias adds GUID_LEAF. */
    if ((status = temporary_link(L"\\GLOBAL??\\OrchardChain", GUID_ALIAS GUID_LEAF, &chain)))
    {
        printf("driver-security: chain link NT=%08lx\n", status);
        ok = FALSE;
    }
    else
    {
        if (!probe_path(observer, NULL, "driver-security: chain", L"\\\\.\\OrchardChain", TAIL_CHILD)) ok = FALSE;
        if (NtClose(chain)) ok = FALSE;
    }
    if (!check_drive_paths(observer)) ok = FALSE;
    if (NtClose(observer)) ok = FALSE;
    return !ok;
}

int main(int argc, char **argv)
{
    const WCHAR *single = L"\\\\.\\OrchardSingle";
    const WCHAR *child = L"\\\\.\\OrchardSingle\\probe";
    const WCHAR *paths[] = {single, child};
    HANDLE first, reopened;
    BOOL blocked;
    unsigned int i, j;
    if (argc == 2 && !strcmp(argv[1], "paths")) return check_path_variants();
    if (argc == 2 && !strcmp(argv[1], "configure"))
        return !configure_class(L"System\\CurrentControlSet\\Control\\Class\\{6ecfc647-9129-4f16-9039-cce1154d05b4}", FALSE) ||
               !configure_class(L"System\\CurrentControlSet\\Control\\Class\\{6ecfc648-9129-4f16-9039-cce1154d05b4}", TRUE);
    /* A missing leaf can belong to a DOS directory, a device directory
     * or a pipe namespace. None of these requests may reach CREATE. */
    if (!check_missing_drive() ||
        !expect(L"\\\\.\\OrchardMissingDos", GENERIC_READ, ERROR_FILE_NOT_FOUND, NULL) ||
        !expect(L"\\\\?\\GLOBALROOT\\Device\\OrchardMissingDevice", GENERIC_READ, ERROR_FILE_NOT_FOUND, NULL) ||
        !expect(L"\\\\.\\pipe\\OrchardMissingPipe", GENERIC_READ, ERROR_FILE_NOT_FOUND, NULL)) return 1;
    if (!check_namespaces(L"oRchardRead", L"\\Device\\OrchardRead") || !check_guid_paths() ||
        !expect(L"\\\\.\\OrchardFixed", GENERIC_READ, ERROR_SUCCESS, NULL) ||
        !expect(L"\\\\.\\OrchardFixed\\Leaf", GENERIC_READ, ERROR_SUCCESS, NULL) ||
        !expect(L"\\\\.\\OrchardFixed\\leaf", GENERIC_READ, ERROR_FILE_NOT_FOUND, NULL) ||
        !expect(L"\\\\.\\OrchardFixed\\Leaf", GENERIC_WRITE, ERROR_ACCESS_DENIED, NULL) ||
        !expect(L"\\\\?\\GLOBALROOT\\GLOBAL??\\OrchardRead", GENERIC_READ, ERROR_SUCCESS, NULL) ||
        !expect(L"\\\\?\\GLOBALROOT\\GLOBAL??\\OrchardRead", GENERIC_WRITE, ERROR_ACCESS_DENIED, NULL) ||
        !expect(L"\\\\.\\Global\\OrchardRead", GENERIC_READ, ERROR_SUCCESS, NULL) ||
        !expect(L"\\\\.\\OrchardRead", GENERIC_WRITE, ERROR_ACCESS_DENIED, NULL) ||
        !expect(L"\\\\.\\OrchardRead", GENERIC_READ, ERROR_SUCCESS, NULL) ||
        !expect(L"\\\\.\\OrchardClosed", GENERIC_READ, ERROR_ACCESS_DENIED, NULL) ||
        !expect(L"\\\\.\\OrchardClosed", GENERIC_WRITE, ERROR_ACCESS_DENIED, NULL) ||
        !expect(L"\\\\.\\OrchardRead", MAXIMUM_ALLOWED, ERROR_SUCCESS, NULL) ||
        !expect(single, GENERIC_WRITE, ERROR_ACCESS_DENIED, NULL) ||
        !expect(child, GENERIC_WRITE, ERROR_ACCESS_DENIED, NULL) ||
        !expect(single, GENERIC_READ, ERROR_SUCCESS, &first)) return 1;
    blocked = expect(single, GENERIC_READ, ERROR_ACCESS_DENIED, NULL) &&
              expect(L"\\\\?\\GLOBALROOT\\GLOBAL??\\OrchardSingle", GENERIC_READ, ERROR_ACCESS_DENIED, NULL) &&
              expect(child, GENERIC_READ, ERROR_ACCESS_DENIED, NULL);
    CloseHandle(first);
    if (!blocked) return 1;
    /* The host can still own the original file until asynchronous CLOSE. */
    for (j = 0; j < ARRAYSIZE(paths); ++j)
    {
        for (i = 0; i < 100; ++i)
        {
            reopened = CreateFileW(paths[j], GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, 0, NULL);
            if (reopened != INVALID_HANDLE_VALUE) break;
            if (GetLastError() != ERROR_ACCESS_DENIED) return 1;
            Sleep(10);
        }
        if (reopened == INVALID_HANDLE_VALUE || !CloseHandle(reopened)) return 1;
    }
    puts("driver-security: access masks, empty ACL, class override, exclusive close and reopen passed");
    return 0;
}
#endif

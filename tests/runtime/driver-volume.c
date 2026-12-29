/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Only create a disposable ordinary file under the test prefix's C: drive. */
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <windows.h>
#include <winternl.h>
#include <stdio.h>
#include <string.h>
#include <wchar.h>

static const char contents[] = "Orchard native volume";

static NTSTATUS open_path(const WCHAR *path, ACCESS_MASK access, ULONG options, HANDLE *file, IO_STATUS_BLOCK *io)
{
    UNICODE_STRING name;
    OBJECT_ATTRIBUTES attr;

    RtlInitUnicodeString(&name, path);
    InitializeObjectAttributes(&attr, &name, OBJ_CASE_INSENSITIVE, NULL, NULL);
    memset(io, 0xcc, sizeof(*io));
    return NtOpenFile(file, access, &attr, io, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, options);
}

static BOOL check_open(const WCHAR *path, NTSTATUS expected)
{
    IO_STATUS_BLOCK io;
    HANDLE file;
    NTSTATUS status;

    /* No read or write rights. An empty access mask can fail before CREATE. */
    status = open_path(path, SYNCHRONIZE, 0, &file, &io);
    if (!status && NtClose(file)) return FALSE;
    if (status != expected) printf("driver-volume: %ls returned %#lx, expected %#lx\n", path, status, expected);
    return status == expected;
}

static BOOL check_null(void)
{
    IO_STATUS_BLOCK io;
    HANDLE file;
    NTSTATUS status;

    /* No driver CREATE completion: the server open must still report FILE_OPENED. */
    status = open_path(L"\\Device\\Null", SYNCHRONIZE, 0, &file, &io);
    if (!status && NtClose(file)) return FALSE;
    if (!status && io.Status == STATUS_SUCCESS && io.Information == FILE_OPENED) return TRUE;
    printf("driver-volume: Null status %#lx, iosb %#lx/%llu\n", status, io.Status, (unsigned long long)io.Information);
    return FALSE;
}

static BOOL check_base(const WCHAR *base)
{
    static const WCHAR child[] = L"\\OrchardMissingFile";
    WCHAR path[MAX_PATH];
    unsigned int len = lstrlenW(base);
    BOOL ok;

    if (len + ARRAYSIZE(child) > ARRAYSIZE(path)) return FALSE;
    ok = check_open(base, STATUS_SUCCESS);
    lstrcpyW(path, base);
    lstrcpyW(path + len, L"\\");
    if (!check_open(path, STATUS_SUCCESS)) ok = FALSE;
    lstrcpyW(path + len, child);
    if (!check_open(path, STATUS_OBJECT_NAME_NOT_FOUND)) ok = FALSE;
    return ok;
}

static BOOL check_read(const WCHAR *path, NTSTATUS expected)
{
    char buffer[sizeof(contents)];
    IO_STATUS_BLOCK io;
    HANDLE file;
    DWORD count;
    NTSTATUS status;
    BOOL ok;

    status = open_path(path, FILE_READ_DATA | SYNCHRONIZE, FILE_NON_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT,
                       &file, &io);
    ok = status == expected;
    if (!status)
    {
        if (io.Status != STATUS_SUCCESS || io.Information != FILE_OPENED ||
            !ReadFile(file, buffer, sizeof(buffer), &count, NULL) || count != sizeof(contents) ||
            memcmp(buffer, contents, sizeof(contents))) ok = FALSE;
        if (NtClose(file)) ok = FALSE;
    }
    if (!ok) printf("driver-volume: read %ls returned %#lx (expected %#lx), iosb %#lx/%llu\n",
                    path, status, expected, io.Status, (unsigned long long)io.Information);
    return ok;
}

/* After warm-up the only handle returned to us is the final file. Neither
 * the disk nor the MountMgr query, directory walk or wait may leak a handle. */
static BOOL check_repeated_opens(const WCHAR *path, NTSTATUS expected)
{
    DWORD before, after;
    unsigned int i;

    if (!check_read(path, expected) || !GetProcessHandleCount(GetCurrentProcess(), &before) || !before)
        return FALSE;
    for (i = 0; i < 8; ++i) if (!check_read(path, expected)) return FALSE;
    if (!GetProcessHandleCount(GetCurrentProcess(), &after)) return FALSE;
    if (before == after) return TRUE;
    printf("driver-volume: handle count changed from %lu to %lu after %#lx opens\n", before, after, expected);
    return FALSE;
}

static BOOL check_mapped_file(const WCHAR *volume)
{
    WCHAR dir[64], dos[96], path[MAX_PATH];
    HANDLE file;
    DWORD written;
    BOOL ok;

    if (wcslen(volume) + ARRAYSIZE(dir) + ARRAYSIZE(dos) + 16 > ARRAYSIZE(path)) return FALSE;
    swprintf(dir, ARRAYSIZE(dir), L"C:\\OrchardVolume-%08lx-%08lx", GetCurrentProcessId(), GetTickCount());
    if (!CreateDirectoryW(dir, NULL)) return FALSE;
    swprintf(dos, ARRAYSIZE(dos), L"%ls\\sample.txt", dir);
    swprintf(path, ARRAYSIZE(path), L"%ls%ls", volume, dos + 2);
    file = CreateFileW(dos, GENERIC_WRITE, 0, NULL, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, NULL);
    if (file == INVALID_HANDLE_VALUE)
    {
        RemoveDirectoryW(dir);
        return FALSE;
    }
    ok = WriteFile(file, contents, sizeof(contents), &written, NULL) && written == sizeof(contents);
    /* A failed filesystem open must not be retried as a device open. */
    if (!check_repeated_opens(path, STATUS_SHARING_VIOLATION)) ok = FALSE;
    if (!CloseHandle(file)) ok = FALSE;
    if (!check_repeated_opens(path, STATUS_SUCCESS)) ok = FALSE;
    /* A directory sharing conflict applies to another open of that
     * directory, not to a child opened below it. Keep the final open real. */
    file = CreateFileW(dir, FILE_LIST_DIRECTORY, 0, NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
    if (file == INVALID_HANDLE_VALUE) ok = FALSE;
    else
    {
        HANDLE second = CreateFileW(dir, FILE_LIST_DIRECTORY, FILE_SHARE_READ, NULL, OPEN_EXISTING,
                                    FILE_FLAG_BACKUP_SEMANTICS, NULL);
        if (second != INVALID_HANDLE_VALUE)
        {
            CloseHandle(second);
            ok = FALSE;
        }
        else if (GetLastError() != ERROR_SHARING_VIOLATION) ok = FALSE;
        if (!check_read(path, STATUS_SUCCESS)) ok = FALSE;
        if (!CloseHandle(file)) ok = FALSE;
    }
    /* The final component may be a file, but it cannot be a parent. */
    lstrcatW(path, L"\\child");
    if (!check_open(path, STATUS_OBJECT_PATH_NOT_FOUND)) ok = FALSE;

    swprintf(path, ARRAYSIZE(path), L"%ls%ls\\missing.txt", volume, dir + 2);
    if (!check_read(path, STATUS_OBJECT_NAME_NOT_FOUND)) ok = FALSE;
    swprintf(path, ARRAYSIZE(path), L"%ls%ls\\missing\\file", volume, dir + 2);
    if (!check_repeated_opens(path, STATUS_OBJECT_PATH_NOT_FOUND)) ok = FALSE;
    /* A native name is counted, not a Win32 path to normalize. */
    swprintf(path, ARRAYSIZE(path), L"%ls%ls\\..%ls", volume, dir + 2, dos + 2);
    if (!check_open(path, STATUS_OBJECT_NAME_INVALID)) ok = FALSE;
    swprintf(path, ARRAYSIZE(path), L"%ls%ls/sample.txt", volume, dir + 2);
    if (!check_open(path, STATUS_OBJECT_NAME_INVALID)) ok = FALSE;
    /* Neither a longer decimal volume number nor a lookalike is this drive. */
    swprintf(path, ARRAYSIZE(path), L"%ls999%ls", volume, dos + 2);
    if (!check_open(path, STATUS_OBJECT_PATH_NOT_FOUND)) ok = FALSE;
    swprintf(path, ARRAYSIZE(path), L"%lsExtra%ls", volume, dos + 2);
    if (!check_open(path, STATUS_OBJECT_PATH_NOT_FOUND)) ok = FALSE;

    if (!DeleteFileW(dos)) ok = FALSE;
    if (!RemoveDirectoryW(dir)) ok = FALSE;
    return ok;
}

int main(void)
{
    static const WCHAR prefix[] = L"\\Device\\HarddiskVolume";
    WCHAR volume[MAX_PATH];
    unsigned int i = ARRAYSIZE(prefix) - 1;
    BOOL ok;

    if (!QueryDosDeviceW(L"C:", volume, ARRAYSIZE(volume)) || wcsncmp(volume, prefix, i) || !volume[i]) return 2;
    for (; volume[i]; ++i) if (volume[i] < '0' || volume[i] > '9') return 2;
    ok = check_base(volume);
    if (!check_base(L"\\Device\\MountPointManager")) ok = FALSE;
    if (!check_null()) ok = FALSE;
    if (!check_mapped_file(volume)) ok = FALSE;
    if (!ok) return 1;
    puts("driver-volume: device opens, Null information, mapped file, sharing and name boundaries passed");
    return 0;
}

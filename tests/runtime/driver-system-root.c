/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Wine winternl.h, -lntdll. Only open existing files in the test prefix. */
#include <ntstatus.h>
#define WIN32_NO_STATUS
#include <stdarg.h>
#include <windef.h>
#include <winbase.h>
#include <winternl.h>
#include <stdio.h>
#include <string.h>

#define ROOT L"\\SystemRoot"
#define SYSTEM ROOT L"\\system32"
#define WINDOWS L"\\??\\C:\\windows"
#define NATIVE WINDOWS L"\\system32"
#define WOW WINDOWS L"\\syswow64"
#define IMAGE L"\\drivers\\mountmgr.sys"
#define NAME(s) (UNICODE_STRING)RTL_CONSTANT_STRING(s)
/* The next WCHAR is not NUL; MaximumLength includes the unwanted suffix. */
#define COUNTED(s) (UNICODE_STRING){sizeof(s) - sizeof(WCHAR), sizeof(s L".extra"), (WCHAR *)s L".extra"}

static unsigned int failures;
static BOOL use_create;

static void close_handle(HANDLE file)
{
    NTSTATUS status;

    if (file && (status = NtClose(file)))
    {
        printf("driver-system-root: NtClose failed: %#lx\n", status);
        ++failures;
    }
}

static HANDLE open_path(HANDLE root, UNICODE_STRING name, ULONG type, NTSTATUS expected)
{
    const ULONG share = FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE;
    const ULONG options = type | FILE_SYNCHRONOUS_IO_NONALERT;
    ACCESS_MASK access = FILE_READ_ATTRIBUTES | SYNCHRONIZE;
    OBJECT_ATTRIBUTES attr;
    IO_STATUS_BLOCK io;
    HANDLE file = NULL;
    NTSTATUS status;

    if (type == FILE_DIRECTORY_FILE) access |= FILE_TRAVERSE;
    InitializeObjectAttributes(&attr, &name, OBJ_CASE_INSENSITIVE, root, NULL);
    memset(&io, 0xcc, sizeof(io));
    if (use_create)
        status = NtCreateFile(&file, access, &attr, &io, NULL, 0, share, FILE_OPEN, options, NULL, 0);
    else
        status = NtOpenFile(&file, access, &attr, &io, share, options);
    if (status != expected || (status ? file != NULL : !file || io.Status || io.Information != FILE_OPENED))
    {
        printf("driver-system-root: %s %.*ls returned %#lx (expected %#lx), handle %p, iosb %#lx/%llu\n",
               use_create ? "NtCreateFile" : "NtOpenFile", (int)(name.Length / sizeof(WCHAR)), name.Buffer,
               status, expected, file, io.Status, (unsigned long long)io.Information);
        ++failures;
    }
    if (!status && !expected) return file;
    close_handle(file);
    return NULL;
}

static BOOL same_file(const BY_HANDLE_FILE_INFORMATION *a, const BY_HANDLE_FILE_INFORMATION *b)
{
    return a->dwVolumeSerialNumber == b->dwVolumeSerialNumber && a->nFileIndexHigh == b->nFileIndexHigh &&
           a->nFileIndexLow == b->nFileIndexLow;
}

/* Keep directory handles for RootDirectory opens. Never read the image contents. */
static HANDLE check_path(HANDLE root, UNICODE_STRING name, ULONG type, const WCHAR *control)
{
    BY_HANDLE_FILE_INFORMATION a, b;
    UNICODE_STRING dos;
    HANDLE file, ref;

    RtlInitUnicodeString(&dos, control);
    ref = open_path(NULL, dos, type, STATUS_SUCCESS);
    file = open_path(root, name, type, STATUS_SUCCESS);
    if (ref && file && (!GetFileInformationByHandle(ref, &a) || !GetFileInformationByHandle(file, &b) ||
                        !(a.nFileIndexHigh || a.nFileIndexLow) || !same_file(&a, &b) ||
                        !!(b.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != (type == FILE_DIRECTORY_FILE)))
    {
        printf("driver-system-root: identity/type check failed for %.*ls vs %ls\n",
               (int)(name.Length / sizeof(WCHAR)), name.Buffer, control);
        ++failures;
    }
    close_handle(ref);
    if (type == FILE_DIRECTORY_FILE) return file;
    close_handle(file);
    return NULL;
}

/* The name-based query APIs must see the same directory and image as FILE_OPEN. */
static void check_attributes(UNICODE_STRING name, const WCHAR *control)
{
    FILE_BASIC_INFORMATION basic;
    FILE_NETWORK_OPEN_INFORMATION full, reference;
    OBJECT_ATTRIBUTES attr;
    UNICODE_STRING dos;

    RtlInitUnicodeString(&dos, control);
    InitializeObjectAttributes(&attr, &dos, OBJ_CASE_INSENSITIVE, NULL, NULL);
    if (NtQueryFullAttributesFile(&attr, &reference))
    {
        puts("driver-system-root: DOS attribute control failed");
        ++failures;
        return;
    }
    attr.ObjectName = &name;
    if (NtQueryAttributesFile(&attr, &basic) || NtQueryFullAttributesFile(&attr, &full) ||
        basic.FileAttributes != reference.FileAttributes || full.FileAttributes != reference.FileAttributes ||
        full.EndOfFile.QuadPart != reference.EndOfFile.QuadPart ||
        full.LastWriteTime.QuadPart != reference.LastWriteTime.QuadPart)
    {
        printf("driver-system-root: attribute mismatch for %ls\n", control);
        ++failures;
    }
}

static void check_view(BOOL redirected)
{
    const WCHAR *system = redirected ? WOW : NATIVE;
    const WCHAR *dll = redirected ? WOW L"\\ntdll.dll" : NATIVE L"\\ntdll.dll";
    HANDLE root, dir, drivers;

    /* DriverStore is exempt from System32 redirection on modern Windows. */
    close_handle(check_path(NULL, COUNTED(SYSTEM L"\\DriverStore"), FILE_DIRECTORY_FILE,
                            redirected ? WINDOWS L"\\sysnative\\DriverStore" : NATIVE L"\\DriverStore"));
    close_handle(check_path(NULL, NAME(NATIVE L"\\DriverStore\\FileRepository"), FILE_DIRECTORY_FILE,
                            redirected ? WINDOWS L"\\sysnative\\DriverStore\\FileRepository" :
                                         NATIVE L"\\DriverStore\\FileRepository"));
    close_handle(check_path(NULL, COUNTED(SYSTEM L"\\DriverStore\\FileRepository"), FILE_DIRECTORY_FILE,
                            redirected ? WINDOWS L"\\sysnative\\DriverStore\\FileRepository" :
                                         NATIVE L"\\DriverStore\\FileRepository"));
    check_attributes(COUNTED(ROOT), WINDOWS);
    check_attributes(COUNTED(SYSTEM L"\\ntdll.dll"), dll);
    root = check_path(NULL, NAME(ROOT), FILE_DIRECTORY_FILE, WINDOWS);
    dir = check_path(NULL, NAME(SYSTEM), FILE_DIRECTORY_FILE, system);
    drivers = check_path(NULL, NAME(SYSTEM L"\\drivers"), FILE_DIRECTORY_FILE,
                         redirected ? WOW L"\\drivers" : NATIVE L"\\drivers");
    close_handle(check_path(NULL, COUNTED(ROOT), FILE_DIRECTORY_FILE, WINDOWS));
    close_handle(check_path(NULL, NAME(ROOT L"\\"), FILE_DIRECTORY_FILE, WINDOWS));
    check_path(NULL, NAME(SYSTEM L"\\ntdll.dll"), FILE_NON_DIRECTORY_FILE, dll);
    check_path(NULL, COUNTED(L"\\sYsTeMrOoT\\System32\\NTDLL.DLL"), FILE_NON_DIRECTORY_FILE, dll);
    if (root) check_path(root, NAME(L"system32\\ntdll.dll"), FILE_NON_DIRECTORY_FILE, dll);
    if (dir) check_path(dir, COUNTED(L"ntdll.dll"), FILE_NON_DIRECTORY_FILE, dll);

    /* Wine installs its own MountMgr in the native tree, not necessarily in SysWOW64. */
    if (!redirected)
    {
        check_path(NULL, NAME(SYSTEM IMAGE), FILE_NON_DIRECTORY_FILE, NATIVE IMAGE);
        if (drivers) check_path(drivers, NAME(L"mountmgr.sys"), FILE_NON_DIRECTORY_FILE, NATIVE IMAGE);
    }
    close_handle(drivers);
    close_handle(dir);
    close_handle(root);

    open_path(NULL, NAME(ROOT L"Extra\\system32\\ntdll.dll"), FILE_NON_DIRECTORY_FILE, STATUS_OBJECT_PATH_NOT_FOUND);
    open_path(NULL, NAME(SYSTEM L"\\drivers\\OrchardMissing.sys"), FILE_NON_DIRECTORY_FILE, STATUS_OBJECT_NAME_NOT_FOUND);
    open_path(NULL, NAME(ROOT L"\\OrchardMissing\\ntdll.dll"), FILE_NON_DIRECTORY_FILE, STATUS_OBJECT_PATH_NOT_FOUND);
    open_path(NULL, NAME(SYSTEM L"\\ntdll.dll\0.bad"), FILE_NON_DIRECTORY_FILE, STATUS_OBJECT_NAME_INVALID);
    open_path(NULL, NAME(SYSTEM L"\\ntdll.dll"), FILE_DIRECTORY_FILE, STATUS_NOT_A_DIRECTORY);
    open_path(NULL, NAME(SYSTEM), FILE_NON_DIRECTORY_FILE, STATUS_FILE_IS_A_DIRECTORY);
    open_path(NULL, NAME(ROOT L"\\..\\windows\\system32\\ntdll.dll"), FILE_NON_DIRECTORY_FILE, STATUS_OBJECT_NAME_INVALID);
    open_path(NULL, NAME(ROOT L"\\system32/ntdll.dll"), FILE_NON_DIRECTORY_FILE, STATUS_OBJECT_NAME_INVALID);
    open_path(NULL, NAME(ROOT L"\\system32\\\\ntdll.dll"), FILE_NON_DIRECTORY_FILE, STATUS_OBJECT_NAME_INVALID);
}

static BOOL check_round(BOOL wow64)
{
    BY_HANDLE_FILE_INFORMATION a, b;
    HANDLE redirected, native;
    unsigned int i;
    void *old;

    for (i = 0; i < 2; ++i)
    {
        use_create = i;
        check_view(wow64);
        if (!wow64) continue;

        check_path(NULL, NAME(ROOT L"\\sysnative\\ntdll.dll"), FILE_NON_DIRECTORY_FILE,
                   WINDOWS L"\\sysnative\\ntdll.dll");
        /* A no-op redirection switch must not pass just because both paths agree. */
        redirected = open_path(NULL, NAME(SYSTEM L"\\ntdll.dll"), FILE_NON_DIRECTORY_FILE, STATUS_SUCCESS);
        if (!Wow64DisableWow64FsRedirection(&old))
        {
            printf("driver-system-root: disabling redirection failed: %lu\n", GetLastError());
            close_handle(redirected);
            return FALSE;
        }
        check_view(FALSE);
        native = open_path(NULL, NAME(SYSTEM L"\\ntdll.dll"), FILE_NON_DIRECTORY_FILE, STATUS_SUCCESS);
        if (native && redirected && (!GetFileInformationByHandle(native, &a) ||
                                     !GetFileInformationByHandle(redirected, &b) || same_file(&a, &b)))
        {
            puts("driver-system-root: expected distinct native and redirected ntdll.dll identities");
            ++failures;
        }
        close_handle(native);
        close_handle(redirected);
        if (!Wow64RevertWow64FsRedirection(old))
        {
            printf("driver-system-root: restoring redirection failed: %lu\n", GetLastError());
            return FALSE;
        }
        check_path(NULL, NAME(SYSTEM L"\\ntdll.dll"), FILE_NON_DIRECTORY_FILE, WOW L"\\ntdll.dll");
    }
    return !failures;
}

/* Keep the parent sharing check independent of the open handles in
 * system32. FileRepository is installed with the test prefix. */
static BOOL check_parent_sharing(BOOL wow64)
{
    const WCHAR *control = wow64 ? WINDOWS L"\\sysnative\\DriverStore\\FileRepository" :
                                   NATIVE L"\\DriverStore\\FileRepository";
    UNICODE_STRING name = NAME(NATIVE L"\\DriverStore");
    OBJECT_ATTRIBUTES attr;
    IO_STATUS_BLOCK io;
    NTSTATUS status;
    HANDLE parent;

    InitializeObjectAttributes(&attr, &name, OBJ_CASE_INSENSITIVE, NULL, NULL);
    status = NtOpenFile(&parent, FILE_LIST_DIRECTORY, &attr, &io, 0, FILE_DIRECTORY_FILE);
    if (status)
    {
        printf("driver-system-root: directory share control returned %#lx\n", status);
        return FALSE;
    }
    check_attributes(NAME(SYSTEM L"\\DriverStore\\FileRepository"), control);
    close_handle(check_path(NULL, NAME(SYSTEM L"\\DriverStore\\FileRepository"), FILE_DIRECTORY_FILE, control));
    /* An explicit open of the held directory must still conflict. */
    open_path(NULL, NAME(SYSTEM L"\\DriverStore"), FILE_DIRECTORY_FILE, STATUS_SHARING_VIOLATION);
    close_handle(parent);
    return !failures;
}

int main(void)
{
    DWORD before, after;
    BOOL wow64;
    unsigned int i;

    if (!IsWow64Process(GetCurrentProcess(), &wow64)) return 1;
    printf("driver-system-root: %u-bit WOW64=%d\n", (unsigned int)(8 * sizeof(void *)), wow64);
    if (sizeof(void *) == 4 && !wow64) return 1;
    wow64 = sizeof(void *) == 4 && wow64;

    /* Warm both entry points before measuring repeated successes and failures. */
    if (!check_round(wow64) || !check_parent_sharing(wow64)) return 1;
    if (!GetProcessHandleCount(GetCurrentProcess(), &before) || !before) return 1;
    for (i = 0; i < 4; ++i) if (!check_round(wow64)) return 1;
    if (!GetProcessHandleCount(GetCurrentProcess(), &after)) return 1;
    printf("driver-system-root: handles %lu -> %lu, %s\n", before, after, before == after ? "passed" : "failed");
    return before != after;
}

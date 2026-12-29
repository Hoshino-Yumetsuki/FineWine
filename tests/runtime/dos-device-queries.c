/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Run only in a disposable prefix, with FINEWINE_TEST_PRIVATE_PREFIX set
 * to its WINEPREFIX. Use Wine's winternl.h and link with -lntdll.
 */
#include <stdarg.h>
#include <windef.h>
#include <winbase.h>
#include <winternl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#define DOS_DIR L"\\DosDevices\\"
#define TARGET L"\\Device\\Null"
#define CAPACITY 65537
static WCHAR buffer[CAPACITY + 1];
static unsigned int failures;

static HANDLE create_link(const WCHAR *path)
{
    UNICODE_STRING name, target = RTL_CONSTANT_STRING(TARGET);
    OBJECT_ATTRIBUTES attr;
    NTSTATUS status;
    HANDLE handle;

    RtlInitUnicodeString(&name, path);
    /* Neither permanent nor open-if: never take over an existing name. */
    InitializeObjectAttributes(&attr, &name, OBJ_CASE_INSENSITIVE, NULL, NULL);
    status = NtCreateSymbolicLinkObject(&handle, GENERIC_READ, &attr, &target);
    if (!status) return handle;
    printf("dos-device-queries: create (%u bytes) failed: %#lx\n", name.Length, status);
    ++failures;
    return NULL;
}

static DWORD query(const WCHAR *name, DWORD size, DWORD expected_error)
{
    DWORD ret, error;

    memset(buffer, 0xcc, sizeof(buffer));
    SetLastError(0xdeadbeef);
    ret = QueryDosDeviceW(name, buffer, size);
    error = GetLastError();
    if (ret > size || buffer[size] != 0xcccc ||
        (expected_error ? ret || error != expected_error : !ret || buffer[ret] != 0xcccc))
    {
        printf("dos-device-queries: %s size %lu returned %lu, error %lu (expected %lu), guard %#x\n",
                name ? "named" : "list", size, ret, error, expected_error, buffer[size]);
        ++failures;
        return 0;
    }
    return ret;
}

static void check_target(const WCHAR *name, DWORD size)
{
    static const WCHAR expected[] = TARGET L"\0";
    DWORD ret = query(name, size, 0);

    if (ret && (ret != ARRAYSIZE(expected) || memcmp(buffer, expected, sizeof(expected))))
    {
        printf("dos-device-queries: wrong target or double null at size %lu (returned %lu)\n", size, ret);
        ++failures;
    }
}

static DWORD check_list(const WCHAR *short_name, const WCHAR *long_name, DWORD size)
{
    DWORD ret = query(NULL, size, 0);
    unsigned int short_hits = 0, long_hits = 0;
    const WCHAR *p;

    if (!ret) return 0;
    if (ret < 2 || buffer[ret - 2] || buffer[ret - 1])
    {
        printf("dos-device-queries: missing final double null (returned %lu)\n", ret);
        ++failures;
        return 0;
    }
    /* The two checked nulls bound the walk. Do not depend on directory order. */
    for (p = buffer; *p; p += wcslen(p) + 1)
    {
        if (!wcscmp(p, short_name)) ++short_hits;
        if (!wcscmp(p, long_name)) ++long_hits;
    }
    if (p != buffer + ret - 1 || short_hits != 1 || long_hits != 1)
    {
        printf("dos-device-queries: incomplete list (returned %lu, short %u, long %u)\n",
                ret, short_hits, long_hits);
        ++failures;
        return 0;
    }
    return ret;
}

static void close_link(HANDLE handle, const WCHAR *name)
{
    NTSTATUS status = NtClose(handle);

    if (status)
    {
        printf("dos-device-queries: close failed: %#lx\n", status);
        ++failures;
    }
    else query(name, 64, ERROR_FILE_NOT_FOUND);
}

int main(void)
{
    const char *prefix = getenv("WINEPREFIX"), *private_prefix = getenv("FINEWINE_TEST_PRIVATE_PREFIX");
    WCHAR short_path[96], long_path[1536];
    const WCHAR *short_name = short_path + ARRAYSIZE(DOS_DIR) - 1;
    const WCHAR *long_name = long_path + ARRAYSIZE(DOS_DIR) - 1;
    HANDLE short_link, long_link;
    DWORD count;
    size_t i;
    int len;

    if (!prefix || !*prefix || !private_prefix || strcmp(prefix, private_prefix))
    {
        fputs("dos-device-queries: set FINEWINE_TEST_PRIVATE_PREFIX to the disposable WINEPREFIX\n", stdout);
        return 2;
    }
    len = swprintf(short_path, ARRAYSIZE(short_path), DOS_DIR L"FineWineQuery-%08lx-%08lx",
                   GetCurrentProcessId(), GetTickCount());
    if (len <= 0 || (size_t)len >= ARRAYSIZE(short_path)) return 2;
    memcpy(long_path, short_path, len * sizeof(WCHAR));
    for (i = len; i < ARRAYSIZE(long_path) - 1; ++i) long_path[i] = L'x';
    long_path[i] = 0;

    if (!(short_link = create_link(short_path))) return 2;
    check_target(short_name, 64);
    check_target(short_name, ARRAYSIZE(TARGET) + 1);
    check_target(short_name, 32768);
    check_target(short_name, 32769);
    check_target(short_name, CAPACITY);
    query(short_name, 0, ERROR_INSUFFICIENT_BUFFER);
    query(short_name, ARRAYSIZE(TARGET), ERROR_INSUFFICIENT_BUFFER);

    if ((long_link = create_link(long_path)))
    {
        check_target(long_name, 64);
        query(NULL, 0, ERROR_INSUFFICIENT_BUFFER);
        query(NULL, 1, ERROR_INSUFFICIENT_BUFFER);
        if ((count = check_list(short_name, long_name, CAPACITY)))
        {
            check_list(short_name, long_name, count);
            query(NULL, count - 1, ERROR_INSUFFICIENT_BUFFER);
        }
        close_link(long_link, long_name);
    }
    close_link(short_link, short_name);
    if (failures) return 1;
    puts("dos-device-queries: named targets, long entries and buffer boundaries passed");
    return 0;
}

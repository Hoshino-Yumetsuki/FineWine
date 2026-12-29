/* Wine 12 SystemModuleInformation and SystemModuleInformationEx regression.
 * Run in a booted Wine prefix with its built-in WineBus service running.
 * Wine's old fixed list already included mountmgr.sys, which cannot prove
 * real reporting. Build with MinGW and -ladvapi32. The test is read-only.
 */
#define WIN32_LEAN_AND_MEAN
#define WIN32_NO_STATUS
#include <windows.h>
#undef WIN32_NO_STATUS
#include <ntstatus.h>
#include <winternl.h>
#include <winsvc.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MODULE_INFORMATION ((SYSTEM_INFORMATION_CLASS)11)
#define MODULE_INFORMATION_EX ((SYSTEM_INFORMATION_CLASS)77)
#define GUARD_SIZE 16

struct module
{
    PVOID section, mapped_base, image_base;
    ULONG image_size, flags;
    USHORT load_order, init_order, load_count, name_offset;
    char name[256];
};

struct module_list
{
    ULONG count;
    struct module modules[];
};

struct module_ex
{
    USHORT next_offset;
    struct module base;
    ULONG checksum, timestamp;
    PVOID default_base;
};

typedef NTSTATUS (WINAPI *query_system_info)(SYSTEM_INFORMATION_CLASS, void *, ULONG, ULONG *);

static BOOL winebus_running(void)
{
    SERVICE_STATUS status = {0};
    SC_HANDLE manager, service;
    ULONGLONG deadline;
    DWORD error;

    if (!(manager = OpenSCManagerA(NULL, NULL, SC_MANAGER_CONNECT)))
    {
        printf("driver-modules: OpenSCManager failed: %lu\n", GetLastError());
        return FALSE;
    }
    /* Boot may still be starting root PnP drivers. Observe only. */
    deadline = GetTickCount64() + 10000;
    do
    {
        if ((service = OpenServiceA(manager, "winebus", SERVICE_QUERY_STATUS)))
        {
            error = QueryServiceStatus(service, &status) ? ERROR_SUCCESS : GetLastError();
            CloseServiceHandle(service);
            if (error || status.dwServiceType != SERVICE_KERNEL_DRIVER || status.dwCurrentState == SERVICE_RUNNING)
                break;
        }
        else if ((error = GetLastError()) != ERROR_SERVICE_DOES_NOT_EXIST) break;
        Sleep(100);
    } while (GetTickCount64() < deadline);
    CloseServiceHandle(manager);

    if (error) printf("driver-modules: could not query WineBus service: %lu\n", error);
    else if (status.dwServiceType == SERVICE_KERNEL_DRIVER && status.dwCurrentState == SERVICE_RUNNING) return TRUE;
    else printf("driver-modules: need a running WineBus kernel service (type %#lx, state %lu)\n",
                status.dwServiceType, status.dwCurrentState);
    return FALSE;
}

static ULONG winebus_image_size(void)
{
    char windows[MAX_PATH], path[MAX_PATH];
    struct pe_header
    {
        DWORD signature;
        IMAGE_FILE_HEADER file;
        IMAGE_OPTIONAL_HEADER32 optional;
    } pe;
    IMAGE_DOS_HEADER dos;
    LARGE_INTEGER offset;
    HANDLE file;
    DWORD bytes, size = 0;
    BOOL wow64;
    UINT len;
    int path_len;
    /* SizeOfImage is at the same offset in PE32 and PE32+. */
    const DWORD optional_size = offsetof(IMAGE_OPTIONAL_HEADER32, SizeOfImage) + sizeof(DWORD);
    const DWORD header_size = offsetof(struct pe_header, optional) + optional_size;

    if (!IsWow64Process(GetCurrentProcess(), &wow64)) return 0;
    len = GetWindowsDirectoryA(windows, sizeof(windows));
    if (!len || len >= sizeof(windows)) return 0;
    path_len = snprintf(path, sizeof(path), "%s\\%s\\drivers\\winebus.sys",
                        windows, wow64 ? "sysnative" : "system32");
    if (path_len < 0 || (size_t)path_len >= sizeof(path)) return 0;
    file = CreateFileA(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_DELETE, NULL,
                       OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (file == INVALID_HANDLE_VALUE) return 0;
    if (ReadFile(file, &dos, sizeof(dos), &bytes, NULL) && bytes == sizeof(dos) &&
        dos.e_magic == IMAGE_DOS_SIGNATURE && dos.e_lfanew >= (LONG)sizeof(dos))
    {
        offset.QuadPart = dos.e_lfanew;
        if (SetFilePointerEx(file, offset, NULL, FILE_BEGIN) &&
            ReadFile(file, &pe, header_size, &bytes, NULL) && bytes == header_size &&
            pe.signature == IMAGE_NT_SIGNATURE && pe.file.SizeOfOptionalHeader >= optional_size &&
            (pe.optional.Magic == IMAGE_NT_OPTIONAL_HDR32_MAGIC || pe.optional.Magic == IMAGE_NT_OPTIONAL_HDR64_MAGIC))
            size = pe.optional.SizeOfImage;
    }
    CloseHandle(file);
    return size;
}

static BOOL valid_length(ULONG length, ULONG overhead, ULONG stride)
{
    return length >= overhead + 2 * stride && length <= 16 * 1024 * 1024 &&
           (length - overhead) % stride == 0;
}

static BOOL guard_intact(const BYTE *end)
{
    for (unsigned int i = 0; i < GUARD_SIZE; i++)
        if (end[i] != 0xcc) return FALSE;
    return TRUE;
}

/* The caller has checked the returned length against both the entry size and
 * the allocation. The last two bytes of the extended list are not an entry. */
static BOOL check_modules(const BYTE *buffer, ULONG count, BOOL extended, ULONG expected,
                          const char *fixture, unsigned int refs)
{
    const struct module_list *list = (const void *)buffer;
    const unsigned int info_class = extended ? MODULE_INFORMATION_EX : MODULE_INFORMATION;
    BOOL kernel = FALSE, hal = FALSE, winebus = FALSE, found = FALSE;
    const BYTE *pos = buffer;
    USHORT next;

    if (!extended && list->count != count)
    {
        printf("driver-modules: class %u count %lu does not match length (%lu entries)\n",
               info_class, list->count, count);
        return FALSE;
    }
    for (ULONG i = 0; i < count; i++)
    {
        const struct module *module;
        const char *end, *slash;

        if (extended)
        {
            const struct module_ex *ex = (const void *)pos;
            if (ex->next_offset != sizeof(*ex))
            {
                printf("driver-modules: class %u invalid NextOffset %u at entry %lu\n", info_class, ex->next_offset, i);
                return FALSE;
            }
            module = &ex->base;
            pos += ex->next_offset;
        }
        else module = &list->modules[i];

        end = memchr(module->name, 0, sizeof(module->name));
        if (!end || module->name_offset >= end - module->name || !module->image_size || !module->load_count)
        {
            printf("driver-modules: class %u invalid name, offset, image size or load count at entry %lu\n", info_class, i);
            return FALSE;
        }
        slash = strrchr(module->name, '\\');
        if (module->name + module->name_offset != (slash ? slash + 1 : module->name))
        {
            printf("driver-modules: class %u bad basename offset for %s\n", info_class, module->name);
            return FALSE;
        }
        if (module->load_order != i)
        {
            printf("driver-modules: class %u load index %u at entry %lu\n", info_class, module->load_order, i);
            return FALSE;
        }
        if (fixture && !_stricmp(module->name + module->name_offset, fixture + 1))
        {
            if (refs && (found || module->load_count != refs))
            {
                printf("driver-modules: class %u expected one %s mapping with %u references, got %u (duplicate=%d)\n",
                       info_class, fixture + 1, refs, module->load_count, found);
                return FALSE;
            }
            /* Wine's WoW64 conversion clears ImageBaseAddress in both layouts.
             * A native caller must see the i386 base without the window offset. */
#ifdef _WIN64
            if (!_stricmp(fixture + 1, "OrchardI386.sys") &&
                (!module->image_base || (ULONG_PTR)module->image_base > MAXDWORD))
#else
            if (module->image_base)
#endif
            {
                printf("driver-modules: class %u unexpected image base %p for %s\n",
                       info_class, module->image_base, fixture + 1);
                return FALSE;
            }
            found = TRUE;
        }
        if (!_stricmp(module->name, "\\SystemRoot\\system32\\ntoskrnl.exe")) kernel = TRUE;
        if (!_stricmp(module->name, "\\SystemRoot\\system32\\hal.dll")) hal = TRUE;
        if (!_stricmp(module->name, "\\SystemRoot\\system32\\drivers\\winebus.sys"))
        {
            if (module->image_size != expected)
            {
                printf("driver-modules: class %u winebus.sys ImageSize %#lx, expected %#lx\n",
                       info_class, module->image_size, expected);
                return FALSE;
            }
            winebus = TRUE;
        }
    }
    if (extended)
    {
        memcpy(&next, pos, sizeof(next));
        if (next)
        {
            printf("driver-modules: class %u missing terminating zero USHORT\n", info_class);
            return FALSE;
        }
    }
    if (!kernel || !hal)
        printf("driver-modules: class %u missing baseline entries (ntoskrnl=%d, hal=%d)\n", info_class, kernel, hal);
    else if (!winebus)
        printf("driver-modules: class %u WineBus is running but winebus.sys is absent from %lu entries\n", info_class, count);
    if (fixture && found != (fixture[0] == '+'))
    {
        printf("driver-modules: class %u expected %s to be %s\n", info_class, fixture + 1,
               found ? "absent" : "present");
        return FALSE;
    }
    return kernel && hal && winebus;
}

static BOOL test_query(query_system_info query, SYSTEM_INFORMATION_CLASS info_class, ULONG expected,
                       const char *fixture, unsigned int refs)
{
    const BOOL extended = info_class == MODULE_INFORMATION_EX;
    const ULONG overhead = extended ? sizeof(USHORT) : offsetof(struct module_list, modules);
    const ULONG stride = extended ? sizeof(struct module_ex) : sizeof(struct module);
    const ULONG short_size = overhead + stride;
    ULONG capacity = 0, length = 0;
    BYTE *buffer;
    NTSTATUS status;
    BOOL ok;

    status = query(info_class, NULL, 0, &capacity);
    if (status != STATUS_INFO_LENGTH_MISMATCH || !valid_length(capacity, overhead, stride))
    {
        printf("driver-modules: class %u size probe returned %#lx, %lu bytes\n", (unsigned int)info_class, (ULONG)status, capacity);
        return FALSE;
    }
    /* The list may grow while drivers load. Retry with the larger size. */
    for (unsigned int attempt = 0; attempt < 4; attempt++)
    {
        if (!(buffer = malloc(capacity + GUARD_SIZE)))
        {
            printf("driver-modules: could not allocate %lu bytes\n", capacity);
            return FALSE;
        }
        if (!attempt)
        {
            memset(buffer, 0xcc, short_size + GUARD_SIZE);
            status = query(info_class, buffer, short_size, &length);
            if (status != STATUS_INFO_LENGTH_MISMATCH || !valid_length(length, overhead, stride) ||
                !guard_intact(buffer + short_size))
            {
                printf("driver-modules: class %u short query returned %#lx, %lu bytes, guard intact=%d\n",
                       (unsigned int)info_class, (ULONG)status, length, guard_intact(buffer + short_size));
                free(buffer);
                return FALSE;
            }
        }
        length = 0;
        memset(buffer, 0xcc, capacity + GUARD_SIZE);
        status = query(info_class, buffer, capacity, &length);
        if (!guard_intact(buffer + capacity) || !valid_length(length, overhead, stride) ||
            (status ? status != STATUS_INFO_LENGTH_MISMATCH || length <= capacity : length > capacity))
        {
            printf("driver-modules: class %u list query (%lu bytes) returned %#lx, %lu bytes, guard intact=%d\n",
                   (unsigned int)info_class, capacity, (ULONG)status, length, guard_intact(buffer + capacity));
            free(buffer);
            return FALSE;
        }
        if (!status)
        {
            ok = check_modules(buffer, (length - overhead) / stride, extended, expected, fixture, refs);
            free(buffer);
            return ok;
        }
        free(buffer);
        capacity = length;
    }
    printf("driver-modules: class %u module list kept growing\n", (unsigned int)info_class);
    return FALSE;
}

int main(int argc, char **argv)
{
    query_system_info query = (void *)GetProcAddress(GetModuleHandleA("ntdll.dll"), "NtQuerySystemInformation");
    const char *fixture = argc > 1 ? argv[1] : NULL;
    ULONG expected;
    char *end = NULL;
    unsigned long refs = argc == 3 ? strtoul(argv[2], &end, 10) : 0;
    BOOL ok;

    if (argc > 3 || (fixture && ((*fixture != '+' && *fixture != '-') || !fixture[1])) ||
        (argc == 3 && (*fixture != '+' || *end || !refs || refs > 0xffff)))
    {
        fprintf(stderr, "Usage: driver-modules.exe [+loaded.sys [references]|-unloaded.sys]\n");
        return 2;
    }

    if (!query)
    {
        printf("driver-modules: NtQuerySystemInformation is unavailable\n");
        return 1;
    }
    if (!winebus_running()) return 1;
    if (!(expected = winebus_image_size()))
    {
        printf("driver-modules: could not read SizeOfImage from the native winebus.sys\n");
        return 1;
    }
    ok = test_query(query, MODULE_INFORMATION, expected, fixture, refs);
    if (!test_query(query, MODULE_INFORMATION_EX, expected, fixture, refs)) ok = FALSE;
    if (!ok) return 1;
    printf("driver-modules: ok (classes 11 and 77, winebus.sys ImageSize %#lx)\n", expected);
    return 0;
}

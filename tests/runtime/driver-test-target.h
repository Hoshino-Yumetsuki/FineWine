/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Only for the notification fixtures. Include after the driver or controller headers.
 * The opt-in selects a test target, never a substitute for the compiler's architecture.
 */
#ifndef FINEWINE_DRIVER_TEST_TARGET_H
#define FINEWINE_DRIVER_TEST_TARGET_H

#if defined(__arm64ec__) || defined(_M_ARM64EC) || defined(_ARM64EC_) || defined(__arm64x__) || defined(_M_ARM64X)
#error Hybrid targets are not supported by these tests
#elif defined(FINEWINE_FEX_X64_TEST)
#if FINEWINE_FEX_X64_TEST != 1 || !defined(_WIN64) || !defined(__x86_64__) || defined(__aarch64__) || defined(_M_ARM64)
#error FINEWINE_FEX_X64_TEST requires an AMD64 Windows target
#endif
#define DRIVER_TEST_MACHINE IMAGE_FILE_MACHINE_AMD64
#else
#if (!defined(__aarch64__) && !defined(_M_ARM64)) || defined(__x86_64__) || defined(_M_X64)
#error Use native ARM64 FineWine or explicitly build the AMD64 Wine fixtures
#endif
#define DRIVER_TEST_MACHINE IMAGE_FILE_MACHINE_ARM64
#endif
_Static_assert(sizeof(void *) == 8, "These fixtures require a 64-bit target");

#if !defined(DRIVER_NOTIFY_LIFECYCLE_KERNEL) && !defined(DRIVER_IMAGE_NOTIFY_KERNEL) && !defined(DRIVER_NOTIFY_REENTRY_DRIVER)
#include <psapi.h>
#include <stddef.h>

/* A SEC_IMAGE_NO_EXECUTE view may expose only the headers in the first region. */
static inline const IMAGE_NT_HEADERS64 *driver_test_headers(const void *base, SIZE_T available)
{
    const IMAGE_DOS_HEADER *dos = base;
    const IMAGE_NT_HEADERS64 *nt;

    if (available < sizeof(*dos) + sizeof(*nt) || dos->e_magic != IMAGE_DOS_SIGNATURE ||
        dos->e_lfanew < (LONG)sizeof(*dos) || (DWORD)dos->e_lfanew > available - sizeof(*nt)) return NULL;
    nt = (const void *)((const BYTE *)base + dos->e_lfanew);
    if (nt->Signature != IMAGE_NT_SIGNATURE || nt->FileHeader.Machine != DRIVER_TEST_MACHINE ||
        nt->OptionalHeader.Magic != IMAGE_NT_OPTIONAL_HDR64_MAGIC) return NULL;
    return nt;
}

static inline BOOL driver_test_module(HMODULE module, MODULEINFO *info)
{
    const IMAGE_NT_HEADERS64 *nt;

    if (!module || !GetModuleInformation(GetCurrentProcess(), module, info, sizeof(*info)) ||
        info->lpBaseOfDll != module) return FALSE;
    nt = driver_test_headers(module, info->SizeOfImage);
    if (!nt || nt->OptionalHeader.SizeOfImage != info->SizeOfImage) return FALSE;
#ifdef FINEWINE_FEX_X64_TEST
    /* An AMD64 header alone can be the x64 view of a hybrid. These builds
     * need neither CHPE nor dynamic relocations; reject ambiguous images. */
    const IMAGE_DATA_DIRECTORY *dir = &nt->OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_LOAD_CONFIG];
    IMAGE_LOAD_CONFIG_DIRECTORY64 cfg;
    SIZE_T read, length = offsetof(IMAGE_LOAD_CONFIG_DIRECTORY64, DynamicValueRelocTableSection)
                          + sizeof(cfg.DynamicValueRelocTableSection);

    if (nt->FileHeader.SizeOfOptionalHeader < sizeof(nt->OptionalHeader) ||
        nt->OptionalHeader.NumberOfRvaAndSizes <= IMAGE_DIRECTORY_ENTRY_LOAD_CONFIG ||
        nt->OptionalHeader.NumberOfRvaAndSizes > IMAGE_NUMBEROF_DIRECTORY_ENTRIES) return FALSE;
    if (!dir->VirtualAddress && !dir->Size) return TRUE;
    if (!dir->VirtualAddress || dir->VirtualAddress >= info->SizeOfImage || dir->Size < length ||
        dir->Size > info->SizeOfImage - dir->VirtualAddress ||
        !ReadProcessMemory(GetCurrentProcess(), (const BYTE *)module + dir->VirtualAddress, &cfg, length, &read) ||
        read != length || cfg.Size != dir->Size || cfg.CHPEMetadataPointer || cfg.DynamicValueRelocTable ||
        cfg.DynamicValueRelocTableOffset || cfg.DynamicValueRelocTableSection) return FALSE;
#endif
    return TRUE;
}

static BOOL driver_test_runtime(void)
{
    HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
#ifdef FINEWINE_FEX_X64_TEST
    HMODULE kernel = GetModuleHandleW(L"kernel32.dll");
    const char *(__cdecl *get_version)(void);
    BOOL (WINAPI *machine)(HANDLE, PROCESS_INFORMATION_CLASS, void *, DWORD);
    BOOL (WINAPI *wow)(HANDLE, USHORT *, USHORT *);
    PROCESS_MACHINE_INFORMATION mi = {0};
    USHORT guest = 0, native = 0;
    MODULEINFO info;
    const char *version;

    if (!driver_test_module(GetModuleHandleW(NULL), &info) || !driver_test_module(ntdll, &info) ||
        !driver_test_module(kernel, &info) || !driver_test_module(GetModuleHandleW(L"kernelbase.dll"), &info))
        return FALSE;
    get_version = (void *)GetProcAddress(ntdll, "wine_get_version");
    if (!get_version || !(version = get_version()) || strncmp(version, "12.", 3) ||
        version[3] < '0' || version[3] > '9') return FALSE;

    machine = (void *)GetProcAddress(kernel, "GetProcessInformation");
    if (!machine || !machine(GetCurrentProcess(), ProcessMachineTypeInfo, &mi, sizeof(mi)) ||
        mi.ProcessMachine != IMAGE_FILE_MACHINE_AMD64 ||
        (mi.MachineAttributes & (UserEnabled | KernelEnabled | Wow64Container)) != (UserEnabled | KernelEnabled)) return FALSE;
    wow = (void *)GetProcAddress(kernel, "IsWow64Process2");
    return wow && wow(GetCurrentProcess(), &guest, &native) &&
           guest == IMAGE_FILE_MACHINE_UNKNOWN && native == IMAGE_FILE_MACHINE_AMD64;
#else
    /* Original ARM64 test: require the FineWine marker, never call it. */
    return ntdll && GetProcAddress(ntdll, "__finewine_get_version");
#endif
}

static BOOL driver_test_disabled(const char *name)
{
    const char *value = getenv(name);
    return value && !strcmp(value, "0");
}

static BOOL driver_test_private_prefix(const WCHAR *controller)
{
    const WCHAR *prefix = _wgetenv(L"WINEPREFIX"), *expected = _wgetenv(L"FINEWINE_TEST_PRIVATE_PREFIX");
    const WCHAR *config = _wgetenv(L"WINECONFIGDIR");
    WCHAR image[MAX_PATH];
    DWORD len;

    if (!driver_test_runtime() || !prefix || *prefix != '/' || !prefix[1] || !expected ||
        wcscmp(prefix, expected) || GetLogicalDrives() != (1u << 2) ||
        !driver_test_disabled("FINEWINE_DOCK_NAMES") || !driver_test_disabled("FINEWINE_GAME_PRESENCE") ||
        !driver_test_disabled("FINEWINE_BUNDLE_ICONS")) return FALSE;
    /* In a C:-only prefix the configuration directory itself has no DOS
     * mapping. Match the runtime's NT name, not just two caller variables. */
    if (!config || wcsncmp(config, L"\\??\\unix", 8)) return FALSE;
    config += 8;
    for (; *prefix; ++prefix, ++config)
        if (*config != (*prefix == '/' ? '\\' : *prefix)) return FALSE;
    if (*config) return FALSE;
    len = GetModuleFileNameW(NULL, image, ARRAYSIZE(image));
    return len && len < ARRAYSIZE(image) && !lstrcmpiW(image, controller);
}

static BOOL driver_test_file(const WCHAR *path)
{
    DWORD attr = GetFileAttributesW(path);
    return attr != INVALID_FILE_ATTRIBUTES && !(attr & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT));
}
#endif /* controller */
#endif /* FINEWINE_DRIVER_TEST_TARGET_H */

/* SPDX-License-Identifier: LGPL-2.1-or-later
 * AMD64 console probe. Run --services only in an isolated test prefix.
 * Inspect the loader's live images, never a second mapping of the files.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <tlhelp32.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>
#include <wchar.h>

#if (!defined(__x86_64__) && !defined(_M_X64)) || defined(__arm64ec__) || defined(_M_ARM64EC)
#error Build this probe for AMD64
#endif

enum { WRONG_MACHINE = 1, HYBRID = 2, UNVERIFIED = 4, ABSENT = 8, CHILD_DONE = 0x100 };

static int error(const WCHAR *who, const char *what)
{
    printf("%ls: %s unavailable (error %lu)\n", who, what, GetLastError());
    return UNVERIFIED;
}

static int machine(const WCHAR *who, HANDLE process)
{
    HMODULE kernel = GetModuleHandleW(L"kernel32.dll");
    BOOL (WINAPI *info)(HANDLE, PROCESS_INFORMATION_CLASS, void *, DWORD);
    BOOL (WINAPI *wow)(HANDLE, USHORT *, USHORT *);
    PROCESS_MACHINE_INFORMATION mi = {0};
    USHORT guest = 0, native = 0;
    int result = 0;

    info = (void *)GetProcAddress(kernel, "GetProcessInformation");
    if (!info || !info(process, ProcessMachineTypeInfo, &mi, sizeof(mi)))
        result |= error(who, "GetProcessInformation(ProcessMachineTypeInfo)");
    else
    {
        printf("%ls: ProcessMachineTypeInfo=0x%04x attributes=0x%x\n", who, mi.ProcessMachine, mi.MachineAttributes);
        if (mi.ProcessMachine != IMAGE_FILE_MACHINE_AMD64 ||
            (mi.MachineAttributes & (UserEnabled | KernelEnabled | Wow64Container)) != (UserEnabled | KernelEnabled))
            result |= WRONG_MACHINE;
    }
    wow = (void *)GetProcAddress(kernel, "IsWow64Process2");
    if (!wow || !wow(process, &guest, &native)) result |= error(who, "IsWow64Process2");
    else
    {
        printf("%ls: IsWow64Process2 process=0x%04x native=0x%04x\n", who, guest, native);
        if (guest != IMAGE_FILE_MACHINE_UNKNOWN || native != IMAGE_FILE_MACHINE_AMD64) result |= WRONG_MACHINE;
    }
    return result;
}

struct image
{
    HANDLE process;
    BYTE *base;
    DWORD size;
};

static BOOL read_image(const struct image *image, SIZE_T rva, void *out, SIZE_T size)
{
    SIZE_T read;
    return rva <= image->size && size <= image->size - rva &&
           ReadProcessMemory(image->process, image->base + rva, out, size, &read) && read == size;
}

/* ARM64X dynamic relocations (symbol 6) may survive a change of PE view.
 * A dynamic relocation table alone is not evidence of ARM64X. */
static int relocations(const struct image *image, const IMAGE_NT_HEADERS64 *nt, SIZE_T sections,
                       const IMAGE_LOAD_CONFIG_DIRECTORY64 *cfg)
{
    struct { DWORD version, size; } table;
    SIZE_T pos, end = image->size;
    WORD index = cfg->DynamicValueRelocTableSection;

    if (index)
    {
        IMAGE_SECTION_HEADER s;
        if (index > nt->FileHeader.NumberOfSections ||
            !read_image(image, sections + (index - 1) * sizeof(s), &s, sizeof(s))) return UNVERIFIED;
        pos = (SIZE_T)s.VirtualAddress + cfg->DynamicValueRelocTableOffset;
        end = (SIZE_T)s.VirtualAddress + s.Misc.VirtualSize;
    }
    else if (cfg->DynamicValueRelocTable) pos = cfg->DynamicValueRelocTable - (ULONG_PTR)image->base;
    else return cfg->DynamicValueRelocTableOffset ? UNVERIFIED : 0;

    if (!read_image(image, pos, &table, sizeof(table)) || (table.version != 1 && table.version != 2))
        return UNVERIFIED;
    pos += sizeof(table);
    if (pos + table.size > end || pos + table.size > image->size) return UNVERIFIED;
    end = pos + table.size;
    while (pos < end)
    {
        /* Packed v1: symbol64, size. v2: header size, size, symbol64, group, flags. */
        DWORD entry[6], header = table.version == 1 ? 12 : 24;
        unsigned symbol = table.version == 1 ? 0 : 2;
        SIZE_T next;
        if (end - pos < header || !read_image(image, pos, entry, header)) return UNVERIFIED;
        if (table.version == 2 && entry[0] < header) return UNVERIFIED;
        next = table.version == 1 ? pos + header + entry[2] : pos + entry[0] + entry[1];
        if (next > end) return UNVERIFIED;
        if (entry[symbol] == 6 && !entry[symbol + 1]) return HYBRID;
        pos = next;
    }
    return 0;
}

static int metadata(const struct image *image, const IMAGE_NT_HEADERS64 *nt, SIZE_T sections, BOOL *chpe)
{
    IMAGE_DATA_DIRECTORY dir = nt->OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_LOAD_CONFIG];
    IMAGE_LOAD_CONFIG_DIRECTORY64 cfg = {0};
    const SIZE_T offset = offsetof(IMAGE_LOAD_CONFIG_DIRECTORY64, CHPEMetadataPointer);

    if (!dir.VirtualAddress && !dir.Size) return 0;
    if (!dir.VirtualAddress || dir.Size < sizeof(cfg.Size) || dir.VirtualAddress > image->size ||
        dir.Size > image->size - dir.VirtualAddress ||
        !read_image(image, dir.VirtualAddress, &cfg, min(dir.Size, sizeof(cfg))) ||
        cfg.Size < sizeof(cfg.Size) || cfg.Size > dir.Size) return UNVERIFIED;
    if (dir.Size <= offsetof(IMAGE_LOAD_CONFIG_DIRECTORY64, DynamicValueRelocTable)) return 0;
    if (cfg.Size < offset || (dir.Size > offset && cfg.Size < offset + sizeof(cfg.CHPEMetadataPointer)))
        return UNVERIFIED;
    /* Never dereference or print the metadata VA. Its presence rules out pure x64. */
    *chpe = cfg.CHPEMetadataPointer != 0;
    if (*chpe) return HYBRID;
    if (dir.Size > offsetof(IMAGE_LOAD_CONFIG_DIRECTORY64, DynamicValueRelocTableOffset) &&
        cfg.Size < offsetof(IMAGE_LOAD_CONFIG_DIRECTORY64, Reserved2)) return UNVERIFIED;
    return relocations(image, nt, sections, &cfg);
}

static int check_image(const WCHAR *who, const WCHAR *name, HANDLE process, const MODULEENTRY32W *module)
{
    struct image image = {process, module->modBaseAddr, module->modBaseSize};
    IMAGE_DOS_HEADER dos;
    IMAGE_NT_HEADERS64 nt;
    MEMORY_BASIC_INFORMATION mem;
    BOOL chpe = FALSE;
    SIZE_T sections;
    int result = UNVERIFIED;

    if (!VirtualQueryEx(process, image.base, &mem, sizeof(mem)) || mem.Type != MEM_IMAGE ||
        mem.AllocationBase != image.base || !read_image(&image, 0, &dos, sizeof(dos)) ||
        dos.e_magic != IMAGE_DOS_SIGNATURE || dos.e_lfanew < (LONG)sizeof(dos) ||
        !read_image(&image, dos.e_lfanew, &nt, sizeof(nt)) || nt.Signature != IMAGE_NT_SIGNATURE)
    {
        printf("%ls: %ls invalid or unreadable mapped PE\n", who, name);
        return UNVERIFIED;
    }
    sections = dos.e_lfanew + offsetof(IMAGE_NT_HEADERS64, OptionalHeader) + nt.FileHeader.SizeOfOptionalHeader;
    if (nt.FileHeader.SizeOfOptionalHeader >= sizeof(nt.OptionalHeader) &&
        nt.OptionalHeader.Magic == IMAGE_NT_OPTIONAL_HDR64_MAGIC &&
        nt.OptionalHeader.NumberOfRvaAndSizes > IMAGE_DIRECTORY_ENTRY_LOAD_CONFIG &&
        nt.OptionalHeader.NumberOfRvaAndSizes <= IMAGE_NUMBEROF_DIRECTORY_ENTRIES &&
        sections + nt.FileHeader.NumberOfSections * sizeof(IMAGE_SECTION_HEADER) <= nt.OptionalHeader.SizeOfHeaders &&
        nt.OptionalHeader.SizeOfHeaders <= nt.OptionalHeader.SizeOfImage && nt.OptionalHeader.SizeOfImage <= image.size)
    {
        image.size = nt.OptionalHeader.SizeOfImage;
        result = metadata(&image, &nt, sections, &chpe);
    }
    printf("%ls: %ls machine=0x%04x hybrid=%s\n", who, name, nt.FileHeader.Machine,
           chpe ? "CHPE" : result == HYBRID ? "ARM64X" : result == UNVERIFIED ? "unknown" : "no");
    if (nt.FileHeader.Machine != IMAGE_FILE_MACHINE_AMD64) result |= WRONG_MACHINE;
    return result;
}

static int inspect(const WCHAR *who, HANDLE process, DWORD pid, const WCHAR *exe)
{
    static const WCHAR *const images[] = {L"exe", L"ntdll.dll", L"kernel32.dll", L"kernelbase.dll"};
    MODULEENTRY32W module = {.dwSize = sizeof(module)};
    int result = machine(who, process);
    HANDLE snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPMODULE, pid);
    BOOL seen[ARRAYSIZE(images)] = {0}, more;
    unsigned i;

    if (snapshot == INVALID_HANDLE_VALUE) return result | error(who, "module snapshot");
    for (more = Module32FirstW(snapshot, &module); more; more = Module32NextW(snapshot, &module))
    {
        BOOL main_image = exe ? !_wcsicmp(exe, module.szExePath) : module.hModule == GetModuleHandleW(NULL);
        for (i = 0; i < ARRAYSIZE(images); ++i)
        {
            if (i ? _wcsicmp(module.szModule, images[i]) : !main_image) continue;
            result |= check_image(who, images[i], process, &module);
            seen[i] = TRUE;
        }
    }
    if (GetLastError() != ERROR_NO_MORE_FILES) result |= error(who, "module enumeration");
    CloseHandle(snapshot);
    for (i = 0; i < ARRAYSIZE(images); ++i)
        if (!seen[i])
        {
            printf("%ls: %ls not mapped\n", who, images[i]);
            result |= UNVERIFIED;
        }
    return result;
}

static BOOL user(HANDLE process, SE_TOKEN_USER *owner)
{
    HANDLE token;
    DWORD size;
    BOOL ok;
    if (!OpenProcessToken(process, TOKEN_QUERY, &token)) return FALSE;
    ok = GetTokenInformation(token, TokenUser, owner, sizeof(*owner), &size);
    CloseHandle(token);
    return ok;
}

static int host(const WCHAR *who, DWORD pid, DWORD session, PSID owner, const WCHAR *system)
{
    WCHAR path[MAX_PATH], expected[MAX_PATH];
    DWORD id, code, length = ARRAYSIZE(path);
    SE_TOKEN_USER target;
    HANDLE query, process;
    int result;

    if (!ProcessIdToSessionId(pid, &id)) return error(who, "ProcessIdToSessionId");
    if (id != session) return ABSENT;
    /* Only request image access after matching the owner and exact system path. */
    query = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!query) return error(who, "OpenProcess(query)");
    if (!user(query, &target) || !QueryFullProcessImageNameW(query, 0, path, &length))
        result = error(who, "host identity");
    else if (swprintf(expected, ARRAYSIZE(expected), L"%ls\\%ls", system, who) < 0)
        result = error(who, "system image name");
    else if (!EqualSid(owner, target.User.Sid) || _wcsicmp(path, expected)) result = ABSENT;
    else if (!(process = OpenProcess(PROCESS_QUERY_INFORMATION | PROCESS_VM_READ, FALSE, pid)))
        result = error(who, "OpenProcess(read)");
    else
    {
        if (!GetExitCodeProcess(query, &code)) result = error(who, "GetExitCodeProcess");
        else if (code == STILL_ACTIVE) result = inspect(who, process, pid, path);
        else
        {
            printf("%ls: exited before inspection\n", who);
            result = UNVERIFIED;
        }
        CloseHandle(process);
    }
    CloseHandle(query);
    return result;
}

static int services(void)
{
    static const WCHAR *const names[] = {L"services.exe", L"winedevice.exe"};
    PROCESSENTRY32W entry = {.dwSize = sizeof(entry)};
    SE_TOKEN_USER owner;
    DWORD session, len;
    WCHAR system[MAX_PATH];
    BOOL seen[ARRAYSIZE(names)] = {0}, more;
    HANDLE snapshot;
    int result = 0;
    unsigned i;

    len = GetSystemDirectoryW(system, ARRAYSIZE(system));
    if (!len || len >= ARRAYSIZE(system) || !user(GetCurrentProcess(), &owner) ||
        !ProcessIdToSessionId(GetCurrentProcessId(), &session)) return error(L"services", "scope");
    snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snapshot == INVALID_HANDLE_VALUE) return error(L"services", "process snapshot");
    for (more = Process32FirstW(snapshot, &entry); more; more = Process32NextW(snapshot, &entry))
    {
        for (i = 0; i < ARRAYSIZE(names); ++i)
        {
            int status;
            if (_wcsicmp(entry.szExeFile, names[i])) continue;
            status = host(names[i], entry.th32ProcessID, session, owner.User.Sid, system);
            if (status == ABSENT) continue;
            seen[i] = TRUE;
            result |= status;
        }
    }
    if (GetLastError() != ERROR_NO_MORE_FILES) result |= error(L"services", "process enumeration");
    else for (i = 0; i < ARRAYSIZE(names); ++i)
        if (!seen[i])
        {
            printf("%ls: absent in scope\n", names[i]);
            result |= ABSENT;
        }
    CloseHandle(snapshot);
    return result;
}

static int child(void)
{
    STARTUPINFOW si = {.cb = sizeof(si)};
    PROCESS_INFORMATION pi;
    WCHAR path[32768], cmd[] = L"fex-x64-guest.exe --child";
    DWORD code, len = GetModuleFileNameW(NULL, path, ARRAYSIZE(path));
    if (!len || len >= ARRAYSIZE(path)) return error(L"child", "GetModuleFileNameW");
    fflush(stdout);
    if (!CreateProcessW(path, cmd, NULL, NULL, FALSE, 0, NULL, NULL, &si, &pi))
        return error(L"child", "CreateProcessW");
    CloseHandle(pi.hThread);
    if (WaitForSingleObject(pi.hProcess, 15000) != WAIT_OBJECT_0 ||
        !GetExitCodeProcess(pi.hProcess, &code) || (code & ~(WRONG_MACHINE | HYBRID | UNVERIFIED)) != CHILD_DONE)
    {
        puts("child: timeout or abnormal exit");
        code = UNVERIFIED;
    }
    else code &= ~CHILD_DONE;
    CloseHandle(pi.hProcess);
    printf("child: result=%lu\n", code);
    return code;
}

int main(int argc, char **argv)
{
    BOOL worker = argc == 2 && !strcmp(argv[1], "--child");
    const WCHAR *who = worker ? L"child" : L"self";
    SYSTEM_INFO native, system;
    int result;

    if (argc != 1 && !worker && !(argc == 2 && !strcmp(argv[1], "--services")))
    {
        puts("usage: fex-x64-guest.exe [--services]");
        return 64;
    }
    GetNativeSystemInfo(&native);
    GetSystemInfo(&system);
    printf("%ls: GetNativeSystemInfo=%u GetSystemInfo=%u\n", who, native.wProcessorArchitecture,
           system.wProcessorArchitecture);
    result = inspect(who, GetCurrentProcess(), 0, NULL);
    if (native.wProcessorArchitecture != PROCESSOR_ARCHITECTURE_AMD64 ||
        system.wProcessorArchitecture != PROCESSOR_ARCHITECTURE_AMD64) result |= WRONG_MACHINE;
    if (worker) return CHILD_DONE | result;
    result |= child();
    if (argc == 2) result |= services();
    printf("fex-x64-guest: %s result=%d\n", !result ? "PASS" : result == ABSENT ? "ABSENT" : "FAIL", result);
    return result;
}

/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Build wow64-child.exe for i686 first, then the AMD64 run-file input.
 * Carry the child as read-only data so one launch uses a fresh Wine prefix.
 */
#define WIN32_LEAN_AND_MEAN
#define _WIN32_WINNT 0x0a00
#include <windows.h>
#include <stdio.h>

enum { CHILD_EXIT = 0x32000025, PARENT_EXIT = 0x6400002a };

static int fail(const char *step, DWORD code)
{
    fprintf(stderr, "fex-x64-wow64: %s: %lu (0x%08lx)\n", step, code, code);
    return 1;
}

#ifdef __i386__
static int check_import(const char *library, const char *symbol)
{
    HMODULE module = LoadLibraryA(library);
    if (!module) return fail(library, GetLastError());
    if (!GetProcAddress(module, symbol)) return fail(symbol, GetLastError());
    FreeLibrary(module);
    return 0;
}

static DWORD WINAPI worker(void *arg)
{
    DWORD slot = (DWORD)(ULONG_PTR)arg;
    if (TlsGetValue(slot) || GetLastError()) return fail("worker TLS not initially empty, slot", slot);
    if (!TlsSetValue(slot, &slot)) return fail("worker TlsSetValue", GetLastError());
    if (TlsGetValue(slot) != &slot) return fail("worker TLS mismatch, slot", slot);
    return 0;
}

static int run(void)
{
    DWORD slot = TlsAlloc(), wait, code;
    HANDLE thread;
    if (slot == TLS_OUT_OF_INDEXES) return fail("child TlsAlloc", GetLastError());
    if (!TlsSetValue(slot, &slot)) return fail("child TlsSetValue", GetLastError());
    thread = CreateThread(NULL, 0, worker, (void *)(ULONG_PTR)slot, 0, NULL);
    if (!thread) return fail("child CreateThread", GetLastError());
    wait = WaitForSingleObject(thread, 10000);
    if (wait != WAIT_OBJECT_0) return fail("worker wait", wait == WAIT_FAILED ? GetLastError() : wait);
    if (!GetExitCodeThread(thread, &code)) return fail("child GetExitCodeThread", GetLastError());
    CloseHandle(thread);
    if (code) return fail("worker exit", code);
    if (TlsGetValue(slot) != &slot) return fail("child TLS changed, slot", slot);
    if (!TlsFree(slot)) return fail("child TlsFree", GetLastError());
    if (check_import("d3d11.dll", "D3D11CreateDevice") ||
        check_import("dxgi.dll", "CreateDXGIFactory")) return 1;
    puts("child: TLS isolated");
    return CHILD_EXIT;
}
#elif defined(__x86_64__)
extern const BYTE child_image[];
extern const DWORD child_size;
__asm__(".section .rdata,\"dr\"\n"
        ".globl child_image, child_size\n"
        "child_image: .incbin \"wow64-child.exe\"\n"
        "child_size: .long child_size - child_image\n"
        ".text\n");

static int run(void)
{
    const WCHAR path[] = L"C:\\FineWineInput\\wow64-child.exe";
    STARTUPINFOW si = {.cb = sizeof(si), .dwFlags = STARTF_USESTDHANDLES,
                       .hStdInput = GetStdHandle(STD_INPUT_HANDLE),
                       .hStdOutput = GetStdHandle(STD_OUTPUT_HANDLE),
                       .hStdError = GetStdHandle(STD_ERROR_HANDLE)};
    PROCESS_INFORMATION pi;
    DWORD written, wait, code;
    HANDLE file = CreateFileW(path, GENERIC_WRITE, 0, NULL, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, NULL);
    if (file == INVALID_HANDLE_VALUE) return fail("stage child CreateFileW", GetLastError());
    if (!WriteFile(file, child_image, child_size, &written, NULL)) return fail("stage child WriteFile", GetLastError());
    if (!CloseHandle(file)) return fail("stage child CloseHandle", GetLastError());
    if (written != child_size) return fail("short child write, bytes", written);

    if (!CreateProcessW(path, NULL, NULL, NULL, TRUE, 0, NULL, NULL, &si, &pi))
        return fail("parent CreateProcessW", GetLastError());
    CloseHandle(pi.hThread);
    wait = WaitForSingleObject(pi.hProcess, 30000);
    if (wait != WAIT_OBJECT_0)
    {
        DWORD error = wait == WAIT_FAILED ? GetLastError() : wait;
        TerminateProcess(pi.hProcess, 1);
        return fail("child wait", error);
    }
    if (!GetExitCodeProcess(pi.hProcess, &code)) return fail("parent GetExitCodeProcess", GetLastError());
    CloseHandle(pi.hProcess);
    if (code != CHILD_EXIT) return fail("unexpected child exit", code);
    printf("parent: child exit=0x%08lx\n", code);
    return PARENT_EXIT;
}
#else
#error Build this probe for AMD64 or i686
#endif

int main(void)
{
    USHORT process, native;
    if (!IsWow64Process2(GetCurrentProcess(), &process, &native))
        return fail(sizeof(void *) == 4 ? "child IsWow64Process2" : "parent IsWow64Process2", GetLastError());
    printf("bits=%u process=0x%04x native=0x%04x\n", (unsigned)(8 * sizeof(void *)), process, native);
    fflush(stdout);
    return run();
}

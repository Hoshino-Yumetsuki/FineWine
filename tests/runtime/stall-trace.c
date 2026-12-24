/* SPDX-License-Identifier: MIT */
/* x64: run with WINEMSYNC=1 and FINEWINE_STALL_TRACE=1, then with tracing off.
 * Expect a render wait signaled by game, an RHI timeout with no signal, and
 * no diagnostic for the ready poll or unclassified thread. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>

#define CHECK(c) do { if (!(c)) { fprintf(stderr, "stall-trace: failed at %d\n", __LINE__); return 1; } } while (0)
static HANDLE ready, resume;
static HRESULT (WINAPI *describe)(HANDLE, PCWSTR);

static DWORD WINAPI render(void *arg)
{
    CHECK(SUCCEEDED(describe(GetCurrentThread(), L"RenderThread 0")));
    CHECK(SetEvent(ready));
    CHECK(WaitForSingleObject(resume, 5000) == WAIT_OBJECT_0);
    CHECK(SUCCEEDED(describe(GetCurrentThread(), L"RHIThread")));
    CHECK(WaitForSingleObject(resume, 150) == WAIT_TIMEOUT);
    CHECK(SetEvent(resume));
    CHECK(WaitForSingleObject(resume, 0) == WAIT_OBJECT_0);
    CHECK(SUCCEEDED(describe(GetCurrentThread(), L"Unclassified")));
    CHECK(WaitForSingleObject(resume, 150) == WAIT_TIMEOUT);
    return 0;
}

int main(void)
{
    DWORD old, code;
    HANDLE thread;
    BYTE *p = VirtualAlloc(NULL, 65536, MEM_COMMIT | MEM_RESERVE, PAGE_EXECUTE_READWRITE);
    CHECK(p);
    describe = (void *)GetProcAddress(GetModuleHandleW(L"kernel32.dll"), "SetThreadDescription");
    CHECK(describe);
    ready = CreateEventW(NULL, FALSE, FALSE, NULL);
    resume = CreateEventW(NULL, FALSE, FALSE, NULL);
    CHECK(ready && resume);
    CHECK(VirtualProtect(p + 4096, 4096, PAGE_NOACCESS, &old));
    thread = CreateThread(NULL, 0, render, NULL, 0, NULL);
    CHECK(thread && WaitForSingleObject(ready, 5000) == WAIT_OBJECT_0);
    CHECK(SUCCEEDED(describe(GetCurrentThread(), L"GameThread")));
    Sleep(150);
    for (unsigned i = 0; i < 128; i++) *(volatile BYTE *)p = i;
    /* One checkable site plus a valid read spanning two guest pages.
     * The latter must remain on the split fault path every time. */
    p[0x2fff] = 0x35;
    p[0x3000] = 0x12;
    for (unsigned i = 0; i < 128; i++)
    {
        unsigned byte, word;
        __asm__ volatile("movzbl (%2), %0; movzwl 0x2fff(%2), %1"
                         : "=&r"(byte), "=&r"(word) : "r"(p) : "memory");
        CHECK(byte == 127 && word == 0x1235);
    }
    CHECK(*p == 127 && SetEvent(resume));
    CHECK(SUCCEEDED(describe(GetCurrentThread(), L"Unclassified")));
    CHECK(WaitForSingleObject(thread, 5000) == WAIT_OBJECT_0);
    CHECK(GetExitCodeThread(thread, &code) && !code);
    CloseHandle(thread);
    CloseHandle(ready);
    CloseHandle(resume);
    CHECK(VirtualFree(p, 0, MEM_RELEASE));
    puts("stall-trace: ok");
    return 0;
}

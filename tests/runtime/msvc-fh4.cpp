/* The outer FH3 catch makes a missed FH4 handler a test failure rather than
 * an unhandled exception. Only the reserved header should reach it. */
#include <windows.h>

extern "C" int fh4_plain(int), fh4_bbt(int), fh4_wide(int), fh4_reserved(int);
extern "C" __declspec(noinline) void throw_int(int value) { throw value; }

static DWORD WINAPI check(void *)
{
    int (*const probes[])(int) = {fh4_plain, fh4_bbt, fh4_wide, fh4_reserved};
    DWORD failures = 0;
    for (unsigned i = 0; i < 4; ++i)
    {
        int value = 12345 + i;
        try
        {
            if (probes[i](value) != value || probes[i] == fh4_reserved) failures |= 1u << i;
        }
        catch (int n)
        {
            if (n != value || probes[i] != fh4_reserved) failures |= 1u << i;
        }
        catch (...) { return 16; }
    }
    return failures;
}

extern "C" void start()
{
    DWORD result, written;
    DWORD failures = check(nullptr);
    HANDLE thread = CreateThread(nullptr, 0, check, nullptr, 0, nullptr);
    if (!thread || WaitForSingleObject(thread, 15000) != WAIT_OBJECT_0 ||
        !GetExitCodeThread(thread, &result) || !CloseHandle(thread)) ExitProcess(32);
    if (failures || result) ExitProcess(failures | result);
    static const char ok[] = "msvc-fh4: ok\n";
    if (!WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), ok, sizeof(ok) - 1, &written, nullptr) ||
        written != sizeof(ok) - 1) ExitProcess(33);
    ExitProcess(0);
}

/* Exercise the x64 Microsoft ABI through Wine's built-in VC runtime.
 * The C++ frames use FH3; msvc-fh4.S supplies the compressed FH4 frames. */
#include <windows.h>
#include <vcruntime_exception.h>

namespace std { __declspec(dllimport) void __cdecl _Xout_of_range(const char *); }

struct Harvest { int kind; };
struct Other { int kind; };
struct Guard
{
    int &destroyed;
    ~Guard() { ++destroyed; }
};

__declspec(noinline) static void raise_one(int n, int &destroyed)
{
    Guard inner{destroyed};
    if (n & 1) throw Harvest{n};
    throw n;
}

__declspec(noinline) static void relay(int n, int &destroyed, bool &rethrown)
{
    Guard outer{destroyed};
    try { raise_one(n, destroyed); }
    catch (const Other &) { return; }  /* Same layout, wrong type. */
    catch (const Harvest &h)
    {
        rethrown = h.kind == n && destroyed == 1;
        throw;
    }
}

static DWORD WINAPI check(void *)
{
    for (int i = 0; i < 64; ++i)
    {
        int destroyed = 0;
        bool rethrown = false;
        try { relay(i, destroyed, rethrown); return 11; }
        catch (const Harvest &h) { if (!(i & 1) || h.kind != i || !rethrown) return 12; }
        catch (int v) { if ((i & 1) || v != i || rethrown) return 13; }
        catch (...) { return 14; }
        if (destroyed != 2) return 15;
    }

    /* ARM64EC msvcp140 throws a derived type. Catch its base in the x64 caller
     * and call back through the exception object's virtual function table. */
    try { std::_Xout_of_range("orchard"); return 16; }
    catch (const std::exception &e) { if (lstrcmpA(e.what(), "orchard")) return 17; }
    catch (...) { return 18; }
    return 0;
}

extern "C" void start()
{
    DWORD result = check(nullptr), written;
    if (result) ExitProcess(result);
    HANDLE thread = CreateThread(nullptr, 0, check, nullptr, 0, nullptr);
    if (!thread || WaitForSingleObject(thread, 15000) != WAIT_OBJECT_0 ||
        !GetExitCodeThread(thread, &result) || !CloseHandle(thread)) ExitProcess(19);
    if (result) ExitProcess(result);

    static const char ok[] = "msvc-exceptions: ok\n";
    if (!WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), ok, sizeof(ok) - 1, &written, nullptr) ||
        written != sizeof(ok) - 1) ExitProcess(20);
    ExitProcess(0);
}

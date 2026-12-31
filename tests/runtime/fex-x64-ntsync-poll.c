/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Exercise expired waits through the actual Wine APIs. A poll must still
 * validate access, consume a signaled object and deliver pending APCs. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "ntsync: line %d: %s, last error %lu\n", \
                                          __LINE__, #x, GetLastError()); return 1; } } while (0)

static volatile LONG received;
static void CALLBACK apc(ULONG_PTR value) { InterlockedExchange(&received, (LONG)value); }
static DWORD WINAPI abandon(void *arg) { return WaitForSingleObject(arg, 0); }

int main(void)
{
    HANDLE events[2] = { CreateEventW(NULL, FALSE, FALSE, NULL), CreateEventW(NULL, FALSE, FALSE, NULL) };
    HANDLE mutex = CreateMutexW(NULL, FALSE, NULL), restricted, owner;
    LARGE_INTEGER start, end, freq;
    DWORD code;
    CHECK(events[0] && events[1] && mutex);
    CHECK(WaitForSingleObject(events[0], 0) == WAIT_TIMEOUT);
    CHECK(SetEvent(events[1]));
    CHECK(WaitForMultipleObjects(2, events, TRUE, 0) == WAIT_TIMEOUT);
    CHECK(WaitForMultipleObjects(2, events, FALSE, 0) == WAIT_OBJECT_0 + 1);
    CHECK(SetEvent(events[0]) && SetEvent(events[1]));
    CHECK(WaitForMultipleObjects(2, events, TRUE, 0) == WAIT_OBJECT_0);
    CHECK(WaitForMultipleObjects(2, events, FALSE, 0) == WAIT_TIMEOUT);
    CHECK(QueueUserAPC(apc, GetCurrentThread(), 42));
    CHECK(WaitForSingleObjectEx(events[0], 0, TRUE) == WAIT_IO_COMPLETION && received == 42);
    CHECK(DuplicateHandle(GetCurrentProcess(), events[0], GetCurrentProcess(), &restricted,
                          EVENT_MODIFY_STATE, FALSE, 0));
    CHECK(WaitForSingleObject(restricted, 0) == WAIT_FAILED && GetLastError() == ERROR_ACCESS_DENIED);
    CHECK(CloseHandle(restricted));
    owner = CreateThread(NULL, 0, abandon, mutex, 0, NULL);
    CHECK(owner && WaitForSingleObject(owner, 5000) == WAIT_OBJECT_0);
    CHECK(GetExitCodeThread(owner, &code) && code == WAIT_OBJECT_0);
    CHECK(WaitForSingleObject(mutex, 0) == WAIT_ABANDONED && ReleaseMutex(mutex));
    CHECK(CloseHandle(owner) && CloseHandle(mutex));
    CHECK(QueryPerformanceFrequency(&freq) && QueryPerformanceCounter(&start));
    CHECK(WaitForSingleObject(events[1], 20) == WAIT_TIMEOUT);
    CHECK(QueryPerformanceCounter(&end) && (end.QuadPart - start.QuadPart) * 100 >= freq.QuadPart);
    for (int pass = 0; pass < 6; pass++) {
        CHECK(QueryPerformanceCounter(&start));
        for (int i = 0; i < 500000; i++) CHECK(WaitForSingleObject(events[0], 0) == WAIT_TIMEOUT);
        CHECK(QueryPerformanceCounter(&end));
        if (pass) printf("event poll ns/op: %.2f\n", (end.QuadPart - start.QuadPart) * 2000.0 / freq.QuadPart);
    }
    CHECK(CloseHandle(events[0]) && CloseHandle(events[1]));
    puts("fex-x64-ntsync-poll: PASS");
    return 0;
}

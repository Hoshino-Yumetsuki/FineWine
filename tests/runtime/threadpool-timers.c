/* Exercise both threadpool timer queues on the same timer object. */
#define _WIN32_WINNT 0x0601
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static PTP_TIMER timer;
static HANDLE fired;
static volatile LONG callbacks;
static ULONGLONG first_tick;

static void require(int ok, const char *what)
{
    if (!ok)
    {
        fprintf(stderr, "threadpool-timers: FAILED %s (callbacks=%ld)\n", what, callbacks);
        exit(1);
    }
}

static void CALLBACK timer_callback(PTP_CALLBACK_INSTANCE instance, void *context, PTP_TIMER object)
{
    (void)instance; (void)context; (void)object;
    if (InterlockedIncrement(&callbacks) == 1) first_tick = GetTickCount64();
    SetEvent(fired);
}

/* Negative milliseconds are relative; positive ones select a future wall time. */
static void arm_window(PTP_TIMER object, int ms, DWORD period, DWORD window)
{
    LARGE_INTEGER due;
    FILETIME ft;

    due.QuadPart = 0;
    if (ms > 0)
    {
        GetSystemTimeAsFileTime(&ft);
        due.LowPart = ft.dwLowDateTime;
        due.HighPart = ft.dwHighDateTime;
    }
    due.QuadPart += ms * 10000LL;
    ft.dwLowDateTime = due.LowPart;
    ft.dwHighDateTime = due.HighPart;
    SetThreadpoolTimer(object, &ft, period, window);
}

static void arm(int ms, DWORD period)
{
    arm_window(timer, ms, period, 0);
}

/* Insert a strict deadline after a flexible timer has already been grouped
 * with a distant wake. Only the middle timer signals the test event. */
static void CALLBACK unused_wake(PTP_CALLBACK_INSTANCE instance, void *context, PTP_TIMER object)
{
    (void)instance; (void)context; (void)object;
}

static void check_window(int sign)
{
    PTP_TIMER anchor = CreateThreadpoolTimer(unused_wake, NULL, NULL);
    PTP_TIMER early = CreateThreadpoolTimer(unused_wake, NULL, NULL);

    require(anchor && early, "create coalescing timers");
    arm_window(anchor, sign * 5000, 0, 0);
    arm_window(early, sign * 100, 0, 6000);
    arm(sign * 200, 0);
    require(WaitForSingleObject(fired, 2000) == WAIT_OBJECT_0,
            sign < 0 ? "relative deadline behind window" : "absolute deadline behind window");
    SetThreadpoolTimer(early, NULL, 0, 0);
    SetThreadpoolTimer(anchor, NULL, 0, 0);
    CloseThreadpoolTimer(early);
    CloseThreadpoolTimer(anchor);
    WaitForThreadpoolTimerCallbacks(timer, FALSE);
    require(callbacks == 1, "middle timer callback count");
    callbacks = 0;
}

static void cancel(void)
{
    SetThreadpoolTimer(timer, NULL, 0, 0);
    WaitForThreadpoolTimerCallbacks(timer, FALSE); /* Don't hide queued callbacks. */
    require(!IsThreadpoolTimerSet(timer), "still armed after cancellation");
}

static void rearm(int count)
{
    for (int i = 0; i < count; ++i) arm(-600000 - i, 0);
}

static void expect_delivery(int ms, DWORD period, const char *what)
{
    ULONGLONG start = GetTickCount64();
    arm(ms, period);
    require(WaitForSingleObject(fired, 5000) == WAIT_OBJECT_0, what);
    if (period)
        require(WaitForSingleObject(fired, 5000) == WAIT_OBJECT_0, "periodic second delivery");
    cancel();
    require(first_tick >= start + abs(ms) / 2, "premature delivery");
    require(period ? callbacks >= 2 : callbacks == 1, what);
    /* Extra periods are possible if the waiter was descheduled. */
    ResetEvent(fired);
    callbacks = 0;
}

static void regression(void)
{
    rearm(32);
    require(IsThreadpoolTimerSet(timer) && !callbacks, "relative rearm");
    expect_delivery(-64, 0, "relative delivery after rearm");

    arm(-600000, 0);
    arm(600000, 0);
    require(IsThreadpoolTimerSet(timer) && !callbacks, "pending absolute rearm");
    expect_delivery(-64, 0, "relative after replacing pending absolute");

    arm(-600000, 0);
    expect_delivery(64, 0, "absolute one-shot");
    expect_delivery(64, 48, "absolute periodic first delivery");
    expect_delivery(-64, 0, "relative after periodic expiry");

    arm(-200, 0);
    require(IsThreadpoolTimerSet(timer), "arm before cancellation");
    cancel();
    require(WaitForSingleObject(fired, 350) == WAIT_TIMEOUT && !callbacks, "cancelled timer fired");
    check_window(-1);
    check_window(1);
    puts("threadpool-timers: ok (relative rearm, absolute transitions, periodic expiry, cancellation, windows)");
}

static void bench(int count)
{
    LARGE_INTEGER freq, start, end;
    require(QueryPerformanceFrequency(&freq) && freq.QuadPart > 0, "counter frequency");
    rearm(256);
    require(IsThreadpoolTimerSet(timer) && !callbacks, "warmup");
    fprintf(stderr, "RelativeResetBegin pid=%04lx tid=%04lx resets=%d\n",
            GetCurrentProcessId(), GetCurrentThreadId(), count);
    fflush(stderr);
    require(QueryPerformanceCounter(&start), "start counter");
    rearm(count);
    require(QueryPerformanceCounter(&end), "end counter");
    fputs("RelativeResetEnd\n", stderr);
    fflush(stderr);
    require(IsThreadpoolTimerSet(timer), "relative rearm");
    cancel();
    require(!callbacks && end.QuadPart > start.QuadPart, "relative benchmark");
    printf("threadpool-timers: %d relative rearms, %.1f ns/op, callbacks=%ld\n", count,
           (end.QuadPart - start.QuadPart) * 1e9 / freq.QuadPart / count, callbacks);
}

int main(int argc, char **argv)
{
    long count = 100000;
    if (argc > 1)
    {
        char *end;
        require(argc <= 3 && !strcmp(argv[1], "--bench"), "usage: threadpool-timers [--bench [count]]");
        if (argc == 3)
        {
            count = strtol(argv[2], &end, 10);
            require(!*end && count > 0 && count <= 10000000, "invalid rearm count");
        }
    }
    fired = CreateEventW(NULL, FALSE, FALSE, NULL);
    require(fired != NULL, "CreateEventW");
    timer = CreateThreadpoolTimer(timer_callback, NULL, NULL);
    require(timer != NULL, "CreateThreadpoolTimer");
    if (argc > 1) bench(count);
    else regression();
    CloseThreadpoolTimer(timer);
    CloseHandle(fired);
    return 0;
}

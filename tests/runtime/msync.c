/* MSync regression probe: build as a console executable and run with no arguments. */
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#define DEADLINE 5000
#define ROUNDS 128

static void require(BOOL success, const char *what)
{
    if (success) return;
    fprintf(stderr, "msync: %s failed (Win32 error %lu)\n", what, GetLastError());
    exit(1);
}

static void expect(const char *what, DWORD actual, DWORD expected)
{
    DWORD err = actual == WAIT_FAILED ? GetLastError() : 0;
    if (actual == expected) return;
    fprintf(stderr, "msync: %s: got %#lx, expected %#lx (wait error %lu)\n",
            what, actual, expected, err);
    exit(1);
}

static void expect_error(const char *what, BOOL failed, DWORD expected)
{
    DWORD actual = GetLastError();

    require(failed, what);
    expect(what, actual, expected);
}

static void wait_for(const char *what, HANDLE handle)
{
    expect(what, WaitForSingleObject(handle, DEADLINE), WAIT_OBJECT_0);
}

static HANDLE event(SECURITY_ATTRIBUTES *sa, BOOL manual, BOOL ready)
{
    HANDLE handle = CreateEventW(sa, manual, ready, NULL);
    require(handle != NULL, "CreateEventW");
    return handle;
}

static HANDLE start(LPTHREAD_START_ROUTINE proc, void *arg)
{
    HANDLE thread = CreateThread(NULL, 0, proc, arg, 0, NULL);
    require(thread != NULL, "CreateThread");
    return thread;
}

static void join(const char *what, HANDLE thread)
{
    wait_for(what, thread);
    CloseHandle(thread);
}

static void signal_event(HANDLE handle)
{
    require(SetEvent(handle), "SetEvent");
}

/* Favor parking the waiter in some rounds, but never assume it has parked. */
static void give_waiter_a_turn(void)
{
    Sleep(1);
}

struct handoff
{
    HANDLE ready, request, reply;
};

static HANDLE duplicate(HANDLE source, DWORD access);

static DWORD WINAPI handoff_worker(void *arg)
{
    const struct handoff *h = arg;
    unsigned i;

    HANDLE handles[] = {event(NULL, TRUE, FALSE), h->request, duplicate(h->request, SYNCHRONIZE)};
    for (i = 0; i < ROUNDS; ++i)
    {
        if (i % 16 == 1)
            expect("WaitAny timeout before rearm", WaitForMultipleObjects(ARRAYSIZE(handles), handles, FALSE, 1), WAIT_TIMEOUT);
        signal_event(h->ready);
        if (i & 1)
            expect("WaitAny picks first alias after rearm", WaitForMultipleObjects(ARRAYSIZE(handles), handles, FALSE, DEADLINE),
                   WAIT_OBJECT_0 + 1);
        else
            expect("handoff worker waiting for auto-reset event",
                   WaitForSingleObject(h->request, INFINITE), WAIT_OBJECT_0);
        if (i % 16 == 8) give_waiter_a_turn();
        require(ReleaseSemaphore(h->reply, 1, NULL), "handoff ReleaseSemaphore");
    }
    CloseHandle(handles[2]);
    CloseHandle(handles[0]);
    return 0;
}

static void test_handoff(void)
{
    struct handoff h = {event(NULL, FALSE, FALSE), event(NULL, FALSE, FALSE),
                        CreateSemaphoreW(NULL, 0, 1, NULL)};
    HANDLE worker;
    unsigned i;

    require(h.reply != NULL, "CreateSemaphoreW");
    worker = start(handoff_worker, &h);
    for (i = 0; i < ROUNDS; ++i)
    {
        wait_for("handoff worker readiness", h.ready);
        if (i % 16 < 2) give_waiter_a_turn();
        signal_event(h.request);
        wait_for("handoff parent waiting for semaphore", h.reply);
    }
    join("handoff worker exit", worker);
    expect("handoff event consumed", WaitForSingleObject(h.request, 0), WAIT_TIMEOUT);
    expect("handoff semaphore consumed", WaitForSingleObject(h.reply, 0), WAIT_TIMEOUT);
    CloseHandle(h.reply);
    CloseHandle(h.request);
    CloseHandle(h.ready);
}

struct object_wait
{
    HANDLE objects[2], ready, abandoned_mutex;
    const char *label;
};

static DWORD WINAPI object_worker(void *arg)
{
    const struct object_wait *w = arg;
    DWORD result;

    signal_event(w->ready);
    if (w->objects[1])
        result = WaitForMultipleObjects(2, w->objects, w->abandoned_mutex != NULL, DEADLINE);
    else
        result = WaitForSingleObject(w->objects[0], DEADLINE);

    if (!w->abandoned_mutex) expect(w->label, result, WAIT_OBJECT_0);
    else
    {
        /* WaitAll reports abandonment without an index requirement. */
        if (!w->objects[1] || result != WAIT_ABANDONED_0 + 1)
            expect(w->label, result, WAIT_ABANDONED_0);
        require(ReleaseMutex(w->abandoned_mutex), "release acquired abandoned mutex");
    }
    return 0;
}

static void test_timeouts_and_mixed_waiters(void)
{
    HANDLE target = event(NULL, TRUE, FALSE), other = event(NULL, TRUE, FALSE);
    struct object_wait waits[] =
    {
        {{target, NULL}, event(NULL, FALSE, FALSE), NULL, "mixed direct waiter 1"},
        {{target, other}, event(NULL, FALSE, FALSE), NULL, "mixed WaitAny waiter"},
        {{target, NULL}, event(NULL, FALSE, FALSE), NULL, "mixed direct waiter 2"},
    };
    HANDLE workers[ARRAYSIZE(waits)];
    ULONGLONG before, elapsed;
    unsigned i;

    expect("unsignaled zero poll", WaitForSingleObject(target, 0), WAIT_TIMEOUT);
    expect("unsignaled WaitAll poll", WaitForMultipleObjects(2, waits[1].objects, TRUE, 0), WAIT_TIMEOUT);
    expect("unsignaled alertable zero poll", WaitForSingleObjectEx(target, 0, TRUE), WAIT_TIMEOUT);
    before = GetTickCount64();
    expect("finite unsignaled wait", WaitForSingleObject(target, 64), WAIT_TIMEOUT);
    elapsed = GetTickCount64() - before;
    if (elapsed < 32)
    {
        fprintf(stderr, "msync: 64 ms wait timed out after only %llu ms\n", elapsed);
        exit(1);
    }

    /* Reuse the timed-out object; one manual-reset signal must wake all three. */
    for (i = 0; i < ARRAYSIZE(waits); ++i) workers[i] = start(object_worker, &waits[i]);
    for (i = 0; i < ARRAYSIZE(waits); ++i) wait_for("mixed waiter readiness", waits[i].ready);
    give_waiter_a_turn();
    signal_event(target);
    for (i = 0; i < ARRAYSIZE(waits); ++i)
    {
        join(waits[i].label, workers[i]);
        CloseHandle(waits[i].ready);
    }
    expect("signaled zero poll", WaitForSingleObject(target, 0), WAIT_OBJECT_0);
    require(ResetEvent(target), "ResetEvent");
    expect("reset zero poll", WaitForSingleObject(target, 0), WAIT_TIMEOUT);
    CloseHandle(other);
    CloseHandle(target);
}

struct owner
{
    HANDLE mutex, ready, leave;
};

static DWORD WINAPI mutex_owner(void *arg)
{
    const struct owner *owner = arg;

    wait_for("mutex owner acquisition", owner->mutex);
    signal_event(owner->ready);
    wait_for("mutex owner exit gate", owner->leave);
    return 0; /* intentionally leave the mutex owned */
}

static void test_abandonment(BOOL all, BOOL poll)
{
    HANDLE mutex = CreateMutexW(NULL, FALSE, NULL), owner_thread, waiter_thread;
    HANDLE independent = all ? event(NULL, FALSE, TRUE) : NULL;
    struct owner owner = {mutex, event(NULL, FALSE, FALSE), event(NULL, FALSE, FALSE)};
    struct object_wait waiter = {{all ? independent : mutex, all ? mutex : NULL},
                                 event(NULL, FALSE, FALSE), mutex,
                                 all ? "abandoned mutex WaitAll" : "abandoned mutex direct wait"};

    require(mutex != NULL, "CreateMutexW");
    owner_thread = start(mutex_owner, &owner);
    wait_for("mutex owner readiness", owner.ready);
    if (all)
        expect("WaitAll poll while mutex owned", WaitForMultipleObjects(2, waiter.objects, TRUE, 0), WAIT_TIMEOUT);
    if (poll)
    {
        signal_event(owner.leave);
        join("abandoning owner exit", owner_thread);
        if (all)
            expect("WaitAll poll after owner exit", WaitForMultipleObjects(2, waiter.objects, TRUE, 0), WAIT_ABANDONED_0);
        else
            expect("direct poll after owner exit", WaitForSingleObject(mutex, 0), WAIT_ABANDONED_0);
        require(ReleaseMutex(mutex), "release polled abandoned mutex");
    }
    else
    {
        waiter_thread = start(object_worker, &waiter);
        wait_for("abandoned mutex waiter readiness", waiter.ready);
        give_waiter_a_turn();
        signal_event(owner.leave);
        join("abandoning owner exit", owner_thread);
        join(waiter.label, waiter_thread);
    }
    if (all)
    {
        expect("WaitAll consumed independent ready event", WaitForSingleObject(independent, 0), WAIT_TIMEOUT);
        CloseHandle(independent);
    }
    expect("released mutex is available and no longer abandoned", WaitForSingleObject(mutex, 0), WAIT_OBJECT_0);
    require(ReleaseMutex(mutex), "release recovered mutex");
    CloseHandle(waiter.ready);
    CloseHandle(owner.leave);
    CloseHandle(owner.ready);
    CloseHandle(mutex);
}

static HANDLE handle_arg(const char *arg)
{
    return (HANDLE)(ULONG_PTR)strtoull(arg, NULL, 10);
}

static int child(char **args)
{
    HANDLE ready = handle_arg(args[0]), request = handle_arg(args[1]), reply = handle_arg(args[2]);

    signal_event(ready);
    wait_for("child waiting for parent signal", request);
    give_waiter_a_turn();
    signal_event(reply);
    return 0;
}

static void test_cross_process(void)
{
    SECURITY_ATTRIBUTES inherit = {sizeof(inherit), NULL, TRUE};
    struct handoff h = {event(&inherit, FALSE, FALSE), event(&inherit, FALSE, FALSE),
                        event(&inherit, FALSE, FALSE)};
    STARTUPINFOW si = {.cb = sizeof(si)};
    PROCESS_INFORMATION pi;
    static WCHAR path[32768];
    WCHAR cmd[100];
    DWORD code, len = GetModuleFileNameW(NULL, path, ARRAYSIZE(path));

    require(len && len < ARRAYSIZE(path), "GetModuleFileNameW");
    swprintf(cmd, ARRAYSIZE(cmd), L"msync.exe --child %llu %llu %llu",
             (unsigned long long)(ULONG_PTR)h.ready, (unsigned long long)(ULONG_PTR)h.request,
             (unsigned long long)(ULONG_PTR)h.reply);
    require(CreateProcessW(path, cmd, NULL, NULL, TRUE, 0, NULL, NULL, &si, &pi), "CreateProcessW");
    CloseHandle(pi.hThread);
    wait_for("cross-process child readiness", h.ready);
    give_waiter_a_turn();
    signal_event(h.request);
    wait_for("parent waiting for child signal", h.reply);
    wait_for("cross-process child exit", pi.hProcess);
    require(GetExitCodeProcess(pi.hProcess, &code), "GetExitCodeProcess");
    if (code)
    {
        fprintf(stderr, "msync: child exited with code %lu\n", code);
        exit(1);
    }
    CloseHandle(pi.hProcess);
    CloseHandle(h.reply);
    CloseHandle(h.request);
    CloseHandle(h.ready);
}

struct alertable_wait
{
    HANDLE ready, target;
    unsigned calls;
};

static void CALLBACK apc(ULONG_PTR arg)
{
    ++((struct alertable_wait *)arg)->calls;
}

static DWORD WINAPI alertable_worker(void *arg)
{
    struct alertable_wait *w = arg;

    signal_event(w->ready);
    expect("APC interrupts alertable wait", WaitForSingleObjectEx(w->target, DEADLINE, TRUE), WAIT_IO_COMPLETION);
    if (w->calls != 1)
    {
        fprintf(stderr, "msync: expected one APC callback, got %u\n", w->calls);
        exit(1);
    }
    signal_event(w->ready);
    wait_for("direct wait after APC", w->target);
    return 0;
}

static void test_alertable(void)
{
    struct alertable_wait w = {event(NULL, FALSE, FALSE), event(NULL, FALSE, FALSE), 0};
    HANDLE worker = start(alertable_worker, &w);

    wait_for("alertable waiter readiness", w.ready);
    give_waiter_a_turn();
    require(QueueUserAPC(apc, worker, (ULONG_PTR)&w) != 0, "QueueUserAPC");
    wait_for("post-APC direct waiter readiness", w.ready);
    give_waiter_a_turn();
    signal_event(w.target);
    join("alertable worker exit", worker);
    CloseHandle(w.target);
    CloseHandle(w.ready);
}

static void test_event_modes(void)
{
    HANDLE manual = event(NULL, TRUE, FALSE), automatic = event(NULL, FALSE, FALSE);

    signal_event(manual);
    expect("manual event first poll", WaitForSingleObject(manual, 0), WAIT_OBJECT_0);
    expect("manual event stays signaled", WaitForSingleObject(manual, 0), WAIT_OBJECT_0);
    require(ResetEvent(manual), "reset manual event");
    expect("manual event reset poll", WaitForSingleObject(manual, 0), WAIT_TIMEOUT);
    signal_event(manual);
    expect("manual event set after reset", WaitForSingleObject(manual, 0), WAIT_OBJECT_0);

    expect("auto event starts clear", WaitForSingleObject(automatic, 0), WAIT_TIMEOUT);
    signal_event(automatic);
    signal_event(automatic);
    expect("auto event first poll", WaitForSingleObject(automatic, 0), WAIT_OBJECT_0);
    expect("auto event sets do not accumulate", WaitForSingleObject(automatic, 0), WAIT_TIMEOUT);
    signal_event(automatic);
    require(ResetEvent(automatic), "reset signaled auto event");
    expect("auto event reset poll", WaitForSingleObject(automatic, 0), WAIT_TIMEOUT);
    CloseHandle(automatic);
    CloseHandle(manual);
}

static HANDLE duplicate(HANDLE source, DWORD access)
{
    HANDLE copy, process = GetCurrentProcess();

    require(DuplicateHandle(process, source, process, &copy, access, FALSE, 0), "DuplicateHandle");
    return copy;
}

static void test_wait_any_poll(void)
{
    HANDLE first = event(NULL, FALSE, TRUE), second = event(NULL, FALSE, TRUE);
    HANDLE alias = duplicate(second, SYNCHRONIZE), modify = duplicate(second, EVENT_MODIFY_STATE);
    HANDLE semaphore = CreateSemaphoreW(NULL, 1, 1, NULL);
    HANDLE handles[] = {first, alias, second, semaphore};
    HANDLE bad[] = {first, modify};
    struct alertable_wait w = {0};
    DWORD first_result, other_result;
    ULONGLONG before;

    /* A ready first object must not hide a bad later handle or lose its signal. */
    require(semaphore != NULL, "CreateSemaphoreW for WaitAny");
    expect_error("WaitAny checks later access", WaitForMultipleObjects(2, bad, FALSE, 0) == WAIT_FAILED,
                 ERROR_ACCESS_DENIED);
    expect_error("timed WaitAny checks later access", WaitForMultipleObjects(2, bad, FALSE, DEADLINE) == WAIT_FAILED,
                 ERROR_ACCESS_DENIED);
    require(CloseHandle(modify), "close modify-only WaitAny handle");
    expect_error("WaitAny checks later closed handle", WaitForMultipleObjects(2, bad, FALSE, 0) == WAIT_FAILED,
                 ERROR_INVALID_HANDLE);
    expect_error("timed WaitAny checks later closed handle",
                 WaitForMultipleObjects(2, bad, FALSE, DEADLINE) == WAIT_FAILED, ERROR_INVALID_HANDLE);

    expect("WaitAny consumes only first event", WaitForMultipleObjects(4, handles, FALSE, 0), WAIT_OBJECT_0);
    expect("WaitAny selects first alias", WaitForMultipleObjects(4, handles, FALSE, 0), WAIT_OBJECT_0 + 1);
    expect("WaitAny preserves later permit", WaitForMultipleObjects(4, handles, FALSE, 0), WAIT_OBJECT_0 + 3);
    expect("WaitAny consumed each signal once", WaitForMultipleObjects(4, handles, FALSE, 0), WAIT_TIMEOUT);

    signal_event(second);
    signal_event(first);
    expect("timed WaitAny takes first auto event", WaitForMultipleObjects(2, handles, FALSE, DEADLINE), WAIT_OBJECT_0);
    expect("timed WaitAny leaves second event ready", WaitForMultipleObjects(2, handles, FALSE, DEADLINE),
           WAIT_OBJECT_0 + 1);
    before = GetTickCount64();
    expect("timed WaitAny with both events clear", WaitForMultipleObjects(2, handles, FALSE, 64), WAIT_TIMEOUT);
    require(GetTickCount64() - before >= 32, "timed WaitAny returned too early");

    /* MSync checks user APCs before ready objects; the server checks them
     * afterwards. Match the single-object path and drain both notifications. */
    signal_event(first);
    require(QueueUserAPC(apc, GetCurrentThread(), (ULONG_PTR)&w) != 0, "queue control APC");
    first_result = WaitForSingleObjectEx(first, 0, TRUE);
    if (first_result != WAIT_IO_COMPLETION) expect("control event first", first_result, WAIT_OBJECT_0);
    other_result = first_result == WAIT_IO_COMPLETION ? WAIT_OBJECT_0 : WAIT_IO_COMPLETION;
    expect("control remaining notification", WaitForSingleObjectEx(first, 0, TRUE), other_result);
    expect("control delivered APC once", w.calls, 1);

    signal_event(first);
    expect("WaitAll still needs both events", WaitForMultipleObjects(2, handles, TRUE, 0), WAIT_TIMEOUT);
    require(QueueUserAPC(apc, GetCurrentThread(), (ULONG_PTR)&w) != 0, "queue WaitAny APC");
    expect("alertable WaitAny matches control", WaitForMultipleObjectsEx(2, handles, FALSE, 0, TRUE), first_result);
    expect("WaitAny remaining notification", WaitForMultipleObjectsEx(2, handles, FALSE, 0, TRUE), other_result);
    expect("WaitAny delivered one more APC", w.calls, 2);
    expect("WaitAny drained both notifications", WaitForMultipleObjectsEx(2, handles, FALSE, 0, TRUE), WAIT_TIMEOUT);
    CloseHandle(semaphore);
    CloseHandle(alias);
    CloseHandle(second);
    CloseHandle(first);
}

static void test_wait_any_abandonment(void)
{
    struct owner owner = {CreateMutexW(NULL, FALSE, NULL), event(NULL, FALSE, FALSE), event(NULL, FALSE, FALSE)};
    HANDLE handles[] = {event(NULL, FALSE, FALSE), owner.mutex};
    HANDLE thread;

    require(owner.mutex != NULL, "CreateMutexW for WaitAny");
    thread = start(mutex_owner, &owner);
    wait_for("WaitAny mutex owner readiness", owner.ready);
    expect("WaitAny mutex still owned", WaitForMultipleObjects(2, handles, FALSE, 0), WAIT_TIMEOUT);
    signal_event(owner.leave);
    join("WaitAny abandoning owner exit", thread);
    expect("WaitAny reports abandoned index", WaitForMultipleObjects(2, handles, FALSE, 0), WAIT_ABANDONED_0 + 1);
    require(ReleaseMutex(owner.mutex), "release WaitAny abandoned mutex");
    expect("WaitAny recovered mutex", WaitForMultipleObjects(2, handles, FALSE, 0), WAIT_OBJECT_0 + 1);
    require(ReleaseMutex(owner.mutex), "release WaitAny recovered mutex");
    CloseHandle(handles[0]);
    CloseHandle(owner.leave);
    CloseHandle(owner.ready);
    CloseHandle(owner.mutex);
}

static void test_wait_all_poll(void)
{
    HANDLE mutex = CreateMutexW(NULL, TRUE, NULL), semaphore = CreateSemaphoreW(NULL, 1, 1, NULL);
    HANDLE automatic = event(NULL, FALSE, TRUE), gate = event(NULL, TRUE, FALSE);
    HANDLE mixed[] = {mutex, automatic, semaphore, gate};
    HANDLE manual[] = {gate, event(NULL, TRUE, TRUE)};

    require(mutex != NULL && semaphore != NULL, "create mixed WaitAll objects");
    expect("WaitAll first event clear", WaitForMultipleObjects(2, manual, TRUE, 0), WAIT_TIMEOUT);
    expect("incomplete WaitAll leaves resources intact",
           WaitForMultipleObjects(ARRAYSIZE(mixed), mixed, TRUE, 0), WAIT_TIMEOUT);
    signal_event(gate);
    expect("WaitAll acquires mixed objects", WaitForMultipleObjects(ARRAYSIZE(mixed), mixed, TRUE, 0),
           WAIT_OBJECT_0);
    expect("WaitAll consumed auto event", WaitForSingleObject(automatic, 0), WAIT_TIMEOUT);
    expect("WaitAll consumed permit", WaitForSingleObject(semaphore, 0), WAIT_TIMEOUT);
    require(ReleaseMutex(mutex), "release recursive WaitAll acquisition");
    require(ReleaseMutex(mutex), "release original mutex acquisition");
    expect_error("failed WaitAll did not add a mutex acquisition", !ReleaseMutex(mutex), ERROR_NOT_OWNER);
    expect("manual WaitAll ready", WaitForMultipleObjects(2, manual, TRUE, 0), WAIT_OBJECT_0);
    expect("manual WaitAll stays ready", WaitForMultipleObjects(2, manual, TRUE, 0), WAIT_OBJECT_0);
    require(ResetEvent(manual[1]), "clear last WaitAll event");
    expect("WaitAll last event clear", WaitForMultipleObjects(2, manual, TRUE, 0), WAIT_TIMEOUT);
    CloseHandle(manual[1]);
    CloseHandle(gate);
    CloseHandle(automatic);
    CloseHandle(semaphore);
    CloseHandle(mutex);
}

static void test_handle_lifetime_and_access(void)
{
    HANDLE original = event(NULL, TRUE, TRUE);
    HANDLE retained = duplicate(original, SYNCHRONIZE);
    HANDLE modify = duplicate(original, EVENT_MODIFY_STATE);
    HANDLE semaphore = CreateSemaphoreW(NULL, 0, 1, NULL), replacement = NULL;
    HANDLE copies[32];
    unsigned i, count = 0;

    require(semaphore != NULL, "CreateSemaphoreW for handle reuse");
    expect("warm full-access event", WaitForSingleObject(original, 0), WAIT_OBJECT_0);
    expect("warm synchronize-only event", WaitForSingleObject(retained, 0), WAIT_OBJECT_0);
    require(ResetEvent(modify), "warm modify-only event");
    expect_error("modify-only event cannot wait", WaitForSingleObject(modify, 0) == WAIT_FAILED,
                 ERROR_ACCESS_DENIED);
    expect_error("synchronize-only event cannot set", !SetEvent(retained), ERROR_ACCESS_DENIED);
    expect("failed set leaves event clear", WaitForSingleObject(original, 0), WAIT_TIMEOUT);
    signal_event(modify);
    expect_error("synchronize-only event cannot reset", !ResetEvent(retained), ERROR_ACCESS_DENIED);
    expect("failed reset leaves event set", WaitForSingleObject(original, 0), WAIT_OBJECT_0);

    require(CloseHandle(original), "close cached event handle");
    expect_error("closed cached handle cannot wait", WaitForSingleObject(original, 0) == WAIT_FAILED,
                 ERROR_INVALID_HANDLE);
    expect_error("closed cached event cannot be set", !SetEvent(original), ERROR_INVALID_HANDLE);
    /* Keep candidates open to walk free slots. Numeric reuse is not required by Win32. */
    while (count < ARRAYSIZE(copies))
    {
        HANDLE copy = copies[count++] = duplicate(semaphore, SYNCHRONIZE);
        if (copy == original)
        {
            replacement = copy;
            break;
        }
    }
    if (!replacement) replacement = copies[0];
    expect("replacement handle refers to empty semaphore", WaitForSingleObject(replacement, 0), WAIT_TIMEOUT);
    expect_error("replacement has no semaphore modify access", !ReleaseSemaphore(replacement, 1, NULL),
                 ERROR_ACCESS_DENIED);
    require(ReleaseSemaphore(semaphore, 1, NULL), "release replacement semaphore");
    expect("replacement handle acquires semaphore", WaitForSingleObject(replacement, 0), WAIT_OBJECT_0);
    expect("replacement semaphore is consumed", WaitForSingleObject(replacement, 0), WAIT_TIMEOUT);
    expect("retained event survives close and reuse", WaitForSingleObject(retained, 0), WAIT_OBJECT_0);
    for (i = 0; i < count; ++i) CloseHandle(copies[i]);
    CloseHandle(semaphore);
    CloseHandle(modify);
    CloseHandle(retained);
}

static DWORD WINAPI poll_owned_mutex(void *arg)
{
    expect("other thread cannot acquire partly released mutex", WaitForSingleObject(arg, 0), WAIT_TIMEOUT);
    expect_error("other thread cannot release owned mutex", !ReleaseMutex(arg), ERROR_NOT_OWNER);
    return 0;
}

static void test_recursive_mutex(void)
{
    HANDLE mutex = CreateMutexW(NULL, FALSE, NULL);

    require(mutex != NULL, "CreateMutexW for recursive acquisition");
    expect("first mutex poll", WaitForSingleObject(mutex, 0), WAIT_OBJECT_0);
    expect("recursive mutex poll", WaitForSingleObject(mutex, 0), WAIT_OBJECT_0);
    require(ReleaseMutex(mutex), "release one recursive level");
    join("recursive mutex contender exit", start(poll_owned_mutex, mutex));
    require(ReleaseMutex(mutex), "release final recursive level");
    expect_error("unowned mutex cannot be released", !ReleaseMutex(mutex), ERROR_NOT_OWNER);
    expect("released recursive mutex can be acquired", WaitForSingleObject(mutex, 0), WAIT_OBJECT_0);
    require(ReleaseMutex(mutex), "release reacquired recursive mutex");
    CloseHandle(mutex);
}

static void test_semaphore_limit(void)
{
    HANDLE semaphore = CreateSemaphoreW(NULL, 1, 2, NULL);
    LONG previous;

    require(semaphore != NULL, "CreateSemaphoreW for limit");
    expect("semaphore starts with one permit", WaitForSingleObject(semaphore, 0), WAIT_OBJECT_0);
    expect("semaphore empty poll", WaitForSingleObject(semaphore, 0), WAIT_TIMEOUT);
    require(ReleaseSemaphore(semaphore, 1, &previous), "release one semaphore permit");
    expect("semaphore previous count was empty", previous, 0);
    expect_error("semaphore release above limit", !ReleaseSemaphore(semaphore, 2, NULL), ERROR_TOO_MANY_POSTS);
    require(ReleaseSemaphore(semaphore, 1, &previous), "release up to semaphore limit");
    expect("failed release did not change count", previous, 1);
    expect("first semaphore permit", WaitForSingleObject(semaphore, 0), WAIT_OBJECT_0);
    expect("second semaphore permit", WaitForSingleObject(semaphore, 0), WAIT_OBJECT_0);
    expect("semaphore limit leaves no extra permit", WaitForSingleObject(semaphore, 0), WAIT_TIMEOUT);
    CloseHandle(semaphore);
}

struct semaphore_wait
{
    HANDLE semaphore, gate, ready;
};

static DWORD WINAPI semaphore_worker(void *arg)
{
    const struct semaphore_wait *w = arg;
    HANDLE objects[] = {w->semaphore, w->gate};

    signal_event(w->ready);
    if (w->gate)
        expect("WaitAll consumes semaphore and gate", WaitForMultipleObjects(2, objects, TRUE, DEADLINE),
               WAIT_OBJECT_0);
    else
        wait_for("ordinary waiter consumes semaphore", w->semaphore);
    return 0;
}

static void test_mixed_semaphore_waiters(void)
{
    HANDLE semaphore = CreateSemaphoreW(NULL, 0, 2, NULL), gate = event(NULL, FALSE, FALSE);
    struct semaphore_wait all = {semaphore, gate, event(NULL, FALSE, FALSE)};
    struct semaphore_wait single = {semaphore, NULL, event(NULL, FALSE, FALSE)};
    unsigned i;

    require(semaphore != NULL, "CreateSemaphoreW for mixed waiters");
    for (i = 0; i < 8; ++i)
    {
        HANDLE all_thread = start(semaphore_worker, &all), single_thread;

        wait_for("semaphore WaitAll readiness", all.ready);
        give_waiter_a_turn();
        single_thread = start(semaphore_worker, &single);
        wait_for("ordinary semaphore waiter readiness", single.ready);
        give_waiter_a_turn();
        if (i & 1)
        {
            signal_event(gate);
            require(ReleaseSemaphore(semaphore, 2, NULL), "release permits for both eligible waiters");
            join("ordinary waiter not stranded by eligible WaitAll", single_thread);
        }
        else
        {
            require(ReleaseSemaphore(semaphore, 1, NULL), "release permit with incomplete WaitAll");
            join("ordinary waiter not stranded by incomplete WaitAll", single_thread);
            signal_event(gate);
            require(ReleaseSemaphore(semaphore, 1, NULL), "release permit for WaitAll");
        }
        join("mixed semaphore WaitAll exit", all_thread);
        expect("mixed waiter gate was consumed", WaitForSingleObject(gate, 0), WAIT_TIMEOUT);
        expect("mixed waiter permits were consumed", WaitForSingleObject(semaphore, 0), WAIT_TIMEOUT);
    }
    CloseHandle(single.ready);
    CloseHandle(all.ready);
    CloseHandle(gate);
    CloseHandle(semaphore);
}

struct address_api
{
    BOOL (WINAPI *wait)(volatile void *, void *, SIZE_T, DWORD);
    void (WINAPI *wake_one)(void *);
    void (WINAPI *wake_all)(void *);
};

/* A pending thread alert (including a nested WOW64 wait) can cause an early
 * return. With no writer, an equal value must still reach ERROR_TIMEOUT. */
static void expect_address_timeout(const struct address_api *api, void *addr, void *cmp, SIZE_T size,
                                   const char *what)
{
    ULONGLONG start = GetTickCount64();

    while (api->wait(addr, cmp, size, 0))
    {
        require(!memcmp(addr, cmp, size), "address changed without a writer");
        require(GetTickCount64() - start < DEADLINE, what);
    }
    expect(what, GetLastError(), ERROR_TIMEOUT);
}

struct address_wait
{
    const struct address_api *api;
    LONG *address;
    HANDLE ready;
};

static DWORD WINAPI address_worker(void *arg)
{
    const struct address_wait *w = arg;
    LONG compare = 0;

    expect_address_timeout(w->api, w->address, &compare, sizeof(compare), "timeout before re-registration");
    signal_event(w->ready);
    while (!InterlockedCompareExchange(w->address, 0, 0))
        require(w->api->wait(w->address, &compare, sizeof(compare), DEADLINE), "wake registered address waiter");
    return 0;
}

struct address_race
{
    const struct address_api *api;
    HANDLE ready;
    LONG value;
};

static DWORD WINAPI address_racer(void *arg)
{
    struct address_race *race = arg;
    LONG expected;

    for (expected = 0; expected < ROUNDS; ++expected)
    {
        signal_event(race->ready);
        while (InterlockedCompareExchange(&race->value, 0, 0) == expected)
            require(race->api->wait(&race->value, &expected, sizeof(expected), DEADLINE), "single address notification");
    }
    return 0;
}

static void race_address_wake(const struct address_api *api)
{
    struct address_race race = {api, event(NULL, FALSE, FALSE), 0};
    HANDLE worker = start(address_racer, &race);
    LONG i;

    for (i = 0; i < ROUNDS; ++i)
    {
        wait_for("address handoff readiness", race.ready);
        if ((i & 15) < 2) give_waiter_a_turn();
        InterlockedExchange(&race.value, i + 1);
        if (i & 1) api->wake_all(&race.value);
        else api->wake_one(&race.value);
    }
    join("single-notification address handoff", worker);
    CloseHandle(race.ready);
}

static void test_address_waits(void)
{
    HMODULE kernelbase = GetModuleHandleW(L"kernelbase.dll");
    struct address_api api;
    ULONGLONG value = 0, compare;
    SIZE_T size;
    SYSTEM_INFO system;
    BYTE *pages;
    struct address_wait waits[3];
    HANDLE threads[ARRAYSIZE(waits)];
    unsigned i, round;

    /* Exercise RtlWaitOnAddress through its public Win32 wrapper without an import library. */
    require(kernelbase != NULL, "GetModuleHandleW(kernelbase.dll)");
    api.wait = (BOOL (WINAPI *)(volatile void *, void *, SIZE_T, DWORD))GetProcAddress(kernelbase, "WaitOnAddress");
    api.wake_one = (void (WINAPI *)(void *))GetProcAddress(kernelbase, "WakeByAddressSingle");
    api.wake_all = (void (WINAPI *)(void *))GetProcAddress(kernelbase, "WakeByAddressAll");
    require(api.wait && api.wake_one && api.wake_all, "resolve public address wait and wake APIs");

    race_address_wake(&api);
    for (size = 1; size <= sizeof(value); size *= 2)
    {
        ULONGLONG unaligned[2] = {0}, other[2] = {0};
        BYTE *addr = (BYTE *)unaligned + 1, *cmp = (BYTE *)other + 1;

        expect_address_timeout(&api, addr, cmp, size, "unaligned address match");
        cmp[size - 1] = 1;
        require(api.wait(addr, cmp, size, 0), "unaligned address mismatch");
        compare = 0;
        if (size < sizeof(compare)) ((BYTE *)&compare)[size] = 1;
        expect_address_timeout(&api, &value, &compare, size, "address poll only compares requested bytes");
        ((BYTE *)&compare)[size - 1] = 1;
        require(api.wait(&value, &compare, size, 0), "address mismatch in last compared byte");
    }

    GetSystemInfo(&system);
    pages = VirtualAlloc(NULL, 2 * (SIZE_T)system.dwPageSize, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
    require(pages != NULL, "allocate adjacent pages for address waits");
    /* Exercise both page-stride addresses independently, then swap their roles to re-register. */
    for (round = 0; round < 2; ++round)
    {
        LONG compare_one = 1;

        *(LONG *)pages = *(LONG *)(pages + system.dwPageSize) = 0;
        for (i = 0; i < ARRAYSIZE(waits); ++i)
        {
            LONG *address = (LONG *)(pages + (round ^ (i != 0)) * system.dwPageSize);

            waits[i] = (struct address_wait){&api, address, event(NULL, FALSE, FALSE)};
            threads[i] = start(address_worker, &waits[i]);
        }
        for (i = 0; i < ARRAYSIZE(waits); ++i) wait_for("address waiter readiness", waits[i].ready);
        InterlockedExchange(waits[0].address, 1);
        api.wake_one(waits[0].address);
        wait_for("one wake releases address waiter", threads[0]);
        expect_address_timeout(&api, waits[0].address, &compare_one, sizeof(compare_one),
                               "wake is not sticky after waiter unregisters");
        InterlockedExchange(waits[1].address, 1);
        api.wake_all(waits[1].address);
        expect("one wake-all releases both address waiters",
               WaitForMultipleObjects(ARRAYSIZE(threads) - 1, threads + 1, TRUE, DEADLINE), WAIT_OBJECT_0);
        for (i = 0; i < ARRAYSIZE(waits); ++i)
        {
            CloseHandle(threads[i]);
            CloseHandle(waits[i].ready);
        }
    }
    require(VirtualFree(pages, 0, MEM_RELEASE), "free address wait pages");
}

struct srw_race
{
    SRWLOCK lock;
    HANDLE ready, leave;
    LONG owners; /* Independent check: -1 for a writer, otherwise the reader count. */
    BOOL check_owners;
    DWORD value, inverse;
};

static DWORD WINAPI srw_writer(void *arg)
{
    struct srw_race *race = arg;
    unsigned i;

    expect("SRW owner excludes a writer", TryAcquireSRWLockExclusive(&race->lock), FALSE);
    signal_event(race->ready);
    for (i = 0; i < ROUNDS; ++i)
    {
        AcquireSRWLockExclusive(&race->lock);
        if (race->check_owners)
            expect("SRW writer is the only owner", InterlockedExchange(&race->owners, -1), 0);
        ++race->value;
        race->inverse = ~race->value;
        if (race->check_owners) InterlockedExchange(&race->owners, 0);
        ReleaseSRWLockExclusive(&race->lock);
    }
    return 0;
}

static DWORD WINAPI srw_reader(void *arg)
{
    struct srw_race *race = arg;
    unsigned i;

    expect("SRW writer excludes readers", TryAcquireSRWLockShared(&race->lock), FALSE);
    signal_event(race->ready);
    for (i = 0; i < ROUNDS; ++i)
    {
        AcquireSRWLockShared(&race->lock);
        if (race->check_owners)
            require(InterlockedIncrement(&race->owners) > 0, "SRW reader excludes writers");
        expect("SRW reader sees a consistent pair", race->inverse, ~race->value);
        if (race->check_owners) InterlockedDecrement(&race->owners);
        ReleaseSRWLockShared(&race->lock);
    }
    return 0;
}

static DWORD WINAPI srw_second_reader(void *arg)
{
    struct srw_race *race = arg;

    AcquireSRWLockShared(&race->lock);
    expect("two simultaneous SRW readers", InterlockedIncrement(&race->owners), 2);
    signal_event(race->ready);
    wait_for("release second SRW reader", race->leave);
    expect("second reader leaves first", InterlockedDecrement(&race->owners), 1);
    ReleaseSRWLockShared(&race->lock);
    return 0;
}

static void test_srw_locks(void)
{
    enum { WRITERS = 2, READERS = 2 };
    struct srw_race race = {.lock = SRWLOCK_INIT, .ready = event(NULL, FALSE, FALSE),
                            .leave = event(NULL, FALSE, FALSE)};
    HANDLE threads[WRITERS + READERS];
    unsigned pass, i;

    /* Run once with the ownership checker and once without its extra barriers. */
    for (pass = 0; pass < 2; ++pass)
    {
        race.check_owners = !pass;
        AcquireSRWLockExclusive(&race.lock);
        race.owners = -1;
        for (i = 0; i < ARRAYSIZE(threads); ++i)
        {
            threads[i] = start(i < READERS ? srw_reader : srw_writer, &race);
            wait_for("SRW waiter readiness", race.ready);
        }
        give_waiter_a_turn();
        race.inverse = ~race.value;
        race.owners = 0;
        ReleaseSRWLockExclusive(&race.lock);
        for (i = 0; i < ARRAYSIZE(threads); ++i) join("SRW waiter after writer release", threads[i]);
        expect("SRW writers completed", race.value, (pass + 1) * WRITERS * ROUNDS);
    }

    /* Admit both readers before starting a writer. Only the last reader
     * may let the waiting writer enter. */
    race.check_owners = TRUE;
    AcquireSRWLockShared(&race.lock);
    InterlockedIncrement(&race.owners);
    threads[1] = start(srw_second_reader, &race);
    wait_for("second SRW reader entered", race.ready);
    threads[0] = start(srw_writer, &race);
    wait_for("SRW writer behind readers", race.ready);
    signal_event(race.leave);
    join("second SRW reader left", threads[1]);
    expect("remaining SRW reader excludes writer", WaitForSingleObject(threads[0], 1), WAIT_TIMEOUT);
    expect("SRW shared owner sees every increment", race.value, 2 * WRITERS * ROUNDS);
    InterlockedDecrement(&race.owners);
    ReleaseSRWLockShared(&race.lock);
    join("SRW writer after last reader release", threads[0]);
    expect("SRW final writer completed", race.value, (2 * WRITERS + 1) * ROUNDS);
    CloseHandle(race.leave);
    CloseHandle(race.ready);
}

struct thread_alert
{
    LONG (WINAPI *send)(HANDLE);
    HANDLE target, request, sent;
};

static DWORD WINAPI alert_sender(void *arg)
{
    struct thread_alert *a = arg;
    unsigned i;

    for (i = 0; i < ROUNDS; ++i)
    {
        wait_for("thread alert request", a->request);
        if (i & 1) give_waiter_a_turn();
        expect("send thread alert", a->send(a->target), 0);
        signal_event(a->sent);
    }
    return 0;
}

static void test_thread_alerts(void)
{
    enum { alerted = 0x101 }; /* STATUS_ALERTED */
    HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
    LONG (WINAPI *wait_alert)(const void *, const LARGE_INTEGER *);
    struct thread_alert a;
    LARGE_INTEGER zero = {0}, limit;
    HANDLE sender;
    unsigned i;

    a.send = (LONG (WINAPI *)(HANDLE))GetProcAddress(ntdll, "NtAlertThreadByThreadId");
    wait_alert = (LONG (WINAPI *)(const void *, const LARGE_INTEGER *))GetProcAddress(ntdll, "NtWaitForAlertByThreadId");
    require(a.send && wait_alert, "resolve thread alerts");
    a.target = (HANDLE)(ULONG_PTR)GetCurrentThreadId();
    a.request = event(NULL, FALSE, FALSE);
    a.sent = event(NULL, FALSE, FALSE);
    sender = start(alert_sender, &a);

    /* Clear any earlier spurious address wake. Two early alerts are one notification. */
    wait_alert(NULL, &zero);
    expect("early alert", a.send(a.target), 0);
    expect("duplicate early alert", a.send(a.target), 0);
    expect("consume pending alert", wait_alert(NULL, NULL), alerted);
    expect("alerts coalesce", wait_alert(NULL, &zero), WAIT_TIMEOUT);
    limit.QuadPart = -10000;
    expect("arm then time out", wait_alert(NULL, &limit), WAIT_TIMEOUT);
    for (i = 0; i < ROUNDS; ++i)
    {
        LONG status;

        /* A short deadline may win the race; then the notification must
         * still be waiting once the sender has finished. */
        limit.QuadPart = -10000LL * (i % 4 == 1 ? 1 : DEADLINE);
        signal_event(a.request);
        status = wait_alert(NULL, &limit);
        wait_for("thread alert delivered", a.sent);
        if (status == WAIT_TIMEOUT && i % 4 == 1)
            expect("late alert survives timeout", wait_alert(NULL, &zero), alerted);
        else
            expect("receive thread alert", status, alerted);
        expect("alert consumed once", wait_alert(NULL, &zero), WAIT_TIMEOUT);
    }
    join("thread alert sender", sender);
    CloseHandle(a.request);
    CloseHandle(a.sent);
}

static DWORD WINAPI watchdog(void *arg)
{
    (void)arg;
    Sleep(20000);
    fprintf(stderr, "msync: watchdog expired (a wait did not honor its deadline)\n");
    TerminateProcess(GetCurrentProcess(), 1);
    return 1;
}

int main(int argc, char **argv)
{
    CloseHandle(start(watchdog, NULL));
    if (argc == 5 && !strcmp(argv[1], "--child")) return child(argv + 2);
    if (argc != 1)
    {
        fprintf(stderr, "usage: msync.exe\n");
        return 1;
    }
    test_handoff();
    test_timeouts_and_mixed_waiters();
    test_abandonment(FALSE, FALSE);
    test_abandonment(FALSE, TRUE);
    test_abandonment(TRUE, FALSE);
    test_abandonment(TRUE, TRUE);
    test_cross_process();
    test_alertable();
    test_event_modes();
    test_wait_any_poll();
    test_wait_any_abandonment();
    test_wait_all_poll();
    test_handle_lifetime_and_access();
    test_recursive_mutex();
    test_semaphore_limit();
    test_mixed_semaphore_waiters();
    test_address_waits();
    test_srw_locks();
    test_thread_alerts();
    puts("msync: ok");
    return 0;
}

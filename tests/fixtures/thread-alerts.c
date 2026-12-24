/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Compile the two USE_FUTEX branches against one thread's alert word.
 * Run nested calls at precise boundaries rather than relying on a scheduler. */
#include <assert.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <time.h>

typedef int32_t LONG;
typedef int64_t LONGLONG;
typedef uint64_t ULONGLONG;
typedef struct { LONGLONG QuadPart; } LARGE_INTEGER;
#define TIMEOUT_INFINITE INT64_MAX
#define TICKSPERSEC 10000000
#define STATUS_SUCCESS 0
#define STATUS_ALERTED 0x101
#define STATUS_TIMEOUT 0x102
#define MSYNC_COUNT(stat) ((void)0)

/* @states */
static struct { LONG futex; } word, *entry = &word;
static const LARGE_INTEGER zero = {0}, expired = {1}, future = {3};
static unsigned parks, wakes;
static int consume_in_gap;
static enum { BEFORE_PARK, AT_TIMEOUT, NESTED_TIMEOUT } scenario;
static int wait_alert(const LARGE_INTEGER *timeout);

/* The fake clock always reads 2. */
static ULONGLONG get_absolute_timeout(const LARGE_INTEGER *t)
{
    return t->QuadPart < 0 ? 2 - t->QuadPart : t->QuadPart;
}

static LONGLONG update_timeout(ULONGLONG end) { return end > 2 ? end - 2 : 0; }

static LONG InterlockedExchange(LONG *ptr, LONG value)
{
    LONG old = *ptr;
    *ptr = value;
    return old;
}

static LONG InterlockedCompareExchange(LONG *ptr, LONG value, LONG expected)
{
    LONG old = *ptr;
    if (old == expected) *ptr = value;
    /* Interrupt after the failed arm, before the outer wait can consume. */
    if (consume_in_gap && value == ALERT_ARMED && old == ALERT_PENDING)
    {
        consume_in_gap = 0;
        assert(wait_alert(&zero) == STATUS_ALERTED);
    }
    return old;
}

static void futex_wake_one(LONG *ptr)
{
    assert(*ptr == ALERT_PENDING);
    ++wakes;
}

static int send_alert(void)
{
    /* @NtAlertThreadByThreadId */
}

static int futex_wait(LONG *ptr, int expected, struct timespec *timeout)
{
    assert(++parks <= 2 && expected == ALERT_ARMED && *ptr == expected);
    if (scenario == NESTED_TIMEOUT && parks == 1)
    {
        assert(wait_alert(&zero) == STATUS_TIMEOUT && *ptr == ALERT_ARMED);
        assert(wait_alert(&expired) == STATUS_TIMEOUT && *ptr == ALERT_IDLE);
        errno = EINTR;
        return -1;
    }
    assert(send_alert() == STATUS_SUCCESS);
    assert(send_alert() == STATUS_SUCCESS);
    assert(*ptr != expected && wakes == 1);
    if (scenario == AT_TIMEOUT)
    {
        assert(timeout && !timeout->tv_sec && timeout->tv_nsec == 100);
        errno = ETIMEDOUT;
    }
    else errno = EAGAIN; /* The compare sees the notification before sleeping. */
    return -1;
}

static int wait_alert(const LARGE_INTEGER *timeout)
{
    /* @NtWaitForAlertByThreadId */
}

int main(void)
{
    assert(send_alert() == STATUS_SUCCESS && send_alert() == STATUS_SUCCESS);
    assert(wait_alert(NULL) == STATUS_ALERTED && wait_alert(&zero) == STATUS_TIMEOUT);
    assert(!parks && !wakes);

    consume_in_gap = 1;
    assert(send_alert() == STATUS_SUCCESS);
    assert(wait_alert(&expired) == STATUS_TIMEOUT && !consume_in_gap);
    assert(!parks && !wakes && word.futex == ALERT_IDLE);

    scenario = BEFORE_PARK;
    assert(wait_alert(NULL) == STATUS_ALERTED && parks == 1 && wakes == 1);
    assert(wait_alert(&zero) == STATUS_TIMEOUT);

    parks = wakes = 0;
    scenario = AT_TIMEOUT;
    assert(wait_alert(&future) == STATUS_TIMEOUT && parks == 1 && wakes == 1);
    assert(wait_alert(&zero) == STATUS_ALERTED && wait_alert(&zero) == STATUS_TIMEOUT);

    parks = wakes = 0;
    scenario = NESTED_TIMEOUT;
    assert(wait_alert(NULL) == STATUS_ALERTED && parks == 2 && wakes == 1);
    assert(word.futex == ALERT_IDLE);
    puts("thread alerts: coalescing, nested consumption, re-arm and timeout races passed");
    return 0;
}

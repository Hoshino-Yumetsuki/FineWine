/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Linux x86_64: compile with cc and run directly, or use FEX-Darwin.
 * RT is the installed runner. Set work to an absolute private directory.
 *
 * mkdir -p "$work/home" "$work/bin" "$work/tmp" "$work/shm"
 * zig cc -target x86_64-linux-gnu.2.35 -std=c11 -O2 -Wall -Wextra -Werror \
 *   tests/runtime/epoll-delivery.c -o "$work/bin/epoll-delivery"
 * env -i HOME="$work/home" PATH=/usr/bin:/bin FEXDARWIN_LKD=1 \
 *   FEXDARWIN_ROOT="$RT/sysroot" FEXDARWIN_ROOT_RO=1 \
 *   FEXDARWIN_BIND="/home/user=$work/bin:ro" LKD_HOST_TMP="$work/tmp" \
 *   LKD_HOST_SHM="$work/shm" "$RT/bin/fexdarwin-run" --cwd /home/user \
 *   --env HOME=/home/user --env USER=user --env PATH=/bin:/usr/bin \
 *   /home/user/epoll-delivery
 */
#define _GNU_SOURCE
#include <errno.h>
#include <err.h>
#include <inttypes.h>
#include <poll.h>
#include <stdbool.h>
#include <stdio.h>
#include <sys/epoll.h>
#include <sys/socket.h>
#include <unistd.h>

enum { COUNT = 11, WINDOW = 73 };
static int ep, pairs[WINDOW][2], npairs;
static uint64_t base;

static int checked(int rc, const char *name)
{
    if (rc < 0) err(1, "%s", name);
    return rc;
}
#define CALL(fn, ...) checked(fn(__VA_ARGS__), #fn)

static void setup(int count)
{
    ep = CALL(epoll_create1, 0);
    npairs = count;
    for (int i = 0; i < npairs; i++)
        CALL(socketpair, AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK, 0, pairs[i]);
}

static void teardown(void)
{
    CALL(close, ep);
    for (int i = 0; i < npairs; i++) {
        CALL(close, pairs[i][0]);
        if (pairs[i][1] >= 0) CALL(close, pairs[i][1]);
    }
}

static int nest(void)
{
    int outer = CALL(epoll_create1, 0);
    struct epoll_event e = { .events = EPOLLIN, .data.fd = ep };
    CALL(epoll_ctl, outer, EPOLL_CTL_ADD, ep, &e);
    return outer;
}

static void watch(int op, uint32_t events)
{
    base += UINT64_C(1) << 32; /* Distinguish stale data after MOD. */
    for (int i = 0; i < npairs; i++) {
        struct epoll_event e = { .events = events, .data.u64 = base + i };
        CALL(epoll_ctl, ep, op, pairs[i][0], &e);
    }
}

static void fill(void)
{
    for (int i = 0; i < npairs; i++)
        if (CALL(write, pairs[i][1], "x", 1) != 1) errx(1, "short write on pair %d", i);
}

static void drain(void)
{
    char c;
    for (int i = 0; i < npairs; i++)
        if (CALL(read, pairs[i][0], &c, 1) != 1 || c != 'x') errx(1, "bad read on pair %d", i);
}

static void quiet(const char *phase)
{
    struct epoll_event e;
    if (CALL(epoll_wait, ep, &e, 1, 0))
        errx(1, "%s: unexpected data=%#" PRIx64 " events=%#x", phase, e.data.u64, e.events);
}

static void check_poll(const char *phase, int fd, short events, bool ready)
{
    struct pollfd p = { .fd = fd, .events = events };
    int n = CALL(poll, &p, 1, 0);
    if (n != ready || p.revents != (ready ? events : 0))
        errx(1, "%s: poll returned %d revents=%#x, expected %#x",
             phase, n, p.revents, ready ? events : 0);
}

/* All writes completed before the first wait. Leave the sockets untouched
 * between batches so a second write cannot hide a lost edge. */
static void collect(const char *phase, int limit, uint32_t expected)
{
    struct epoll_event events[WINDOW];
    bool seen[WINDOW] = { false };
    for (int total = 0; total < npairs; ) {
        int n = CALL(epoll_wait, ep, events, limit, 0);
        if (!n || n > limit)
            errx(1, "%s: maxevents=%d returned %d after %d/%d", phase, limit, n, total, npairs);
        for (int i = 0; i < n; i++) {
            uint64_t id = events[i].data.u64 - base;
            if (id >= (uint64_t)npairs || seen[id] || events[i].events != expected)
                errx(1, "%s: invalid or duplicate data=%#" PRIx64 " events=%#x (expected %#x)",
                     phase, events[i].data.u64, events[i].events, expected);
            seen[id] = true;
        }
        total += n;
    }
}

static void take_one(const char *phase, uint32_t expected)
{
    struct epoll_event e;
    if (CALL(epoll_wait, ep, &e, 1, 0) != 1 || e.data.u64 - base >= (uint64_t)npairs ||
        e.events != expected)
        errx(1, "%s: expected one current event with mask %#x", phase, expected);
}

static void saved_drain(bool nested)
{
    const char *phase = nested ? "nested saved edge" : "direct saved edge";
    setup(2);
    int observer = nested ? nest() : ep;

    /* Keep both filters registered, but leave no writable direction that
     * could legitimately keep a saved event ready after the input drains. */
    static const char filler[16384];
    for (int i = 0; i < npairs; i++) {
        int fd = pairs[i][0];
        while (write(fd, filler, sizeof(filler)) > 0) {}
        if (errno != EAGAIN) err(1, "%s: filling send buffer", phase);
        struct pollfd p = { .fd = fd, .events = POLLOUT };
        if (CALL(poll, &p, 1, 0)) errx(1, "%s: pair %d still writable", phase, i);
    }
    watch(EPOLL_CTL_ADD, EPOLLIN | EPOLLOUT | EPOLLET);
    fill();
    take_one(phase, EPOLLIN);
    check_poll(phase, observer, POLLIN, true);
    drain();
    /* Observe before an inner wait can discard the undelivered edge. */
    check_poll(phase, observer, POLLIN, false);
    if (nested) {
        struct epoll_event e;
        if (CALL(epoll_wait, observer, &e, 1, 0))
            errx(1, "%s: outer epoll ready after drain", phase);
        CALL(close, observer);
    }
    quiet(phase);
    teardown();
}

static void sparse_delivery(void)
{
    /* Straddle two word boundaries and leave idle slots past the last
     * ready watch, so a scan must wrap through a partial word. */
    static const int slots[] = { 0, 63, 64, 127, 128, 131 };
    enum { IDLE = 128 };
    int idle[IDLE];
    setup(sizeof(slots) / sizeof(slots[0]));
    for (int i = 0; i < IDLE; i += 2)
        CALL(socketpair, AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK, 0, &idle[i]);

    base += UINT64_C(1) << 32;
    for (int slot = 0, next = 0; slot < IDLE + npairs; slot++) {
        struct epoll_event e = { .events = EPOLLIN, .data.u64 = UINT64_MAX };
        int fd;
        if (next < npairs && slot == slots[next]) {
            e.data.u64 = base + next;
            fd = pairs[next++][0];
        } else {
            fd = idle[slot - next];
        }
        CALL(epoll_ctl, ep, EPOLL_CTL_ADD, fd, &e);
    }
    quiet("sparse idle");
    fill();
    check_poll("sparse level", ep, POLLIN, true);
    collect("sparse level", 1, EPOLLIN);
    collect("sparse level wrap", 1, EPOLLIN);

    /* Peek before taking a single edge so the remaining edges must
     * survive in the ready set without another write. */
    watch(EPOLL_CTL_MOD, EPOLLIN | EPOLLET | EPOLLONESHOT);
    check_poll("sparse saved edges", ep, POLLIN, true);
    collect("sparse saved edges", 1, EPOLLIN);
    check_poll("sparse edges consumed", ep, POLLIN, false);
    quiet("sparse disabled");
    watch(EPOLL_CTL_MOD, EPOLLOUT | EPOLLONESHOT);
    collect("sparse rearm", 1, EPOLLOUT);
    quiet("sparse rearm delivered");

    /* Leave the original byte unread when each peer shuts down its writer. */
    for (int i = 0; i < npairs; i++) CALL(shutdown, pairs[i][1], SHUT_WR);
    watch(EPOLL_CTL_MOD, EPOLLRDHUP | EPOLLONESHOT);
    collect("sparse unread shutdown", 1, EPOLLRDHUP);
    quiet("sparse shutdown delivered");

    teardown();
    for (int i = 0; i < IDLE; i++) CALL(close, idle[i]);
}

static void hangup_level(uint32_t interest)
{
    const uint32_t expected = interest ? EPOLLRDHUP : EPOLLHUP;
    setup(1);
    int outer = nest();
    watch(EPOLL_CTL_ADD, interest);
    fill();
    quiet("unrequested input");
    check_poll("unrequested input", ep, POLLIN, false);
    check_poll("nested unrequested input", outer, POLLIN, false);
    drain();

    if (interest) CALL(shutdown, pairs[0][1], SHUT_WR);
    else CALL(shutdown, pairs[0][0], SHUT_RDWR);
    take_one("first hangup", expected);
    check_poll("nested level hangup", outer, POLLIN, true);
    check_poll("level hangup", ep, POLLIN, true);
    take_one("repeated hangup", expected);

    watch(EPOLL_CTL_MOD, interest | EPOLLONESHOT);
    take_one("one-shot hangup", expected);
    quiet("disabled hangup");
    watch(EPOLL_CTL_MOD, interest | EPOLLET);
    take_one("edge hangup", expected);
    quiet("consumed hangup edge");
    watch(EPOLL_CTL_MOD, interest);
    take_one("level hangup after MOD", expected);
    watch(EPOLL_CTL_DEL, 0);
    check_poll("nested hangup after DEL", outer, POLLIN, false);
    quiet("hangup after DEL");
    CALL(close, outer);
    teardown();
}

/* Observe shutdown before draining the byte, either by waiting on epoll
 * or by polling it without consuming the event. */
static void unread_hangup(uint32_t expected, bool peek)
{
    const uint32_t interest = expected & EPOLLRDHUP; /* HUP is implicit. */
    setup(1);
    watch(EPOLL_CTL_ADD, interest);
    fill();
    if (expected & EPOLLHUP) {
        CALL(close, pairs[0][1]);
        pairs[0][1] = -1;
    } else {
        CALL(shutdown, pairs[0][1], SHUT_WR);
    }

    if (peek) check_poll("hangup with unread byte", ep, POLLIN, true);
    else take_one("hangup with unread byte", expected);
    drain();
    take_one(peek ? "hangup after poll and drain" : "hangup after wait and drain", expected);
    take_one("repeated hangup after drain", expected);
    watch(EPOLL_CTL_MOD, interest);
    take_one("drained hangup after MOD", expected);
    take_one("repeated drained hangup after MOD", expected);
    teardown();
}

static void shutdown_direction(bool peer)
{
    setup(1);
    if (!peer) watch(EPOLL_CTL_ADD, EPOLLRDHUP);
    fill();
    CALL(shutdown, pairs[0][peer], SHUT_WR);
    check_poll(peer ? "peer SHUT_WR" : "local SHUT_WR", pairs[0][0], POLLRDHUP, peer);
    if (!peer) quiet("local SHUT_WR with unread byte");
    drain();
    if (!peer) quiet("local SHUT_WR after drain");
    teardown();
}

int main(void)
{
    const uint32_t both = EPOLLIN | EPOLLOUT;
    setup(COUNT);

    watch(EPOLL_CTL_ADD, EPOLLIN | EPOLLET);
    fill();
    collect("edge", 1, EPOLLIN);
    quiet("unread edge");
    drain();
    fill();
    collect("fresh edge", 3, EPOLLIN);
    quiet("unread fresh edge");

    /* Both directions are ready before MOD. Linux reports one combined
     * mask per watch, even when only one result slot is available. */
    watch(EPOLL_CTL_MOD, both | EPOLLET | EPOLLONESHOT);
    collect("one-shot", 1, both);
    quiet("one-shot delivered");
    drain();
    fill();
    quiet("one-shot disabled on fresh input");
    watch(EPOLL_CTL_MOD, both | EPOLLET | EPOLLONESHOT);
    collect("one-shot rearmed", COUNT, both);
    quiet("one-shot rearmed and delivered");

    watch(EPOLL_CTL_MOD, EPOLLIN);
    collect("level", COUNT, EPOLLIN);
    collect("level still readable", COUNT, EPOLLIN);
    drain();
    quiet("level drained");

    fill();
    watch(EPOLL_CTL_MOD, both | EPOLLET);
    collect("duplex edge", 1, both);
    quiet("unread duplex edge");
    fill(); /* A second write without draining must produce a new edge. */
    collect("fresh duplex edge", 3, both);
    quiet("unread fresh duplex edge");

    /* Check nested readiness with ten events still undelivered, before
     * replacing all watches with new data regardless of delivery order. */
    watch(EPOLL_CTL_MOD, both | EPOLLET);
    take_one("before MOD", both);
    int outer = nest();
    struct epoll_event e;
    if (CALL(epoll_wait, outer, &e, 1, 0) != 1 || e.data.fd != ep || e.events != EPOLLIN)
        errx(1, "nested epoll missed pending duplex edges");
    watch(EPOLL_CTL_MOD, both | EPOLLET);
    collect("duplex MOD while pending", 3, both);
    quiet("duplex MOD delivered");

    watch(EPOLL_CTL_MOD, both | EPOLLET);
    take_one("before DEL", both);
    watch(EPOLL_CTL_DEL, 0);
    if (CALL(epoll_wait, outer, &e, 1, 0))
        errx(1, "nested epoll still ready after DEL");
    CALL(close, outer);
    quiet("duplex DEL while pending");
    watch(EPOLL_CTL_ADD, both | EPOLLET);
    collect("duplex re-add", 1, both);
    quiet("duplex re-add delivered");
    teardown();

    hangup_level(0);
    hangup_level(EPOLLRDHUP);
    for (int peek = 0; peek < 2; peek++) {
        unread_hangup(EPOLLHUP | EPOLLRDHUP, peek);
        unread_hangup(EPOLLHUP, peek);
        unread_hangup(EPOLLRDHUP, peek);
    }
    shutdown_direction(true);
    shutdown_direction(false);
    saved_drain(false);
    saved_drain(true);
    sparse_delivery();

    /* Queue all 73 writable watches before any input. The two directions
     * can then fall in different 64-record host batches. */
    setup(WINDOW);
    watch(EPOLL_CTL_ADD, both | EPOLLET);
    fill();
    collect("duplex window", 17, both);
    quiet("unread duplex window");
    check_poll("unread duplex window", ep, POLLIN, false);
    fill();
    collect("fresh duplex window", 17, both);
    quiet("unread fresh duplex window");
    check_poll("unread fresh duplex window", ep, POLLIN, false);
    teardown();

    /* Queue all idle write events before input and shutdown. A full batch
     * of write events must not disable one-shot watches before they report EOF. */
    setup(WINDOW);
    watch(EPOLL_CTL_ADD, both | EPOLLRDHUP | EPOLLONESHOT);
    fill();
    for (int i = 0; i < npairs; i++) CALL(shutdown, pairs[i][1], SHUT_WR);
    collect("unread one-shot shutdown", 1, both | EPOLLRDHUP);
    quiet("disabled one-shot shutdown");
    watch(EPOLL_CTL_MOD, EPOLLRDHUP | EPOLLONESHOT);
    collect("rearmed unread one-shot shutdown", 17, EPOLLRDHUP);
    drain();
    quiet("disabled one-shot shutdown after drain");
    teardown();

    puts("epoll-delivery: PASS");
    return 0;
}

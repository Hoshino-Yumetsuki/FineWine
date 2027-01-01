/* SPDX-License-Identifier: MIT
 * Host-only test of the actual Neptune unixlib, without a display or Wine process.
 * cc -std=c11 -pthread -I<patched-wine>/dlls/nptunix fex-x64-wsipacing.c -o wsipacing
 * Run with each of: default, latch, off, before, after, isolation, wake, cancel, reuse,
 * stop, stop-before, stop-after. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "wsipacing:%d: %s\n", __LINE__, #x); exit(1); } } while (0)

/* Observe parking without guessing when a thread has reached the wait. */
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
static pthread_cond_t *parked;
static unsigned waits, timeouts, polls, sends, detaches, clears, broadcasts;
static int hold_send;
static enum action { QUEUE, DROP, FAIL, FAIL_DROP, FAIL_READ, FAIL_RETIRED, FAIL_ALLOC, FAIL_ATTACH } action;

static void signal_count(unsigned *counter)
{
    pthread_mutex_lock(&lock);
    ++*counter;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&lock);
}

static unsigned count(unsigned *counter)
{
    unsigned value;
    pthread_mutex_lock(&lock);
    value = *counter;
    pthread_mutex_unlock(&lock);
    return value;
}

static void await_count(unsigned *counter, unsigned target)
{
    pthread_mutex_lock(&lock);
    while (*counter < target) pthread_cond_wait(&changed, &lock);
    pthread_mutex_unlock(&lock);
}

static int observe_wait(pthread_cond_t *cond, pthread_mutex_t *mutex, const struct timespec *until)
{
    parked = cond; /* protected by the unixlib state lock */
    signal_count(&waits);
    int rc = pthread_cond_timedwait(cond, mutex, until);
    if (rc == ETIMEDOUT) ++timeouts;
    return rc;
}

static int observe_broadcast(pthread_cond_t *cond)
{
    if (cond == parked) ++broadcasts;
    return pthread_cond_broadcast(cond);
}

static int observe_poll(struct pollfd *fd, nfds_t n, int timeout)
{
    CHECK(n == 1 && timeout == 1000 && fd->events == POLLIN);
    signal_count(&polls);
    return poll(fd, n, timeout);
}

static void *frame_realloc(void *ptr, size_t size)
{
    if (action == FAIL_ALLOC) return NULL;
    return realloc(ptr, size);
}

static void *fake_open(const char *, int);
static void *fake_symbol(void *, const char *);
#define dlopen fake_open
#define dlsym fake_symbol
#define pthread_cond_timedwait observe_wait
#define pthread_cond_broadcast observe_broadcast
#define poll observe_poll
#define realloc frame_realloc
#include "npt_unix_wsi_wsd.c"
#undef realloc
#undef poll
#undef pthread_cond_timedwait
#undef pthread_cond_broadcast
#undef dlsym
#undef dlopen

static void (*released)(unsigned int, unsigned int, uint64_t);
static void (*presented)(unsigned int, uint64_t, uint64_t);
static void set_release(void (*fn)(unsigned int, unsigned int, uint64_t)) { released = fn; }
static void set_presented(void (*fn)(unsigned int, uint64_t, uint64_t)) { presented = fn; }
static void external(unsigned int id, BOOL32 on) { (void)id; (void)on; }
static uint64_t serial;
static uint64_t next_serial(void) { return __atomic_add_fetch(&serial, 1, __ATOMIC_RELAXED); }
static struct wsd_present last;
static uint64_t destroy_on_rect;

static void destroy(uint64_t handle)
{
    struct npt_unix_wsi_destroy_params p = { .wsi = handle };
    CHECK(npt_do_wsi_destroy(&p) == STATUS_SUCCESS);
}

static BOOL32 rect(unsigned int id, int *x, int *y, unsigned int *w, unsigned int *h)
{
    (void)id;
    if (destroy_on_rect) destroy(destroy_on_rect);
    *x = *y = 7;
    *w = *h = 1;
    return 0; /* fallback to the swapchain size */
}

static BOOL32 send_message(unsigned int type, const void *data, unsigned int size, int fd)
{
    const struct wsd_present_region *r = data;
    if (type == WSD_BUFFER_ATTACH) return fd >= 0 && !(action == FAIL_ATTACH && fd == 4);
    if (type == WSD_BUFFER_DETACH) { signal_count(&detaches); return 1; }
    CHECK(type == WSD_PRESENT_REGION && size == sizeof(*r) && fd == -1);
    if (!r->present.buffer_id) { signal_count(&clears); return 1; }
    CHECK(r->width == 320 && r->height == 200 && !r->x && !r->y);
    pthread_mutex_lock(&lock);
    last = r->present;
    ++sends;
    pthread_cond_broadcast(&changed);
    while (hold_send) pthread_cond_wait(&changed, &lock);
    pthread_mutex_unlock(&lock);
    switch (action) {
    case DROP:
    case FAIL_DROP:
    case FAIL_READ:
        released(r->present.buffer_id, action == FAIL_READ, r->present.serial);
        return action == DROP;
    case FAIL_RETIRED:
        presented(r->present.buffer_id, r->present.serial, 0);
        return 0;
    case FAIL: return 0;
    default: return 1;
    }
}

static void *fake_open(const char *name, int flags)
{
    CHECK(!strcmp(name, "wineobelisk.so") && (flags & RTLD_NOLOAD));
    return &serial;
}

static void *fake_symbol(void *module, const char *name)
{
    CHECK(module == &serial);
    if (!strcmp(name, "obelisk_wsd_set_release_listener")) return set_release;
    if (!strcmp(name, "obelisk_wsd_set_presented_listener")) return set_presented;
    if (!strcmp(name, "obelisk_wsd_next_serial")) return next_serial;
    if (!strcmp(name, "obelisk_wsd_set_external")) return external;
    if (!strcmp(name, "obelisk_wsd_send")) return send_message;
    if (!strcmp(name, "obelisk_wsd_client_rect")) return rect;
    return NULL;
}

static uint64_t create(unsigned int window)
{
    struct npt_unix_wsi_init_params p = { .x11_window = window, .num_images = 2, .fds = { 3, 4 },
        .strides = { 1280, 1280 }, .width = 320, .height = 200 };
    CHECK(npt_do_wsi_init(&p) == STATUS_SUCCESS && !p.result && p.wsi && released && presented);
    return p.wsi;
}

static struct wsi_state snapshot(uint64_t handle)
{
    struct wsi_state value;
    pthread_mutex_lock(&g_lock);
    CHECK(state_of(handle));
    value = *state_of(handle);
    pthread_mutex_unlock(&g_lock);
    return value;
}

static void *submit(void *arg)
{
    CHECK(npt_do_wsi_present(arg) == STATUS_SUCCESS);
    return NULL;
}

static struct wsd_present push(uint64_t handle, unsigned int image, unsigned int sync)
{
    struct npt_unix_wsi_present_params p = { .wsi = handle, .image_index = image, .sync_interval = sync, .wait_fence_fd = -1 };
    submit(&p);
    CHECK(!p.result && !p.wait_fence_consumed);
    return last;
}

static void *drain_thread(void *arg)
{
    CHECK(npt_do_wsi_drain(arg) == STATUS_SUCCESS);
    return NULL;
}

static void drain(uint64_t handle, unsigned int a, unsigned int b)
{
    struct npt_unix_wsi_drain_params p = { .wsi = handle };
    drain_thread(&p);
    CHECK(!p.result && p.released_count[0] == a && p.released_count[1] == b);
}

static pthread_t start(void *(*fn)(void *), void *arg, unsigned *counter)
{
    unsigned target = count(counter) + 1;
    pthread_t thread;
    CHECK(!pthread_create(&thread, NULL, fn, arg));
    await_count(counter, target);
    return thread;
}

static void resume_send(void)
{
    pthread_mutex_lock(&lock);
    hold_send = 0;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&lock);
}

static void mailbox(void)
{
    uint64_t h = create(1);
    struct wsd_present a, b, delayed[64];
    struct npt_unix_wsi_present_params p = { .wsi = h, .wait_fence_fd = -1, .sync_interval = 1 };
    action = DROP; /* Complete inside send, as when the listener beats the WSI worker. */
    for (unsigned i = 0; i < 512; ++i) push(h, i % 2, i % 3);
    drain(h, 256, 256);
    CHECK(!snapshot(h).in_flight && !snapshot(h).stat_presented && !count(&waits));
    drain(h, 0, 0);
    action = QUEUE;
    a = push(h, 0, 0);
    released(a.buffer_id, 1, a.serial);
    drain(h, 1, 0);
    CHECK(snapshot(h).in_flight == 1);
    b = push(h, 0, 0);
    CHECK(a.buffer_id == b.buffer_id && a.serial != b.serial);
    presented(a.buffer_id, a.serial, 7);
    presented(a.buffer_id, a.serial, 7);
    released(a.buffer_id, 0, a.serial);
    released(b.buffer_id ^ 1, 0, b.serial);
    presented(b.buffer_id, b.serial + 1, 10);
    CHECK(snapshot(h).in_flight == 1 && snapshot(h).stat_presented == 1);
    presented(b.buffer_id, b.serial, 0);
    CHECK(!snapshot(h).in_flight && snapshot(h).stat_presented == 1);
    drain(h, 0, 0);
    released(b.buffer_id, 1, b.serial);
    released(b.buffer_id, 1, b.serial);
    drain(h, 1, 0);
    for (int i = 0; i < 64; ++i) {
        delayed[i] = push(h, i % 2, 0);
        released(delayed[i].buffer_id, 1, delayed[i].serial);
    }
    CHECK(snapshot(h).in_flight == 64);
    for (int i = 63; i >= 0; --i) presented(delayed[i].buffer_id, delayed[i].serial, 1);
    drain(h, 32, 32);
    CHECK(!snapshot(h).in_flight && snapshot(h).stat_presented == 65);
    a = push(h, 1, 0);
    action = FAIL;
    submit(&p);
    CHECK(p.result == -1 && snapshot(h).in_flight == 1);
    drain(h, 1, 0);
    released(last.buffer_id, 0, last.serial);
    drain(h, 0, 0);
    released(a.buffer_id, 0, a.serial);
    CHECK(!snapshot(h).in_flight);
    drain(h, 0, 1);
    action = QUEUE;
    destroy(h);
}

/* The producer has already taken image 1. Like the guest drain worker, wait
 * for its return independently of the worker that sees the present error. */
static void failed_present(enum action fault)
{
    int attempted = fault != FAIL_ALLOC && fault != FAIL_ATTACH;
    unsigned before = count(&sends), wakes = broadcasts;
    action = fault;
    uint64_t h = create(1);
    struct npt_unix_wsi_present_params p = { .wsi = h, .image_index = 1, .sync_interval = 1, .wait_fence_fd = -1 };
    struct npt_unix_wsi_drain_params d = { .wsi = h, .timeout_ms = 5000 };
    pthread_t drainer = start(drain_thread, &d, &waits);

    submit(&p);
    CHECK(p.result == -1 && count(&sends) == before + attempted);
    CHECK(broadcasts > wakes); /* don't let a timeout substitute for the wake */
    CHECK(!pthread_join(drainer, NULL));
    CHECK(!d.result && !d.released_count[0] && d.released_count[1] == 1);
    CHECK(!snapshot(h).presents && !snapshot(h).in_flight && !snapshot(h).stat_presented);
    struct wsd_present rejected = last;
    action = QUEUE;
    if (fault == FAIL_ATTACH) {
        p.image_index = UINT32_MAX; /* not a pool image: no return owed */
        submit(&p);
        CHECK(p.result == -1 && count(&sends) == before);
        drain(h, 0, 0);
        destroy(h);
        h = create(1); /* attach is attempted only at init */
    }
    struct wsd_present next = push(h, 1, 0);
    if (attempted) {
        released(rejected.buffer_id, 0, rejected.serial);
        presented(rejected.buffer_id, rejected.serial, 1);
    }
    drain(h, 0, 0);
    CHECK(snapshot(h).in_flight == 1 && !snapshot(h).stat_presented);
    released(next.buffer_id, 1, next.serial);
    presented(next.buffer_id, next.serial, 1);
    drain(h, 0, 1);
    CHECK(!snapshot(h).in_flight && snapshot(h).stat_presented == 1);
    destroy(h);
}

static void fence(void)
{
    int fds[2];
    uint64_t h = create(1), start_ns;
    struct npt_unix_wsi_present_params p = { .wsi = h };
    unsigned before = count(&sends);
    pthread_t thread;
    CHECK(!pipe(fds));
    p.wait_fence_fd = fds[0];
    thread = start(submit, &p, &polls);
    CHECK(count(&sends) == before);
    destroy(h);
    h = create(1);
    CHECK(write(fds[1], "!", 1) == 1);
    CHECK(!pthread_join(thread, NULL));
    CHECK(p.result == -1 && p.wait_fence_consumed && count(&sends) == before && !snapshot(h).presents);
    CHECK(fcntl(fds[0], F_GETFD) == -1 && errno == EBADF);
    close(fds[1]);
    CHECK(!pipe(fds));
    p.wsi = h;
    p.wait_fence_fd = fds[0];
    start_ns = now_ns();
    submit(&p);
    CHECK(now_ns() - start_ns >= 990000000 && !p.result && p.wait_fence_consumed);
    CHECK(fcntl(fds[0], F_GETFD) == -1 && errno == EBADF);
    CHECK(count(&sends) == before + 1 && snapshot(h).in_flight == 1 && !snapshot(h).stat_presented);
    close(fds[1]);
    drain(h, 0, 0);
    released(last.buffer_id, 0, last.serial);
    drain(h, 1, 0);
    CHECK(!pipe(fds));
    p.wait_fence_fd = fds[0];
    thread = start(submit, &p, &polls);
    CHECK(count(&sends) == before + 1);
    CHECK(write(fds[1], "!", 1) == 1);
    CHECK(!pthread_join(thread, NULL) && !p.result && p.wait_fence_consumed);
    CHECK(count(&sends) == before + 2 && snapshot(h).in_flight == 1);
    CHECK(fcntl(fds[0], F_GETFD) == -1 && errno == EBADF);
    close(fds[1]);
    released(last.buffer_id, 1, last.serial);
    presented(last.buffer_id, last.serial, 1);
    drain(h, 1, 0);
    destroy(h);
}

static void lifetime(void)
{
    uint64_t h = create(1), replacement;
    unsigned before = count(&sends), n, c;
    struct npt_unix_wsi_present_params p = { .wsi = h, .sync_interval = 1, .wait_fence_fd = -1 };
    struct npt_unix_wsi_drain_params d = { .timeout_ms = 5000 };
    struct wsd_present old;
    pthread_t t, drainer;
    destroy_on_rect = h;
    submit(&p);
    CHECK(p.result == -1 && count(&sends) == before);
    destroy_on_rect = 0;
    d.wsi = p.wsi = h = create(1);
    drain(h, 0, 0);
    drainer = start(drain_thread, &d, &waits);
    t = start(submit, &p, &waits);
    old = last;
    destroy(h);
    replacement = create(1);
    CHECK(!pthread_join(t, NULL) && !pthread_join(drainer, NULL));
    CHECK(p.result == -1 && d.result == -1);
    released(old.buffer_id, 0, old.serial);
    presented(old.buffer_id, old.serial, 1);
    CHECK(!snapshot(replacement).stat_presented && !snapshot(replacement).presents);
    drain(replacement, 0, 0);
    n = count(&detaches);
    c = count(&clears);
    p.wsi = replacement;
    hold_send = 1;
    action = FAIL;
    t = start(submit, &p, &sends);
    destroy(replacement);
    h = create(1);
    CHECK(count(&detaches) == n);
    resume_send();
    CHECK(!pthread_join(t, NULL) && p.result == -1);
    CHECK(count(&detaches) == n + 2 && count(&clears) == c && !snapshot(h).in_flight);
    drain(h, 0, 0);
    action = QUEUE;
    destroy(h);
}

static void reclaim(void)
{
    uint64_t handles[NPT_WSI_MAX_STATES];
    struct npt_unix_wsi_present_params p = { .wsi = create(1), .sync_interval = 1, .wait_fence_fd = -1 };
    pthread_t t = start(submit, &p, &waits);
    struct wsd_present stale = last;
    for (unsigned i = 0; i < NPT_WSI_MAX_STATES; ++i) handles[i] = create(1);
    CHECK(!pthread_join(t, NULL) && p.result == -1);
    released(stale.buffer_id, 0, stale.serial);
    presented(stale.buffer_id, stale.serial, 1);
    for (unsigned i = 0; i < NPT_WSI_MAX_STATES; ++i) {
        CHECK(!snapshot(handles[i]).stat_presented && !snapshot(handles[i]).in_flight);
        drain(handles[i], 0, 0);
        destroy(handles[i]);
    }
}

static void isolation(void)
{
    uint64_t a = create(1), b = create(2);
    struct npt_unix_wsi_drain_params d = { .wsi = a, .timeout_ms = 5000 };
    pthread_t t = start(drain_thread, &d, &waits);
    action = DROP;
    for (int i = 0; i < 512; ++i) push(b, i % 2, 0);
    pthread_mutex_lock(&g_lock);
    fprintf(stderr, "broadcasts to unrelated drain: %u\n", broadcasts);
    CHECK(!broadcasts);
    pthread_mutex_unlock(&g_lock);
    push(a, 1, 0);
    CHECK(!pthread_join(t, NULL) && !d.result && d.released_count[1] == 1);
    drain(b, 256, 256);
    destroy(a);
    destroy(b);
}

/* Force a predicate recheck: neither another serial's release nor the wrong
 * kind of notification may let the WSI worker through. */
static void expect_still_waiting(void)
{
    pthread_mutex_lock(&g_lock);
    unsigned next = count(&waits) + 1;
    pthread_cond_broadcast(parked);
    pthread_mutex_unlock(&g_lock);
    await_count(&waits, next);
}

static void no_releases(const struct npt_unix_wsi_drain_params *p)
{
    for (unsigned i = 0; i < NPT_WSI_MAX_IMAGES; ++i) CHECK(!p->released_count[i]);
}

enum { TEST_STOP = 0x53544f50u };

static int drain_command(uint64_t wsi, unsigned timeout_ms, uint32_t tag, uint64_t handle)
{
    struct npt_unix_wsi_drain_params p = {
        .wsi = wsi, .timeout_ms = timeout_ms, .pad = tag,
        .released_count = { (uint32_t)handle, (uint32_t)(handle >> 32) }, .result = -2
    };
    drain_thread(&p);
    no_releases(&p);
    return p.result;
}

static int wake_drain(uint64_t handle) { return drain_command(0, 0, 0x57414b45u, handle); }
static int request_stop(uint64_t handle) { return drain_command(0, 0, TEST_STOP, handle); }

static void wake(void)
{
    uint64_t a = create(1), b = create(1);
    struct wsd_present f = push(a, 1, 0);
    struct npt_unix_wsi_drain_params d = { .wsi = a, .timeout_ms = 5000 };
    pthread_t waiter = start(drain_thread, &d, &waits);
    CHECK(!wake_drain(b) && !broadcasts); /* same window, different swapchain */
    expect_still_waiting();
    CHECK(!wake_drain(a));
    CHECK(!pthread_join(waiter, NULL) && !d.result && broadcasts && !timeouts);
    no_releases(&d);
    CHECK(!count(&detaches) && !count(&clears) && snapshot(a).in_flight == 1);
    drain(a, 0, 0);
    released(f.buffer_id, 1, f.serial);
    presented(f.buffer_id, f.serial, 1);
    drain(a, 0, 1);
    CHECK(!snapshot(a).in_flight && snapshot(a).stat_presented == 1);
    destroy(a);
    destroy(b);
    CHECK(count(&detaches) == 4 && count(&clears) == 1);
}

static void cancel(void)
{
    uint64_t h = create(1);
    struct npt_unix_wsi_drain_params d = { .wsi = h, .timeout_ms = 5000 };
    CHECK(!wake_drain(h)); /* stop won the race with entry to the wait */
    drain_thread(&d);
    CHECK(!d.result && !count(&waits));
    no_releases(&d);

    /* One return already pending, another delivered inside an outstanding
     * send. Neither the command nor the cancelled wait may take them. */
    struct wsd_present a = push(h, 0, 0);
    released(a.buffer_id, 1, a.serial);
    struct npt_unix_wsi_present_params p = { .wsi = h, .image_index = 1, .wait_fence_fd = -1 };
    hold_send = 1;
    pthread_t sender = start(submit, &p, &sends);
    struct wsd_present b = last;
    CHECK(!wake_drain(h) && !wake_drain(h)); /* coalesce before the next wait */
    presented(a.buffer_id, a.serial, 1);
    presented(b.buffer_id, b.serial, 1);
    released(b.buffer_id, 1, b.serial);
    drain_thread(&d);
    CHECK(!d.result && !count(&waits) && !count(&detaches) && !count(&clears));
    no_releases(&d);
    resume_send();
    CHECK(!pthread_join(sender, NULL) && !p.result);
    drain_thread(&d);
    CHECK(!d.result && d.released_count[0] == 1 && d.released_count[1] == 1 && !count(&waits));
    drain(h, 0, 0);
    destroy(h);
}

static void reuse(void)
{
    uint64_t old = create(1);
    struct wsd_present stale = push(old, 0, 0);
    CHECK(!wake_drain(old)); /* no worker consumes this one */
    destroy(old);

    /* Reuse the slot and low word, but not the full handle or serial. */
    g_next_handle = UINT64_C(1) << 63;
    uint64_t h = create(1);
    struct wsd_present f = push(h, 0, 0);
    struct npt_unix_wsi_drain_params invalid = { .released_count = { (uint32_t)h, (uint32_t)(h >> 32) } };
    drain_thread(&invalid); /* old client, no WAKE tag */
    CHECK(invalid.result == -1 && wake_drain(0) == -1 && wake_drain(old) == -1);
    released(stale.buffer_id, 0, stale.serial);
    presented(stale.buffer_id, stale.serial, 1);
    CHECK(snapshot(h).in_flight == 1);
    released(f.buffer_id, 0, f.serial);
    struct npt_unix_wsi_drain_params d = { .wsi = h, .timeout_ms = 5000 };
    drain_thread(&d);
    CHECK(!d.result && d.released_count[0] == 1 && !d.released_count[1] && !count(&waits));
    pthread_t waiter = start(drain_thread, &d, &waits);
    CHECK(!wake_drain(h));
    CHECK(!pthread_join(waiter, NULL) && !d.result && !timeouts);
    no_releases(&d);
    destroy(h);
}

static void stop_reuse(uint64_t old)
{
    /* Same slot and low word. Neither the old STOP nor a malformed command
     * may suppress a send on the new generation. */
    g_next_handle = (UINT64_C(1) << 63) + old - 1;
    uint64_t h = create(1);
    unsigned sent = count(&sends), parked_before = count(&waits);
    CHECK(request_stop(0) == -1 && request_stop(old) == -1);
    CHECK(drain_command(0, 1, TEST_STOP, h) == -1);
    CHECK(!drain_command(h, 0, TEST_STOP, h));
    struct wsd_present a = push(h, 0, 0);
    CHECK(count(&sends) == sent + 1);
    released(a.buffer_id, 0, a.serial);

    /* STOP beats entry to the latch, but the driver already has image 1.
     * Both the queued WAKE and image 0's real release must survive. */
    struct npt_unix_wsi_present_params p = { .wsi = h, .image_index = 1, .sync_interval = 1, .wait_fence_fd = -1 };
    struct npt_unix_wsi_drain_params d = { .wsi = h, .timeout_ms = 5000 };
    hold_send = 1;
    pthread_t t = start(submit, &p, &sends);
    CHECK(!wake_drain(h) && !request_stop(h));
    resume_send();
    CHECK(!pthread_join(t, NULL) && !p.result && count(&waits) == parked_before);
    drain_thread(&d);
    CHECK(!d.result && !timeouts);
    no_releases(&d);
    drain(h, 1, 0);
    released(last.buffer_id, 0, last.serial);
    drain(h, 0, 1);
    drain(h, 0, 0);
    destroy(h);
}

/* STOP cancels display pacing, not a pending renderer fence. Exercise both
 * orderings against a real pipe whose writer stays open without data. */
static void stop_fence(bool stop_first)
{
    uint64_t h = create(1);
    unsigned sent = count(&sends);
    int fds[2];
    CHECK(!pipe(fds));
    struct npt_unix_wsi_present_params p = { .wsi = h, .image_index = 1, .sync_interval = 1,
                                             .wait_fence_fd = fds[0], .result = -1 };
    if (stop_first) CHECK(!request_stop(h));
    pthread_t t = start(submit, &p, &polls);
    if (!stop_first) CHECK(!request_stop(h));

    /* No credit, send or close while the fence is still pending. */
    struct pollfd probe = { .fd = fds[0], .events = POLLIN };
    CHECK(!poll(&probe, 1, 25) && fcntl(fds[0], F_GETFD) >= 0);
    drain(h, 0, 0);
    CHECK(count(&sends) == sent && write(fds[1], "!", 1) == 1);
    CHECK(!pthread_join(t, NULL) && !p.result && p.wait_fence_consumed);
    CHECK(fcntl(fds[0], F_GETFD) == -1 && errno == EBADF);
    CHECK(!close(fds[1]));
    struct wsi_state s = snapshot(h);
    CHECK(!s.total_fence_timeouts && !s.count && !s.in_flight && count(&sends) == sent);
    drain(h, 0, 1);
    drain(h, 0, 0);
    destroy(h);
}

static void stop_pacing(const char *mode)
{
    bool before = mode && !strcmp(mode, "before");
    if (mode) CHECK(!setenv("NPT_WSD_PACING", mode, 1));
    uint64_t h = create(1), sibling = create(1);
    struct npt_unix_wsi_present_params p = { .wsi = h, .image_index = before, .sync_interval = 1, .wait_fence_fd = -1 };
    if (before) push(h, 0, 0);
    pthread_t t = start(submit, &p, &waits);
    struct wsd_present f = last;
    CHECK(count(&sends) == 1 && !request_stop(sibling) && !broadcasts);
    expect_still_waiting();
    CHECK(!request_stop(h));
    CHECK(!pthread_join(t, NULL) && !p.result && broadcasts && !timeouts);
    /* Image 0 was sent. Only the before-send waiter owes a local return. */
    drain(h, 0, before);
    drain(h, 0, 0);

    /* Work still in the producer queue when STOP arrived owns a real fd.
     * Its credit must reach a timed drain, not be hidden by a fake WAKE. */
    int fds[2];
    CHECK(!pipe(fds) && write(fds[1], "!", 1) == 1);
    p.image_index = 1;
    p.wait_fence_fd = fds[0];
    p.result = -1;
    submit(&p);
    CHECK(!p.result && p.wait_fence_consumed);
    CHECK(fcntl(fds[0], F_GETFD) == -1 && errno == EBADF);
    close(fds[1]);
    struct wsi_state s = snapshot(h);
    CHECK(count(&sends) == 1 && s.count == 1 && s.in_flight == 1 && !timeouts);
    CHECK(!request_stop(h)); /* repeated STOP cannot drain the unsent image */
    struct npt_unix_wsi_drain_params d = { .wsi = h, .timeout_ms = 5000 };
    drain_thread(&d);
    CHECK(!d.result && !d.released_count[0] && d.released_count[1] == 1);
    drain(h, 0, 0);

    presented(f.buffer_id, f.serial, 1);
    CHECK(!snapshot(h).in_flight && snapshot(h).stat_presented == 1);
    drain(h, 0, 0);
    released(f.buffer_id, 1, f.serial);
    released(f.buffer_id, 1, f.serial);
    drain(h, 1, 0);
    drain(h, 0, 0);
    CHECK(!snapshot(h).count && !count(&detaches) && !count(&clears) && !timeouts);
    destroy(h);
    destroy(sibling);
    if (!mode) {
        stop_reuse(h);
        stop_fence(true);
        stop_fence(false);
    }
}

static void pacing(const char *mode)
{
    uint64_t h = create(1);
    struct npt_unix_wsi_present_params p = { .wsi = h, .wait_fence_fd = -1, .sync_interval = !strcmp(mode, "default") };
    struct wsd_present a, b;
    pthread_t t;
    if (!strcmp(mode, "before")) {
        a = push(h, 0, 1);
        t = start(submit, &p, &waits);
        CHECK(count(&sends) == 1);
        released(a.buffer_id, 0, a.serial);
        CHECK(!pthread_join(t, NULL) && !p.result && count(&sends) == 2);
        t = start(submit, &p, &waits);
        destroy(h);
        CHECK(!pthread_join(t, NULL) && p.result == -1 && count(&sends) == 2);
        return;
    }
    if (!strcmp(mode, "off")) {
        a = push(h, 0, 1);
        CHECK(!count(&waits) && snapshot(h).in_flight == 1);
        released(a.buffer_id, 0, a.serial);
        drain(h, 1, 0);
    } else {
        uint64_t begin = now_ns();
        a = push(h, 0, 1); /* no reply: timeout alone must not retire or release this frame */
        CHECK(now_ns() - begin >= 95000000 && snapshot(h).in_flight == 1);
        drain(h, 0, 0);
        t = start(submit, &p, &waits);
        b = last;
        released(a.buffer_id, 0, a.serial);
        CHECK(snapshot(h).in_flight == 1);
        if (!strcmp(mode, "after")) {
            released(b.buffer_id, 1, b.serial);
            CHECK(snapshot(h).in_flight == 1);
            expect_still_waiting();
            presented(b.buffer_id, b.serial, 0);
        } else {
            presented(b.buffer_id, b.serial, 10);
            CHECK(!snapshot(h).in_flight);
            expect_still_waiting();
            released(b.buffer_id, 1, b.serial);
        }
        CHECK(!pthread_join(t, NULL) && !p.result);
        drain(h, 2, 0);
        CHECK(!snapshot(h).in_flight);
    }
    action = DROP;
    push(h, 1, 1);
    drain(h, 0, 1);
    CHECK(!snapshot(h).in_flight);
    action = QUEUE;
    destroy(h);
}

int main(int argc, char **argv)
{
    CHECK(argc == 2);
    alarm(15);
    unsetenv("NPT_WSD_PACING");
    if (!strcmp(argv[1], "isolation")) isolation();
    else if (!strcmp(argv[1], "wake")) wake();
    else if (!strcmp(argv[1], "cancel")) cancel();
    else if (!strcmp(argv[1], "reuse")) reuse();
    else if (!strcmp(argv[1], "stop")) stop_pacing(NULL);
    else if (!strcmp(argv[1], "stop-before")) stop_pacing("before");
    else if (!strcmp(argv[1], "stop-after")) stop_pacing("after");
    else if (!strcmp(argv[1], "default")) {
        mailbox();
        failed_present(FAIL);
        failed_present(FAIL_ALLOC);
        failed_present(FAIL_ATTACH);
        failed_present(FAIL_DROP);
        failed_present(FAIL_READ);
        failed_present(FAIL_RETIRED);
        fence();
        lifetime();
        reclaim();
        pacing(argv[1]);
    } else {
        setenv("NPT_WSD_PACING", argv[1], 1);
        pacing(argv[1]);
    }
    printf("Neptune WSI %s: PASS\n", argv[1]);
    return 0;
}

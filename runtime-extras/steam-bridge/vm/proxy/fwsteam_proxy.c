/* fwsteam-proxy: the Mac side of FineWine's Steam bridge across a VM.
 *
 * A game in the VM loads FineWine's stand-in steamclient(64).dll: lsteamclient's Windows half,
 * whose unix calls come here over a Seemless byte channel (through the guest helper,
 * fwsteam.exe) instead of into Wine. This process loads lsteamclient's Mac half
 * (lsteamclient.so, with ntdll.so from this folder in place of Wine's) and makes each call
 * with the params the guest sent. Steam sees this process as the game.
 *
 * The params hold pointers into the game's memory. Nothing of the game's memory is here, so
 * those pointers are given places in this process that are not mapped yet; when the Mac half
 * touches one, the fault handler asks the guest for that page and maps it, and after the call
 * the bytes the call changed are sent back. For a 32-bit game the whole 4 GB of its memory
 * is such a window, as in FineWine's Wine runtime (patch 0043), and lsteamclient adds the
 * window's base to every 32-bit pointer itself. For a 64-bit game each pointer in the params
 * gets an arena of its own and is changed to point into it.
 *
 * The guest is untrusted. Everything it sends is checked: frame sizes, the call table, the
 * params size of every call, interface handles, buffers and callback tokens that the Mac half
 * gave out; calls that cannot be made safely across a VM are refused (gen_tables.py says
 * which and why), and calls are rate-limited. The guest never names an address here: the
 * only addresses it can reach are the windows and arenas this process set up.
 *
 * Copyright 2026 FineWine contributors. GPL-3.0-or-later.
 */
#include <dlfcn.h>
#include <errno.h>
#include <mach-o/dyld.h>
#include <setjmp.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#include <libgen.h>
#include <limits.h>

#include "protocol.h"
#include "fws_tables.h"

typedef uint32_t NTSTATUS;
typedef NTSTATUS (*unixlib_entry_t)(void *args);

#define STATUS_SUCCESS          0x00000000u
#define STATUS_NOT_SUPPORTED    0xC00000BBu
#define STATUS_INVALID_PARAMETER 0xC000000Du
#define STATUS_ACCESS_VIOLATION 0xC0000005u
#define STATUS_NO_MEMORY        0xC0000017u
#define STATUS_TOO_MANY_REQUESTS 0xC00002CDu   /* STATUS_QUOTA_EXCEEDED-like; the stand-in only logs it */

#define ARENA_SIZE   (256ull << 20)
#define ARENA_COUNT  256u
#define MAX_PAGES    2048u          /* 32 MB of the game's memory per call */
#define WINDOW_SIZE  (4ull << 30)
#define MAX_RATE     20000u         /* calls a second */
#define SET_SIZE     65536u
#define PAIR_COUNT   1024u
#define TEMP_PATH_BUFFER_LENGTH 4096u

/* ---------------------------------------------------------------- logging */

static int verbose;
#define CALL_LOG_FIRST 300   /* calls per connection always logged */
#define CALL_LOG_BYTES 40
static unsigned long long calls_made, calls_refused;
static unsigned refused_count[FWS_CALL_COUNT];

static void logf_(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static char log_tag[40] = "fwsteam-proxy: ";

static void logf_(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    fputs(log_tag, stderr);
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    fflush(stderr);
    va_end(ap);
}

/* In the fault handler: no stdio. */
static void sig_log(const char *a, const char *b)
{
    char buf[256];
    size_t n = 0;
    const char *parts[] = { log_tag, a, b, "\n" };
    for (int i = 0; i < 4; i++)
        for (const char *p = parts[i]; p && *p && n < sizeof(buf) - 1; p++) buf[n++] = *p;
    (void)!write(2, buf, n);
}

static __attribute__((noreturn)) void die(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    fputs(log_tag, stderr);
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    va_end(ap);
    exit(1);
}

/* ---------------------------------------------------------------- the channel */

static int chan = -1;

static int write_all(const void *buf, size_t n)
{
    const char *p = buf;
    while (n)
    {
        ssize_t r = write(chan, p, n);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return -1;
        p += r;
        n -= (size_t)r;
    }
    return 0;
}

static int send_frame(uint16_t type, uint16_t conn, const void *a, size_t alen, const void *b, size_t blen)
{
    struct fws_header h = { FWS_MAGIC, type, conn, (uint32_t)(alen + blen) };
    if (write_all(&h, sizeof(h))) return -1;
    if (alen && write_all(a, alen)) return -1;
    if (blen && write_all(b, blen)) return -1;
    return 0;
}

static int read_all(void *buf, size_t n)
{
    char *p = buf;
    while (n)
    {
        ssize_t r = read(chan, p, n);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return -1;
        p += r;
        n -= (size_t)r;
    }
    return 0;
}

/* One frame from the channel into `buf` (FWS_MAX_FRAME bytes). Before the guest is known,
 * bytes that are not a frame are skipped (a channel may hold bytes of an earlier run). */
static int read_frame(struct fws_header *h, uint8_t *buf, int resync)
{
    if (read_all(h, sizeof(*h))) return -1;
    while (h->magic != FWS_MAGIC)
    {
        if (!resync) return -2;
        memmove(h, (uint8_t *)h + 1, sizeof(*h) - 1);
        if (read_all((uint8_t *)h + sizeof(*h) - 1, 1)) return -1;
    }
    if (h->len > FWS_MAX_FRAME) return -2;
    return read_all(buf, h->len);
}

/* Frames read while a call waited for a page: other connections' calls, opens and closes.
 * Each connection has at most one call in flight, so this stays small. */
#define QUEUE_BYTES (4u << 20)
static uint8_t *queue_buf;
static size_t queue_head, queue_tail;

static int queue_put(const struct fws_header *h, const uint8_t *body)
{
    size_t need = sizeof(*h) + h->len;
    if (queue_tail + need > QUEUE_BYTES)
    {
        if (queue_head == queue_tail) queue_head = queue_tail = 0;
        if (queue_tail + need > QUEUE_BYTES) return -1;
    }
    memcpy(queue_buf + queue_tail, h, sizeof(*h));
    memcpy(queue_buf + queue_tail + sizeof(*h), body, h->len);
    queue_tail += need;
    return 0;
}

static int queue_get(struct fws_header *h, uint8_t *body)
{
    if (queue_head == queue_tail) return 0;
    memcpy(h, queue_buf + queue_head, sizeof(*h));
    memcpy(body, queue_buf + queue_head + sizeof(*h), h->len);
    queue_head += sizeof(*h) + h->len;
    if (queue_head == queue_tail) queue_head = queue_tail = 0;
    return 1;
}

/* ---------------------------------------------------------------- sets of things handed out */

struct set64 { uint64_t *slot; unsigned count; const char *what; };

static uint64_t mix(uint64_t x) { x ^= x >> 33; x *= 0xff51afd7ed558ccdull; x ^= x >> 33; return x; }

static void set_add(struct set64 *s, uint64_t v)
{
    if (!v) return;
    if (!s->slot) s->slot = calloc(SET_SIZE, sizeof(uint64_t));
    if (s->count >= SET_SIZE / 2)
    {
        logf_("too many %s; forgetting the older ones", s->what);
        memset(s->slot, 0, SET_SIZE * sizeof(uint64_t));
        s->count = 0;
    }
    for (uint64_t i = mix(v);; i++)
    {
        uint64_t *p = &s->slot[i & (SET_SIZE - 1)];
        if (*p == v) return;
        if (!*p) { *p = v; s->count++; return; }
    }
}

static int set_has(const struct set64 *s, uint64_t v)
{
    if (!v || !s->slot) return 0;
    for (uint64_t i = mix(v);; i++)
    {
        uint64_t p = s->slot[i & (SET_SIZE - 1)];
        if (p == v) return 1;
        if (!p) return 0;
    }
}

/* Leaves a tombstone (1: never a value, all of them are pointers or hashes with bit 0 set
 * only by buffer_key, which is never deleted). */
static void set_del(struct set64 *s, uint64_t v)
{
    if (!v || !s->slot) return;
    for (uint64_t i = mix(v);; i++)
    {
        uint64_t *p = &s->slot[i & (SET_SIZE - 1)];
        if (*p == v) { *p = 1; return; }
        if (!*p) return;
    }
}

static struct set64 ifaces = { .what = "interface handles" };
static struct set64 cookies = { .what = "callback messages" };
static struct set64 buffers = { .what = "returned buffers" };   /* hash of (ptr, len) */
static struct { uint64_t function, context; } pairs[PAIR_COUNT];
static unsigned pair_next;

static uint64_t buffer_key(uint64_t ptr, uint64_t len) { return mix(ptr) ^ (len * 0x9e3779b97f4a7c15ull) ^ 1; }

/* ---------------------------------------------------------------- connections */

struct conn
{
    int open;
    uint32_t pid, bits;
    char name[64];
    uint8_t *window;            /* 32-bit games: the 4 GB window */
    uint64_t tmppath;           /* what g_tmppath is for this game, here */
    /* get_unix_buffer: the game's copy of each Mac buffer, as lsteamclient keeps them */
    uint64_t *cache_key, *cache_val;
    unsigned cache_count;
    unsigned logged;            /* calls written to the log so far */
};
static struct conn conns[FWS_MAX_CONNS + 1];

static void cache_put(struct conn *c, uint64_t key, uint64_t val)
{
    if (!c->cache_key)
    {
        c->cache_key = calloc(16384, sizeof(uint64_t));
        c->cache_val = calloc(16384, sizeof(uint64_t));
    }
    if (c->cache_count >= 8192) { memset(c->cache_key, 0, 16384 * 8); c->cache_count = 0; }
    for (uint64_t i = mix(key);; i++)
    {
        unsigned k = i & 16383;
        if (c->cache_key[k] == key) { c->cache_val[k] = val; return; }
        if (!c->cache_key[k]) { c->cache_key[k] = key; c->cache_val[k] = val; c->cache_count++; return; }
    }
}

static uint64_t cache_get(struct conn *c, uint64_t key)
{
    if (!c->cache_key) return 0;
    for (uint64_t i = mix(key);; i++)
    {
        unsigned k = i & 16383;
        if (c->cache_key[k] == key) return c->cache_val[k];
        if (!c->cache_key[k]) return 0;
    }
}

/* ---------------------------------------------------------------- the game's memory here */

static uint8_t *arena_pool;
static struct { uint64_t guest; } arenas[ARENA_COUNT];
static unsigned arenas_used;

#define MAX_IDENTITY 8
static struct { uint64_t start, end; } identity[MAX_IDENTITY];
static unsigned identity_count;

struct page
{
    uint8_t *mac;
    uint64_t guest;
    uint32_t readable;
};
static struct page pages[MAX_PAGES];
static unsigned page_count;
static uint8_t *originals;      /* MAX_PAGES * FWS_PAGE: each page as the guest sent it */

/* Bytes the proxy changed in the game's memory for a call (pointers moved into arenas,
 * config values); put back before the call's changes are sent. */
#define MAX_PATCHES 2048
static struct { uint8_t *at; uint8_t old[8]; } patches[MAX_PATCHES];
static unsigned patch_count;

static struct conn *cur;        /* the connection whose call is running */
static volatile sig_atomic_t in_call;
static sigjmp_buf call_jmp;
static const char *abort_reason;
static uint8_t *frame_buf;      /* FWS_MAX_FRAME, for frames read in the fault handler */
static struct sigaction prev_segv, prev_bus;

static int page_lookup(uint8_t *mac)
{
    for (unsigned i = 0; i < page_count; i++) if (pages[i].mac == mac) return (int)i;
    return -1;
}

/* Where an address here is in the running call's game, if it is in one of its places. */
static int to_guest(uintptr_t a, uint64_t *guest)
{
    if (arena_pool && a >= (uintptr_t)arena_pool && a < (uintptr_t)arena_pool + ARENA_SIZE * ARENA_COUNT)
    {
        unsigned i = (unsigned)((a - (uintptr_t)arena_pool) / ARENA_SIZE);
        if (i >= arenas_used) return 0;
        *guest = arenas[i].guest + (a - (uintptr_t)arena_pool - i * ARENA_SIZE);
        return 1;
    }
    if (cur && cur->window && a >= (uintptr_t)cur->window && a < (uintptr_t)cur->window + WINDOW_SIZE)
    {
        *guest = a - (uintptr_t)cur->window;
        return 1;
    }
    if (cur && cur->bits == 64)
        for (unsigned i = 0; i < identity_count; i++)
            if (a >= identity[i].start && a < identity[i].end) { *guest = a; return 1; }
    return 0;
}

static __attribute__((noreturn)) void abort_call(const char *why)
{
    abort_reason = why;
    siglongjmp(call_jmp, 1);
}

/* Asks the guest for one page and maps it. Runs in the fault handler, or before a call. */
static void fetch_page(uint8_t *mac, uint64_t guest)
{
    if (page_count >= MAX_PAGES) abort_call("the call touched more than 32 MB of the game's memory");
    unsigned conn = (unsigned)(cur - conns);
    struct fws_fetch f = { guest, FWS_PAGE };
    if (send_frame(FWS_FETCH, (uint16_t)conn, &f, sizeof(f), NULL, 0)) abort_call("the channel closed");
    for (;;)
    {
        struct fws_header h;
        int r = read_frame(&h, frame_buf, 0);
        if (r) abort_call(r == -1 ? "the channel closed" : "the guest sent a malformed stream");
        if (h.type == FWS_DATA && h.conn == conn)
        {
            struct fws_data *d = (struct fws_data *)frame_buf;
            if (h.len != sizeof(*d) + FWS_PAGE || d->addr != guest || d->len != FWS_PAGE)
                abort_call("the guest answered with another page");
            if (mprotect(mac, FWS_PAGE, PROT_READ | PROT_WRITE)) abort_call("cannot map a page");
            memcpy(mac, frame_buf + sizeof(*d), FWS_PAGE);
            memcpy(originals + (size_t)page_count * FWS_PAGE, mac, FWS_PAGE);
            pages[page_count].mac = mac;
            pages[page_count].guest = guest;
            pages[page_count].readable = d->readable & 0xf;
            page_count++;
            return;
        }
        if (h.type == FWS_CLOSE && h.conn == conn) abort_call("the game went away during the call");
        if (queue_put(&h, frame_buf)) abort_call("too many messages arrived during a call");
    }
}

static void on_fault(int sig, siginfo_t *si, void *uc)
{
    uintptr_t a = (uintptr_t)si->si_addr;
    uint64_t guest;
    if (in_call && to_guest(a, &guest))
    {
        uint8_t *mac = (uint8_t *)(a & ~(uintptr_t)(FWS_PAGE - 1));
        if (page_lookup(mac) >= 0)
        {
            sig_log("a fault on a page already fetched", "");
            abort_call("access violation");
        }
        fetch_page(mac, guest & ~(uint64_t)(FWS_PAGE - 1));
        return;
    }
    if (in_call && !(a >> 32) && cur && cur->bits == 32)
    {
        /* a 32-bit pointer the Mac half did not move into the window */
        sig_log("a 32-bit address was used outside the window", "");
        abort_call("access violation");
    }
    /* Not ours: as if this handler was not there. */
    struct sigaction *prev = sig == SIGBUS ? &prev_bus : &prev_segv;
    if (prev->sa_flags & SA_SIGINFO && prev->sa_sigaction) { prev->sa_sigaction(sig, si, uc); return; }
    if (prev->sa_handler != SIG_DFL && prev->sa_handler != SIG_IGN && prev->sa_handler) { prev->sa_handler(sig); return; }
    signal(sig, SIG_DFL);
}

static void install_fault_handler(void)
{
    struct sigaction now;
    sigaction(SIGSEGV, NULL, &now);
    if ((now.sa_flags & SA_SIGINFO) && now.sa_sigaction == on_fault)
    {
        sigaction(SIGBUS, NULL, &now);
        if ((now.sa_flags & SA_SIGINFO) && now.sa_sigaction == on_fault) return;
    }
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = on_fault;
    sa.sa_flags = SA_SIGINFO | SA_NODEFER;
    sigemptyset(&sa.sa_mask);
    struct sigaction old;
    sigaction(SIGSEGV, &sa, &old);
    if (!((old.sa_flags & SA_SIGINFO) && old.sa_sigaction == on_fault)) prev_segv = old;
    sigaction(SIGBUS, &sa, &old);
    if (!((old.sa_flags & SA_SIGINFO) && old.sa_sigaction == on_fault)) prev_bus = old;
}

/* A place here for the game's pointer `guest`. */
static uint64_t arena_for(uint64_t guest)
{
    if (!guest) return 0;
    if (arenas_used >= ARENA_COUNT) abort_call("too many pointers in one call");
    uint64_t base = guest & ~(uint64_t)(FWS_PAGE - 1);
    arenas[arenas_used].guest = base;
    return (uint64_t)(uintptr_t)(arena_pool + arenas_used++ * ARENA_SIZE) + (guest - base);
}

/* A 32-bit game's pointer, here. */
static uint64_t window_for(uint32_t guest)
{
    return guest >= 0x10000 ? (uint64_t)(uintptr_t)cur->window + guest : guest;
}

static void patch64(uint8_t *at, uint64_t value)
{
    if (patch_count >= MAX_PATCHES) abort_call("too many pointers in one call");
    patches[patch_count].at = at;
    memcpy(patches[patch_count].old, at, 8);
    patch_count++;
    memcpy(at, &value, 8);
}

/* Sends back what the call changed, then forgets the pages. */
static int end_call_memory(unsigned conn)
{
    int failed = 0;
    for (unsigned i = patch_count; i-- > 0;) memcpy(patches[i].at, patches[i].old, 8);
    patch_count = 0;
    for (unsigned i = 0; i < page_count; i++)
    {
        uint8_t *now = pages[i].mac, *was = originals + (size_t)i * FWS_PAGE;
        for (unsigned sub = 0; sub < FWS_PAGE / FWS_GUEST_PAGE; sub++)
        {
            if (!(pages[i].readable & (1u << sub))) continue;
            unsigned off = sub * FWS_GUEST_PAGE, end = off + FWS_GUEST_PAGE;
            while (off < end)
            {
                while (off < end && now[off] == was[off]) off++;
                if (off == end) break;
                unsigned run = off, last = off;
                while (off < end && (now[off] != was[off] || off - last < 32))
                {
                    if (now[off] != was[off]) last = off;
                    off++;
                }
                struct fws_store s = { pages[i].guest + run, last + 1 - run };
                if (!failed && send_frame(FWS_STORE, (uint16_t)conn, &s, sizeof(s), now + run, s.len)) failed = 1;
            }
        }
        mmap(pages[i].mac, FWS_PAGE, PROT_NONE, MAP_FIXED | MAP_ANON | MAP_PRIVATE, -1, 0);
    }
    page_count = 0;
    arenas_used = 0;
    return failed ? -1 : 0;
}

/* ---------------------------------------------------------------- lsteamclient */

static const unixlib_entry_t *funcs64, *funcs32;
static char **p_g_tmppath;
static uint64_t *p_window_base;
static void (*p_add_map)(const char *, const char *);
static void (*p_set_log)(FILE *, int);
static char app_id[32];
static char scratch_tmppath[TEMP_PATH_BUFFER_LENGTH];

static void load_lsteamclient(const char *path)
{
    char self[PATH_MAX], real[PATH_MAX], dir[PATH_MAX], stub[PATH_MAX];
    uint32_t size = sizeof(self);
    if (_NSGetExecutablePath(self, &size) || !realpath(self, real)) die("cannot find my own folder");
    snprintf(dir, sizeof(dir), "%s", dirname(real));
    snprintf(stub, sizeof(stub), "%s/ntdll.so", dir);

    void *ntdll = dlopen(stub, RTLD_NOW | RTLD_GLOBAL);
    if (!ntdll) die("cannot load %s: %s", stub, dlerror());
    p_add_map = (void (*)(const char *, const char *))dlsym(ntdll, "fws_stub_add_map");
    p_set_log = (void (*)(FILE *, int))dlsym(ntdll, "fws_stub_set_log");
    p_window_base = (uint64_t *)dlsym(ntdll, "__wine_wow_window_base");
    if (!p_add_map || !p_set_log || !p_window_base) die("%s is not the bridge's ntdll.so", stub);

    void *lib = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!lib) die("cannot load %s: %s", path, dlerror());
    for (uint32_t i = 0; i < _dyld_image_count(); i++)
    {
        const char *name = _dyld_get_image_name(i);
        const char *slash = strrchr(name, '/');
        char r[PATH_MAX];
        if (slash && !strcmp(slash + 1, "ntdll.so") && realpath(name, r) && strcmp(r, stub)
            && strcmp(name, stub))
            die("a Wine ntdll.so was loaded (%s); refusing to run Valve's Mac half on it", name);
    }
    funcs64 = (const unixlib_entry_t *)dlsym(lib, "__wine_unix_call_funcs");
    funcs32 = (const unixlib_entry_t *)dlsym(lib, "__wine_unix_call_wow64_funcs");
    p_g_tmppath = (char **)dlsym(lib, "g_tmppath");
    if (!funcs64 || !funcs32 || !p_g_tmppath) die("%s is not lsteamclient's Mac half", path);
    /* The two tables lie one after the other: the distance is the number of calls. */
    if (funcs32 > funcs64 && (size_t)(funcs32 - funcs64) != FWS_CALL_COUNT)
        die("%s has %zu calls, this bridge was made for %u: runtime and bridge differ",
            path, (size_t)(funcs32 - funcs64), FWS_CALL_COUNT);
}

/* ---------------------------------------------------------------- calls */

static uint8_t params_buf[65536] __attribute__((aligned(16)));
static uint32_t rate_second, rate_count;

static void refuse(unsigned code, const char *why)
{
    calls_refused++;
    if (code < FWS_CALL_COUNT && refused_count[code]++ == 0)
        logf_("refused: %s (%s; later ones are counted)", fws_calls[code].name, why);
    else if (code >= FWS_CALL_COUNT)
        logf_("refused: an unknown call (%u)", code);
}

static int reply(unsigned conn, uint32_t seq, uint32_t status, const void *params, size_t len)
{
    struct fws_result r = { seq, status };
    return send_frame(FWS_RESULT, (uint16_t)conn, &r, sizeof(r), params, len);
}

static uint64_t rd64(const uint8_t *p) { uint64_t v; memcpy(&v, p, 8); return v; }
static uint32_t rd32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }
static void wr64(uint8_t *p, uint64_t v) { memcpy(p, &v, 8); }

/* get_unix_buffer, made here: copies a Mac buffer the Mac half returned earlier into the
 * game, once per game and buffer, as lsteamclient's own cache does. */
static NTSTATUS get_unix_buffer(unsigned conn, uint8_t *p)
{
    struct conn *c = &conns[conn];
    uint64_t ptr = rd64(p), len = rd64(p + 8);
    uint64_t dest = c->bits == 64 ? rd64(p + 16) : rd32(p + 16);
    uint64_t key = buffer_key(ptr, len);
    if (!set_has(&buffers, key)) return STATUS_INVALID_PARAMETER;
    uint64_t have = cache_get(c, key);
    if (have) dest = have;
    else
    {
        if (!dest || len > 16u << 20) return STATUS_INVALID_PARAMETER;
        for (uint64_t off = 0; off < len; off += 65536)
        {
            uint64_t n = len - off < 65536 ? len - off : 65536;
            struct fws_store s = { dest + off, (uint32_t)n };
            if (send_frame(FWS_STORE, (uint16_t)conn, &s, sizeof(s), (const void *)(uintptr_t)(ptr + off), n)) return STATUS_ACCESS_VIOLATION;
        }
        cache_put(c, key, dest);
    }
    if (c->bits == 64) wr64(p + 16, dest);
    else { uint32_t d32 = (uint32_t)dest; memcpy(p + 16, &d32, 4); }
    return STATUS_SUCCESS;
}

/* Reads a guest value through a place here (faults it in). */
static void touch(const volatile uint8_t *p, size_t n) { for (size_t i = 0; i < n; i += 64) (void)p[i]; if (n) (void)p[n - 1]; }

static void prepare_config(uint8_t *p, const struct fws_field *f)
{
    int32_t count;
    memcpy(&count, p + f->aux, 4);
    uint64_t array = cur->bits == 64 ? rd64(p + f->offset) : rd32(p + f->offset);
    if (!array || count <= 0) return;
    if (count > 256) abort_call("too many config values");
    uint8_t *here = (uint8_t *)(uintptr_t)(cur->bits == 64 ? arena_for(array) : window_for((uint32_t)array));
    if (cur->bits == 64) wr64(p + f->offset, (uint64_t)(uintptr_t)here);
    touch(here, (size_t)count * 16);
    for (int i = 0; i < count; i++)
    {
        uint8_t *v = here + i * 16;
        uint32_t type = rd32(v + 4);
        if (type == 4)          /* string */
        {
            uint64_t s = cur->bits == 64 ? rd64(v + 8) : rd32(v + 8);
            patch64(v + 8, cur->bits == 64 ? arena_for(s) : window_for((uint32_t)s));
        }
        else if (type == 5)     /* a function of the game: Steam cannot call it here */
        {
            logf_("a config value holds a function of the game; it is left out");
            patch64(v + 8, 0);
        }
        else if (cur->bits == 32 && type != 1 && type != 3)
            ;                   /* int64 is 8 bytes on both sides */
    }
}

static void prepare_strarray(uint8_t *p, const struct fws_field *f)
{
    uint64_t g = rd64(p + f->offset);
    if (!g) return;
    uint8_t *arr = (uint8_t *)(uintptr_t)arena_for(g);
    wr64(p + f->offset, (uint64_t)(uintptr_t)arr);
    touch(arr, 16);
    int32_t n;
    memcpy(&n, arr + 8, 4);
    uint64_t strings = rd64(arr);
    if (n <= 0 || !strings) return;
    if (n > 128) abort_call("too many strings");
    uint8_t *list = (uint8_t *)(uintptr_t)arena_for(strings);
    patch64(arr, (uint64_t)(uintptr_t)list);
    touch(list, (size_t)n * 8);
    for (int i = 0; i < n; i++) patch64(list + i * 8, arena_for(rd64(list + i * 8)));
}

/* The game's temp path buffer (g_tmppath) for a 64-bit game: it must be at the same address
 * here, because the Mac half writes paths into it and gives the game pointers to them. */
static uint64_t identity_tmppath(uint64_t guest)
{
    uint64_t start = guest & ~(uint64_t)(FWS_PAGE - 1);
    uint64_t end = (guest + TEMP_PATH_BUFFER_LENGTH + FWS_PAGE - 1) & ~(uint64_t)(FWS_PAGE - 1);
    for (unsigned i = 0; i < identity_count; i++)
        if (start >= identity[i].start && end <= identity[i].end) return guest;
    if (identity_count < MAX_IDENTITY && guest >> 32)
    {
        void *m = mmap((void *)(uintptr_t)start, end - start, PROT_NONE, MAP_ANON | MAP_PRIVATE, -1, 0);
        if (m == (void *)(uintptr_t)start)
        {
            identity[identity_count].start = start;
            identity[identity_count].end = end;
            identity_count++;
            return guest;
        }
        if (m != MAP_FAILED) munmap(m, end - start);
    }
    logf_("the game's path buffer (%#llx) is not free here; paths in some callbacks will be empty",
          (unsigned long long)guest);
    return (uint64_t)(uintptr_t)scratch_tmppath;
}

static void handle_call(unsigned conn, const uint8_t *body, uint32_t len)
{
    struct conn *c = &conns[conn];
    if (len < sizeof(struct fws_call)) { logf_("short call"); return; }
    const struct fws_call *call = (const struct fws_call *)body;
    unsigned code = call->code;
    uint32_t plen = len - sizeof(*call);
    const uint8_t *params = body + sizeof(*call);

    if (code >= FWS_CALL_COUNT) { refuse(code, "unknown"); reply(conn, call->seq, STATUS_NOT_SUPPORTED, params, plen); return; }
    const struct fws_call_info *info = &fws_calls[code];
    unsigned want = c->bits == 64 ? info->size64 : info->size32;
    if (plen != want || plen > sizeof(params_buf))
    {
        logf_("%s: the params are %u bytes, not %u", info->name, plen, want);
        refuse(code, "params of the wrong size");
        reply(conn, call->seq, STATUS_INVALID_PARAMETER, params, plen);
        return;
    }
    const char *refused = c->bits == 64 ? info->refused64 : info->refused32;
    if (refused) { refuse(code, refused); reply(conn, call->seq, STATUS_NOT_SUPPORTED, params, plen); return; }

    uint32_t now = (uint32_t)time(NULL);
    if (now != rate_second) { rate_second = now; rate_count = 0; }
    if (++rate_count > MAX_RATE)
    {
        if (rate_count == MAX_RATE + 1) logf_("calls over %u/s refused", MAX_RATE);
        calls_refused++;
        reply(conn, call->seq, STATUS_TOO_MANY_REQUESTS, params, plen);
        return;
    }

    uint8_t *p = params_buf;
    memcpy(p, params, plen);
    const struct fws_field *fields = fws_fields + (c->bits == 64 ? info->fields64 : info->fields32);
    unsigned nfields = c->bits == 64 ? info->nfields64 : info->nfields32;
    uint64_t saved[64];
    NTSTATUS status = STATUS_SUCCESS;
    const char *bad = NULL;

    /* What the guest may not invent. */
    for (unsigned i = 0; i < nfields && !bad; i++)
    {
        const struct fws_field *f = &fields[i];
        if (f->kind == FWS_K_IFACE && !set_has(&ifaces, rd64(p + f->offset))) bad = "unknown interface handle";
        else if (f->kind == FWS_K_IFACE_RET) wr64(p + f->offset, 0);
        else if (f->kind == FWS_K_BUFFER_RET) { wr64(p + f->offset, 0); wr64(p + f->offset + 8, 0); }
    }
    if (code == FWS_CODE_set_callback_result)
    {
        uint64_t fn = rd64(p), ctx = rd64(p + 8);
        unsigned k;
        for (k = 0; k < PAIR_COUNT; k++) if (pairs[k].function == fn && pairs[k].context == ctx && fn) break;
        if (k == PAIR_COUNT) bad = "unknown callback result pair";
        else pairs[k].function = pairs[k].context = 0;
    }
    if (code == FWS_CODE_callback_message_receive)
    {
        if (!set_has(&cookies, rd64(p))) bad = "unknown callback token";
        else set_del(&cookies, rd64(p));   /* the Mac half frees it */
    }
    if (bad)
    {
        logf_("%s: %s", info->name, bad);
        refuse(code, bad);
        reply(conn, call->seq, STATUS_INVALID_PARAMETER, params, plen);
        return;
    }

    if (code == FWS_CODE_init_registry) { calls_made++; reply(conn, call->seq, STATUS_SUCCESS, p, plen); return; }
    if (code == FWS_CODE_get_unix_buffer)
    {
        calls_made++;
        status = get_unix_buffer(conn, p);
        reply(conn, call->seq, status, p, plen);
        return;
    }

    cur = c;
    *p_window_base = c->window ? (uint64_t)(uintptr_t)c->window : 0;
    *p_g_tmppath = c->tmppath ? (char *)(uintptr_t)c->tmppath : scratch_tmppath;
    install_fault_handler();
    abort_reason = NULL;
    in_call = 1;
    if (sigsetjmp(call_jmp, 1) == 0)
    {
        unsigned nsaved = 0;
        if (c->bits == 64)
        {
            for (unsigned i = 0; i < nfields; i++)
            {
                const struct fws_field *f = &fields[i];
                if (f->kind == FWS_K_RELOC || f->kind == FWS_K_STRARRAY || f->kind == FWS_K_CONFIG)
                    if (nsaved < 64) saved[nsaved++] = rd64(p + f->offset);
                if (f->kind == FWS_K_RELOC) wr64(p + f->offset, arena_for(rd64(p + f->offset)));
                else if (f->kind == FWS_K_STRARRAY) prepare_strarray(p, f);
                else if (f->kind == FWS_K_CONFIG) prepare_config(p, f);
            }
            if (code == FWS_CODE_callback_message_receive)
            {
                uint8_t *msg = (uint8_t *)(uintptr_t)rd64(p + 8);
                if (msg) { touch(msg, 24); patch64(msg + 8, arena_for(rd64(msg + 8))); }
            }
        }
        else
            for (unsigned i = 0; i < nfields; i++)
                if (fields[i].kind == FWS_K_CONFIG) prepare_config(p, &fields[i]);

        if (code == FWS_CODE_init)
        {
            /* Made with the 64-bit table for both kinds of games, with this process's app id
             * (from Steam, through FineWine), not the one the guest names. */
            uint64_t tmp = c->bits == 64 ? rd64(p) : window_for(rd32(p));
            if (c->bits == 64 && tmp && !c->tmppath)
            {
                /* rd64(p) was moved into an arena above: the guest's own value is saved[0] */
                c->tmppath = identity_tmppath(saved[0]);
            }
            else if (c->bits == 32 && !c->tmppath) c->tmppath = tmp;
            *p_g_tmppath = (char *)(uintptr_t)c->tmppath;
            uint8_t init[8 + 8 + 1 + 8 + 1];
            wr64(init, c->tmppath);
            wr64(init + 8, (uint64_t)(uintptr_t)app_id);
            init[16] = app_id[0] ? 0 : 1;
            wr64(init + 17, 0);
            init[25] = 1;
            status = funcs64[code](init);
        }
        else status = (c->bits == 64 ? funcs64 : funcs32)[code](p);
        in_call = 0;

        /* Put the guest's own pointers back into the params it gets back. */
        nsaved = 0;
        if (c->bits == 64)
            for (unsigned i = 0; i < nfields; i++)
            {
                const struct fws_field *f = &fields[i];
                if ((f->kind == FWS_K_RELOC || f->kind == FWS_K_STRARRAY || f->kind == FWS_K_CONFIG) && nsaved < 64)
                    wr64(p + f->offset, saved[nsaved++]);
            }
    }
    else
    {
        in_call = 0;
        logf_("%s: %s", info->name, abort_reason ? abort_reason : "aborted");
        status = STATUS_ACCESS_VIOLATION;
        memcpy(p, params, plen);
    }
    cur = NULL;

    /* What the Mac half gave out, so later calls may use it. */
    for (unsigned i = 0; i < nfields; i++)
    {
        const struct fws_field *f = &fields[i];
        if (f->kind == FWS_K_IFACE_RET) set_add(&ifaces, rd64(p + f->offset));
        else if (f->kind == FWS_K_BUFFER_RET && rd64(p + f->offset)) set_add(&buffers, buffer_key(rd64(p + f->offset), rd64(p + f->offset + 8)));
    }
    if (code == FWS_CODE_next_callback && p[16])
    {
        pairs[pair_next].function = rd64(p);
        pairs[pair_next].context = rd64(p + 8);
        pair_next = (pair_next + 1) % PAIR_COUNT;
    }
    if (code == FWS_CODE_Steam_BGetCallback && p[0]) set_add(&cookies, rd64(p + 1 + 4));

    calls_made++;
    if (end_call_memory(conn) || reply(conn, call->seq, status, p, plen))
    {
        logf_("the channel closed");
        exit(0);
    }
    /* Each connection's first calls, and every failure, go to the log with the params as the
     * call left them (handles, pipes, users, results): what a failed game run needs. */
    if (verbose || c->logged < CALL_LOG_FIRST || status)
    {
        char hex[2 * CALL_LOG_BYTES + 1];
        unsigned n = plen < CALL_LOG_BYTES ? plen : CALL_LOG_BYTES;
        for (unsigned i = 0; i < n; i++) snprintf(hex + 2 * i, 3, "%02x", p[i]);
        hex[2 * n] = 0;
        logf_("[%u] %s -> %#x  %s", conn, info->name, status, hex);
        c->logged++;
    }
}

/* ---------------------------------------------------------------- frames */

static void close_conn(unsigned n)
{
    struct conn *c = &conns[n];
    if (!c->open) return;
    if (c->window) munmap(c->window, WINDOW_SIZE);
    free(c->cache_key);
    free(c->cache_val);
    memset(c, 0, sizeof(*c));
    logf_("game connection %u closed", n);
}

static void handle_frame(const struct fws_header *h, uint8_t *body)
{
    unsigned n = h->conn;
    if (h->type == FWS_HELLO) return;   /* repeated hellos of the helper */
    if (h->type == FWS_EXITED) { logf_("the game has ended"); exit(0); }
    if (h->type == FWS_LOG)
    {
        char text[512];
        size_t k = h->len < sizeof(text) - 1 ? h->len : sizeof(text) - 1;
        for (size_t i = 0; i < k; i++) text[i] = body[i] >= 0x20 && body[i] < 0x7f ? (char)body[i] : '?';
        text[k] = 0;
        logf_("guest: %s", text);
        return;
    }
    if (!n || n > FWS_MAX_CONNS) { logf_("bad connection id"); return; }
    struct conn *c = &conns[n];
    switch (h->type)
    {
    case FWS_OPEN:
    {
        uint32_t status = 0;
        if (h->len < sizeof(struct fws_open)) { logf_("bad OPEN"); return; }
        const struct fws_open *o = (const struct fws_open *)body;
        close_conn(n);
        if ((o->bits != 32 && o->bits != 64) || o->table != FWS_TABLE_HASH) status = 2;
        else
        {
            c->open = 1;
            c->pid = o->pid;
            c->bits = o->bits;
            size_t k = h->len - sizeof(*o);
            if (k > sizeof(c->name) - 1) k = sizeof(c->name) - 1;
            for (size_t i = 0; i < k; i++) { uint8_t ch = body[sizeof(*o) + i]; c->name[i] = ch >= 0x20 && ch < 0x7f ? (char)ch : '?'; }
            if (o->bits == 32)
            {
                /* 4 GB at a multiple of 4 GB, as Wine runtime patch 0043 lays it out */
                uint8_t *m = mmap(NULL, 2 * WINDOW_SIZE, PROT_NONE, MAP_ANON | MAP_PRIVATE, -1, 0);
                if (m == MAP_FAILED) { status = 3; c->open = 0; }
                else
                {
                    uintptr_t base = ((uintptr_t)m + WINDOW_SIZE - 1) & ~(uintptr_t)(WINDOW_SIZE - 1);
                    if (base > (uintptr_t)m) munmap(m, base - (uintptr_t)m);
                    munmap((uint8_t *)base + WINDOW_SIZE, (uintptr_t)m + 2 * WINDOW_SIZE - base - WINDOW_SIZE);
                    c->window = (uint8_t *)base;
                }
            }
            if (c->open) logf_("game connection %u opened: %s (pid %u, %u-bit)", n, c->name, c->pid, c->bits);
        }
        if (status) logf_("game connection %u refused (%u)", n, status);
        send_frame(FWS_OPENED, (uint16_t)n, &status, sizeof(status), NULL, 0);
        return;
    }
    case FWS_CALL:
        if (!c->open) { logf_("call on a connection that is not open"); return; }
        handle_call(n, body, h->len);
        return;
    case FWS_CLOSE:
        close_conn(n);
        exit(0);   /* a worker serves one game process */
    case FWS_DATA:
    case FWS_STORED:
        return;   /* late answers of an aborted call */
    default:
        logf_("unexpected message %u", h->type);
    }
}

/* ---------------------------------------------------------------- main */

static void usage(void)
{
    fprintf(stderr, "usage: fwsteam-proxy --channel <socket> --lsteamclient <lsteamclient.so> [--map <Mac>=<guest>]...\n"
                    "                     [--parent <pid>] [--verbose]\n");
    exit(2);
}

static void summary(void)
{
    logf_("%llu calls made, %llu refused", calls_made, calls_refused);
    for (unsigned i = 0; i < FWS_CALL_COUNT; i++)
        if (refused_count[i]) logf_("  %s (not allowed): %u", fws_calls[i].name, refused_count[i]);
}

/* ---------------------------------------------------------------- a worker: one game process
 *
 * On Windows every process that uses Steam has its own copy of Steam's client library, with
 * its own pipes, user and shutdown; programs depend on that (Rainbow Six Siege passes its
 * user and pipe handles the wrong way round, which only works while both are 1). So each
 * game process the guest helper connects gets a worker process of its own here, with its own
 * lsteamclient.so and Steam client library. The parent below owns the channel and passes
 * each connection's frames to its worker over a socket pair. */

static int worker_main(int fd, unsigned conn, const char *lsteamclient, int maps, const char **map_mac, const char **map_guest)
{
    snprintf(log_tag, sizeof(log_tag), "fwsteam-proxy[%u]: ", conn);
    chan = fd;
    load_lsteamclient(lsteamclient);
    p_set_log(stderr, verbose ? 1 : 0);
    for (int i = 0; i < maps; i++) p_add_map(map_mac[i], map_guest[i]);
    arena_pool = mmap(NULL, ARENA_SIZE * ARENA_COUNT, PROT_NONE, MAP_ANON | MAP_PRIVATE, -1, 0);
    originals = mmap(NULL, (size_t)MAX_PAGES * FWS_PAGE, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    frame_buf = malloc(FWS_MAX_FRAME);
    queue_buf = malloc(QUEUE_BYTES);
    uint8_t *body = malloc(FWS_MAX_FRAME);
    if (arena_pool == MAP_FAILED || originals == MAP_FAILED || !frame_buf || !queue_buf || !body) die("out of memory");
    atexit(summary);
    for (;;)
    {
        struct fws_header h;
        if (!queue_get(&h, body))
        {
            int r = read_frame(&h, body, 0);
            if (r) exit(0);   /* the parent closed the socket: the game or the proxy ended */
        }
        if (h.conn != conn) { logf_("a frame for connection %u", h.conn); continue; }
        handle_frame(&h, body);
    }
}

/* ---------------------------------------------------------------- the parent */

static int workers[FWS_MAX_CONNS + 1];   /* socket to each connection's worker, or -1 */
static pid_t worker_pids[FWS_MAX_CONNS + 1];

static int fd_write_all(int fd, const void *buf, size_t n)
{
    const char *p = buf;
    while (n)
    {
        ssize_t r = write(fd, p, n);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return -1;
        p += r;
        n -= (size_t)r;
    }
    return 0;
}

static int fd_read_all(int fd, void *buf, size_t n)
{
    char *p = buf;
    while (n)
    {
        ssize_t r = read(fd, p, n);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return -1;
        p += r;
        n -= (size_t)r;
    }
    return 0;
}

static void end_worker(unsigned n)
{
    if (workers[n] < 0) return;
    close(workers[n]);
    workers[n] = -1;
}

int main(int argc, char **argv)
{
    const char *channel = NULL, *lsteamclient = NULL;
    const char *map_mac[16], *map_guest[16];
    int maps = 0, worker_fd = -1;
    unsigned worker_conn = 0;
    pid_t parent = 0;
    for (int i = 1; i < argc; i++)
    {
        if (!strcmp(argv[i], "--channel") && i + 1 < argc) channel = argv[++i];
        else if (!strcmp(argv[i], "--lsteamclient") && i + 1 < argc) lsteamclient = argv[++i];
        else if (!strcmp(argv[i], "--parent") && i + 1 < argc) parent = (pid_t)strtol(argv[++i], NULL, 10);
        else if (!strcmp(argv[i], "--verbose")) verbose = 1;
        else if (!strcmp(argv[i], "--worker") && i + 2 < argc)
        {
            worker_fd = atoi(argv[++i]);
            worker_conn = (unsigned)atoi(argv[++i]);
        }
        else if (!strcmp(argv[i], "--map") && i + 1 < argc)
        {
            char *m = argv[++i], *eq = strrchr(m, '=');
            if (!eq || eq == m || !eq[1] || maps == 16) die("bad --map %s", m);
            *eq = 0;
            map_mac[maps] = m;
            map_guest[maps++] = eq + 1;
        }
        else usage();
    }
    if (!lsteamclient || (!channel && worker_fd < 0)) usage();

    /* The Steam overlay cannot draw into a game in a VM. */
    unsetenv("DYLD_INSERT_LIBRARIES");
    unsetenv("STEAM_DYLD_INSERT_LIBRARIES");
    const char *id = getenv("SteamAppId");
    snprintf(app_id, sizeof(app_id), "%s", id && strlen(id) < sizeof(app_id) ? id : "");
    signal(SIGPIPE, SIG_IGN);

    if (worker_fd >= 0)
    {
        if (!worker_conn || worker_conn > FWS_MAX_CONNS) usage();
        signal(SIGTERM, SIG_DFL);
        return worker_main(worker_fd, worker_conn, lsteamclient, maps, map_mac, map_guest);
    }

    const char *client = getenv("STEAM_COMPAT_CLIENT_INSTALL_PATH");
    logf_("app %s, Steam client library from %s", app_id[0] ? app_id : "(none)", client ? client : "(not set)");
    if (access(lsteamclient, R_OK)) die("cannot read %s", lsteamclient);
    char self[PATH_MAX];
    uint32_t self_len = sizeof(self);
    if (_NSGetExecutablePath(self, &self_len)) die("cannot find this program");

    struct sockaddr_un sa = { .sun_family = AF_UNIX };
    if (strlen(channel) >= sizeof(sa.sun_path)) die("channel path too long: %s", channel);
    strcpy(sa.sun_path, channel);
    chan = socket(AF_UNIX, SOCK_STREAM, 0);
    if (chan < 0 || connect(chan, (struct sockaddr *)&sa, sizeof(sa))) die("cannot open the channel %s: %s", channel, strerror(errno));
    for (unsigned i = 0; i <= FWS_MAX_CONNS; i++) workers[i] = -1;

    int kq = kqueue();
    struct kevent ev[4];
    int nev = 0;
    EV_SET(&ev[nev++], chan, EVFILT_READ, EV_ADD, 0, 0, NULL);
    signal(SIGTERM, SIG_IGN);
    signal(SIGINT, SIG_IGN);
    signal(SIGHUP, SIG_IGN);
    signal(SIGCHLD, SIG_IGN);   /* workers are reaped by the system */
    EV_SET(&ev[nev++], SIGTERM, EVFILT_SIGNAL, EV_ADD, 0, 0, NULL);
    EV_SET(&ev[nev++], SIGINT, EVFILT_SIGNAL, EV_ADD, 0, 0, NULL);
    if (parent > 0)
    {
        EV_SET(&ev[nev++], parent, EVFILT_PROC, EV_ADD, NOTE_EXIT, 0, NULL);
        if (kill(parent, 0) && errno == ESRCH) die("the parent is already gone");
    }
    if (kevent(kq, ev, nev, NULL, 0, NULL) < 0) die("kqueue: %s", strerror(errno));

    uint8_t *body = malloc(FWS_MAX_FRAME);
    if (!body) die("out of memory");
    int welcomed = 0;
    unsigned opened = 0;
    for (;;)
    {
        struct kevent got;
        int r = kevent(kq, NULL, 0, &got, 1, NULL);
        if (r < 0 && errno == EINTR) continue;
        if (r < 0) die("kqueue: %s", strerror(errno));
        if (got.filter == EVFILT_SIGNAL) { logf_("signal %d", (int)got.ident); break; }
        if (got.filter == EVFILT_PROC) { logf_("the parent has ended"); break; }
        struct fws_header h;
        if ((int)got.ident != chan)
        {
            /* A worker's frame, for the guest. */
            unsigned n = (unsigned)(uintptr_t)got.udata;
            if (n < 1 || n > FWS_MAX_CONNS || workers[n] < 0) continue;
            if (fd_read_all(workers[n], &h, sizeof(h)) || h.magic != FWS_MAGIC || h.len > FWS_MAX_FRAME || h.conn != n
                || fd_read_all(workers[n], body, h.len))
            {
                /* The worker ended (its game process closed, or it failed). */
                int was_open = workers[n] >= 0;
                end_worker(n);
                if (was_open) send_frame(FWS_BYE, (uint16_t)n, NULL, 0, NULL, 0);
                continue;
            }
            if (send_frame(h.type, h.conn, body, h.len, NULL, 0)) { logf_("the channel closed"); break; }
            continue;
        }
        int rr = read_frame(&h, body, !welcomed);
        if (rr == -1) { logf_("the channel closed"); break; }
        if (rr == -2) { logf_("the guest sent a malformed stream"); break; }
        if (!welcomed)
        {
            if (h.type != FWS_HELLO || h.conn || h.len != sizeof(struct fws_hello)) continue;
            struct fws_hello *hello = (struct fws_hello *)body;
            struct fws_welcome w = { FWS_PROTOCOL, 0, FWS_TABLE_HASH, hello->nonce, (uint32_t)getpid() };
            if (hello->protocol != FWS_PROTOCOL) w.status = 1;
            else if (hello->table != FWS_TABLE_HASH) w.status = 2;
            send_frame(FWS_WELCOME, 0, &w, sizeof(w), NULL, 0);
            if (w.status)
            {
                logf_("the guest's bridge does not match: protocol %u/%u, table %016llx/%016llx",
                      hello->protocol, FWS_PROTOCOL, (unsigned long long)hello->table, (unsigned long long)FWS_TABLE_HASH);
                exit(1);
            }
            logf_("guest helper connected (guest pid %u)", hello->guest_pid);
            welcomed = 1;
            continue;
        }
        if (h.conn == 0)
        {
            if (h.type == FWS_EXITED) { logf_("the game has ended"); break; }
            if (h.type == FWS_LOG)
            {
                char text[512];
                size_t k = h.len < sizeof(text) - 1 ? h.len : sizeof(text) - 1;
                for (size_t i = 0; i < k; i++) text[i] = body[i] >= 0x20 && body[i] < 0x7f ? (char)body[i] : '?';
                text[k] = 0;
                logf_("guest: %s", text);
            }
            continue;   /* repeated hellos */
        }
        unsigned n = h.conn;
        if (n > FWS_MAX_CONNS) { logf_("bad connection id"); continue; }
        if (h.type == FWS_OPEN)
        {
            /* A new game process: a new worker (an earlier one on this id ends). */
            end_worker(n);
            int sv[2];
            if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv)) { logf_("socketpair: %s", strerror(errno)); continue; }
            pid_t pid = fork();
            if (pid == 0)
            {
                close(sv[0]);
                close(chan);
                char fdtext[16], conntext[16];
                snprintf(fdtext, sizeof(fdtext), "%d", sv[1]);
                snprintf(conntext, sizeof(conntext), "%u", n);
                const char *wargv[8 + 2 * 16];
                int k = 0;
                wargv[k++] = self;
                wargv[k++] = "--worker"; wargv[k++] = fdtext; wargv[k++] = conntext;
                wargv[k++] = "--lsteamclient"; wargv[k++] = lsteamclient;
                char maptext[16][PATH_MAX * 2];
                for (int i = 0; i < maps; i++)
                {
                    snprintf(maptext[i], sizeof(maptext[i]), "%s=%s", map_mac[i], map_guest[i]);
                    wargv[k++] = "--map"; wargv[k++] = maptext[i];
                }
                if (verbose) wargv[k++] = "--verbose";
                wargv[k] = NULL;
                execv(self, (char *const *)wargv);
                _exit(127);
            }
            close(sv[1]);
            if (pid < 0) { close(sv[0]); logf_("fork: %s", strerror(errno)); continue; }
            workers[n] = sv[0];
            worker_pids[n] = pid;
            struct kevent wev;
            EV_SET(&wev, sv[0], EVFILT_READ, EV_ADD, 0, 0, (void *)(uintptr_t)n);
            kevent(kq, &wev, 1, NULL, 0, NULL);
            opened++;
        }
        if (workers[n] < 0)
        {
            if (h.type == FWS_CALL) logf_("a call on connection %u, which has no worker", n);
            continue;
        }
        struct fws_header out = h;
        if (fd_write_all(workers[n], &out, sizeof(out)) || (h.len && fd_write_all(workers[n], body, h.len)))
            end_worker(n);
        if (h.type == FWS_CLOSE) end_worker(n);
    }
    for (unsigned i = 1; i <= FWS_MAX_CONNS; i++) end_worker(i);
    logf_("%u game connection(s) served", opened);
    return 0;
}

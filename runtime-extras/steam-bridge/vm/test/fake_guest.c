/* fake_guest: tests fwsteam-proxy on the Mac, against the Steam client that is running,
 * without a VM. It plays the guest helper and one game process (64-bit or 32-bit): the
 * game's memory is a block here with guest addresses of its own, which the proxy reads with
 * FETCH and writes with STORE just as it would a process in the VM.
 *
 *   fake_guest --proxy <fwsteam-proxy> --lsteamclient <lsteamclient.so> --bits 64|32
 *              [--socket <path>] [--verbose]
 *
 * The environment needs SteamAppId (480 is Spacewar) and Steam must be running and logged
 * on. Exits 0 when every step got a sane answer; prints each one.
 *
 * Copyright 2026 FineWine contributors. GPL-3.0-or-later.
 */
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#include "protocol.h"
#include "fws_tables.h"

#define MEM_SIZE (8u << 20)
static uint8_t *mem;
static uint64_t base;          /* the guest address of mem[0] */
static unsigned bits;
static int chan = -1;
static uint32_t seq;
static uint16_t conn_id = 1;
static int second, shutdown_first;
static uint8_t *body;
static unsigned fetches, stores;
static int verbose;

static void fail(const char *what)
{
    fprintf(stderr, "FAIL: %s\n", what);
    exit(1);
}

static void write_all(const void *buf, size_t n)
{
    const char *p = buf;
    while (n)
    {
        ssize_t r = write(chan, p, n);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) fail("the proxy closed the channel");
        p += r;
        n -= (size_t)r;
    }
}

static void read_all(void *buf, size_t n)
{
    char *p = buf;
    while (n)
    {
        ssize_t r = read(chan, p, n);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) fail("the proxy closed the channel");
        p += r;
        n -= (size_t)r;
    }
}

static void send_frame(uint16_t type, uint16_t conn, const void *a, uint32_t alen, const void *b, uint32_t blen)
{
    struct fws_header h = { FWS_MAGIC, type, conn, alen + blen };
    write_all(&h, sizeof(h));
    if (alen) write_all(a, alen);
    if (blen) write_all(b, blen);
}

static void read_frame(struct fws_header *h)
{
    read_all(h, sizeof(*h));
    if (h->magic != FWS_MAGIC || h->len > FWS_MAX_FRAME) fail("a malformed frame from the proxy");
    if (h->len) read_all(body, h->len);
}

/* ---------------------------------------------------------------- the game's memory */

static uint64_t heap_next = 0x10000;
static uint64_t galloc(size_t n)
{
    uint64_t a = (heap_next + 15) & ~15ull;
    heap_next = a + n;
    if (heap_next > MEM_SIZE) fail("out of fake guest memory");
    return base + a;
}
static void *at(uint64_t guest) { return mem + (guest - base); }
static uint64_t gstr(const char *s) { uint64_t a = galloc(strlen(s) + 1); strcpy(at(a), s); return a; }

/* Params: 64-bit pointers are 8 bytes, 32-bit ones 4; the structs are packed. */
struct pbuf { uint8_t b[512]; unsigned n; };
static void p_u8(struct pbuf *p, uint8_t v) { p->b[p->n++] = v; }
static void p_u32(struct pbuf *p, uint32_t v) { memcpy(p->b + p->n, &v, 4); p->n += 4; }
static void p_u64(struct pbuf *p, uint64_t v) { memcpy(p->b + p->n, &v, 8); p->n += 8; }
static void p_ptr(struct pbuf *p, uint64_t v) { if (bits == 64) p_u64(p, v); else p_u32(p, (uint32_t)v); }
static uint64_t g_u64(const struct pbuf *p, unsigned off) { uint64_t v; memcpy(&v, p->b + off, 8); return v; }
static uint32_t g_u32(const struct pbuf *p, unsigned off) { uint32_t v; memcpy(&v, p->b + off, 4); return v; }

static unsigned code_of(const char *name)
{
    for (unsigned i = 0; i < FWS_CALL_COUNT; i++)
        if (!strcmp(fws_calls[i].name, name)) return i;
    fprintf(stderr, "no call %s\n", name);
    exit(1);
}

static uint32_t call(const char *name, struct pbuf *p)
{
    unsigned code = code_of(name);
    unsigned want = bits == 64 ? fws_calls[code].size64 : fws_calls[code].size32;
    if (p->n != want) { fprintf(stderr, "%s: built %u bytes of params, the table says %u\n", name, p->n, want); exit(1); }
    struct fws_call c = { code, ++seq };
    send_frame(FWS_CALL, conn_id, &c, sizeof(c), p->b, p->n);
    for (;;)
    {
        struct fws_header h;
        read_frame(&h);
        if (h.conn != conn_id) fail("a frame for another connection");
        if (h.type == FWS_FETCH)
        {
            struct fws_fetch f;
            memcpy(&f, body, sizeof(f));
            static uint8_t page[sizeof(struct fws_data) + FWS_PAGE];
            struct fws_data *d = (struct fws_data *)page;
            d->addr = f.addr;
            d->len = FWS_PAGE;
            d->readable = 0;
            memset(page + sizeof(*d), 0, FWS_PAGE);
            for (unsigned i = 0; i < FWS_PAGE / FWS_GUEST_PAGE; i++)
            {
                uint64_t a = f.addr + i * FWS_GUEST_PAGE;
                if (a < base || a + FWS_GUEST_PAGE > base + MEM_SIZE) continue;
                memcpy(page + sizeof(*d) + i * FWS_GUEST_PAGE, at(a), FWS_GUEST_PAGE);
                d->readable |= 1u << i;
            }
            if (verbose) fprintf(stderr, "  FETCH %#llx -> %#x\n", (unsigned long long)f.addr, d->readable);
            fetches++;
            send_frame(FWS_DATA, conn_id, page, sizeof(page), NULL, 0);
        }
        else if (h.type == FWS_STORE)
        {
            struct fws_store s;
            memcpy(&s, body, sizeof(s));
            if (s.len != h.len - sizeof(s)) fail("a STORE of the wrong length");
            if (s.addr < base || s.addr + s.len > base + MEM_SIZE)
            {
                fprintf(stderr, "  STORE outside the game's memory: %#llx +%u (left out)\n", (unsigned long long)s.addr, s.len);
                continue;
            }
            if (verbose) fprintf(stderr, "  STORE %#llx +%u\n", (unsigned long long)s.addr, s.len);
            stores++;
            memcpy(at(s.addr), body + sizeof(s), s.len);
        }
        else if (h.type == FWS_RESULT)
        {
            struct fws_result r;
            memcpy(&r, body, sizeof(r));
            if (r.seq != c.seq || h.len != sizeof(r) + p->n) fail("a RESULT that does not match the call");
            memcpy(p->b, body + sizeof(r), p->n);
            return r.status;
        }
        else fail("an unexpected frame");
    }
}

/* ---------------------------------------------------------------- the test */

static int failures;
static void check(int ok, const char *what)
{
    printf("%s %s\n", ok ? "ok  " : "FAIL", what);
    if (!ok) failures++;
}

int main(int argc, char **argv)
{
    const char *proxy = NULL, *lsteamclient = NULL, *sock = "/tmp/fwsteam-fake-guest.sock";
    bits = 64;
    for (int i = 1; i < argc; i++)
    {
        if (!strcmp(argv[i], "--proxy") && i + 1 < argc) proxy = argv[++i];
        else if (!strcmp(argv[i], "--lsteamclient") && i + 1 < argc) lsteamclient = argv[++i];
        else if (!strcmp(argv[i], "--bits") && i + 1 < argc) bits = (unsigned)atoi(argv[++i]);
        else if (!strcmp(argv[i], "--socket") && i + 1 < argc) sock = argv[++i];
        else if (!strcmp(argv[i], "--verbose")) verbose = 1;
        else if (!strcmp(argv[i], "--second")) second = 1;
        else if (!strcmp(argv[i], "--shutdown-first")) second = shutdown_first = 1;
        else { fprintf(stderr, "usage: fake_guest --proxy P --lsteamclient L --bits 64|32 [--socket S] [--verbose]\n"); return 2; }
    }
    if (!proxy || !lsteamclient || (bits != 32 && bits != 64)) { fprintf(stderr, "usage: fake_guest --proxy P --lsteamclient L --bits 64|32\n"); return 2; }
    signal(SIGPIPE, SIG_IGN);
    mem = calloc(1, MEM_SIZE);
    body = malloc(FWS_MAX_FRAME);
    base = bits == 64 ? 0x00007ff650000000ull : 0x10000000ull;

    struct sockaddr_un sa = { .sun_family = AF_UNIX };
    snprintf(sa.sun_path, sizeof(sa.sun_path), "%s", sock);
    unlink(sock);
    int ls = socket(AF_UNIX, SOCK_STREAM, 0);
    if (ls < 0 || bind(ls, (struct sockaddr *)&sa, sizeof(sa)) || listen(ls, 1)) fail("cannot listen");
    pid_t pid = fork();
    if (!pid)
    {
        char parent[16];
        snprintf(parent, sizeof(parent), "%d", (int)getppid());
        execl(proxy, proxy, "--channel", sock, "--lsteamclient", lsteamclient, "--parent", parent,
              verbose ? "--verbose" : NULL, (char *)NULL);
        _exit(127);
    }
    chan = accept(ls, NULL, NULL);
    if (chan < 0) fail("the proxy did not connect");

    /* The helper's hello, with some junk first, as an earlier client could leave. */
    write_all("junk", 4);
    struct fws_hello hello = { FWS_PROTOCOL, 4242, FWS_TABLE_HASH, 0x1122334455667788ull };
    send_frame(FWS_HELLO, 0, &hello, sizeof(hello), NULL, 0);
    struct fws_header h;
    read_frame(&h);
    struct fws_welcome w;
    memcpy(&w, body, sizeof(w));
    check(h.type == FWS_WELCOME && w.status == 0 && w.nonce == hello.nonce, "the proxy welcomes the helper");

    char open[sizeof(struct fws_open) + 16];
    struct fws_open o = { 777, bits, FWS_TABLE_HASH };
    memcpy(open, &o, sizeof(o));
    memcpy(open + sizeof(o), "fakegame.exe", 12);
    send_frame(FWS_OPEN, 1, open, sizeof(o) + 12, NULL, 0);
    read_frame(&h);
    uint32_t st;
    memcpy(&st, body, 4);
    check(h.type == FWS_OPENED && st == 0, "the proxy opens the game's connection");

    /* steamclient_init, as the stand-in's load_steamclient makes it */
    uint64_t tmppath = galloc(4096);
    struct pbuf p = { .n = 0 };
    p_ptr(&p, tmppath); p_ptr(&p, gstr("480")); p_u8(&p, 0); p_ptr(&p, 0); p_u8(&p, 1);
    st = call("steamclient_init", &p);
    check(st == 0, "init");

    /* CreateInterface("SteamClient020") */
    uint64_t rc = galloc(4);
    p.n = 0; p_u64(&p, 0); p_ptr(&p, gstr("SteamClient020")); p_ptr(&p, rc);
    st = call("steamclient_CreateInterface", &p);
    uint64_t client = g_u64(&p, 0);
    printf("     SteamClient020 = %#llx\n", (unsigned long long)client);
    check(st == 0 && client, "CreateInterface(SteamClient020)");
    if (!client) goto done;

    p.n = 0; p_u64(&p, client); p_u32(&p, 0);
    st = call("ISteamClient_SteamClient020_CreateSteamPipe", &p);
    int32_t pipe = (int32_t)g_u32(&p, 8);
    printf("     pipe %d\n", pipe);
    check(st == 0 && pipe, "CreateSteamPipe");

    p.n = 0; p_u64(&p, client); p_u32(&p, 0); p_u32(&p, (uint32_t)pipe);
    st = call("ISteamClient_SteamClient020_ConnectToGlobalUser", &p);
    int32_t user = (int32_t)g_u32(&p, 8);
    printf("     user %d\n", user);
    check(st == 0 && user, "ConnectToGlobalUser");

    p.n = 0; p_u64(&p, client); p_u64(&p, 0); p_u32(&p, (uint32_t)user); p_u32(&p, (uint32_t)pipe); p_ptr(&p, gstr("SteamUser023"));
    st = call("ISteamClient_SteamClient020_GetISteamUser", &p);
    uint64_t suser = g_u64(&p, 8);
    check(st == 0 && suser, "GetISteamUser(SteamUser023)");

    if (suser)
    {
        /* Steam may take a moment to report the new user as logged on. */
        int logged = 0;
        for (int tries = 0; tries < 8 && !logged; tries++)
        {
            if (tries) usleep(250000);
            p.n = 0; p_u64(&p, suser); p_u8(&p, 0);
            st = call("ISteamUser_SteamUser023_BLoggedOn", &p);
            logged = st == 0 && p.b[8] == 1;
        }
        printf("     logged on: %s\n", logged ? "yes" : "no (Steam itself may be offline: see its logs/connection_log.txt)");
        check(st == 0, "BLoggedOn answers");

        uint64_t id = galloc(8);
        p.n = 0; p_u64(&p, suser); p_ptr(&p, id);
        st = call("ISteamUser_SteamUser023_GetSteamID", &p);
        uint64_t sid;
        memcpy(&sid, at(id), 8);
        printf("     SteamID %llu (account type %u, universe %u)\n", (unsigned long long)sid, (unsigned)((sid >> 52) & 0xf), (unsigned)(sid >> 56));
        check(st == 0 && sid >> 56 == 1 && ((sid >> 52) & 0xf) == 1, "GetSteamID is an individual on the public universe (written by STORE)");
    }

    /* The version Rainbow Six Siege's steam_api64.dll asks for. */
    p.n = 0; p_u64(&p, client); p_u64(&p, 0); p_u32(&p, (uint32_t)user); p_u32(&p, (uint32_t)pipe); p_ptr(&p, gstr("SteamUser020"));
    st = call("ISteamClient_SteamClient020_GetISteamUser", &p);
    uint64_t suser20 = g_u64(&p, 8);
    check(st == 0 && suser20, "GetISteamUser(SteamUser020)");
    if (suser20)
    {
        uint64_t id = galloc(8);
        p.n = 0; p_u64(&p, suser20); p_ptr(&p, id);
        st = call("ISteamUser_SteamUser020_GetSteamID", &p);
        uint64_t sid;
        memcpy(&sid, at(id), 8);
        check(st == 0 && sid >> 56 == 1, "SteamUser020 GetSteamID");
    }

    p.n = 0; p_u64(&p, client); p_u64(&p, 0); p_u32(&p, (uint32_t)pipe); p_ptr(&p, gstr("SteamUtils010"));
    /* {iface, _ret, hSteamPipe, pchVersion} */
    st = call("ISteamClient_SteamClient020_GetISteamUtils", &p);
    uint64_t utils = g_u64(&p, 8);
    check(st == 0 && utils, "GetISteamUtils(SteamUtils010)");
    if (utils)
    {
        p.n = 0; p_u64(&p, utils); p_u32(&p, 0);
        st = call("ISteamUtils_SteamUtils010_GetAppID", &p);
        printf("     app id %u\n", g_u32(&p, 8));
        check(st == 0 && g_u32(&p, 8) == 480, "GetAppID is 480");

        p.n = 0; p_u64(&p, utils); p_u64(&p, 0); p_u64(&p, 0);   /* {iface, u_buffer _ret} */
        st = call("ISteamUtils_SteamUtils010_GetIPCountry", &p);
        uint64_t ubuf = g_u64(&p, 8), ulen = g_u64(&p, 16);
        check(st == 0 && ubuf && ulen && ulen < 16, "GetIPCountry returns a Mac buffer");
        if (ubuf)
        {
            /* what the stand-in's get_unix_buffer does with it: copy it into the game */
            uint64_t dst = galloc(ulen);
            p.n = 0; p_u64(&p, ubuf); p_u64(&p, ulen); p_ptr(&p, dst);
            st = call("steamclient_get_unix_buffer", &p);
            printf("     country \"%s\"\n", (char *)at(dst));
            check(st == 0 && strlen(at(dst)) == 2, "get_unix_buffer copies it into the game");

            p.n = 0; p_u64(&p, ubuf + 8); p_u64(&p, 64); p_ptr(&p, dst);
            st = call("steamclient_get_unix_buffer", &p);
            check(st != 0, "get_unix_buffer of a made-up buffer is refused");
        }
    }

    /* Things the guest may not invent. */
    p.n = 0; p_u64(&p, 0x4141414141414141ull); p_u32(&p, 0);
    st = call("ISteamClient_SteamClient020_CreateSteamPipe", &p);
    check(st != 0, "a made-up interface handle is refused");

    /* A callback poll: nothing may be waiting, but it must answer. */
    uint64_t msg = galloc(64);
    p.n = 0; p_u8(&p, 0); p_u32(&p, (uint32_t)pipe); p_u64(&p, 0); p_ptr(&p, msg); p_ptr(&p, galloc(4));
    if (p.n == (bits == 64 ? fws_calls[code_of("steamclient_Steam_BGetCallback")].size64 : fws_calls[code_of("steamclient_Steam_BGetCallback")].size32))
    {
        st = call("steamclient_Steam_BGetCallback", &p);
        check(st == 0, "Steam_BGetCallback answers");
    }
    else printf("skip Steam_BGetCallback (params layout differs: %u bytes)\n", p.n);

    if (second)
    {
        /* A second game process while the first keeps its connection (Ubisoft's starter,
         * then the game): its own init, interface, pipe and user. */
        if (shutdown_first)
        {
            /* The first program shuts Steam down as SteamAPI_Shutdown does (Ubisoft's starter
             * once it has the Steam info), keeping its connection open. */
            p.n = 0; p_u64(&p, client); p_u32(&p, (uint32_t)pipe); p_u32(&p, (uint32_t)user);
            call("ISteamClient_SteamClient020_ReleaseUser", &p);
            p.n = 0; p_u64(&p, client); p_u8(&p, 0); p_u32(&p, (uint32_t)pipe);
            call("ISteamClient_SteamClient020_BReleaseSteamPipe", &p);
            p.n = 0; p_u64(&p, client); p_u8(&p, 0);
            call("ISteamClient_SteamClient020_BShutdownIfAllPipesClosed", &p);
            printf("     first program: BShutdownIfAllPipesClosed -> %u\n", p.b[8]);
        }
        o.pid = 778;
        memcpy(open, &o, sizeof(o));
        send_frame(FWS_OPEN, 2, open, sizeof(o) + 12, NULL, 0);
        read_frame(&h);
        check(h.type == FWS_OPENED && h.conn == 2, "a second game connection opens");
        conn_id = 2;
        p.n = 0; p_ptr(&p, galloc(4096)); p_ptr(&p, gstr("480")); p_u8(&p, 0); p_ptr(&p, 0); p_u8(&p, 1);
        check(call("steamclient_init", &p) == 0, "second: init");
        p.n = 0; p_u64(&p, 0); p_ptr(&p, gstr("SteamClient020")); p_ptr(&p, galloc(4));
        st = call("steamclient_CreateInterface", &p);
        uint64_t client2 = g_u64(&p, 0);
        check(st == 0 && client2, "second: CreateInterface(SteamClient020)");
        p.n = 0; p_u64(&p, client2); p_u32(&p, 0);
        call("ISteamClient_SteamClient020_CreateSteamPipe", &p);
        int32_t pipe2 = (int32_t)g_u32(&p, 8);
        p.n = 0; p_u64(&p, client2); p_u32(&p, 0); p_u32(&p, (uint32_t)pipe2);
        call("ISteamClient_SteamClient020_ConnectToGlobalUser", &p);
        int32_t user2 = (int32_t)g_u32(&p, 8);
        printf("     second: pipe %d user %d\n", pipe2, user2);
        check(pipe2 && user2, "second: pipe and user");
        p.n = 0; p_u64(&p, client2); p_u64(&p, 0); p_u32(&p, (uint32_t)user2); p_u32(&p, (uint32_t)pipe2); p_ptr(&p, gstr("SteamUser020"));
        st = call("ISteamClient_SteamClient020_GetISteamUser", &p);
        check(st == 0 && g_u64(&p, 8), "second: GetISteamUser(SteamUser020)");
        send_frame(FWS_CLOSE, 2, NULL, 0, NULL, 0);
        conn_id = 1;
    }

    p.n = 0; p_u64(&p, client); p_u8(&p, 0); p_u32(&p, (uint32_t)pipe);
    st = call("ISteamClient_SteamClient020_BReleaseSteamPipe", &p);
    check(st == 0, "BReleaseSteamPipe");

done:
    printf("     %u pages fetched, %u stores\n", fetches, stores);
    send_frame(FWS_CLOSE, 1, NULL, 0, NULL, 0);
    uint32_t code = 0;
    send_frame(FWS_EXITED, 0, &code, 4, NULL, 0);
    int status;
    waitpid(pid, &status, 0);
    check(WIFEXITED(status) && WEXITSTATUS(status) == 0, "the proxy ends when the game has ended");
    unlink(sock);
    printf("%s: %d failure(s)\n", failures ? "FAILED" : "PASSED", failures);
    return failures ? 1 : 0;
}

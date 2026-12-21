/* The transport of FineWine's stand-in steamclient(64).dll for a game in a VM.
 *
 * The stand-in is lsteamclient's Windows half (Valve's, from Proton) with its unix calls
 * sent here instead of into Wine (main.patch). Each call goes to the guest helper's pipe
 * (fwsteam.exe), which carries it over a Seemless byte channel to fwsteam-proxy on the Mac.
 * While the call runs there, the proxy asks for the pages of this process that the call
 * reads (FETCH) and sends back the bytes it changed (STORE); then the result comes.
 *
 * Calls are made one at a time per process. A call the proxy refuses returns as if it had
 * failed quietly (its outputs stay zero), and is logged; so does any call once the
 * connection is lost, so the game carries on without Steam rather than crashing.
 *
 * Copyright 2026 FineWine contributors. GPL-3.0-or-later.
 */
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "windef.h"
#include "winbase.h"
#include "winreg.h"
#include "winternl.h"

#include "protocol.h"
#include "fws_tables.h"

#define STATUS_NOT_SUPPORTED     0xC00000BBu
#define STATUS_ACCESS_VIOLATION_ 0xC0000005u
#define STATUS_TOO_MANY_REQUESTS 0xC00002CDu

static CRITICAL_SECTION cs;
static HANDLE pipe = INVALID_HANDLE_VALUE;
static int lost;                 /* the connection failed: calls answer "no" from now on */
static uint32_t seq;
static int debug_level = -1;
static HANDLE log_file = INVALID_HANDLE_VALUE;
static uint8_t *buf;             /* FWS_MAX_FRAME */

/* ---------------------------------------------------------------- logging */

static void init_logging(void)
{
    char v[MAX_PATH];
    WCHAR path[MAX_PATH];
    if (debug_level >= 0) return;
    debug_level = 0;
    if (GetEnvironmentVariableA("FWSTEAM_DEBUG", v, sizeof(v)) && v[0]) debug_level = atoi(v) > 0 ? atoi(v) : 1;
    if (debug_level && GetEnvironmentVariableW(L"FWSTEAM_LOG", path, MAX_PATH))
        log_file = CreateFileW(path, FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_ALWAYS, 0, NULL);
}

static void log_text(const char *text)
{
    char line[1024];
    int n = snprintf(line, sizeof(line), "fwsteam-dll %04lx: %s", (unsigned long)GetCurrentProcessId(), text);
    if (n < 0) return;
    if (n >= (int)sizeof(line)) n = sizeof(line) - 1;
    OutputDebugStringA(line);
    if (log_file != INVALID_HANDLE_VALUE)
    {
        DWORD w;
        WriteFile(log_file, line, (DWORD)n, &w, NULL);
    }
}

static void logf_(const char *fmt, ...)
{
    char text[900];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(text, sizeof(text) - 2, fmt, ap);
    va_end(ap);
    strcat(text, "\n");
    log_text(text);
}

/* Wine's debug output (wine/debug.h), which lsteamclient's Windows half uses. */
struct __wine_debug_channel { unsigned char flags; char name[15]; };

unsigned char __cdecl __wine_dbg_get_channel_flags(struct __wine_debug_channel *channel)
{
    (void)channel;
    init_logging();
    if (debug_level >= 2) return 0xf;
    if (debug_level >= 1) return 0x7;   /* fixme, err, warn */
    return 0x2;                         /* err */
}

const char * __cdecl __wine_dbg_strdup(const char *str)
{
    static char ring[8192];
    static LONG pos;
    size_t n = strlen(str) + 1;
    if (n > 1024) n = 1024;
    LONG at = InterlockedExchangeAdd(&pos, (LONG)n) % (LONG)(sizeof(ring) - 1024);
    memcpy(ring + at, str, n);
    ring[at + n - 1] = 0;
    return ring + at;
}

int __cdecl __wine_dbg_output(const char *str)
{
    init_logging();
    log_text(str);
    return (int)strlen(str);
}

int __cdecl __wine_dbg_header(int cls, struct __wine_debug_channel *channel, const char *function)
{
    static const char *const names[] = { "fixme", "err", "warn", "trace" };
    char text[200];
    snprintf(text, sizeof(text), "%s:%s:%s ", names[cls & 3], channel ? channel->name : "", function ? function : "");
    init_logging();
    log_text(text);
    return (int)strlen(text);
}

/* ---------------------------------------------------------------- the pipe */

static int pipe_write(const void *data, DWORD len)
{
    const char *p = data;
    while (len)
    {
        DWORD w = 0;
        if (!WriteFile(pipe, p, len, &w, NULL) || !w) return -1;
        p += w;
        len -= w;
    }
    return 0;
}

static int pipe_read(void *data, DWORD len)
{
    char *p = data;
    while (len)
    {
        DWORD r = 0;
        if (!ReadFile(pipe, p, len, &r, NULL) || !r) return -1;
        p += r;
        len -= r;
    }
    return 0;
}

static int send_frame(uint16_t type, const void *a, uint32_t alen, const void *b, uint32_t blen)
{
    struct fws_header h = { FWS_MAGIC, type, 0, alen + blen };
    if (pipe_write(&h, sizeof(h))) return -1;
    if (alen && pipe_write(a, alen)) return -1;
    if (blen && pipe_write(b, blen)) return -1;
    return 0;
}

static int read_frame(struct fws_header *h)
{
    if (pipe_read(h, sizeof(*h))) return -1;
    if (h->magic != FWS_MAGIC || h->len > FWS_MAX_FRAME) return -2;
    return h->len ? pipe_read(buf, h->len) : 0;
}

static void lose(const char *what)
{
    if (!lost) logf_("Steam connection lost: %s (error %lu); further calls answer \"no\"", what, GetLastError());
    lost = 1;
    if (pipe != INVALID_HANDLE_VALUE) CloseHandle(pipe);
    pipe = INVALID_HANDLE_VALUE;
}

/* The helper's pipe: named in the environment it gives the game, or in the registry for
 * programs the game starts some other way. */
static int find_pipe_name(WCHAR *name, DWORD len)
{
    DWORD size = len * sizeof(WCHAR), type;
    if (GetEnvironmentVariableW(L"FWSTEAM_PIPE", name, len) && !wcsncmp(name, L"\\\\.\\pipe\\fwsteam-", 17)) return 1;
    if (!RegGetValueW(HKEY_CURRENT_USER, L"Software\\Valve\\Steam\\ActiveProcess", L"FineWinePipe", RRF_RT_REG_SZ,
                      &type, name, &size) && !wcsncmp(name, L"\\\\.\\pipe\\fwsteam-", 17))
        return 1;
    return 0;
}

static int connect_helper(void)
{
    WCHAR name[128], exe[MAX_PATH];
    if (pipe != INVALID_HANDLE_VALUE) return 0;
    if (lost) return -1;
    if (!buf && !(buf = HeapAlloc(GetProcessHeap(), 0, FWS_MAX_FRAME))) { lose("out of memory"); return -1; }
    if (!find_pipe_name(name, ARRAY_SIZE(name))) { lose("cannot open the helper's pipe (not named)"); return -1; }
    for (int tries = 0; tries < 20; tries++)
    {
        pipe = CreateFileW(name, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, 0, NULL);
        if (pipe != INVALID_HANDLE_VALUE) break;
        if (GetLastError() != ERROR_PIPE_BUSY && GetLastError() != ERROR_FILE_NOT_FOUND) break;
        WaitNamedPipeW(name, 500);
    }
    if (pipe == INVALID_HANDLE_VALUE) { lose("cannot open the helper's pipe"); return -1; }

    char open[sizeof(struct fws_open) + 260];
    struct fws_open *o = (struct fws_open *)open;
    o->pid = GetCurrentProcessId();
    o->bits = sizeof(void *) * 8;
    o->table = FWS_TABLE_HASH;
    DWORD n = GetModuleFileNameW(NULL, exe, MAX_PATH), k = 0;
    const WCHAR *base = exe;
    for (DWORD i = 0; i < n; i++) if (exe[i] == '\\') base = exe + i + 1;
    for (; base[k] && k < 260; k++) open[sizeof(*o) + k] = base[k] < 0x80 ? (char)base[k] : '?';
    struct fws_header h;
    if (send_frame(FWS_OPEN, open, sizeof(*o) + k, NULL, 0) || read_frame(&h) || h.type != FWS_OPENED || h.len < 4)
    {
        lose("the helper did not answer");
        return -1;
    }
    uint32_t status;
    memcpy(&status, buf, 4);
    if (status) { SetLastError(status); lose("the Mac side refused this game"); return -1; }
    return 0;
}

/* ---------------------------------------------------------------- this process's memory */

static int readable(const void *p)
{
    MEMORY_BASIC_INFORMATION mbi;
    if (!VirtualQuery(p, &mbi, sizeof(mbi)) || mbi.State != MEM_COMMIT) return 0;
    if (mbi.Protect & (PAGE_GUARD | PAGE_NOACCESS)) return 0;
    return (mbi.Protect & (PAGE_READONLY | PAGE_READWRITE | PAGE_WRITECOPY | PAGE_EXECUTE_READ |
                           PAGE_EXECUTE_READWRITE | PAGE_EXECUTE_WRITECOPY)) != 0;
}

static int writable(const void *p, size_t n)
{
    const char *a = p, *end = a + n;
    while (a < end)
    {
        MEMORY_BASIC_INFORMATION mbi;
        if (!VirtualQuery(a, &mbi, sizeof(mbi)) || mbi.State != MEM_COMMIT) return 0;
        if (mbi.Protect & (PAGE_GUARD | PAGE_NOACCESS)) return 0;
        if (!(mbi.Protect & (PAGE_READWRITE | PAGE_WRITECOPY | PAGE_EXECUTE_READWRITE | PAGE_EXECUTE_WRITECOPY))) return 0;
        a = (const char *)mbi.BaseAddress + mbi.RegionSize;
    }
    return 1;
}

static int answer_fetch(const struct fws_header *h)
{
    static uint8_t page[sizeof(struct fws_data) + FWS_PAGE];
    struct fws_fetch f;
    if (h->len != sizeof(f)) return -2;
    memcpy(&f, buf, sizeof(f));
    struct fws_data *d = (struct fws_data *)page;
    d->addr = f.addr;
    d->len = FWS_PAGE;
    d->readable = 0;
    memset(page + sizeof(*d), 0, FWS_PAGE);
    if (f.len == FWS_PAGE && !(f.addr & (FWS_PAGE - 1)) && f.addr <= (uint64_t)(ULONG_PTR)-1 - FWS_PAGE)
        for (unsigned i = 0; i < FWS_PAGE / FWS_GUEST_PAGE; i++)
        {
            const void *at = (const void *)(ULONG_PTR)(f.addr + i * FWS_GUEST_PAGE);
            if (!readable(at) || IsBadReadPtr(at, FWS_GUEST_PAGE)) continue;
            memcpy(page + sizeof(*d) + i * FWS_GUEST_PAGE, at, FWS_GUEST_PAGE);
            d->readable |= 1u << i;
        }
    return send_frame(FWS_DATA, page, sizeof(page), NULL, 0);
}

static void apply_store(const struct fws_header *h)
{
    struct fws_store s;
    if (h->len < sizeof(s)) return;
    memcpy(&s, buf, sizeof(s));
    if (s.len != h->len - sizeof(s) || s.addr > (uint64_t)(ULONG_PTR)-1 - s.len) return;
    void *at = (void *)(ULONG_PTR)s.addr;
    if (!writable(at, s.len) || IsBadWritePtr(at, s.len))
    {
        logf_("the Mac side wrote to %p (%u bytes), which cannot be written; left out", at, s.len);
        return;
    }
    memcpy(at, buf + sizeof(s), s.len);
}

/* ---------------------------------------------------------------- calls */

static uint32_t refused_logged[(FWS_CALL_COUNT + 31) / 32];

NTSTATUS fws_unix_call(unsigned int code, void *args)
{
    NTSTATUS status = 0;
    if (code >= FWS_CALL_COUNT) return STATUS_NOT_SUPPORTED;
    uint32_t size = fws_params_size[code];
    char head[sizeof(struct fws_call)];
    struct fws_header h;

    EnterCriticalSection(&cs);
    if (connect_helper()) goto done;
    struct fws_call call = { code, ++seq };
    memcpy(head, &call, sizeof(call));
    if (send_frame(FWS_CALL, head, sizeof(head), args, size)) { lose("the helper's pipe closed"); goto done; }
    for (;;)
    {
        int r = read_frame(&h);
        if (r) { lose(r == -1 ? "the helper's pipe closed" : "a malformed frame from the Mac side"); goto done; }
        if (h.type == FWS_FETCH) { if (answer_fetch(&h)) { lose("the helper's pipe closed"); goto done; } }
        else if (h.type == FWS_STORE) apply_store(&h);
        else if (h.type == FWS_RESULT && h.len == sizeof(struct fws_result) + size)
        {
            struct fws_result res;
            memcpy(&res, buf, sizeof(res));
            if (res.seq != call.seq) { lose("the reply does not match the call"); goto done; }
            status = res.status;
            if (status == STATUS_NOT_SUPPORTED || status == STATUS_TOO_MANY_REQUESTS || status == STATUS_ACCESS_VIOLATION_)
            {
                if (!(refused_logged[code / 32] & (1u << (code % 32))))
                {
                    refused_logged[code / 32] |= 1u << (code % 32);
                    logf_("call %s is not allowed (status %#x)", fws_call_names[code], (unsigned)status);
                }
                status = 0;   /* outputs stay as the caller set them: zero, false */
            }
            else memcpy(args, buf + sizeof(res), size);
            break;
        }
        else if (h.type == FWS_BYE) { lose("the Mac side ended the connection"); goto done; }
        else { lose("unexpected message"); goto done; }
    }
done:
    if (lost) status = 0xC0000001;   /* STATUS_UNSUCCESSFUL: init and CreateInterface fail, the rest warn */
    LeaveCriticalSection(&cs);
    return status;
}

void fws_init(HINSTANCE instance)
{
    (void)instance;
    InitializeCriticalSection(&cs);
}

void fws_detach(void)
{
    if (pipe != INVALID_HANDLE_VALUE)
    {
        send_frame(FWS_CLOSE, NULL, 0, NULL, 0);
        CloseHandle(pipe);
        pipe = INVALID_HANDLE_VALUE;
    }
}

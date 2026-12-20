/* fwsteam.exe: the guest helper of FineWine's Steam bridge across a VM.
 *
 *   fwsteam.exe [--install DIR] [--port NAME] [--log FILE] [--timeout S]
 *       Run by FineWine with the Seemless runner's `run-file` (from a read-only drive): copies
 *       itself into DIR (C:\FineWine\steam), then receives the stand-ins over the `files`
 *       channel from fwsteam-send into the same folder.
 *   fwsteam.exe --receive DIR [--port NAME] [--log FILE] [--timeout S]
 *       Only the second part.
 *   fwsteam.exe --port NAME --appid N [--language L] [--log FILE] [--debug N] [--cwd DIR]
 *               [--timeout S] -- GAME.exe [ARGS...]
 *       Run by FineWine with the runner's `play`: tells Windows programs where Steam's client
 *       library is (the stand-ins in this folder), opens the `steam` channel to fwsteam-proxy,
 *       starts the game in a job and carries the game's Steam calls between the stand-in in
 *       each of its processes (a named pipe each) and the channel, until the game's
 *       processes have all ended. Exits with the game's exit code.
 *
 * Copyright 2026 FineWine contributors. GPL-3.0-or-later.
 */
#define WIN32_LEAN_AND_MEAN
#ifndef UNICODE
#define UNICODE
#endif
#ifndef _UNICODE
#define _UNICODE
#endif
#include <windows.h>
#include <bcrypt.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#include "protocol.h"
#include "fws_tables.h"

#define DEFAULT_DIR L"C:\\FineWine\\steam"
#define EXIT_USAGE 2
#define EXIT_NO_MAC 3
#define EXIT_START 4
#define EXIT_COPY 5

#ifndef FWSTEAM_BUILD_ID
#define FWSTEAM_BUILD_ID "dev"
#endif

static HANDLE log_file = INVALID_HANDLE_VALUE;
static CRITICAL_SECTION log_cs;

static void logf_(const char *fmt, ...)
{
    char line[1200];
    SYSTEMTIME t;
    GetLocalTime(&t);
    int n = snprintf(line, sizeof(line), "%02u:%02u:%02u.%03u fwsteam: ", t.wHour, t.wMinute, t.wSecond, t.wMilliseconds);
    va_list ap;
    va_start(ap, fmt);
    n += vsnprintf(line + n, sizeof(line) - n - 2, fmt, ap);
    va_end(ap);
    if (n > (int)sizeof(line) - 3) n = sizeof(line) - 3;
    line[n++] = '\r';
    line[n++] = '\n';
    EnterCriticalSection(&log_cs);
    DWORD w;
    if (log_file != INVALID_HANDLE_VALUE) WriteFile(log_file, line, n, &w, NULL);
    HANDLE err = GetStdHandle(STD_ERROR_HANDLE);
    if (err && err != INVALID_HANDLE_VALUE) WriteFile(err, line, n, &w, NULL);
    LeaveCriticalSection(&log_cs);
}

static void open_log(const WCHAR *path)
{
    WIN32_FILE_ATTRIBUTE_DATA a;
    if (GetFileAttributesExW(path, GetFileExInfoStandard, &a) && a.nFileSizeLow > (1u << 20)) DeleteFileW(path);
    log_file = CreateFileW(path, FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_ALWAYS, 0, NULL);
}

/* ---------------------------------------------------------------- overlapped I/O */

static int io_write(HANDLE h, const void *data, DWORD len, DWORD timeout)
{
    OVERLAPPED o = { 0 };
    o.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
    DWORD done = 0;
    BOOL ok = WriteFile(h, data, len, NULL, &o);
    if (!ok && GetLastError() == ERROR_IO_PENDING)
    {
        if (WaitForSingleObject(o.hEvent, timeout) != WAIT_OBJECT_0) { CancelIoEx(h, &o); GetOverlappedResult(h, &o, &done, TRUE); ok = FALSE; SetLastError(WAIT_TIMEOUT); }
        else ok = GetOverlappedResult(h, &o, &done, FALSE);
    }
    else if (ok) GetOverlappedResult(h, &o, &done, FALSE);
    CloseHandle(o.hEvent);
    return ok ? (int)done : -1;
}

/* ---------------------------------------------------------------- the channel */

static HANDLE chan = INVALID_HANDLE_VALUE;
static CRITICAL_SECTION chan_cs;

static HANDLE open_channel(const char *port, DWORD timeout_ms)
{
    WCHAR path[128];
    swprintf(path, 128, L"\\\\.\\Global\\%hs", port);
    DWORD start = GetTickCount();
    DWORD last = 0;
    for (;;)
    {
        HANDLE h = CreateFileW(path, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, FILE_FLAG_OVERLAPPED, NULL);
        if (h != INVALID_HANDLE_VALUE) return h;
        if (GetLastError() != last) { last = GetLastError(); logf_("cannot open the channel %hs yet (error %lu)", port, last); }
        if (GetTickCount() - start > timeout_ms) return INVALID_HANDLE_VALUE;
        Sleep(250);
    }
}

/* Writes in pieces of at most 4 KiB; while no Mac client is connected the port refuses
 * writes, so they are tried again. */
static int chan_write_raw(const uint8_t *p, size_t n)
{
    DWORD start = GetTickCount();
    while (n)
    {
        DWORD piece = n > FWS_CHANNEL_CHUNK ? FWS_CHANNEL_CHUNK : (DWORD)n;
        int w = io_write(chan, p, piece, 30000);
        if (w <= 0)
        {
            if (GetTickCount() - start > 30000) return -1;
            Sleep(50);
            continue;
        }
        p += w;
        n -= (size_t)w;
    }
    return 0;
}

static int chan_send(uint16_t type, uint16_t conn, const void *a, uint32_t alen, const void *b, uint32_t blen)
{
    struct fws_header h = { FWS_MAGIC, type, conn, alen + blen };
    int r = 0;
    EnterCriticalSection(&chan_cs);
    if (chan_write_raw((const uint8_t *)&h, sizeof(h)) || (alen && chan_write_raw(a, alen)) || (blen && chan_write_raw(b, blen))) r = -1;
    LeaveCriticalSection(&chan_cs);
    return r;
}

/* A stream reader over a handle, for frames. */
/* A stream reader over an overlapped handle, for frames. Its read stays pending across
 * timeouts and is never cancelled: cancelling a read on the VM's serial port can lose the
 * bytes arriving at that moment (2026-12-20, the first install of the rebuilt bridge). */
struct reader
{
    HANDLE h;
    uint8_t *buf;
    size_t have, cap;
    OVERLAPPED ov;
    int pending;
    uint8_t in[FWS_CHANNEL_CHUNK];
};

static void reader_init(struct reader *r, HANDLE h)
{
    memset(r, 0, sizeof(*r));
    r->h = h;
    r->cap = FWS_MAX_FRAME + sizeof(struct fws_header) + FWS_CHANNEL_CHUNK;
    r->buf = malloc(r->cap);
    r->ov.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
}

static int reader_fill(struct reader *r, size_t want, DWORD timeout)
{
    DWORD start = GetTickCount();
    while (r->have < want)
    {
        DWORD done = 0;
        if (!r->pending)
        {
            DWORD room = (DWORD)(r->cap - r->have);
            if (room > FWS_CHANNEL_CHUNK) room = FWS_CHANNEL_CHUNK;
            ResetEvent(r->ov.hEvent);
            if (ReadFile(r->h, r->in, room, NULL, &r->ov)) r->pending = 1;
            else if (GetLastError() == ERROR_IO_PENDING) r->pending = 1;
            else return -1;
        }
        DWORD left = INFINITE;
        if (timeout != INFINITE)
        {
            DWORD spent = GetTickCount() - start;
            left = spent >= timeout ? 0 : timeout - spent;
        }
        DWORD w = WaitForSingleObject(r->ov.hEvent, left);
        if (w == WAIT_TIMEOUT) return -2;   /* the read stays pending for the next call */
        if (w != WAIT_OBJECT_0) return -1;
        r->pending = 0;
        if (!GetOverlappedResult(r->h, &r->ov, &done, FALSE)) return -1;
        if (!done) continue;
        memcpy(r->buf + r->have, r->in, done);
        r->have += done;
    }
    return 0;
}

/* The next frame (header and body at r->buf); `resync` skips bytes that are not a frame. */
static int reader_next(struct reader *r, struct fws_header *h, DWORD timeout, int resync)
{
    for (;;)
    {
        int e = reader_fill(r, sizeof(*h), timeout);
        if (e) return e;
        memcpy(h, r->buf, sizeof(*h));
        if (h->magic != FWS_MAGIC || h->len > FWS_MAX_FRAME)
        {
            if (!resync) return -3;
            memmove(r->buf, r->buf + 1, --r->have);
            continue;
        }
        e = reader_fill(r, sizeof(*h) + h->len, timeout);
        if (e) return e;
        return 0;
    }
}

static void reader_drop(struct reader *r, const struct fws_header *h)
{
    size_t n = sizeof(*h) + h->len;
    memmove(r->buf, r->buf + n, r->have - n);
    r->have -= n;
}

static uint64_t random64(void)
{
    uint64_t v = 0;
    BCryptGenRandom(NULL, (UCHAR *)&v, sizeof(v), BCRYPT_USE_SYSTEM_PREFERRED_RNG);
    return v ? v : GetTickCount64();
}

/* ---------------------------------------------------------------- receiving files */

static int good_path(const char *p, uint32_t n)
{
    if (!n || n > FWS_COPY_MAX_PATH || p[0] == '/') return 0;
    uint32_t start = 0;
    for (uint32_t i = 0; i <= n; i++)
    {
        if (i == n || p[i] == '/')
        {
            if (i == start || (i - start == 1 && p[start] == '.') || (i - start == 2 && p[start] == '.' && p[start + 1] == '.')) return 0;
            start = i + 1;
            continue;
        }
        char c = p[i];
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-')) return 0;
    }
    return 1;
}

static int make_dirs(const WCHAR *path)
{
    WCHAR tmp[MAX_PATH];
    wcsncpy(tmp, path, MAX_PATH - 1);
    tmp[MAX_PATH - 1] = 0;
    for (WCHAR *p = tmp + 3; *p; p++)
        if (*p == '\\') { *p = 0; CreateDirectoryW(tmp, NULL); *p = '\\'; }
    return CreateDirectoryW(tmp, NULL) || GetLastError() == ERROR_ALREADY_EXISTS;
}

static int receive_files(const WCHAR *dir, const char *port, DWORD timeout_ms)
{
    if (!make_dirs(dir)) { logf_("cannot create %ls (error %lu)", dir, GetLastError()); return EXIT_COPY; }
    chan = open_channel(port, timeout_ms);
    if (chan == INVALID_HANDLE_VALUE) { logf_("cannot open the channel %hs", port); return EXIT_NO_MAC; }
    static struct reader r;
    reader_init(&r, chan);
    uint64_t nonce = random64();
    struct fws_copy_hello hello = { FWS_PROTOCOL, GetCurrentProcessId(), nonce };
    struct fws_header h;
    DWORD start = GetTickCount();
    int began = 0;
    DWORD last_hello = GetTickCount() - 1000;
    uint32_t files = 0, got_files = 0;
    uint64_t bytes = 0, got_bytes = 0;
    HANDLE out = INVALID_HANDLE_VALUE;
    WCHAR part[MAX_PATH], final[MAX_PATH];
    uint64_t size = 0, written = 0;
    BCRYPT_ALG_HANDLE alg = NULL;
    BCRYPT_HASH_HANDLE hash = NULL;
    const char *error = NULL;
    BCryptOpenAlgorithmProvider(&alg, BCRYPT_SHA256_ALGORITHM, NULL, 0);

    while (!error)
    {
        if (!began)
        {
            if (GetTickCount() - start > timeout_ms) { error = "nothing arrived"; break; }
            if (GetTickCount() - last_hello >= 1000)
            {
                chan_send(FWS_COPY_HELLO, 0, &hello, sizeof(hello), NULL, 0);
                last_hello = GetTickCount();
            }
        }
        int e = reader_next(&r, &h, began ? timeout_ms : 250, !began);
        if (e == -2 && !began) continue;
        if (e == -2) { error = "nothing arrived"; break; }
        if (e) { error = e == -3 ? "malformed frame" : "channel closed"; break; }
        const uint8_t *body = r.buf + sizeof(h);
        switch (h.type)
        {
        case FWS_FILES_BEGIN:
        {
            struct fws_files_begin b;
            if (h.len < sizeof(b)) { error = "malformed frame"; break; }
            memcpy(&b, body, sizeof(b));
            if (b.nonce != nonce) break;           /* for an earlier run */
            if (began) { error = "unexpected FILES_BEGIN"; break; }
            if (b.protocol != FWS_PROTOCOL) { error = "unknown copy protocol"; break; }
            if (b.files > FWS_COPY_MAX_FILES || b.bytes > FWS_COPY_MAX_BYTES) { error = "too much to receive"; break; }
            began = 1;
            files = b.files;
            bytes = b.bytes;
            logf_("receiving %u files, %llu bytes into %ls", files, (unsigned long long)bytes, dir);
            break;
        }
        case FWS_FILE_BEGIN:
        {
            struct fws_file_begin b;
            if (!began || out != INVALID_HANDLE_VALUE || h.len <= sizeof(b)) { error = "unexpected FILE_BEGIN"; break; }
            memcpy(&b, body, sizeof(b));
            const char *path = (const char *)body + sizeof(b);
            uint32_t plen = h.len - sizeof(b);
            if (!good_path(path, plen) || got_files >= files || b.size > bytes - got_bytes)
            {
                logf_("refused path %.*s", (int)plen, path);
                error = "refused path";
                break;
            }
            WCHAR rel[FWS_COPY_MAX_PATH + 1];
            for (uint32_t i = 0; i < plen; i++) rel[i] = path[i] == '/' ? L'\\' : (WCHAR)path[i];
            rel[plen] = 0;
            swprintf(final, MAX_PATH, L"%ls\\%ls", dir, rel);
            swprintf(part, MAX_PATH, L"%ls.fwpart", final);
            WCHAR parent[MAX_PATH];
            wcscpy(parent, final);
            WCHAR *slash = wcsrchr(parent, L'\\');
            if (slash) { *slash = 0; make_dirs(parent); }
            out = CreateFileW(part, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, 0, NULL);
            if (out == INVALID_HANDLE_VALUE) { logf_("cannot create %ls (error %lu)", part, GetLastError()); error = "cannot create a file"; break; }
            size = b.size;
            written = 0;
            if (hash) BCryptDestroyHash(hash);
            hash = NULL;
            BCryptCreateHash(alg, &hash, NULL, 0, NULL, 0, 0);
            break;
        }
        case FWS_FILE_DATA:
        {
            DWORD w;
            if (out == INVALID_HANDLE_VALUE || written + h.len > size) { error = "unexpected FILE_DATA"; break; }
            if (!WriteFile(out, body, h.len, &w, NULL) || w != h.len) { logf_("cannot write %ls (error %lu)", part, GetLastError()); error = "cannot write"; break; }
            BCryptHashData(hash, (PUCHAR)body, h.len, 0);
            written += h.len;
            break;
        }
        case FWS_FILE_END:
        {
            uint8_t digest[32];
            if (out == INVALID_HANDLE_VALUE || h.len != 32) { error = "unexpected FILE_END"; break; }
            CloseHandle(out);
            out = INVALID_HANDLE_VALUE;
            BCryptFinishHash(hash, digest, 32, 0);
            if (written != size) { logf_("%ls: %llu of %llu bytes", final, (unsigned long long)written, (unsigned long long)size); error = "short file"; break; }
            if (memcmp(digest, body, 32)) { logf_("%ls: contents differ from the Mac's", final); error = "contents differ"; break; }
            if (!MoveFileExW(part, final, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH))
            {
                logf_("cannot replace %ls (error %lu)", final, GetLastError());
                error = "cannot replace a file (is a game still running?)";
                break;
            }
            got_files++;
            got_bytes += size;
            break;
        }
        case FWS_FILES_END:
            if (!began || out != INVALID_HANDLE_VALUE) { error = "unexpected FILES_END"; break; }
            if (got_files != files || got_bytes != bytes)
            {
                logf_("got %u files / %llu bytes, announced %u / %llu", got_files, (unsigned long long)got_bytes, files, (unsigned long long)bytes);
                error = "files missing";
                break;
            }
            goto finished;
        default:
            if (began) { logf_("unexpected message %u", h.type); error = "unexpected message"; }
        }
        reader_drop(&r, &h);
    }
finished:
    if (out != INVALID_HANDLE_VALUE) { CloseHandle(out); DeleteFileW(part); }
    if (hash) BCryptDestroyHash(hash);
    if (alg) BCryptCloseAlgorithmProvider(alg, 0);
    uint32_t status = error ? 1 : 0;
    const char *text = error ? error : "ok";
    chan_send(FWS_COPY_DONE, 0, &status, sizeof(status), text, (uint32_t)strlen(text));
    FlushFileBuffers(chan);
    Sleep(200);
    if (error) { logf_("copy failed: %s", error); return EXIT_COPY; }

    SYSTEMTIME t;
    GetSystemTime(&t);
    char json[256];
    int n = snprintf(json, sizeof(json), "{\"buildid\":\"%s\",\"files\":%u,\"bytes\":%llu,\"copied\":\"%04u-%02u-%02uT%02u:%02u:%02uZ\"}\n",
                     FWSTEAM_BUILD_ID, files, (unsigned long long)bytes, t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute, t.wSecond);
    WCHAR jpath[MAX_PATH];
    swprintf(jpath, MAX_PATH, L"%ls\\fwsteam-copy.json", dir);
    HANDLE j = CreateFileW(jpath, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, 0, NULL);
    if (j != INVALID_HANDLE_VALUE) { DWORD w; WriteFile(j, json, n, &w, NULL); CloseHandle(j); }
    logf_("received %u files, %llu bytes (build %s)", files, (unsigned long long)bytes, FWSTEAM_BUILD_ID);
    return 0;
}

static int install_self(const WCHAR *dir)
{
    WCHAR self[MAX_PATH], dest[MAX_PATH], part[MAX_PATH];
    if (!make_dirs(dir)) { logf_("cannot create %ls (error %lu)", dir, GetLastError()); return EXIT_COPY; }
    GetModuleFileNameW(NULL, self, MAX_PATH);
    swprintf(dest, MAX_PATH, L"%ls\\fwsteam.exe", dir);
    if (!_wcsicmp(self, dest)) return 0;
    swprintf(part, MAX_PATH, L"%ls.fwpart", dest);
    if (!CopyFileW(self, part, FALSE) || !MoveFileExW(part, dest, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH))
    {
        logf_("cannot install %ls (error %lu)", dest, GetLastError());
        DeleteFileW(part);
        return EXIT_COPY;
    }
    logf_("installed %ls", dest);
    return 0;
}

/* ---------------------------------------------------------------- game connections */

struct gconn
{
    HANDLE pipe;
    CRITICAL_SECTION cs;
    int open;
};
static struct gconn gconns[FWS_MAX_CONNS + 1];
static CRITICAL_SECTION gconns_cs;
static WCHAR pipe_name[64];
static volatile LONG mac_ready;
static HANDLE welcome_event;
static uint64_t hello_nonce;
static volatile LONG channel_dead;

static DWORD WINAPI game_conn_thread(void *arg)
{
    unsigned n = (unsigned)(ULONG_PTR)arg;
    struct gconn *g = &gconns[n];
    struct reader *rp = malloc(sizeof(struct reader));
    if (!rp) return 0;
    reader_init(rp, g->pipe);
    struct fws_header h;
    logf_("connection %u opened", n);
    while (rp->buf && !channel_dead)
    {
        int e = reader_next(rp, &h, INFINITE, 0);
        if (e)
        {
            if (e == -3) logf_("connection %u sent a malformed frame", n);
            break;
        }
        if (h.type != FWS_OPEN && h.type != FWS_CALL && h.type != FWS_DATA && h.type != FWS_CLOSE && h.type != FWS_STORED)
        {
            logf_("connection %u sent message type %u", n, h.type);
            break;
        }
        if (chan_send(h.type, (uint16_t)n, rp->buf + sizeof(h), h.len, NULL, 0)) { logf_("channel write failed (error %lu)", GetLastError()); break; }
        reader_drop(rp, &h);
        if (h.type == FWS_CLOSE) break;
    }
    chan_send(FWS_CLOSE, (uint16_t)n, NULL, 0, NULL, 0);
    EnterCriticalSection(&g->cs);
    CloseHandle(g->pipe);
    g->pipe = INVALID_HANDLE_VALUE;
    g->open = 0;
    LeaveCriticalSection(&g->cs);
    CloseHandle(rp->ov.hEvent);
    free(rp->buf);
    free(rp);
    logf_("connection %u closed", n);
    return 0;
}

static DWORD WINAPI pipe_server_thread(void *arg)
{
    (void)arg;
    for (;;)
    {
        HANDLE p = CreateNamedPipeW(pipe_name, PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED, PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
                                    PIPE_UNLIMITED_INSTANCES, 65536, 65536, 0, NULL);
        if (p == INVALID_HANDLE_VALUE) { logf_("cannot create the pipe (error %lu)", GetLastError()); Sleep(1000); continue; }
        OVERLAPPED o = { 0 };
        o.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL);
        BOOL ok = ConnectNamedPipe(p, &o);
        if (!ok && GetLastError() == ERROR_IO_PENDING) { DWORD d; ok = GetOverlappedResult(p, &o, &d, TRUE); }
        else if (!ok && GetLastError() == ERROR_PIPE_CONNECTED) ok = TRUE;
        CloseHandle(o.hEvent);
        if (!ok) { CloseHandle(p); continue; }
        unsigned n;
        EnterCriticalSection(&gconns_cs);
        for (n = 1; n <= FWS_MAX_CONNS && gconns[n].open; n++);
        if (n <= FWS_MAX_CONNS) { gconns[n].open = 1; gconns[n].pipe = p; }
        LeaveCriticalSection(&gconns_cs);
        if (n > FWS_MAX_CONNS) { logf_("too many game connections"); CloseHandle(p); continue; }
        CloseHandle(CreateThread(NULL, 0, game_conn_thread, (void *)(ULONG_PTR)n, 0, NULL));
    }
    return 0;
}

static DWORD WINAPI channel_reader_thread(void *arg)
{
    (void)arg;
    static struct reader r;
    reader_init(&r, chan);
    struct fws_header h;
    while (r.buf)
    {
        int e = reader_next(&r, &h, INFINITE, !mac_ready);
        if (e) { logf_(e == -3 ? "malformed frame from the Mac side" : "channel closed"); break; }
        const uint8_t *body = r.buf + sizeof(h);
        if (h.conn == 0)
        {
            if (h.type == FWS_WELCOME && h.len == sizeof(struct fws_welcome))
            {
                struct fws_welcome w;
                memcpy(&w, body, sizeof(w));
                if (w.nonce == hello_nonce && !mac_ready)
                {
                    if (w.status)
                        logf_("the Mac side refused: status %u (table %016llx; ours %016llx)", w.status,
                              (unsigned long long)w.table, (unsigned long long)FWS_TABLE_HASH);
                    else
                    {
                        logf_("Mac side ready (proxy pid %u)", w.proxy_pid);
                        InterlockedExchange(&mac_ready, 1);
                    }
                    SetEvent(welcome_event);
                }
            }
            else if (h.type == FWS_BYE && h.len >= 4)
            {
                uint32_t code;
                memcpy(&code, body, 4);
                logf_("the Mac side ended the channel: code %u %.*s", code, (int)(h.len - 4), body + 4);
            }
        }
        else if (h.conn <= FWS_MAX_CONNS)
        {
            struct gconn *g = &gconns[h.conn];
            EnterCriticalSection(&g->cs);
            if (g->open && g->pipe != INVALID_HANDLE_VALUE)
            {
                struct fws_header out = h;
                out.conn = 0;
                if (io_write(g->pipe, &out, sizeof(out), 10000) != sizeof(out) || (h.len && io_write(g->pipe, body, h.len, 10000) != (int)h.len))
                    logf_("connection %u: the game is not reading", h.conn);
            }
            LeaveCriticalSection(&g->cs);
        }
        reader_drop(&r, &h);
    }
    InterlockedExchange(&channel_dead, 1);
    SetEvent(welcome_event);
    return 0;
}

/* ---------------------------------------------------------------- Steam, as the game sees it */

static void set_sz(HKEY root, const WCHAR *key, const WCHAR *name, const WCHAR *value)
{
    LSTATUS s = RegSetKeyValueW(root, key, name, REG_SZ, value, (DWORD)((wcslen(value) + 1) * sizeof(WCHAR)));
    if (s && root == HKEY_CURRENT_USER) logf_("cannot set %ls\\%ls (error %ld)", key, name, (long)s);
}

static void set_dword(HKEY root, const WCHAR *key, const WCHAR *name, DWORD value)
{
    RegSetKeyValueW(root, key, name, REG_DWORD, &value, sizeof(value));
}

static void setup_steam(const WCHAR *dir, unsigned appid, const WCHAR *language)
{
    static const WCHAR active[] = L"Software\\Valve\\Steam\\ActiveProcess";
    WCHAR path[MAX_PATH], exe[MAX_PATH], apps[96];
    set_dword(HKEY_CURRENT_USER, active, L"pid", GetCurrentProcessId());
    swprintf(path, MAX_PATH, L"%ls\\steamclient64.dll", dir);
    set_sz(HKEY_CURRENT_USER, active, L"SteamClientDll64", path);
    swprintf(path, MAX_PATH, L"%ls\\steamclient.dll", dir);
    set_sz(HKEY_CURRENT_USER, active, L"SteamClientDll", path);
    set_sz(HKEY_CURRENT_USER, active, L"Universe", L"Public");
    set_sz(HKEY_CURRENT_USER, active, L"SteamPath", dir);
    set_sz(HKEY_CURRENT_USER, active, L"FineWinePipe", pipe_name);
    set_sz(HKEY_CURRENT_USER, L"Software\\Valve\\Steam", L"SteamPath", dir);
    swprintf(exe, MAX_PATH, L"%ls\\fwsteam.exe", dir);
    set_sz(HKEY_CURRENT_USER, L"Software\\Valve\\Steam", L"SteamExe", exe);
    if (language && *language) set_sz(HKEY_CURRENT_USER, L"Software\\Valve\\Steam", L"language", language);
    /* Ubisoft Connect and others look here; needs an administrator, so it may not stick. */
    RegSetKeyValueW(HKEY_LOCAL_MACHINE, L"Software\\Wow6432Node\\Valve\\Steam", L"InstallPath", REG_SZ, dir, (DWORD)((wcslen(dir) + 1) * sizeof(WCHAR)));
    RegSetKeyValueW(HKEY_LOCAL_MACHINE, L"Software\\Valve\\Steam", L"InstallPath", REG_SZ, dir, (DWORD)((wcslen(dir) + 1) * sizeof(WCHAR)));
    if (appid)
    {
        swprintf(apps, 96, L"Software\\Valve\\Steam\\Apps\\%u", appid);
        set_dword(HKEY_CURRENT_USER, apps, L"Installed", 1);
        set_dword(HKEY_CURRENT_USER, apps, L"Running", 1);
        set_dword(HKEY_CURRENT_USER, apps, L"Updating", 0);
    }
}

static void end_steam(unsigned appid)
{
    WCHAR apps[96];
    if (!appid) return;
    swprintf(apps, 96, L"Software\\Valve\\Steam\\Apps\\%u", appid);
    set_dword(HKEY_CURRENT_USER, apps, L"Running", 0);
}

static LRESULT CALLBACK steam_wndproc(HWND w, UINT m, WPARAM a, LPARAM b) { return DefWindowProcW(w, m, a, b); }

/* Some launchers look for Steam's window. */
static DWORD WINAPI steam_window_thread(void *arg)
{
    (void)arg;
    WNDCLASSEXW wc = { sizeof(wc) };
    wc.lpfnWndProc = steam_wndproc;
    wc.hInstance = GetModuleHandleW(NULL);
    wc.lpszClassName = L"vguiPopupWindow";
    RegisterClassExW(&wc);
    CreateWindowExW(0, wc.lpszClassName, L"Steam", WS_POPUP, 40, 40, 1, 1, NULL, NULL, wc.hInstance, NULL);
    MSG msg;
    while (GetMessageW(&msg, NULL, 0, 0) > 0) DispatchMessageW(&msg);
    return 0;
}

/* ---------------------------------------------------------------- main */

static void append_arg(WCHAR *cmd, size_t cap, const WCHAR *arg)
{
    size_t n = wcslen(cmd);
    int quote = !*arg || wcspbrk(arg, L" \t\"") != NULL;
    if (n && n + 1 < cap) cmd[n++] = L' ';
    if (quote && n + 1 < cap) cmd[n++] = L'"';
    for (const WCHAR *p = arg; *p && n + 3 < cap; p++)
    {
        size_t bs = 0;
        while (*p == L'\\') { bs++; p++; }
        if (!*p) { for (size_t i = 0; i < (quote ? bs * 2 : bs) && n + 1 < cap; i++) cmd[n++] = L'\\'; break; }
        if (*p == L'"') { for (size_t i = 0; i < bs * 2 + 1 && n + 1 < cap; i++) cmd[n++] = L'\\'; }
        else for (size_t i = 0; i < bs && n + 1 < cap; i++) cmd[n++] = L'\\';
        cmd[n++] = *p;
    }
    if (quote && n + 1 < cap) cmd[n++] = L'"';
    cmd[n] = 0;
}

static void usage(void)
{
    logf_("usage: fwsteam.exe [--port NAME] [--appid N] [--language L] [--log FILE] [--debug N] [--cwd DIR] [--timeout S]\n"
          "                   -- GAME.exe [ARGS...]\n"
          "       fwsteam.exe --receive DIR [--port NAME] [--log FILE] [--timeout S]\n"
          "       fwsteam.exe [--install DIR [--port NAME] [--log FILE] [--timeout S]]");
}

int wmain(int argc, WCHAR **argv)
{
    InitializeCriticalSection(&log_cs);
    InitializeCriticalSection(&chan_cs);
    InitializeCriticalSection(&gconns_cs);
    for (unsigned i = 0; i <= FWS_MAX_CONNS; i++) { InitializeCriticalSection(&gconns[i].cs); gconns[i].pipe = INVALID_HANDLE_VALUE; }

    const WCHAR *dir = DEFAULT_DIR, *log = NULL, *cwd = NULL, *language = NULL, *receive = NULL, *install = NULL;
    char port[64] = "";
    unsigned appid = 0, debug = 0, timeout = 120;
    int game = 0;
    for (int i = 1; i < argc; i++)
    {
        const WCHAR *a = argv[i];
        int more = i + 1 < argc;
        if (!wcscmp(a, L"--")) { game = i + 1; break; }
        else if (!wcscmp(a, L"--port") && more) snprintf(port, sizeof(port), "%ls", argv[++i]);
        else if (!wcscmp(a, L"--appid") && more) appid = (unsigned)wcstoul(argv[++i], NULL, 10);
        else if (!wcscmp(a, L"--language") && more) language = argv[++i];
        else if (!wcscmp(a, L"--log") && more) log = argv[++i];
        else if (!wcscmp(a, L"--debug") && more) debug = (unsigned)wcstoul(argv[++i], NULL, 10);
        else if (!wcscmp(a, L"--cwd") && more) cwd = argv[++i];
        else if (!wcscmp(a, L"--timeout") && more) timeout = (unsigned)wcstoul(argv[++i], NULL, 10);
        else if (!wcscmp(a, L"--receive") && more) receive = argv[++i];
        else if (!wcscmp(a, L"--install") && more) install = argv[++i];
        else { open_log(DEFAULT_DIR L"\\fwsteam.log"); usage(); return EXIT_USAGE; }
    }
    for (const char *p = port; *p; p++)
        if (!((*p >= 'a' && *p <= 'z') || (*p >= '0' && *p <= '9') || *p == '.' || *p == '-')) { usage(); return EXIT_USAGE; }
    if (timeout < 5) timeout = 5;
    if (timeout > 3600) timeout = 3600;

    if (!game)
    {
        /* Installing: copy myself, then receive the rest. */
        const WCHAR *target = receive ? receive : install ? install : dir;
        if (wcslen(target) < 4 || target[1] != L':' || wcsstr(target, L"..")) { logf_("bad install folder"); return EXIT_USAGE; }
        make_dirs(target);
        WCHAR lp[MAX_PATH];
        swprintf(lp, MAX_PATH, L"%ls\\fwsteam.log", target);
        open_log(log ? log : lp);
        if (!receive)
        {
            int r = install_self(target);
            if (r) return r;
        }
        return receive_files(target, port[0] ? port : "app.seemless.chan.files", timeout * 1000);
    }

    if (game >= argc) { usage(); return EXIT_USAGE; }
    WCHAR lp[MAX_PATH];
    swprintf(lp, MAX_PATH, L"%ls\\fwsteam.log", dir);
    open_log(log ? log : lp);
    if (!port[0]) snprintf(port, sizeof(port), "app.seemless.chan.steam");

    /* The Mac side first: without it the game has no Steam. */
    chan = open_channel(port, timeout * 1000);
    if (chan == INVALID_HANDLE_VALUE)
    {
        logf_("cannot open the channel %hs", port);
        fprintf(stderr, "fwsteam: cannot open the channel %s\n", port);
        return EXIT_NO_MAC;
    }
    welcome_event = CreateEventW(NULL, TRUE, FALSE, NULL);
    hello_nonce = random64();
    CloseHandle(CreateThread(NULL, 0, channel_reader_thread, NULL, 0, NULL));
    struct fws_hello hello = { FWS_PROTOCOL, GetCurrentProcessId(), FWS_TABLE_HASH, hello_nonce };
    DWORD start = GetTickCount();
    while (!mac_ready && !channel_dead && GetTickCount() - start < timeout * 1000u)
    {
        chan_send(FWS_HELLO, 0, &hello, sizeof(hello), NULL, 0);
        WaitForSingleObject(welcome_event, 500);
    }
    if (!mac_ready)
    {
        logf_("no answer from the Mac side");
        fprintf(stderr, "fwsteam: no answer from the Mac side\n");
        return EXIT_NO_MAC;
    }

    swprintf(pipe_name, 64, L"\\\\.\\pipe\\fwsteam-%lu", GetCurrentProcessId());
    CloseHandle(CreateThread(NULL, 0, pipe_server_thread, NULL, 0, NULL));
    setup_steam(dir, appid, language);
    HANDLE lock = CreateEventW(NULL, FALSE, FALSE, L"Steam3Master_SharedMemLock");
    HANDLE ipc = CreateEventW(NULL, FALSE, FALSE, L"Global\\Valve_SteamIPC_Class");
    CloseHandle(CreateThread(NULL, 0, steam_window_thread, NULL, 0, NULL));

    WCHAR value[32];
    swprintf(value, 32, L"%u", appid);
    if (appid)
    {
        SetEnvironmentVariableW(L"SteamAppId", value);
        SetEnvironmentVariableW(L"SteamGameId", value);
        SetEnvironmentVariableW(L"SteamOverlayGameId", value);
    }
    SetEnvironmentVariableW(L"SteamPath", dir);
    SetEnvironmentVariableW(L"FWSTEAM_PIPE", pipe_name);
    if (debug)
    {
        WCHAR d[16], dl[MAX_PATH];
        swprintf(d, 16, L"%u", debug);
        SetEnvironmentVariableW(L"FWSTEAM_DEBUG", d);
        swprintf(dl, MAX_PATH, L"%ls\\fwsteam-dll.log", dir);
        SetEnvironmentVariableW(L"FWSTEAM_LOG", dl);
    }

    WCHAR *cmd = calloc(32768, sizeof(WCHAR));
    for (int i = game; i < argc; i++) append_arg(cmd, 32768, argv[i]);
    WCHAR folder[MAX_PATH];
    if (!cwd)
    {
        GetFullPathNameW(argv[game], MAX_PATH, folder, NULL);
        WCHAR *slash = wcsrchr(folder, L'\\');
        if (slash) *slash = 0;
        cwd = folder;
    }

    /* The game and everything it starts in one job, so the end of the job is the end of the
     * game; programs that leave the job on purpose (launchers) may. */
    HANDLE job = CreateJobObjectW(NULL, NULL);
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION lim = { 0 };
    lim.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | JOB_OBJECT_LIMIT_BREAKAWAY_OK;
    SetInformationJobObject(job, JobObjectExtendedLimitInformation, &lim, sizeof(lim));
    HANDLE port_iocp = CreateIoCompletionPort(INVALID_HANDLE_VALUE, NULL, 0, 1);
    JOBOBJECT_ASSOCIATE_COMPLETION_PORT acp = { job, port_iocp };
    SetInformationJobObject(job, JobObjectAssociateCompletionPortInformation, &acp, sizeof(acp));

    STARTUPINFOW si = { sizeof(si) };
    PROCESS_INFORMATION pi;
    logf_("starting %ls (app %u)", argv[game], appid);
    if (!CreateProcessW(NULL, cmd, NULL, NULL, FALSE, CREATE_SUSPENDED | CREATE_UNICODE_ENVIRONMENT, NULL, cwd, &si, &pi))
    {
        DWORD e = GetLastError();
        logf_("cannot start the game (error %lu)", e);
        fprintf(stderr, "fwsteam: cannot start the game (error %lu)\n", e);
        end_steam(appid);
        chan_send(FWS_EXITED, 0, &e, sizeof(e), NULL, 0);
        return EXIT_START;
    }
    AssignProcessToJobObject(job, pi.hProcess);
    ResumeThread(pi.hThread);
    CloseHandle(pi.hThread);

    DWORD code, ignored;
    ULONG_PTR key;
    LPOVERLAPPED ov;
    for (;;)
    {
        if (!GetQueuedCompletionStatus(port_iocp, &code, &key, &ov, INFINITE)) break;
        if (code == JOB_OBJECT_MSG_ACTIVE_PROCESS_ZERO) break;
    }
    DWORD exit_code = 1;
    WaitForSingleObject(pi.hProcess, 5000);
    GetExitCodeProcess(pi.hProcess, &exit_code);
    logf_("the game has ended (exit code %lu)", exit_code);
    (void)ignored;
    end_steam(appid);
    chan_send(FWS_EXITED, 0, &exit_code, sizeof(exit_code), NULL, 0);
    FlushFileBuffers(chan);
    if (lock) CloseHandle(lock);
    if (ipc) CloseHandle(ipc);
    return (int)exit_code;
}

/* ntdll.so for fwsteam-proxy: the few things lsteamclient's Mac half takes from Wine's ntdll.
 *
 * lsteamclient.so is linked against @rpath/ntdll.so. In fwsteam-proxy there is no Wine, so
 * this library stands in: path conversion between the Mac game folder and the guest folder it
 * is mounted at (--map), string conversion, Wine's debug output (to the proxy's log), and the
 * window base of 32-bit games (Wine runtime patch 0043), which the proxy sets before each
 * call of a 32-bit game. Registry calls fail: the guest's registry is the guest helper's job.
 *
 * Copyright 2026 FineWine contributors. GPL-3.0-or-later.
 */
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

typedef uint16_t WCHAR;
typedef uint32_t NTSTATUS;
typedef uint32_t DWORD;
typedef uint32_t UINT;
typedef int BOOL;

#define EXPORT __attribute__((visibility("default")))
#define STATUS_SUCCESS              0x00000000u
#define STATUS_NOT_IMPLEMENTED      0xC0000002u
#define STATUS_NO_MEMORY            0xC0000017u
#define STATUS_OBJECT_PATH_NOT_FOUND 0xC000003Au

/* The base of a 32-bit game's 4 GB window in this process (Wine runtime patch 0043). */
EXPORT uint64_t __wine_wow_window_base;

#define MAX_MAPS 16
static struct { char *mac; size_t mac_len; WCHAR *guest; size_t guest_len; } maps[MAX_MAPS];
static int map_count;
static FILE *log_file;
static int log_level;  /* 0 errors, 1 warnings, 2 traces */
static pthread_mutex_t log_lock = PTHREAD_MUTEX_INITIALIZER;

/* ---- UTF-8 / UTF-16 ---- */

static size_t utf8_to_utf16(const char *src, size_t srclen, WCHAR *dst, size_t dstlen, int *bad)
{
    const unsigned char *s = (const unsigned char *)src, *end = s + srclen;
    size_t n = 0;
    while (s < end)
    {
        uint32_t c = *s++;
        if (c >= 0x80)
        {
            int more = c >= 0xf0 ? 3 : c >= 0xe0 ? 2 : c >= 0xc0 ? 1 : -1;
            if (more < 0 || end - s < more) { c = 0xfffd; if (bad) *bad = 1; if (more > 0) s = end; }
            else
            {
                c &= 0x3f >> more;
                for (int i = 0; i < more; i++)
                {
                    if ((*s & 0xc0) != 0x80) { c = 0xfffd; if (bad) *bad = 1; break; }
                    c = (c << 6) | (*s++ & 0x3f);
                }
            }
        }
        if (c >= 0x10000)
        {
            if (dst && n + 1 < dstlen) { dst[n] = 0xd800 | ((c - 0x10000) >> 10); dst[n + 1] = 0xdc00 | (c & 0x3ff); }
            n += 2;
        }
        else
        {
            if (dst && n < dstlen) dst[n] = (WCHAR)c;
            n++;
        }
    }
    return n;
}

static size_t utf16_to_utf8(const WCHAR *src, size_t srclen, char *dst, size_t dstlen, int *bad)
{
    size_t n = 0;
    for (size_t i = 0; i < srclen; i++)
    {
        uint32_t c = src[i];
        if (c >= 0xd800 && c < 0xdc00 && i + 1 < srclen && src[i + 1] >= 0xdc00 && src[i + 1] < 0xe000)
            c = 0x10000 + ((c - 0xd800) << 10) + (src[++i] - 0xdc00);
        else if (c >= 0xd800 && c < 0xe000) { c = 0xfffd; if (bad) *bad = 1; }
        unsigned char b[4];
        int k;
        if (c < 0x80) { b[0] = c; k = 1; }
        else if (c < 0x800) { b[0] = 0xc0 | (c >> 6); b[1] = 0x80 | (c & 0x3f); k = 2; }
        else if (c < 0x10000) { b[0] = 0xe0 | (c >> 12); b[1] = 0x80 | ((c >> 6) & 0x3f); b[2] = 0x80 | (c & 0x3f); k = 3; }
        else { b[0] = 0xf0 | (c >> 18); b[1] = 0x80 | ((c >> 12) & 0x3f); b[2] = 0x80 | ((c >> 6) & 0x3f); b[3] = 0x80 | (c & 0x3f); k = 4; }
        if (dst && n + k <= dstlen) memcpy(dst + n, b, k);
        n += k;
    }
    return n;
}

static size_t wlen(const WCHAR *s) { size_t n = 0; while (s[n]) n++; return n; }

EXPORT DWORD ntdll_umbstowcs(const char *src, DWORD srclen, WCHAR *dst, DWORD dstlen)
{
    size_t n = utf8_to_utf16(src, srclen, dst, dstlen, NULL);
    return (DWORD)(n > dstlen ? dstlen : n);
}

EXPORT int ntdll_wcstoumbs(const WCHAR *src, DWORD srclen, char *dst, DWORD dstlen, BOOL strict)
{
    int bad = 0;
    size_t n = utf16_to_utf8(src, srclen, dst, dstlen, &bad);
    if (strict && bad) return -1;
    if (n > dstlen) return strict ? -1 : (int)dstlen;
    return (int)n;
}

EXPORT NTSTATUS RtlUTF8ToUnicodeN(WCHAR *dst, DWORD dstlen, DWORD *reslen, const char *src, DWORD srclen)
{
    size_t n = utf8_to_utf16(src, srclen, dst, dst ? dstlen / sizeof(WCHAR) : 0, NULL);
    if (reslen) *reslen = (DWORD)(n * sizeof(WCHAR));
    return STATUS_SUCCESS;
}

/* ---- paths: the Mac game folder <-> the guest folder it is mounted at ---- */

EXPORT void fws_stub_add_map(const char *mac, const char *guest)
{
    if (map_count >= MAX_MAPS) return;
    size_t ml = strlen(mac), gl = strlen(guest);
    while (ml > 1 && mac[ml - 1] == '/') ml--;
    while (gl > 3 && (guest[gl - 1] == '\\' || guest[gl - 1] == '/')) gl--;
    maps[map_count].mac = strndup(mac, ml);
    maps[map_count].mac_len = ml;
    maps[map_count].guest = calloc(gl + 1, sizeof(WCHAR));
    maps[map_count].guest_len = utf8_to_utf16(guest, gl, maps[map_count].guest, gl, NULL);
    for (size_t i = 0; i < maps[map_count].guest_len; i++)
        if (maps[map_count].guest[i] == '/') maps[map_count].guest[i] = '\\';
    map_count++;
}

EXPORT void fws_stub_set_log(FILE *file, int level)
{
    log_file = file;
    log_level = level;
}

static WCHAR wlower(WCHAR c) { return c >= 'A' && c <= 'Z' ? c + 32 : c; }

/* A path with a ".." component could leave the mapped folder. */
static int has_dotdot_w(const WCHAR *s, size_t n)
{
    for (size_t i = 0; i + 1 < n; i++)
        if (s[i] == '.' && s[i + 1] == '.' && (i == 0 || s[i - 1] == '\\' || s[i - 1] == '/')
            && (i + 2 == n || s[i + 2] == '\\' || s[i + 2] == '/'))
            return 1;
    return 0;
}

static int has_dotdot(const char *s)
{
    for (const char *p = s; (p = strstr(p, "..")); p += 2)
        if ((p == s || p[-1] == '/') && (p[2] == 0 || p[2] == '/')) return 1;
    return 0;
}

/* Unix path -> "\??\C:\..." for a path in a mapped folder; anything else is not reachable
 * from the guest. */
EXPORT NTSTATUS ntdll_get_dos_file_name(const char *unix_name, WCHAR **dos, UINT disposition)
{
    (void)disposition;
    *dos = NULL;
    if (!unix_name || has_dotdot(unix_name)) return STATUS_OBJECT_PATH_NOT_FOUND;
    for (int i = 0; i < map_count; i++)
    {
        size_t ml = maps[i].mac_len;
        if (strncmp(unix_name, maps[i].mac, ml) || (unix_name[ml] && unix_name[ml] != '/')) continue;
        const char *rest = unix_name + ml;
        size_t rl = strlen(rest);
        size_t wl = utf8_to_utf16(rest, rl, NULL, 0, NULL);
        WCHAR *out = malloc((4 + maps[i].guest_len + wl + 1) * sizeof(WCHAR));
        if (!out) return STATUS_NO_MEMORY;
        out[0] = '\\'; out[1] = '?'; out[2] = '?'; out[3] = '\\';
        memcpy(out + 4, maps[i].guest, maps[i].guest_len * sizeof(WCHAR));
        utf8_to_utf16(rest, rl, out + 4 + maps[i].guest_len, wl, NULL);
        size_t total = 4 + maps[i].guest_len + wl;
        for (size_t k = 4; k < total; k++) if (out[k] == '/') out[k] = '\\';
        out[total] = 0;
        *dos = out;
        return STATUS_SUCCESS;
    }
    return STATUS_OBJECT_PATH_NOT_FOUND;
}

/* "\??\C:\..." (or "C:\...") in a mapped guest folder -> the Mac path. */
EXPORT NTSTATUS ntdll_get_unix_file_name(const WCHAR *nt, char **unix_name, UINT disposition)
{
    (void)disposition;
    *unix_name = NULL;
    if (!nt) return STATUS_OBJECT_PATH_NOT_FOUND;
    if (nt[0] == '\\' && nt[1] == '?' && nt[2] == '?' && nt[3] == '\\') nt += 4;
    size_t n = wlen(nt);
    if (has_dotdot_w(nt, n)) return STATUS_OBJECT_PATH_NOT_FOUND;
    for (int i = 0; i < map_count; i++)
    {
        size_t gl = maps[i].guest_len, k;
        if (n < gl) continue;
        for (k = 0; k < gl; k++)
        {
            WCHAR a = nt[k] == '/' ? '\\' : nt[k];
            if (wlower(a) != wlower(maps[i].guest[k])) break;
        }
        if (k < gl || (n > gl && nt[gl] != '\\' && nt[gl] != '/')) continue;
        size_t ul = utf16_to_utf8(nt + gl, n - gl, NULL, 0, NULL);
        char *out = malloc(maps[i].mac_len + ul + 1);
        if (!out) return STATUS_NO_MEMORY;
        memcpy(out, maps[i].mac, maps[i].mac_len);
        utf16_to_utf8(nt + gl, n - gl, out + maps[i].mac_len, ul, NULL);
        out[maps[i].mac_len + ul] = 0;
        for (char *p = out + maps[i].mac_len; *p; p++) if (*p == '\\') *p = '/';
        *unix_name = out;
        return STATUS_SUCCESS;
    }
    return STATUS_OBJECT_PATH_NOT_FOUND;
}

/* ---- registry: the guest helper's job ---- */

EXPORT NTSTATUS NtCreateKey(void *a, uint32_t b, void *c, uint32_t d, void *e, uint32_t f, void *g)
{ (void)a; (void)b; (void)c; (void)d; (void)e; (void)f; (void)g; return STATUS_NOT_IMPLEMENTED; }
EXPORT NTSTATUS NtSetValueKey(void *a, void *b, uint32_t c, uint32_t d, const void *e, uint32_t f)
{ (void)a; (void)b; (void)c; (void)d; (void)e; (void)f; return STATUS_NOT_IMPLEMENTED; }
EXPORT NTSTATUS NtQueryInformationToken(void *a, int b, void *c, uint32_t d, uint32_t *e)
{ (void)a; (void)b; (void)c; (void)d; (void)e; return STATUS_NOT_IMPLEMENTED; }
EXPORT NTSTATUS NtClose(void *a) { (void)a; return STATUS_SUCCESS; }

/* ---- Wine's debug output ---- */

struct __wine_debug_channel { unsigned char flags; char name[15]; };
enum __wine_debug_class { __WINE_DBCL_FIXME, __WINE_DBCL_ERR, __WINE_DBCL_WARN, __WINE_DBCL_TRACE };

EXPORT unsigned char __wine_dbg_get_channel_flags(struct __wine_debug_channel *channel)
{
    (void)channel;
    unsigned char f = 1 << __WINE_DBCL_ERR;
    if (log_level >= 1) f |= 1 << __WINE_DBCL_WARN | 1 << __WINE_DBCL_FIXME;
    if (log_level >= 2) f |= 1 << __WINE_DBCL_TRACE;
    return f;
}

EXPORT const char *__wine_dbg_strdup(const char *str)
{
    static __thread char ring[4096];
    static __thread size_t pos;
    size_t n = strlen(str) + 1;
    if (n > sizeof(ring)) n = sizeof(ring);
    if (pos + n > sizeof(ring)) pos = 0;
    char *p = ring + pos;
    memcpy(p, str, n);
    p[n - 1] = 0;
    pos += n;
    return p;
}

EXPORT int __wine_dbg_output(const char *str)
{
    if (!log_file) return (int)strlen(str);
    pthread_mutex_lock(&log_lock);
    fputs(str, log_file);
    fflush(log_file);
    pthread_mutex_unlock(&log_lock);
    return (int)strlen(str);
}

EXPORT int __wine_dbg_header(enum __wine_debug_class cls, struct __wine_debug_channel *channel, const char *function)
{
    static const char *const names[] = { "fixme", "err", "warn", "trace" };
    if (!log_file) return -1;
    char buf[160];
    int n = snprintf(buf, sizeof(buf), "lsteamclient %s:%s:%s ", names[cls & 3], channel ? channel->name : "", function ? function : "");
    __wine_dbg_output(buf);
    return n;
}

#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Run the Wine tray implementation against a local WSD peer and a Win32 message sink.

No Wine tree, FEX, display server or GUI required. The timeout case deliberately
waits for the driver's real receipt deadline; all other cases use handshakes.
"""
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[1] / 'scripts/fex-x64'


class NativeTray(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.work = Path(tmp.name).resolve()
        cls.exe = cls.work / 'tray'
        subprocess.run(['cc', '-std=c11', '-Wall', '-Werror', '-O2', '-pthread', '-I', SCRIPTS,
                        '-x', 'c', '-', '-o', cls.exe], cwd=cls.work, input=HARNESS,
                       text=True, check=True, timeout=30)

    def exercise(self, case):
        # Separate processes give every case an empty driver without poking its table.
        result = subprocess.run([self.exe, case], cwd=self.work, capture_output=True, text=True, timeout=8)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_legacy_and_send_failure(self):
        self.exercise('fallback')

    def test_rejection_and_late_receipts(self):
        self.exercise('reject')

    def test_real_timeout_compensates_once(self):
        self.exercise('timeout')

    def test_disconnect_wakes_pending_and_forgets_live(self):
        self.exercise('disconnect')

    def test_reverse_receipts_for_same_id_different_owners(self):
        self.exercise('reverse')

    def test_pending_operations_and_owner_cleanup(self):
        self.exercise('pending')

    def test_classic_and_v3_mouse_messages(self):
        self.exercise('classic')

    def test_v4_coordinates_select_context_menu_and_double_clicks(self):
        self.exercise('v4')

    def test_hidden_disabled_and_malformed_buttons(self):
        self.exercise('filter')

    def test_id_collisions_and_stale_tokens(self):
        self.exercise('identity')

    def test_invalid_window_cleanup_is_owner_scoped(self):
        self.exercise('owner')

    def test_capacity_and_slot_reuse(self):
        self.exercise('capacity')

    def test_shell_balloon_opt_out_and_owner_events(self):
        self.exercise('balloon')

    def test_badge_shares_icon_copy_but_not_tray_state(self):
        self.exercise('badge')

    def test_icon_descriptor_and_tooltip_lifetime(self):
        self.exercise('image')


HARNESS = r'''
#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include "finewine-tray.h"

#define ARRAY_SIZE(a) (sizeof(a)/sizeof((a)[0]))
#define TRACE(...) ((void)0)
typedef uint16_t WCHAR;
typedef uint32_t UINT;
typedef uintptr_t HWND, HICON, WPARAM;
typedef intptr_t LPARAM, LRESULT;
typedef int BOOL;
enum { FALSE, TRUE, MAX_PATH = 260, ERROR_INVALID_WINDOW_HANDLE = 1400, NtUserSendNotifyMessage = 17 };
enum { NIM_ADD, NIM_MODIFY, NIM_DELETE, NIM_SETFOCUS, NIM_SETVERSION };
enum { NIF_MESSAGE=1, NIF_ICON=2, NIF_TIP=4, NIF_STATE=8, NIS_HIDDEN=1, NOTIFYICON_VERSION_4=4 };
enum { NIF_INFO=16, NIIF_NOSOUND=16, NOTIFYICON_VERSION=3, NIN_BALLOONSHOW=0x402, NIN_BALLOONUSERCLICK=0x405 };
enum { WM_CONTEXTMENU=0x7b, WM_LBUTTONDOWN=0x201, WM_LBUTTONUP, WM_LBUTTONDBLCLK,
       WM_RBUTTONDOWN, WM_RBUTTONUP, WM_RBUTTONDBLCLK, WM_MBUTTONDOWN, WM_MBUTTONUP,
       WM_MBUTTONDBLCLK, NIN_SELECT=0x400 };
#define MAKEWPARAM(x,y) ((WPARAM)((uint16_t)(x) | ((uint32_t)(uint16_t)(y) << 16)))
#define MAKELPARAM(x,y) ((LPARAM)MAKEWPARAM(x,y))
typedef struct { UINT length, max; WCHAR *buffer; } UNICODE_STRING;
typedef struct { HICON hbmMask, hbmColor; } ICONINFO;
typedef struct { int bmWidth, bmHeight; } BITMAP;
typedef struct {
    HWND hWnd;
    UINT uID, uFlags, uCallbackMessage, uVersion, dwState, dwStateMask;
    HICON hIcon;
    WCHAR szTip[128], szInfoTitle[64], szInfo[256];
    UINT dwInfoFlags;
} NOTIFYICONDATAW;

/* Mock only the GDI inputs. The production code owns the temporary bitmaps,
 * validates dimensions and writes the image into a real, unlinked descriptor. */
enum { COLOR=1, MONO, BAD_IMAGE, TOO_WIDE };
static unsigned lookups, deleted;
static int image_fd = -1;
static BOOL NtUserGetIconInfo(HICON image, ICONINFO *info, UNICODE_STRING *mod,
                              UNICODE_STRING *res, void *bpp, UINT flags)
{
    ++lookups;
    if (image == BAD_IMAGE) return FALSE;
    info->hbmMask = image;
    info->hbmColor = image == MONO ? 0 : 10;
    return TRUE;
}
static int NtGdiExtGetObjectW(HICON mask, int size, BITMAP *bm)
{
    assert(size == sizeof(*bm));
    *bm = (BITMAP){mask == TOO_WIDE ? 257 : 3, mask == MONO ? 4 : 2};
    return sizeof(*bm);
}
static BOOL NtGdiDeleteObjectApp(HICON obj) { assert(obj); ++deleted; return TRUE; }
static UINT *cursor_pixels(HICON image, ICONINFO *info, UINT width, UINT height)
{
    assert(width == 3 && height == 2);
    UINT *pixels = malloc(6 * sizeof(*pixels));
    assert(pixels);
    for (UINT i = 0; i < 6; ++i) pixels[i] = 0xff123400u + i;
    return pixels;
}
static int mock_memfd(int nr, const char *name, int flags)
{
    char path[] = "image.XXXXXX";
    image_fd = mkstemp(path);
    assert(image_fd >= 0 && unlink(path) == 0);
    return image_fd;
}

static UINT fw_wsd_caps = FW_WSD_CAP_TRAY, last_error;
static BOOL wsd_send(UINT, const void *, UINT, const void *, UINT, int);
static LRESULT NtUserMessageCall(HWND, UINT, WPARAM, LPARAM, void *, UINT, BOOL);
static UINT RtlGetLastWin32Error(void) { return last_error; }
static unsigned timeouts;
static int observed_wait(pthread_cond_t *cond, pthread_mutex_t *lock, const struct timespec *until)
{
    int rc = pthread_cond_timedwait(cond, lock, until);
    if (rc == ETIMEDOUT) ++timeouts;
    return rc;
}
#ifndef __NR_memfd_create
#define __NR_memfd_create 1
#endif
typedef int NTSTATUS;
typedef uint32_t DWORD;
enum { STATUS_SUCCESS, STATUS_UNSUCCESSFUL, STATUS_NOT_SUPPORTED, STATUS_INVALID_PARAMETER, STATUS_INVALID_HANDLE };
#define ULongToHandle(h) (h)
#define GetCurrentProcessId() 65
#define WS_CHILD 0x40000000u
#define NtUserGetWindowLongW(h,i) ((h) == 6 ? WS_CHILD : 0)
#define is_toplevel(h) ((h) != 7)
static unsigned NtUserGetWindowThread(HWND h, DWORD *pid) { *pid = h == 5 ? 77 : 65; return 1; }
struct obeliskdrv_badge_call { UINT owner, icon; };
struct obelisk_win { UINT created, menu_cookie; };
static struct obelisk_win root = {1, 0x123456};
static struct obelisk_win *get_win(HWND h) { return h == 4 ? &root : NULL; }
static UINT win_id(struct obelisk_win *w) { assert(w == &root); return 2; }
static pthread_mutex_t win_lock = PTHREAD_MUTEX_INITIALIZER;
#define syscall mock_memfd
#define pthread_cond_timedwait observed_wait
#include "obelisk-tray.h"
#undef pthread_cond_timedwait
#undef syscall

/* wsd_send runs under the driver's lock. The test thread observes the packet
 * via a separate condition and feeds replies to the real reader entry point. */
struct packet { UINT type; struct fw_tray_update update; };
static struct packet wire[2 * FW_TRAY_LIMIT + 16];
static unsigned sent;
static struct fw_balloon notice;
static unsigned balloons, badges;
static BOOL fail_send;
static pthread_mutex_t peer = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t received = PTHREAD_COND_INITIALIZER;
static BOOL wsd_send(UINT type, const void *data, UINT len, const void *extra, UINT extra_len, int fd)
{
    assert(!extra && !extra_len && data);
    if (type == FW_WSD_BALLOON) {
        assert(fd == -1 && len == sizeof(notice));
        memcpy(&notice, data, len);
        ++balloons;
        return TRUE;
    }
    if (type == FW_WSD_BADGE || type == FW_WSD_BADGE_CLEAR) {
        const struct fw_badge *b = data;
        assert(len == sizeof(*b) && b->owner == 4 && b->slot == 2 && b->cookie == 0x123456);
        assert(pthread_mutex_trylock(&win_lock) == EBUSY);
        if (type == FW_WSD_BADGE_CLEAR) assert(fd == -1 && !b->width && !b->height);
        else assert(fd == image_fd && fd >= 0 && b->width == 3 && b->height == 2);
        ++badges;
        return !fail_send;
    }
    if (type == FW_WSD_TRAY_IMAGE) {
        UINT px[6];
        assert(fd == image_fd && fd >= 0 && pread(fd, px, sizeof(px), 0) == sizeof(px));
        for (UINT i = 0; i < 6; ++i) assert(px[i] == 0xff123400u + i);
    } else assert(fd == -1 && (type == FW_WSD_TRAY_UPDATE || type == FW_WSD_TRAY_REMOVE));
    if (fail_send) return FALSE;
    pthread_mutex_lock(&peer);
    assert(sent < ARRAY_SIZE(wire));
    struct packet *p = &wire[sent++];
    p->type = type;
    assert(len == (type == FW_WSD_TRAY_REMOVE ? sizeof(uint64_t) : sizeof(p->update)));
    memcpy(&p->update, data, len);
    assert(p->update.token);
    pthread_cond_signal(&received);
    pthread_mutex_unlock(&peer);
    return TRUE;
}

struct callback { HWND owner; UINT message; WPARAM wp; LPARAM lp; };
static struct callback calls[24];
static unsigned count;
static LRESULT NtUserMessageCall(HWND owner, UINT message, WPARAM wp, LPARAM lp,
                                 void *data, UINT kind, BOOL ansi)
{
    assert(!data && kind == NtUserSendNotifyMessage && !ansi);
    assert(pthread_mutex_trylock(&tray_lock) == 0); /* callbacks can re-enter */
    pthread_mutex_unlock(&tray_lock);
    assert(count < ARRAY_SIZE(calls));
    calls[count++] = (struct callback){owner, message, wp, lp};
    return !last_error;
}
static void expect(unsigned i, HWND owner, UINT message, WPARAM wp, LPARAM lp)
{
    assert(i < count && calls[i].owner == owner && calls[i].message == message);
    assert(calls[i].wp == wp && calls[i].lp == lp);
}
static void removed(unsigned i, uint64_t token)
{
    assert(i < sent && wire[i].type == FW_WSD_TRAY_REMOVE && wire[i].update.token == token);
}
static void reply(uint64_t token, uint64_t accepted)
{
    struct fw_tray_receipt r = {token, accepted};
    tray_event(FW_WSD_TRAY_RECEIPT, &r, sizeof(r));
}
static void button(uint64_t token, UINT which, UINT down, UINT clicks)
{
    struct fw_tray_button b = {token, -7, -19, which, down, clicks, 0};
    unsigned char unaligned[sizeof(b)+1];
    memcpy(unaligned+1, &b, sizeof(b));
    tray_event(FW_WSD_TRAY_BUTTON, unaligned+1, sizeof(b));
}

enum { A=0x101234, B=0x201234, ID=0x1234abcd, MSG=0x800b, SENDER=0x301234 };
static NOTIFYICONDATAW icon(HWND owner, UINT id)
{
    return (NOTIFYICONDATAW){.hWnd=owner, .uID=id, .uFlags=NIF_MESSAGE, .uCallbackMessage=MSG};
}
#define notify(op,nid) OBELISK_NotifyIcon(SENDER, op, &(nid))
struct request { NOTIFYICONDATAW nid; LRESULT result; pthread_t thread; };
static void *submit(void *arg)
{
    struct request *r = arg;
    r->result = notify(NIM_ADD, r->nid);
    return NULL;
}
static uint64_t start(struct request *r, NOTIFYICONDATAW nid)
{
    r->nid = nid;
    pthread_mutex_lock(&peer);
    unsigned i = sent;
    assert(!pthread_create(&r->thread, NULL, submit, r));
    while (sent == i) pthread_cond_wait(&received, &peer);
    assert(wire[i].update.flags & FW_TRAY_ADD);
    uint64_t token = wire[i].update.token;
    pthread_mutex_unlock(&peer);
    return token;
}
static void finish(struct request *r, LRESULT expected)
{
    assert(!pthread_join(r->thread, NULL));
    assert(r->result == expected);
}
static uint64_t add(NOTIFYICONDATAW nid)
{
    struct request r;
    uint64_t token = start(&r, nid);
    reply(token, 1);
    finish(&r, TRUE);
    return token;
}
static void version(NOTIFYICONDATAW nid, UINT v)
{
    nid.uVersion = v;
    unsigned before = sent;
    assert(notify(NIM_SETVERSION, nid) == TRUE && sent == before);
}

static void fallback(void)
{
    NOTIFYICONDATAW a = icon(A, ID);
    a.uFlags |= NIF_ICON;
    a.hIcon = COLOR;
    fw_wsd_caps = 0x3f;
    assert(notify(NIM_ADD, a) == -1 && notify(NIM_MODIFY, a) == -1);
    assert(notify(NIM_DELETE, a) == -1 && notify(NIM_SETVERSION, a) == -1);
    assert(!sent && !lookups);
    fw_wsd_caps = FW_WSD_CAP_TRAY;
    a.uFlags = NIF_MESSAGE;
    fail_send = TRUE;
    assert(notify(NIM_ADD, a) == -1 && !sent);
    fail_send = FALSE;
    uint64_t token = add(a);
    assert(notify(NIM_SETFOCUS, a) == -1);
    fail_send = TRUE;
    a.uFlags |= NIF_STATE;
    a.dwState = a.dwStateMask = NIS_HIDDEN;
    a.uCallbackMessage++;
    assert(notify(NIM_MODIFY, a) == FALSE);
    button(token, 0, 1, 1);
    assert(count == 1);
    expect(0, A, MSG, ID, WM_LBUTTONDOWN);
    assert(notify(NIM_DELETE, a) == FALSE);
    button(token, 0, 1, 1);
    assert(count == 1 && sent == 1);
}

static void reject(void)
{
    NOTIFYICONDATAW a = icon(A, ID);
    for (UINT accepted = 0; accepted <= 2; accepted += 2) {
        struct request r;
        unsigned before = sent;
        uint64_t token = start(&r, a);
        struct fw_tray_receipt bad = {token, 1};
        tray_event(FW_WSD_TRAY_RECEIPT, &bad, sizeof(bad)-1);
        reply(token+100, 1);
        reply(token, accepted);
        finish(&r, -1);
        assert(sent == before+2);
        removed(before+1, token);
        reply(token, 1);
        button(token, 0, 1, 1);
        assert(!count && notify(NIM_DELETE, a) == FALSE);
    }
    add(a);
    assert(sent == 5);
}

static void timeout(void)
{
    NOTIFYICONDATAW a = icon(A, ID);
    assert(notify(NIM_ADD, a) == -1 && timeouts == 1 && sent == 2);
    uint64_t old = wire[0].update.token;
    removed(1, old);
    struct request r;
    uint64_t token = start(&r, a);
    assert(token != old);
    reply(old, 1);
    button(old, 0, 1, 1);
    reply(token, 1);
    finish(&r, TRUE);
    reply(token, 0); /* duplicate receipt cannot revoke an accepted icon */
    button(old, 0, 1, 1);
    button(token, 0, 1, 1);
    assert(count == 1 && sent == 3);
    expect(0, A, MSG, ID, WM_LBUTTONDOWN);
}

static void disconnect(void)
{
    uint64_t live = add(icon(A, ID));
    struct request r, s;
    uint64_t first = start(&r, icon(A, 0));
    uint64_t second = start(&s, icon(B, ID));
    tray_disconnect();
    finish(&s, -1);
    finish(&r, -1);
    reply(first, 1);
    reply(second, 1);
    button(live, 1, 0, 1);
    button(first, 0, 0, 1);
    button(second, 0, 0, 1);
    OBELISK_CleanupIcons(A);
    OBELISK_CleanupIcons(B);
    assert(!count && sent == 3);
}

static void reverse(void)
{
    struct request r, s;
    uint64_t first = start(&r, icon(A, ID));
    uint64_t second = start(&s, icon(B, ID));
    reply(second, 1);
    finish(&s, TRUE);
    reply(first, 0);
    finish(&r, -1);
    assert(sent == 3);
    removed(2, first);
    button(first, 1, 1, 1);
    button(second, 1, 1, 1);
    assert(count == 1);
    expect(0, B, MSG, ID, WM_RBUTTONDOWN);
}

static void pending(void)
{
    struct request r;
    NOTIFYICONDATAW a = icon(A, ID);
    uint64_t token = start(&r, a);
    button(token, 0, 1, 1);
    assert(!count && notify(NIM_ADD, a) == FALSE);
    assert(notify(NIM_MODIFY, a) == FALSE && notify(NIM_DELETE, a) == FALSE);
    assert(notify(NIM_SETVERSION, a) == FALSE && sent == 1);
    OBELISK_CleanupIcons(A);
    finish(&r, -1);
    removed(1, token);
    reply(token, 1);
    assert(add(a) != token && sent == 3);
}

static void classic(void)
{
    NOTIFYICONDATAW a = icon(A, ID);
    uint64_t token = add(a);
    button(token, 0, 1, 1);
    button(token, 0, 0, 1);
    button(token, 1, 0, 1);
    button(token, 2, 1, 2);
    button(token, 2, 0, 2);
    assert(count == 5);
    expect(0, A, MSG, ID, WM_LBUTTONDOWN);
    expect(1, A, MSG, ID, WM_LBUTTONUP);
    expect(2, A, MSG, ID, WM_RBUTTONUP);
    expect(3, A, MSG, ID, WM_MBUTTONDBLCLK);
    expect(4, A, MSG, ID, WM_MBUTTONUP);
    version(a, 3);
    button(token, 1, 0, 1);
    assert(count == 7);
    expect(5, A, MSG, ID, WM_RBUTTONUP);
    expect(6, A, MSG, ID, WM_CONTEXTMENU);
}

static void v4(void)
{
    NOTIFYICONDATAW a = icon(A, ID);
    uint64_t token = add(a);
    version(a, NOTIFYICON_VERSION_4);
    button(token, 0, 1, 2);
    button(token, 0, 0, 2);
    button(token, 1, 1, 1);
    button(token, 1, 0, 1);
    button(token, 1, 1, 2);
    button(token, 2, 0, 1);
    assert(count == 8);
    /* Independent callback expectations: signed (-7,-19), low 16 bits of ID. */
    expect(0, A, MSG, 0xffedfff9u, 0xabcd0203u);
    expect(1, A, MSG, 0xffedfff9u, 0xabcd0202u);
    expect(2, A, MSG, 0xffedfff9u, 0xabcd0400u);
    expect(3, A, MSG, 0xffedfff9u, 0xabcd0204u);
    expect(4, A, MSG, 0xffedfff9u, 0xabcd0205u);
    expect(5, A, MSG, 0xffedfff9u, 0xabcd007bu);
    expect(6, A, MSG, 0xffedfff9u, 0xabcd0206u);
    expect(7, A, MSG, 0xffedfff9u, 0xabcd0208u);
}

static void filter(void)
{
    NOTIFYICONDATAW a = icon(A, ID);
    a.uFlags = 0;
    uint64_t token = add(a);
    button(token, 0, 1, 1);
    a.uFlags = NIF_MESSAGE | NIF_STATE;
    a.dwStateMask = a.dwState = NIS_HIDDEN;
    assert(notify(NIM_MODIFY, a) == TRUE && wire[1].update.flags == FW_TRAY_HIDDEN);
    a.dwStateMask = a.dwState = 0;
    a.uCallbackMessage++;
    assert(notify(NIM_MODIFY, a) == TRUE && wire[2].update.flags == FW_TRAY_HIDDEN);
    button(token, 0, 1, 1);
    a.uFlags = NIF_STATE;
    a.dwStateMask = NIS_HIDDEN;
    assert(notify(NIM_MODIFY, a) == TRUE && !wire[3].update.flags);
    button(0, 0, 1, 1);
    button(token, 3, 1, 1);
    button(token, 0, 2, 1);
    button(token, 0, 1, 0);
    struct fw_tray_button b = {token, 0, 0, 0, 1, 1, 1};
    tray_event(FW_WSD_TRAY_BUTTON, &b, sizeof(b));
    b.reserved = 0;
    tray_event(FW_WSD_TRAY_BUTTON, &b, sizeof(b)-1);
    assert(!count);
    button(token, 0, 1, 3);
    assert(count == 1);
    expect(0, A, MSG+1, ID, WM_LBUTTONDOWN);
}

static void identity(void)
{
    NOTIFYICONDATAW a = icon(A, ID), b = icon(B, ID), other = icon(A, ID & 0xffff);
    uint64_t first = add(a);
    assert(OBELISK_NotifyIcon(B, NIM_ADD, &a) == FALSE && sent == 1);
    uint64_t second = add(b);
    uint64_t third = add(other);
    assert(first != second && first != third && second != third);
    button(first, 0, 1, 1);
    button(second, 0, 1, 1);
    button(third, 0, 1, 1);
    expect(0, A, MSG, ID, WM_LBUTTONDOWN);
    expect(1, B, MSG, ID, WM_LBUTTONDOWN);
    expect(2, A, MSG, ID & 0xffff, WM_LBUTTONDOWN);
    assert(notify(NIM_DELETE, a) == TRUE);
    removed(3, first);
    assert(notify(NIM_DELETE, a) == FALSE && notify(NIM_MODIFY, a) == FALSE);
    uint64_t fresh = add(a);
    assert(fresh != first && sent == 5);
    button(first, 0, 1, 1);
    button(fresh, 0, 1, 1);
    assert(count == 4);
    expect(3, A, MSG, ID, WM_LBUTTONDOWN);
}

static void owner(void)
{
    NOTIFYICONDATAW a = icon(A, ID);
    uint64_t first = add(a);
    uint64_t second = add(icon(A, 0));
    uint64_t other = add(icon(B, ID));
    version(a, 4);
    last_error = 5; /* a transient error must not evict an owner */
    button(first, 1, 0, 1);
    assert(count == 1 && sent == 3);
    last_error = ERROR_INVALID_WINDOW_HANDLE;
    button(first, 1, 0, 1);
    last_error = 0;
    assert(count == 2 && sent == 5);
    assert(wire[3].type == FW_WSD_TRAY_REMOVE && wire[4].type == FW_WSD_TRAY_REMOVE);
    assert((wire[3].update.token == first && wire[4].update.token == second) ||
           (wire[4].update.token == first && wire[3].update.token == second));
    OBELISK_CleanupIcons(A);
    button(first, 0, 1, 1);
    button(second, 0, 1, 1);
    button(other, 0, 1, 1);
    assert(count == 3 && sent == 5);
    expect(2, B, MSG, ID, WM_LBUTTONDOWN);
    OBELISK_CleanupIcons(B);
    OBELISK_CleanupIcons(B);
    assert(sent == 6);
    removed(5, other);
}

static void capacity(void)
{
    NOTIFYICONDATAW a = icon(A, 0), b = icon(B, 0);
    uint64_t old = add(a);
    for (UINT i = 1; i < FW_TRAY_LIMIT; ++i) add(icon(A, i));
    assert(notify(NIM_ADD, b) == -1 && notify(NIM_ADD, a) == FALSE && sent == FW_TRAY_LIMIT);
    assert(notify(NIM_DELETE, a) == TRUE);
    removed(FW_TRAY_LIMIT, old);
    uint64_t fresh = add(b);
    button(old, 0, 1, 1);
    button(fresh, 0, 1, 1);
    assert(count == 1);
    expect(0, B, MSG, 0, WM_LBUTTONDOWN);
    OBELISK_CleanupIcons(A);
    OBELISK_CleanupIcons(B);
    assert(sent == 2 * (FW_TRAY_LIMIT + 1));
    removed(sent-1, fresh);
}

static void image(void)
{
    NOTIFYICONDATAW a = icon(A, ID);
    a.uFlags |= NIF_ICON | NIF_TIP;
    a.hIcon = BAD_IMAGE;
    assert(notify(NIM_ADD, a) == -1 && !sent);
    a.hIcon = TOO_WIDE;
    assert(notify(NIM_ADD, a) == -1 && !sent && deleted == 2);
    a.hIcon = COLOR;
    for (UINT i = 0; i < ARRAY_SIZE(a.szTip); ++i) a.szTip[i] = 0x4e00 + i;
    uint64_t token = add(a);
    assert(fcntl(image_fd, F_GETFD) == -1 && errno == EBADF && deleted == 4);
    assert(wire[0].type == FW_WSD_TRAY_IMAGE && wire[0].update.flags == (FW_TRAY_ADD | FW_TRAY_TIP));
    assert(wire[0].update.width == 3 && wire[0].update.height == 2 && wire[0].update.tip_len == 128);
    assert(!memcmp(wire[0].update.tip, a.szTip, sizeof(a.szTip)));
    a.hIcon = MONO;
    a.szTip[1] = 0;
    assert(notify(NIM_MODIFY, a) == TRUE && sent == 2 && deleted == 5);
    assert(wire[1].update.token == token && wire[1].update.height == 2 && wire[1].update.tip_len == 1);
    assert(fcntl(image_fd, F_GETFD) == -1 && errno == EBADF);
    a.hIcon = BAD_IMAGE;
    assert(notify(NIM_MODIFY, a) == FALSE && sent == 2);
    a.hIcon = 0;
    assert(notify(NIM_MODIFY, a) == TRUE && wire[2].type == FW_WSD_TRAY_UPDATE);
    assert(wire[2].update.flags == (FW_TRAY_TIP | FW_TRAY_CLEAR) && !wire[2].update.width && !wire[2].update.height);
    a.hIcon = COLOR;
    fail_send = TRUE;
    assert(notify(NIM_MODIFY, a) == FALSE && sent == 3);
    assert(fcntl(image_fd, F_GETFD) == -1 && errno == EBADF && deleted == 7);
}

static void balloon(void)
{
    NOTIFYICONDATAW a = icon(A, ID);
    uint64_t token = add(a);
    a.uFlags |= NIF_INFO;
    a.szInfoTitle[0] = 0x4e2d;
    a.szInfo[0] = 0x4e00;
    a.dwInfoFlags = NIIF_NOSOUND;
    assert(notify(NIM_MODIFY, a) && !balloons);
    fw_wsd_caps |= FW_WSD_CAP_SHELL;
    assert(notify(NIM_MODIFY, a) && balloons == 1 && !notice.sound && !notice.reserved);
    assert(notice.token == token && notice.title[0] == 0x4e2d && notice.body[0] == 0x4e00);
    a.dwInfoFlags = 0;
    a.szInfo[0] = 0;
    assert(notify(NIM_MODIFY, a) && balloons == 2 && !notice.body[0] && notice.sound);
    struct fw_balloon_event e = {token, FW_BALLOON_SHOWN};
    tray_event(FW_WSD_BALLOON_EVENT, &e, sizeof(e));
    assert(!count); /* a version-zero icon does not get NIN_BALLOONSHOW */
    version(a, 3);
    tray_event(FW_WSD_BALLOON_EVENT, &e, sizeof(e));
    expect(0, A, MSG, ID, NIN_BALLOONSHOW);
    version(a, 4);
    e.action = FW_BALLOON_CLICK;
    tray_event(FW_WSD_BALLOON_EVENT, &e, sizeof(e));
    expect(1, A, MSG, 0, MAKELPARAM(NIN_BALLOONUSERCLICK, ID));
    assert(notify(NIM_DELETE, a));
    tray_event(FW_WSD_BALLOON_EVENT, &e, sizeof(e));
    assert(count == 2);
}

static void badge(void)
{
    struct obeliskdrv_badge_call call = {4, COLOR};
    assert(obeliskdrv_badge(&call) == STATUS_NOT_SUPPORTED && !badges);
    fw_wsd_caps |= FW_WSD_CAP_SHELL;
    assert(obeliskdrv_badge(&call) == STATUS_SUCCESS && badges == 1);
    assert(fcntl(image_fd, F_GETFD) == -1 && errno == EBADF);
    call.icon = 0;
    assert(obeliskdrv_badge(&call) == STATUS_SUCCESS && badges == 2);
    call.icon = BAD_IMAGE;
    assert(obeliskdrv_badge(&call) == STATUS_INVALID_PARAMETER && badges == 2);
    call.icon = COLOR;
    for (call.owner = 5; call.owner < 9; ++call.owner) assert(obeliskdrv_badge(&call) == STATUS_INVALID_HANDLE);
    assert(!sent && !count && badges == 2);
}

int main(int argc, char **argv)
{
    assert(argc == 2);
    if (!strcmp(argv[1], "timeout")) { timeout(); return 0; }
#define CASE(name) if (!strcmp(argv[1], #name)) { name(); assert(!timeouts); return 0; }
    CASE(fallback) CASE(reject) CASE(disconnect) CASE(reverse) CASE(pending)
    CASE(classic) CASE(v4) CASE(filter) CASE(identity) CASE(owner) CASE(capacity) CASE(image) CASE(balloon) CASE(badge)
    return 2;
}
'''

if __name__ == '__main__':
    unittest.main()

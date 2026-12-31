/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Run the Wine driver's cursor callbacks against an in-memory wire recorder. */
#include <assert.h>
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <pthread.h>
#include "wsd_protocol.h"
#include "finewine-surface.h"

typedef int INT, BOOL;
typedef unsigned UINT;
typedef uint64_t UINT64;
typedef uintptr_t HWND, HCURSOR;
typedef struct { int x, y; } POINT;
typedef struct { int left, top, right, bottom; } RECT;
#define TRUE 1
#define FALSE 0
#define GA_ROOT 2
#define WARN(...) ((void)0)
#define max(a,b) ((a) > (b) ? (a) : (b))
#define min(a,b) ((a) < (b) ? (a) : (b))
#include "types.inc"

static struct obelisk_win windows[WSD_MAX_WINDOWS];
static pthread_mutex_t win_lock = PTHREAD_MUTEX_INITIALIZER, cursor_lock = PTHREAD_MUTEX_INITIALIZER;
static HCURSOR current_cursor;
static HWND foreground;
static HWND NtUserGetForegroundWindow(void) { return foreground; }
static HWND NtUserGetAncestor(HWND hwnd, UINT which) { assert(which == GA_ROOT); return hwnd == 11 ? 10 : hwnd; }
static BOOL NtUserGetCursorPos(POINT *pos) { *pos = (POINT){12, 23}; return TRUE; }
static UINT64 now_ns(void) { return 777; }
static UINT mac_cursor(HCURSOR c) { return (UINT)c; }
static void free_buffer(struct obelisk_buffer *buf) { assert(!buf->id); }
static unsigned messages, warps;
static int visible[WSD_MAX_WINDOWS + 1], relative[WSD_MAX_WINDOWS + 1];
static struct wsd_cursor_clip clips[WSD_MAX_WINDOWS + 1];
static BOOL wsd_send(UINT type, const void *p, UINT n, const void *extra, UINT len, int fd)
{
    const struct wsd_window_flag *f = p;
    const struct wsd_cursor_clip *r = p;
    assert(!extra && !len && fd == -1);
    ++messages;
    switch (type)
    {
    case WSD_CURSOR_VISIBLE:
    case WSD_RELATIVE_MOUSE:
        assert(n == sizeof(*f) && f->window_id && f->window_id <= WSD_MAX_WINDOWS);
        (type == WSD_CURSOR_VISIBLE ? visible : relative)[f->window_id] = f->value;
        break;
    case WSD_CURSOR_CLIP:
        assert(n == sizeof(*r) && r->window_id && r->window_id <= WSD_MAX_WINDOWS);
        clips[r->window_id] = *r;
        break;
    case WSD_CURSOR_WARP: assert(n == sizeof(struct wsd_cursor_pos)); ++warps; break;
    case WSD_CURSOR_SET: assert(n == sizeof(struct wsd_cursor_set)); break;
    case WSD_WINDOW_DESTROY: assert(n == sizeof(struct wsd_window)); break;
    default: assert(0);
    }
    return TRUE;
}
/* Wine 0016 also cleans up native menus on destruction. This fixture
 * never publishes one; keep the real destroy_win and slot reset. */
#define forget_menus(win) assert(!(win)->bar && !(win)->submenu)
#include "driver.inc"

static struct obelisk_win *create(HWND hwnd)
{
    struct obelisk_win *w = alloc_win(hwnd);
    w->shown = w->created = TRUE;
    w->visible = (RECT){10, 20, 200, 200};
    visible[win_id(w)] = TRUE;
    return w;
}

int main(void)
{
    struct obelisk_win *a = create(10), *b = create(20);
    const RECT point = {50, 80, 50, 80};
    foreground = 20;
    OBELISK_SetCursor(11, 0); /* child of A, not the foreground B */
    assert(!visible[1] && visible[2] && !relative[1]);
    OBELISK_SetCursor(20, 0); /* same cursor state, different slot */
    assert(!visible[2] && messages == 2);
    OBELISK_SetCursor(20, 0);
    OBELISK_SetCursor(999, 0);
    assert(messages == 2);
    OBELISK_ClipCursor(&point, FALSE);
    assert(clips[2].enable && clips[2].x == 40 && clips[2].y == 60 && clips[2].width == 1 && clips[2].height == 1);
    assert(relative[2] && !relative[1]);
    OBELISK_SetCursorPos(100, 100);
    assert(!warps);
    foreground = 10;
    OBELISK_ClipCursor(&point, FALSE);
    assert(!relative[2] && !clips[2].enable && clips[1].enable && relative[1] && !warps);
    foreground = 0;
    OBELISK_ClipCursor(NULL, TRUE);
    assert(!clips[1].enable && !relative[1] && !warps);
    foreground = 10;
    a->fullscreen = TRUE;
    update_relative_mouse(a);
    assert(relative[1]);
    OBELISK_SetCursor(11, 1);
    assert(visible[1] && !relative[1] && warps == 1 && a->cursor.warp_ns == 777 && !b->cursor.warp_ns);
    OBELISK_SetCursor(11, 0);
    assert(relative[1]);
    a->minimized = TRUE;
    assert(!update_relative_mouse(a) && !relative[1]);
    OBELISK_SetCursorPos(80, 80);
    assert(warps == 1);
    a->minimized = FALSE;
    update_relative_mouse(a);
    assert(relative[1]);
    destroy_win(a);
    a = create(30);
    assert(win_id(a) == 1 && !a->cursor.hidden && !a->cursor.relative && !a->cursor.clipped && !a->cursor.warp_ns);
    OBELISK_SetCursorPos(90, 90); /* stale foreground */
    assert(warps == 1);
    puts("fex-cursor: Wine window bindings, clip transfer/reset, fullscreen, unlock and slot reuse passed");
    return 0;
}

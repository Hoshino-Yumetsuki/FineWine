#!/usr/bin/python3 -IB
# SPDX-License-Identifier: MIT
"""Run against <patched-wine>/dlls/wineobelisk.drv. No Wine process or display.

Compile the driver's child handling and socket writer with a small Win32 window
hierarchy. Mutate foreign ancestors without delivering local driver callbacks.
"""

import argparse
from pathlib import Path
import re
import subprocess
import tempfile


WINDOWS = r'''
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <unistd.h>
#include "wsd_protocol.h"
#include "finewine-surface.h"

#define CHECK(c) do { if (!(c)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #c); exit(1); } } while (0)
#define TRACE(...)
#define WARN(...)
#define OBELISK_EXPORT
#define TRUE 1
#define FALSE 0
#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))
#define max(a,b) ((a) > (b) ? (a) : (b))
#define ULongToHandle(h) ((HWND)(h))
#define HandleToULong(h) ((UINT)(h))
#define IsRectEmpty(r) ((r)->left >= (r)->right || (r)->top >= (r)->bottom)
#define GetCurrentProcessId() 1u
#define NtCurrentProcess() ((HANDLE)-1)
#define ProcessBasicInformation 0
#define WS_CHILD 0x40000000u
#define WS_VISIBLE 0x10000000u
#define GWL_STYLE (-16)
#define GA_ROOT 2

typedef unsigned UINT, HWND, DWORD, BOOL;
typedef unsigned short WCHAR;
typedef uintptr_t HANDLE, ULONG_PTR;
typedef struct { int left, top, right, bottom; } RECT;
typedef struct { int x, y; } POINT;
typedef struct { ULONG_PTR InheritedFromUniqueProcessId; } PROCESS_BASIC_INFORMATION;
static int query_error = 1;
static int NtQueryInformationProcess(HANDLE proc, int kind, PROCESS_BASIC_INFORMATION *info, UINT size, void *ret)
{
    CHECK(proc == NtCurrentProcess() && kind == ProcessBasicInformation && size == sizeof(*info) && !ret);
    info->InheritedFromUniqueProcessId = 3;
    return query_error;
}
static int wsd_fd, peer;
static pthread_mutex_t write_lock = PTHREAD_MUTEX_INITIALIZER;
static DWORD last_error;
#define RtlGetLastWin32Error() last_error
#define RtlSetLastWin32Error(e) (last_error = (e))

enum { A = WSD_MAX_WINDOWS + 1, B, PANE, CHILD, DECOY, SECOND };
static struct window {
    HWND parent;
    DWORD pid, style;
    int x, y;
    HANDLE cookie, slot;
} win[] = {
    [A]      = { 0, 2, 0, 0, 0, 0xa00000001, 2 },
    [B]      = { 0, 3, WS_VISIBLE, 0, 0, 0xb00000001, 2 },
    [PANE]   = { A, 2, WS_CHILD | WS_VISIBLE, 10, 20, 0, 0 },
    [CHILD]  = { PANE, 1, WS_CHILD | WS_VISIBLE, 3, 4, 0, 0 },
    [DECOY]  = { 0, 1, WS_VISIBLE, 0, 0, 0xd00000001, 2 },
    [SECOND] = { DECOY, 1, WS_CHILD | WS_VISIBLE, 0, 0, 0, 0 },
};
static HWND reparent_during_map;
static DWORD NtUserGetWindowThread(HWND w, DWORD *pid) { return *pid = win[w].pid; }
static DWORD NtUserGetWindowLongW(HWND w, int i) { CHECK(i == GWL_STYLE); return win[w].style; }
static HWND NtUserGetAncestor(HWND w, UINT which)
{
    CHECK(which == GA_ROOT);
    while (win[w].parent) w = win[w].parent;
    return win[w].pid ? w : 0;
}
static BOOL NtUserIsWindowVisible(HWND w)
{
    for (; w; w = win[w].parent) if (!(win[w].style & WS_VISIBLE)) return FALSE;
    return TRUE;
}
static BOOL NtUserIsChild(HWND parent, HWND w)
{
    while ((w = win[w].parent)) if (w == parent) return TRUE;
    return FALSE;
}
static BOOL NtUserGetClientRect(HWND w, RECT *r, UINT dpi)
{
    CHECK(!dpi && (win[w].pid == GetCurrentProcessId() || win[w].pid == 3));
    *r = (RECT){0, 0, 320, 200};
    return TRUE;
}
static int NtUserMapWindowPoints(HWND w, HWND root, POINT *p, UINT n, UINT dpi)
{
    CHECK(n == 2 && !dpi);
    for (; w != root; w = win[w].parent) {
        CHECK(w);
        p[0].x += win[w].x; p[1].x += win[w].x;
        p[0].y += win[w].y; p[1].y += win[w].y;
    }
    if (reparent_during_map) win[PANE].parent = reparent_during_map;
    return p[0].x || p[0].y;
}
'''

PROPERTIES = r'''
static HANDLE NtUserGetProp(HWND w, const WCHAR *key)
{
    if (key == surface_propW) return win[w].cookie;
    CHECK(key == obelisk_window_propW);
    return win[w].slot;
}
'''

TEST = r'''
static UINT serial;
static void connect_pair(void)
{
    int sockets[2];
    CHECK(!socketpair(AF_UNIX, SOCK_STREAM, 0, sockets));
    wsd_fd = sockets[0]; peer = sockets[1];
}
static BOOL frame(HWND w, UINT width)
{
    struct wsd_present_region r = { .present = {w, 0x80000001, ++serial, 123}, .width = width, .height = width };
    return obelisk_wsd_send(WSD_PRESENT_REGION, &r, sizeof(r), -1);
}
static void receive(UINT type, void *payload, UINT size)
{
    struct wsd_hdr header;
    CHECK(recv(peer, &header, sizeof(header), MSG_DONTWAIT) == sizeof(header));
    CHECK(header.type == type && header.len == size);
    CHECK(recv(peer, payload, size, MSG_DONTWAIT) == size);
}
static void empty(void)
{
    char byte;
    CHECK(recv(peer, &byte, 1, MSG_DONTWAIT) == -1 && errno == EAGAIN);
}
static void expect(UINT op, HWND w, HWND root, HANDLE cookie, UINT slot, BOOL visible, int x, int y)
{
    struct fw_child msg;
    receive(FW_WSD_CHILD, &msg, sizeof(msg));
    CHECK(msg.op == op && msg.region.present.window_id == w);
    CHECK(msg.target.root == root && msg.target.cookie == cookie && msg.target.slot == slot);
    if (op == FW_CHILD_PRESENT) {
        CHECK(msg.region.present.buffer_id == 0x80000001 && msg.region.present.serial == serial);
        CHECK(msg.region.present.client_time_ns == 123);
    } else CHECK(!msg.region.present.buffer_id && !msg.region.present.serial);
    if (op == FW_CHILD_DETACH) return;
    CHECK(msg.visible == visible);
    CHECK(msg.region.x == x && msg.region.y == y && msg.region.width == 320 && msg.region.height == 200);
}
static void present(HWND root, BOOL visible, int x, int y)
{
    CHECK(frame(CHILD, 640));
    expect(FW_CHILD_PRESENT, CHILD, root, win[root].cookie, win[root].slot, visible, x, y);
    empty();
}
int main(void)
{
    struct wsd_present_region region;
    signal(SIGPIPE, SIG_IGN);
    connect_pair();
    CHECK(frame(2, 640)); /* The same slot on three connections never substitutes for a child HWND. */
    receive(WSD_PRESENT_REGION, &region, sizeof(region));
    CHECK(region.present.window_id == 2 && region.width == 640);
    CHECK(!frame(PANE, 640) && !frame(DECOY, 640));
    empty();

    /* The GPU worker owns neither the root nor its creator's child. A failed
     * process query and a window from an unrelated process are not grants. */
    win[CHILD].pid = 3;
    CHECK(!frame(CHILD, 640));
    empty();
    query_error = 0;
    present(A, FALSE, 13, 24);
    win[CHILD].pid = 2;
    CHECK(!frame(CHILD, 640));
    expect(FW_CHILD_DETACH, CHILD, A, win[A].cookie, 2, 0, 0, 0);
    CHECK(!frame(PANE, 640) && !frame(B, 640));
    empty();
    win[CHILD].pid = 1;
    present(A, FALSE, 13, 24);
    win[A].style = WS_VISIBLE;
    present(A, TRUE, 13, 24);
    present(A, TRUE, 13, 24); /* no detach or layout on an unchanged frame */
    win[PANE].style &= ~WS_VISIBLE;
    present(A, FALSE, 13, 24);
    win[PANE].style |= WS_VISIBLE;
    win[PANE].x = 40;
    present(A, TRUE, 43, 24);
    update_children(DECOY, TRUE);
    empty();

    win[PANE].parent = B;
    CHECK(frame(CHILD, 640));
    expect(FW_CHILD_DETACH, CHILD, A, win[A].cookie, 2, 0, 0, 0);
    expect(FW_CHILD_PRESENT, CHILD, B, win[B].cookie, 2, TRUE, 43, 24);
    win[B].cookie = 0xb00000002;
    CHECK(frame(CHILD, 640));
    expect(FW_CHILD_DETACH, CHILD, B, 0xb00000001, 2, 0, 0, 0);
    expect(FW_CHILD_PRESENT, CHILD, B, win[B].cookie, 2, TRUE, 43, 24);
    win[B].slot = 0x100000002; /* not a valid slot even if truncation would yield 2 */
    CHECK(!frame(CHILD, 640));
    expect(FW_CHILD_DETACH, CHILD, B, win[B].cookie, 2, 0, 0, 0);
    win[B].slot = 3;
    win[B].cookie = 0;
    CHECK(!frame(CHILD, 640));
    empty();
    win[B].cookie = 0xb00000003;
    present(B, TRUE, 43, 24);

    reparent_during_map = A;
    CHECK(!frame(CHILD, 640));
    expect(FW_CHILD_DETACH, CHILD, B, win[B].cookie, 3, 0, 0, 0);
    empty();
    reparent_during_map = 0;
    present(A, TRUE, 43, 24);
    win[CHILD].y = 6;
    update_children(CHILD, FALSE);
    expect(FW_CHILD_LAYOUT, CHILD, A, win[A].cookie, 2, TRUE, 43, 26);
    win[PANE].parent = B;
    update_children(CHILD, FALSE);
    expect(FW_CHILD_DETACH, CHILD, A, win[A].cookie, 2, 0, 0, 0);
    empty(); /* a layout cannot attach a new overlay */
    present(B, TRUE, 43, 26);
    win[B].pid = 0;
    CHECK(!frame(CHILD, 640));
    expect(FW_CHILD_DETACH, CHILD, B, win[B].cookie, 3, 0, 0, 0);
    win[PANE].parent = A;
    present(A, TRUE, 43, 26);

    last_error = 5;
    CHECK(frame(SECOND, 640));
    expect(FW_CHILD_PRESENT, SECOND, DECOY, win[DECOY].cookie, 2, TRUE, 0, 0);
    CHECK(last_error == 5);
    update_children(CHILD, TRUE);
    expect(FW_CHILD_DETACH, CHILD, A, win[A].cookie, 2, 0, 0, 0);
    win[CHILD].pid = 0;
    CHECK(!frame(CHILD, 640));
    CHECK(frame(SECOND, 640)); /* an earlier free entry must not duplicate SECOND */
    expect(FW_CHILD_PRESENT, SECOND, DECOY, win[DECOY].cookie, 2, TRUE, 0, 0);
    CHECK(frame(SECOND, 0) && frame(SECOND, 0));
    expect(FW_CHILD_DETACH, SECOND, DECOY, win[DECOY].cookie, 2, 0, 0, 0);
    empty();

    win[CHILD].pid = 1;
    close(peer);
    CHECK(!frame(CHILD, 640));
    close(wsd_fd);
    connect_pair();
    update_children(CHILD, FALSE);
    empty(); /* a failed first send did not install a route */
    present(A, TRUE, 43, 26);
    close(peer);
    CHECK(!frame(CHILD, 0));
    close(wsd_fd);
    puts("fex-x64-child-refresh: ok");
    return 0;
}
'''


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('driver', type=Path)
    driver = parser.parse_args().driver.resolve(strict=True)
    source = (driver / 'obelisk.c').read_text()

    def block(start, end):
        i = source.index(start)
        return source[i:source.index(end, i)]

    def writer(name):
        # Skip wsd_send's prototype and stop at the writer's own closing brace,
        # not the next function: unrelated headers can appear between them.
        pattern = r'^static BOOL ' + name + r'\([^;{}]*\)\n\{\n.*?^\}$'
        match = re.search(pattern, source, re.MULTILINE | re.DOTALL)
        if not match:
            raise ValueError(f'cannot find definition of {name} in obelisk.c')
        return match.group()

    code = '\n'.join((WINDOWS, writer('write_all'), writer('wsd_send'),
                      block('static const WCHAR obelisk_window_propW[]', '\n'),
                      block('static const WCHAR surface_propW[]', 'static void export_surface('), PROPERTIES,
                      block('static BOOL child_presenter(', 'static void set_frame_style('),
                      block('OBELISK_EXPORT BOOL obelisk_wsd_send(', 'OBELISK_EXPORT void obelisk_wsd_set_release_listener('),
                      '#line 1 "child-checks"', TEST))
    with tempfile.TemporaryDirectory(prefix='child-refresh-') as tmp:
        exe = Path(tmp) / 'check'
        subprocess.run(['cc', '-std=gnu11', '-Wall', '-Wextra', '-Werror', '-pthread', '-I', driver,
                        '-x', 'c', '-', '-o', exe], input=code, text=True, check=True)
        subprocess.run([exe], check=True, timeout=5)


if __name__ == '__main__':
    main()

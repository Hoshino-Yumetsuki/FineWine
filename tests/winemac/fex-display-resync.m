/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Synthetic AppKit inputs, real Foundation notifications and AF_UNIX sockets.
 * fex-display-resync.py extracts the WSD and wineobelisk code verbatim. */
#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <pthread.h>
#include <sys/socket.h>
#include <unistd.h>
#include "wsd_protocol.h"

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "%d: %s\n", __LINE__, #x); exit(1); } } while (0)
#define LOG(...) ((void)0)
#define NSApplicationDidBecomeActiveNotification @"didActivate"
#define NSApplicationDidResignActiveNotification @"didResign"
#define NSApplicationDidChangeScreenParametersNotification @"screenChanged"
#define NSScreen FixtureScreen
#define NSWindow FixtureScreen
static NSObject *NSApp;
@interface FixtureScreen : NSObject
@property NSRect frame, visibleFrame;
@property CGFloat backingScaleFactor;
@property NSInteger maximumFramesPerSecond;
@end
@implementation FixtureScreen @end
static NSScreen *screen;
static NSScreen *primary_screen(void) { return screen; }
static NSRect display_frame(NSScreen *sc) { return sc.frame; }
static NSRect desktop_work_area(NSScreen *sc, NSRect frame) { return NSIntersectionRect(frame, sc.visibleFrame); }
static unsigned fits, rescales, scheduled;
static void fw_schedule_native_modes(void) { scheduled++; }
static BOOL g_retina = YES;
static int g_render_percent = 100;
static uint32_t g_mode_width_px, g_mode_height_px;
static __weak id g_mode_owner;
static NSMutableSet *g_clients;
static struct wsd_hello_reply g_display;
typedef struct { double x, y; } WsdScale;
@interface WsdWindow : NSObject @end
@implementation WsdWindow
- (NSWindow *)window { return screen; }
- (void)fitScreen:(BOOL)rescale { fits++; if (rescale) rescales++; }
- (void)keepPixelsFromScale:(WsdScale)old { CHECK(old.x > 0 && old.y > 0); }
@end
@interface WsdClient : NSObject
@property BOOL modeCatalogue;
@property int fd, peer;
@property BOOL dead;
@property uint64_t progressBytesWritten;
@property(strong) NSMutableData *outbuf;
@property(strong) dispatch_source_t writeSrc;
@property(strong) NSDictionary *windows;
@end
#include "fex-test-no-catalogue.h"
@implementation WsdClient
- (void)close { CHECK(NO); }
#include "send.inc"
@end
#include "display.inc"

/* Stop at the Wine syscall boundary. The desktop and the game both receive
 * the event, but only the desktop is allowed to refresh win32u's cache. */
typedef uint32_t DWORD;
static int wsd_fd;
static pthread_mutex_t display_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t display_cond = PTHREAD_COND_INITIALIZER;
static uint64_t display_serial;
static struct wsd_hello_reply hello;
static WsdClient *desktop, *game;
static unsigned updates;
#define min(a,b) MIN(a,b)
#define TRACE(...) ((void)0)
#define NtUserGetWindowThread(hwnd,pid) (*(pid) = (DWORD)desktop.peer)
#define GetCurrentProcessId() ((DWORD)wsd_fd)
enum { NtUserCallNoParam_DisplayModeChanged = 1 };
static void NtUserCallNoParam(int code)
{
    CHECK(code == NtUserCallNoParam_DisplayModeChanged && wsd_fd == desktop.peer);
    CHECK(!memcmp(&hello, &g_display, sizeof(hello)));
    updates++;
}
#include "read.inc"
static void receive(WsdClient *c, BOOL expected)
{
    wsd_fd = c.peer;
    char payload[WSD_MAX_PAYLOAD];
    if (expected) {
        struct wsd_hdr msg, *hdr = &msg;
        uint64_t serial = display_serial;
        unsigned before = updates;
        CHECK(wsd_read(hdr, payload));
        CHECK(hdr->type == WSD_EV_DISPLAY && hdr->len == sizeof(hello));
        memset(&hello, 0, sizeof(hello));
        switch (hdr->type) {
#include "event.inc"
        default: CHECK(NO);
        }
        CHECK(display_serial == serial + 1 && updates == before + (c == desktop));
        CHECK(!memcmp(&hello, &g_display, sizeof(hello)));
    }
    CHECK(!c.outbuf.length && recv(wsd_fd, payload, 1, MSG_PEEK) == -1 && errno == EAGAIN);
}
static WsdClient *connect_client(void)
{
    int pair[2];
    CHECK(!socketpair(AF_UNIX, SOCK_STREAM, 0, pair));
    CHECK(!fcntl(pair[1], F_SETFL, O_NONBLOCK));
    WsdClient *c = [WsdClient new];
    c.fd = pair[0]; c.peer = pair[1]; c.outbuf = [NSMutableData data];
    [g_clients addObject:c];
    return c;
}
static void notify(NSString *name, id sender, BOOL expected)
{
    [NSNotificationCenter.defaultCenter postNotificationName:name object:sender];
    receive(desktop, expected);
    receive(game, expected);
}
static void activate(BOOL expected) { notify(NSApplicationDidBecomeActiveNotification, NSApp, expected); }

int main(int argc, char **argv)
{
    @autoreleasepool {
        BOOL force = !strcmp(argv[1], "force");
        NSApp = [NSObject new];
        g_clients = [NSMutableSet set];
        screen = [NSScreen new];
        screen.frame = screen.visibleFrame = NSMakeRect(0, 0, 1600, 1000);
        screen.backingScaleFactor = 2;
        screen.maximumFramesPerSecond = 60;
#include "observers.inc"
        desktop = connect_client(); /* Wine's desktop need not own a window. */
        game = connect_client();
        game.windows = @{@1: [WsdWindow new]};
        activate(NO); /* before HELLO */
        CHECK(!update_display(desktop, NO) && !update_display(game, NO));
        CHECK(g_display.display_width_px == 3200 && g_display.max_refresh_hz == 60);
        notify(NSApplicationDidBecomeActiveNotification, [NSObject new], NO);
        notify(NSApplicationDidResignActiveNotification, NSApp, NO);
        activate(force);
        activate(force);
        CHECK(!fits && !scheduled);

        notify(NSApplicationDidResignActiveNotification, NSApp, NO);
        screen.maximumFramesPerSecond = 120; /* missed screen notification */
        activate(YES);
        CHECK(g_display.max_refresh_hz == 120 && !fits && !scheduled);
        notify(NSApplicationDidResignActiveNotification, NSApp, NO);
        screen.maximumFramesPerSecond = 90; /* normal notification in the background */
        notify(NSApplicationDidChangeScreenParametersNotification, NSApp, YES);
        CHECK(g_display.max_refresh_hz == 90 && fits == 1 && !rescales && scheduled == 1);
        activate(force);
        screen.visibleFrame = NSMakeRect(0, 0, 1600, 975); /* missed Dock/menu change */
        activate(YES);
        CHECK(g_display.work_y == 50 && g_display.work_height == 1950 && fits == 1 && scheduled == 1);
        notify(NSApplicationDidChangeScreenParametersNotification, NSApp, NO); /* late callback */
        screen.backingScaleFactor = 1;
        activate(YES);
        CHECK(g_display.display_width_px == 1600 && g_display.backing_scale_x1000 == 1000 && rescales == 1);
        activate(force);
        CHECK(fits == 3 && scheduled == 2);

        set_display_mode(game, 960, 600); /* guest mode, never a Quartz mode */
        receive(desktop, YES); receive(game, YES);
        activate(force);
        CHECK(g_mode_owner == game && g_display.display_width_px == 960 && g_display.native_width_px == 1600);
        set_display_mode(game, 960, 600); /* unchanged request still gets its private ACK */
        receive(desktop, NO); receive(game, YES);
        screen = nil;
        activate(NO);
        CHECK(g_display.display_width_px == 960);
        for (WsdClient *c in g_clients) { close(c.fd); close(c.peer); }
    }
    return 0;
}

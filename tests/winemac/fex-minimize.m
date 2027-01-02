/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Exercise the actual Dock animation, not just the ordered-out fallback.
 * Wine can restore before reading any events from the display socket. */
#include "fex-test-window.h"

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "minimize:%d: %s\n", __LINE__, #x); return 1; } } while (0)
#define REQUEST(type, msg) [client handle:type data:(const uint8_t *)&(msg) len:sizeof(msg)]

@interface DockClient : TestClient
@property(nonatomic, readonly) unsigned minimizes, restores;
@property(nonatomic, readonly) BOOL failed;
@end

@implementation DockClient
- (void)send:(uint32_t)type payload:(const void *)p len:(uint32_t)n extra:(NSData *)extra
{
    if (type == WSD_EV_ERROR) _failed = YES;
    if (type != WSD_EV_MINIMIZE) return;
    const struct wsd_window_flag *event = p;
    if (n != sizeof(*event) || extra.length || event->window_id != 1 || event->value > 1) _failed = YES;
    else if (event->value) ++_minimizes;
    else ++_restores;
}
@end

static void guest(DockClient *client, BOOL minimize)
{
    struct wsd_window_flag request = {1, minimize};
    REQUEST(WSD_WINDOW_MINIMIZE, request);
}

/* Checking visible immediately after the two commands would pass even if
 * the first animation hadn't started yet. Wait for the native completion. */
static BOOL complete(NSWindow *window, BOOL minimized, void (^request)(void))
{
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    NSNotificationName name = minimized ? NSWindowDidMiniaturizeNotification : NSWindowDidDeminiaturizeNotification;
    __block BOOL done = NO;
    id observer = [center addObserverForName:name object:window queue:nil usingBlock:^(NSNotification *note) {
        done = YES;
    }];
    request();
    uint64_t deadline = now_ns() + 3 * NSEC_PER_SEC;
    while (!done && now_ns() < deadline) pump(0.01);
    [center removeObserver:observer];
    return done && window.miniaturized == minimized;
}

static BOOL hidden(NSWindow *window)
{
    uint64_t deadline = now_ns() + NSEC_PER_SEC;
    while (window.visible && now_ns() < deadline) pump(0.01);
    return !window.visible;
}

static int exercise(DockClient *client)
{
    struct wsd_window_create create = {1, 400, 220, WSD_STYLE_TITLED | WSD_STYLE_MINIATURIZABLE | WSD_STYLE_NOACTIVATE};
    struct wsd_window_flag show = {1, 2}, hide = {1, 0};
    REQUEST(WSD_WINDOW_CREATE, create);
    NSWindow *window = client.windows[@1].window;
    window.ignoresMouseEvents = YES;
    REQUEST(WSD_WINDOW_SHOW, show);
    CHECK(window.visible && !window.miniaturized && !window.canBecomeKeyWindow);

    CHECK(complete(window, NO, ^{ guest(client, YES); guest(client, NO); }));
    CHECK(window.visible && !client.failed && !client.minimizes && !client.restores);

    /* Ordering in before even the first Dock notification can silently
     * cancel minimization. A later minimize must still work. */
    CHECK(complete(window, NO, ^{
        guest(client, YES);
        REQUEST(WSD_WINDOW_SHOW, hide);
        REQUEST(WSD_WINDOW_SHOW, show);
    }));
    CHECK(window.visible && !client.failed && !client.minimizes && !client.restores);
    CHECK(complete(window, YES, ^{ guest(client, YES); }));
    CHECK(complete(window, NO, ^{ REQUEST(WSD_WINDOW_SHOW, show); }));
    CHECK(window.visible && !client.failed && !client.minimizes && !client.restores);

    /* Changing topmost status normally reorders the window. Neither
     * direction may interrupt a minimize before its first callback. */
    struct wsd_window_flag normal = {1, create.style}, floating = {1, create.style | WSD_STYLE_TOPMOST};
    CHECK(complete(window, YES, ^{
        guest(client, YES);
        REQUEST(WSD_WINDOW_SET_STYLE, floating);
    }));
    CHECK(complete(window, NO, ^{ guest(client, NO); }));
    CHECK(window.visible && window.level == NSFloatingWindowLevel);
    CHECK(complete(window, YES, ^{
        guest(client, YES);
        REQUEST(WSD_WINDOW_SET_STYLE, normal);
    }));
    CHECK(complete(window, NO, ^{ guest(client, NO); }));
    CHECK(window.visible && window.level == NSNormalWindowLevel);
    CHECK(!client.failed && !client.minimizes && !client.restores);

    /* A gesture on the very same window must still reach the guest once. */
    CHECK(complete(window, YES, ^{ [window performMiniaturize:nil]; }));
    CHECK(client.minimizes == 1 && !client.restores);
    CHECK(complete(window, NO, ^{ [window deminiaturize:nil]; }));
    CHECK(window.visible && client.minimizes == 1 && client.restores == 1);

    /* Reverse a restore as well. A hide following the final restore must
     * leave neither an ordered-in window nor a miniature in the Dock. */
    CHECK(complete(window, YES, ^{ guest(client, YES); }));
    CHECK(complete(window, YES, ^{ guest(client, NO); guest(client, YES); }));
    CHECK(complete(window, NO, ^{ guest(client, NO); REQUEST(WSD_WINDOW_SHOW, hide); }));
    CHECK(hidden(window) && !client.failed && client.minimizes == 1 && client.restores == 1);
    REQUEST(WSD_WINDOW_SHOW, show);
    CHECK(window.visible && !window.miniaturized && !client.failed);

    /* A fast restore can finish between a hide and a restyle's re-show.
     * Deliver the notification in this turn, before the hide deadline. */
    ((WsdNSWindow *)window).clientRestore = YES;
    REQUEST(WSD_WINDOW_SHOW, hide);
    [client.windows[@1] windowDidDeminiaturize:
        [NSNotification notificationWithName:NSWindowDidDeminiaturizeNotification object:window]];
    CHECK(window.visible);
    REQUEST(WSD_WINDOW_SHOW, show);
    pump(2.0 * HIDE_DELAY_NS / NSEC_PER_SEC);
    CHECK(window.visible && !client.failed && client.minimizes == 1 && client.restores == 1);

    /* Restyle before the restore finishes. A borderless hide does not
     * send its own MINIMIZE(0); SHOW must supersede the queued minimize. */
    CHECK(complete(window, YES, ^{ guest(client, YES); }));
    struct wsd_window_flag borderless = {1, WSD_STYLE_BORDERLESS | WSD_STYLE_NOACTIVATE};
    CHECK(complete(window, NO, ^{
        guest(client, NO);
        REQUEST(WSD_WINDOW_SET_STYLE, borderless);
        guest(client, YES);
        REQUEST(WSD_WINDOW_SHOW, hide);
        REQUEST(WSD_WINDOW_SHOW, show);
    }));
    CHECK(window.visible && !client.failed && client.minimizes == 1 && client.restores == 1);
    guest(client, YES);
    CHECK(!window.visible && !window.miniaturized);
    guest(client, NO);
    CHECK(window.visible && !window.miniaturized);
    REQUEST(WSD_WINDOW_SHOW, hide);
    CHECK(hidden(window) && !client.failed && client.minimizes == 1 && client.restores == 1);
    puts("minimize: guest reversals, native actions, hide and reshow passed");
    return 0;
}

int main(void)
{
    @autoreleasepool {
        [NSApplication sharedApplication];
        CHECK([NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory]);
        [NSApp finishLaunching];
        g_dev = MTLCreateSystemDefaultDevice();
        CHECK(g_dev);
        g_display = display_info();
        DockClient *client = [DockClient new];
        client.fd = -1;
        client.windows = [NSMutableDictionary dictionary];
        g_clients = [NSMutableSet setWithObject:client];
        @try {
            return exercise(client);
        } @finally {
            [client close];
        }
    }
}

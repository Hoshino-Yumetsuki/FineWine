/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Exercise the Dock reopen and activation callbacks. Borderless windows
 * order out synchronously on minimize, but AppKit activation is asynchronous. */
#import <Cocoa/Cocoa.h>
#include "fex-test-window.h"

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "reopen:%d: %s\n", __LINE__, #x); return 1; } } while (0)
#define REQUEST(client, type, msg) [client handle:type data:(const uint8_t *)&(msg) len:sizeof(msg)]

enum { Root = 1, Tool, Popup, Transparent, ClickThrough, NeverShown };

@interface ReopenClient : TestClient
@property(nonatomic, readonly) unsigned events, restores;
@property(nonatomic, readonly) BOOL failed;
@end

@implementation ReopenClient
- (void)send:(uint32_t)type payload:(const void *)p len:(uint32_t)n extra:(NSData *)extra
{
    /* Making the root key can deliver focus and held modifiers before or
     * after the restore. They do not acknowledge a guest minimize. */
    if (type == WSD_EV_FOCUS || type == WSD_EV_KEY || type == WSD_EV_APP_DEACTIVATED) return;
    ++_events;
    if (type == WSD_EV_ERROR) _failed = YES;
    if (type != WSD_EV_MINIMIZE) return;
    const struct wsd_window_flag *event = p;
    if (n != sizeof(*event) || extra.length || event->value || event->window_id != Root) _failed = YES;
    else ++_restores;
}
@end

static ReopenClient *connection(void)
{
    ReopenClient *client = [ReopenClient new];
    client.fd = -1;
    client.windows = [NSMutableDictionary dictionary];
    [g_clients addObject:client];
    return client;
}

static void flag(ReopenClient *client, uint32_t type, uint32_t slot, uint32_t value)
{
    struct wsd_window_flag msg = {slot, value};
    REQUEST(client, type, msg);
}

static NSWindow *createWindow(ReopenClient *client, uint32_t slot, uint32_t width, uint32_t style, BOOL show)
{
    struct wsd_window_create create = {slot, width, 72, WSD_STYLE_BORDERLESS | style};
    REQUEST(client, WSD_WINDOW_CREATE, create);
    if (show) flag(client, WSD_WINDOW_SHOW, slot, 2); /* show without activating */
    return client.windows[@(slot)].window;
}

/* Wait for a later, observable hide rather than assuming a debounce interval. */
static BOOL hideLauncher(ReopenClient *launcher)
{
    NSWindow *window = launcher.windows[@(Root)].window;
    flag(launcher, WSD_WINDOW_SHOW, Root, 0);
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:1];
    while (window.visible && until.timeIntervalSinceNow > 0) pump(0.01);
    return !window.visible;
}

static int dockClick(WsdAppDelegate *delegate, ReopenClient *launcher, ReopenClient *client, BOOL restore)
{
    NSWindow *anchor = launcher.windows[@(Root)].window;
    NSWindow *root = client.windows[@(Root)].window;
    BOOL visible = root.visible;
    unsigned events = launcher.events + client.events, restores = client.restores;
    BOOL useDefault = [delegate applicationShouldHandleReopen:NSApp hasVisibleWindows:anchor.visible || visible];
    CHECK(root.visible == (visible || restore));
    CHECK(!client.failed && !launcher.failed);
    CHECK(client.restores == restores + restore && !launcher.restores);
    CHECK(launcher.events + client.events == events + restore);
    if (anchor) {
        CHECK(anchor.visible && useDefault == !restore);
        CHECK(!launcher.windows[@(Tool)].window.visible);
        CHECK(!launcher.windows[@(Popup)].window.visible);
        CHECK(!launcher.windows[@(Transparent)].window.visible);
        CHECK(!launcher.windows[@(ClickThrough)].window.visible);
        CHECK(!launcher.windows[@(NeverShown)].window.visible);
    }
    return 0;
}

static int exercise(WsdAppDelegate *delegate, ReopenClient *launcher, ReopenClient *client)
{
    /* Both clients use slot Root. Each larger candidate has a separate
     * reason to stay out of the way of the smaller, interactive root. */
    NSWindow *anchor = createWindow(launcher, Root, 240, 0, YES);
    NSWindow *tool = createWindow(launcher, Tool, 220, WSD_STYLE_NOACTIVATE, YES);
    NSWindow *popup = createWindow(launcher, Popup, 200, 0, YES);
    NSWindow *transparent = createWindow(launcher, Transparent, 180, FW_WSD_LAYERED, YES);
    NSWindow *clickThrough = createWindow(launcher, ClickThrough, 160, 0, YES);
    clickThrough.ignoresMouseEvents = YES;
    NSWindow *neverShown = createWindow(launcher, NeverShown, 140, 0, NO);
    NSWindow *root = createWindow(client, Root, 120, 0, YES);
    struct fw_surface surface = {.cookie = 1, .root = 0x10002, .slot = Root};
    struct fw_owner owner = {.window_id = Popup, .target = surface};
    REQUEST(launcher, FW_WSD_EXPORT, surface);
    REQUEST(launcher, FW_WSD_OWNER, owner);
    CHECK(anchor.visible && root.visible && root.canBecomeMainWindow);
    CHECK(!root.ignoresMouseEvents && root.alphaValue == 1);
    CHECK(tool.visible && !tool.canBecomeKeyWindow);
    CHECK(popup.visible && popup.parentWindow == anchor);
    CHECK(transparent.visible && transparent.alphaValue == 0 && !transparent.ignoresMouseEvents);
    CHECK(clickThrough.visible && clickThrough.ignoresMouseEvents && clickThrough.alphaValue == 1);
    CHECK(neverShown && !neverShown.visible && neverShown.canBecomeMainWindow);

    NSNotification *active = [NSNotification notificationWithName:NSApplicationDidBecomeActiveNotification object:NSApp];
    [delegate applicationDidBecomeActive:active]; /* first activation, before minimizing */
    /* The native child detaches on hide, but its guest owner still exists. */
    flag(launcher, WSD_WINDOW_SHOW, Popup, 0);
    for (uint32_t slot = Tool; slot <= NeverShown; ++slot)
        flag(launcher, WSD_WINDOW_MINIMIZE, slot, 1);
    flag(client, WSD_WINDOW_MINIMIZE, Root, 1);
    CHECK(!popup.parentWindow && popup.canBecomeMainWindow);
    CHECK(!root.visible && !root.miniaturized);
    unsigned events = launcher.events + client.events;
    [delegate applicationDidBecomeActive:active];
    CHECK(anchor.visible && !root.visible);
    CHECK(!tool.visible && !popup.visible && !transparent.visible && !clickThrough.visible && !neverShown.visible);
    CHECK(!client.restores && !launcher.restores && launcher.events + client.events == events);

    CHECK(dockClick(delegate, launcher, client, YES) == 0);
    /* A new owner may not have exported its surface yet. The popup still
     * isn't a root, and neither a second click nor a guest echo may restore it. */
    ++owner.target.cookie;
    REQUEST(launcher, FW_WSD_OWNER, owner);
    CHECK(dockClick(delegate, launcher, client, NO) == 0);
    events = client.events;
    flag(client, WSD_WINDOW_MINIMIZE, Root, 0);
    CHECK(root.visible && client.events == events && !client.failed);

    /* Minimize while the window is still on screen. Its pending hide
     * must not take it away again after the Dock restores it. */
    flag(client, WSD_WINDOW_SHOW, Root, 0);
    CHECK(root.visible);
    flag(client, WSD_WINDOW_MINIMIZE, Root, 1);
    CHECK(!root.visible);
    CHECK(dockClick(delegate, launcher, client, YES) == 0);
    CHECK(hideLauncher(launcher) && root.visible);
    flag(launcher, WSD_WINDOW_SHOW, Root, 2);

    /* AppKit orders the root back in before the Space exit notification.
     * That is not a restore. A client restore before the notification wins. */
    WsdWindow *w = client.windows[@(Root)];
    NSNotification *will = [NSNotification notificationWithName:NSWindowWillExitFullScreenNotification object:root];
    NSNotification *did = [NSNotification notificationWithName:NSWindowDidExitFullScreenNotification object:root];
    for (int restored = 0; restored <= 1; ++restored) {
        unsigned before = client.restores;
        [w windowWillExitFullScreen:will];
        flag(client, WSD_WINDOW_MINIMIZE, Root, 1);
        CHECK(!root.visible);
        [root orderFront:nil];
        CHECK(root.visible);
        if (restored) flag(client, WSD_WINDOW_MINIMIZE, Root, 0);
        [w windowDidExitFullScreen:did];
        [delegate applicationDidBecomeActive:active];
        CHECK(root.visible == restored && client.restores == before && anchor.visible);
        CHECK(dockClick(delegate, launcher, client, !restored) == 0);
    }
    unsigned before = client.restores;

    /* The opposite order is a real hide, even after the hide has expired
     * and the last visible client has gone away. */
    flag(client, WSD_WINDOW_MINIMIZE, Root, 1);
    flag(client, WSD_WINDOW_SHOW, Root, 0);
    CHECK(!root.visible && anchor.visible);
    CHECK(dockClick(delegate, launcher, client, NO) == 0);
    CHECK(hideLauncher(launcher));
    /* Activation can arrive after the last hide, before disconnect. None
     * of the larger auxiliary windows should be brought back as a root. */
    [delegate applicationDidBecomeActive:active];
    CHECK(!tool.visible && !popup.visible && !transparent.visible && !clickThrough.visible && !neverShown.visible);
    CHECK(!client.failed && !launcher.failed && !root.visible && client.restores == before);
    [launcher close];
    CHECK(dockClick(delegate, launcher, client, NO) == 0);
    CHECK(!root.visible && client.restores == before);

    /* Without a visible window, both activation and Dock reopen recover it. */
    flag(client, WSD_WINDOW_SHOW, Root, 2);
    CHECK(root.visible);
    flag(client, WSD_WINDOW_MINIMIZE, Root, 1);
    CHECK(!root.visible);
    events = client.events;
    [delegate applicationDidBecomeActive:active];
    CHECK(root.visible && client.restores == before + 1 && client.events == events + 1 && !client.failed);
    flag(client, WSD_WINDOW_MINIMIZE, Root, 1);
    CHECK(!root.visible);
    CHECK(dockClick(delegate, launcher, client, YES) == 0);
    puts("reopen: Dock restore, activation, hidden and auxiliary windows passed");
    return 0;
}

int main(void)
{
    @autoreleasepool {
        [NSApplication sharedApplication];
        CHECK([NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory]);
        WsdAppDelegate *delegate = [WsdAppDelegate new];
        NSApp.delegate = delegate;
        [NSApp finishLaunching];
        g_dev = MTLCreateSystemDefaultDevice();
        CHECK(g_dev);
        g_display = display_info();
        g_clients = [NSMutableSet set];
        ReopenClient *launcher = connection(), *client = connection();
        @try {
            return exercise(delegate, launcher, client);
        } @finally {
            [client close];
            [launcher close];
            NSApp.delegate = nil;
        }
    }
}

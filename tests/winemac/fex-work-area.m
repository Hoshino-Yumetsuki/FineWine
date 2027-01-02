/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Check the desktop reported to Wine and the lifetime of a fullscreen Space.
 * Supply AppKit geometry and callbacks without starting an application. */
#import <Cocoa/Cocoa.h>

@interface AreaScreen : NSObject
@property CGDirectDisplayID number;
@property CGFloat backingScaleFactor;
@property NSRect visibleFrame;
@end
@implementation AreaScreen
- (NSRect)frame { return NSMakeRect(0, 0, 1512, 982); }
- (NSEdgeInsets)safeAreaInsets { return NSEdgeInsetsMake(32, 0, 0, 0); }
- (NSInteger)maximumFramesPerSecond { return 120; }
- (NSString *)localizedName { return @"Synthetic"; }
- (NSDictionary *)deviceDescription { return @{@"NSScreenNumber": @(_number)}; }
@end
static AreaScreen *areaScreen;

static void set_screen(CGDirectDisplayID number, NSRect visible)
{
    areaScreen = [AreaScreen new];
    areaScreen.number = number;
    areaScreen.backingScaleFactor = 2;
    areaScreen.visibleFrame = visible;
}

/* Only calls in this translation unit use these selectors. */
@interface NSScreen (AreaFixture)
+ (NSArray<NSScreen *> *)fwAreaScreens;
+ (NSScreen *)fwAreaMainScreen;
+ (BOOL)fwAreaSeparateSpaces;
@end
@implementation NSScreen (AreaFixture)
+ (NSArray<NSScreen *> *)fwAreaScreens { return @[(id)areaScreen]; }
+ (NSScreen *)fwAreaMainScreen { return (id)areaScreen; }
+ (BOOL)fwAreaSeparateSpaces { return YES; }
@end
@interface NSWindow (AreaFixture)
+ (NSArray<NSNumber *> *)fwAreaWindowNumbers:(NSUInteger)options;
@end
@implementation NSWindow (AreaFixture)
+ (NSArray<NSNumber *> *)fwAreaWindowNumbers:(NSUInteger)options { return @[]; }
@end
@interface AreaApp : NSObject
@property(weak) NSWindow *keyWindow, *mainWindow;
@property NSApplicationPresentationOptions presentationOptions;
@end
@implementation AreaApp
- (BOOL)isActive { return self.keyWindow != nil; }
- (NSMenu *)mainMenu { return nil; }
- (NSWindow *)windowWithWindowNumber:(NSInteger)number { return nil; }
@end
static AreaApp *areaApp;

static void pump(NSTimeInterval seconds) __attribute__((unused));
#define NSApp ((NSApplication *)(id)areaApp)
#define screens fwAreaScreens
#define mainScreen fwAreaMainScreen
#define screensHaveSeparateSpaces fwAreaSeparateSpaces
#define windowNumbersWithOptions fwAreaWindowNumbers
#include "fex-test-window.h"
#undef windowNumbersWithOptions
#undef screensHaveSeparateSpaces
#undef mainScreen
#undef screens
#undef NSApp

/* Visibility, focus and AppKit transition completion are independent. */
@interface AreaWindow : NSObject
@property NSRect frame;
@property NSSize clientFrameSize;
@property NSWindowStyleMask styleMask;
@property NSWindowCollectionBehavior collectionBehavior;
@property NSWindowLevel level;
@property NSWindowAnimationBehavior animationBehavior;
@property(weak) NSWindow *parentWindow;
@property(weak) id<NSWindowDelegate> delegate;
@property(strong) WsdView *contentView;
@property(strong) NSColor *backgroundColor;
@property(getter=isOpaque) BOOL opaque;
@property BOOL hasShadow;
@property BOOL noActivate, clientRestore;
@property(getter=isVisible) BOOL visible;
@property(getter=isMiniaturized) BOOL miniaturized;
@property CGFloat alphaValue;
@property(getter=isOnActiveSpace) BOOL onActiveSpace;
@property unsigned toggles;
@end
@implementation AreaWindow
- (NSScreen *)screen { return (id)areaScreen; }
- (CGFloat)backingScaleFactor { return areaScreen.backingScaleFactor; }
- (NSInteger)windowNumber { return 1; }
- (BOOL)isKeyWindow { return areaApp.keyWindow == (id)self; }
- (BOOL)canBecomeMainWindow { return self.canBecomeKeyWindow && !self.parentWindow; }
- (BOOL)canBecomeKeyWindow { return !self.noActivate && !self.clientRestore; }
- (NSWindowOcclusionState)occlusionState { return NSWindowOcclusionStateVisible; }
- (BOOL)ignoresMouseEvents { return NO; }
- (NSWindow *)sheetParent { return nil; }
- (NSWindow *)attachedSheet { return nil; }
- (NSRect)contentRectForFrameRect:(NSRect)frame { return frame; }
- (NSRect)frameRectForContentRect:(NSRect)content { return content; }
- (NSRect)convertRectFromScreen:(NSRect)rect { return NSOffsetRect(rect, -NSMinX(_frame), -NSMinY(_frame)); }
- (NSArray *)childWindows { return @[]; }
- (void)addChildWindow:(AreaWindow *)child ordered:(NSWindowOrderingMode)mode { child.parentWindow = (id)self; }
- (void)removeChildWindow:(AreaWindow *)child { child.parentWindow = nil; }
- (void)setFrame:(NSRect)frame display:(BOOL)display
{
    _frame = frame;
    _contentView.frame = (NSRect){.size = frame.size};
}
- (BOOL)makeFirstResponder:(NSResponder *)responder { return responder == _contentView; }
- (void)toggleFullScreen:(id)sender { ++_toggles; }
- (void)orderOut:(id)sender { self.visible = NO; if (self.isKeyWindow) areaApp.keyWindow = nil; }
- (void)orderFrontRegardless { self.visible = YES; }
- (void)makeKeyAndOrderFront:(id)sender { self.visible = YES; areaApp.keyWindow = (id)self; }
- (void)close { self.contentView = nil; }
@end

/* AppKit points, then guest pixels at 2x and at (4/3, 10/13). Excluding
 * the 33 camera rows leaves 1512 x 949 points before Dock and menu insets. */
typedef struct { unsigned width, height; int x, y; unsigned workWidth, workHeight; } Guest;
typedef struct { NSRect visible; Guest native, stretched; } Desktop;
static const Desktop bottom = {
    {{0, 83}, {1512, 866}}, {3024, 1898, 0, 0, 3024, 1732}, {2016, 730, 0, 0, 2016, 666}
};
static const Desktop left = {
    {{71, 0}, {1441, 930}}, {3024, 1898, 142, 38, 2882, 1860}, {2016, 730, 95, 15, 1921, 715}
};
static const Desktop hidden = {
    {{0, 0}, {1512, 949}}, {3024, 1898, 0, 0, 3024, 1898}, {2016, 730, 0, 0, 2016, 730}
};
static const Guest menuStretched = {2016, 730, 0, 15, 2016, 715};
static const Guest left1x = {1512, 949, 71, 19, 1441, 930};
static const Guest *expected;
static const char *phase;
static unsigned errors;
#define REQUEST(c, t, m) [c handle:t data:(const uint8_t *)&(m) len:sizeof(m)]

@interface AreaClient : TestClient
@property BOOL greeted;
@property unsigned displays;
- (void)expectDisplays:(unsigned)count;
@end
@implementation AreaClient
- (void)send:(uint32_t)type payload:(const void *)p len:(uint32_t)n extra:(NSData *)extra
{
    if (type == WSD_EV_ERROR) {
        const struct wsd_ev_error *e = p;
        fprintf(stderr, "%s client %d: request %u failed: %d\n", phase, self.pid, e->request_type, e->code);
        exit(1);
    }
    if (type != WSD_EV_HELLO && type != WSD_EV_DISPLAY) return;
    const struct wsd_hello_reply *r = p;
    const char *event = type == WSD_EV_HELLO ? "EV_HELLO" : "EV_DISPLAY";
    if (n != sizeof(*r)) {
        fprintf(stderr, "%s client %d %s: expected %zu bytes, got %u\n", phase, self.pid, event, sizeof(*r), n);
        exit(1);
    }
    if (type == WSD_EV_HELLO) {
        if (_greeted) {
            fprintf(stderr, "%s client %d: duplicate EV_HELLO\n", phase, self.pid);
            ++errors;
        }
        _greeted = YES;
    } else ++_displays;

    const Guest *g = expected;
    unsigned nw = 1512 * areaScreen.backingScaleFactor, nh = 949 * areaScreen.backingScaleFactor;
    if (r->display_width_px == g->width && r->display_height_px == g->height &&
        r->work_x == g->x && r->work_y == g->y && r->work_width == g->workWidth && r->work_height == g->workHeight &&
        r->native_width_px == nw && r->native_height_px == nh) return;
    fprintf(stderr, "%s client %d %s: expected %ux%u work %d,%d %ux%u native %ux%u, "
                    "got %ux%u work %d,%d %ux%u native %ux%u\n", phase, self.pid, event,
            g->width, g->height, g->x, g->y, g->workWidth, g->workHeight, nw, nh,
            r->display_width_px, r->display_height_px, r->work_x, r->work_y, r->work_width, r->work_height,
            r->native_width_px, r->native_height_px);
    ++errors;
}
- (void)expectDisplays:(unsigned)count
{
    if (_displays != count) {
        fprintf(stderr, "%s client %d: expected %u EV_DISPLAY, got %u\n", phase, self.pid, count, _displays);
        ++errors;
    }
    _displays = 0;
}
@end

static AreaClient *game, *peer;

static AreaClient *join(int pid)
{
    AreaClient *c = [AreaClient new];
    c.pid = pid;
    c.fd = -1;
    c.windows = [NSMutableDictionary dictionary];
    [g_clients addObject:c];
    struct wsd_hello hello = {WSD_PROTOCOL_VERSION, pid};
    REQUEST(c, WSD_HELLO, hello);
    if (!c.greeted) {
        fprintf(stderr, "%s client %d: missing EV_HELLO\n", phase, pid);
        exit(1);
    }
    [c expectDisplays:0];
    return c;
}

static void expect_displays(unsigned count)
{
    [game expectDisplays:count];
    [peer expectDisplays:count];
}

/* Whoever sees a change first must notify existing clients immediately.
 * The joining client gets HELLO only. A late screen notification is silent. */
enum Change { Stable, HelloFirst, ScreenFirst };
static void observe(const char *step, const Guest *target, enum Change first)
{
    phase = step;
    expected = target;
    if (first == ScreenFirst) {
        screens_changed();
        expect_displays(1);
    }
    [peer close];
    peer = join(2);
    [game expectDisplays:first == HelloFirst];
    screens_changed();
    expect_displays(0);
}

static void set_mode(const Desktop *desktop, BOOL stretch)
{
    expected = stretch ? &desktop->stretched : &desktop->native;
    struct wsd_display_mode mode = stretch ? (struct wsd_display_mode){2016, 730} : (struct wsd_display_mode){0};
    REQUEST(game, WSD_SET_DISPLAY_MODE, mode);
    expect_displays(1);
}

static void toggle(AreaWindow *host, BOOL enter)
{
    struct wsd_window_flag request = {1, enter};
    host.toggles = 0;
    REQUEST(game, WSD_WINDOW_FULLSCREEN, request);
    if (host.toggles != 1) {
        fprintf(stderr, "%s: expected one native toggle, got %u\n", phase, host.toggles);
        exit(1);
    }
    expect_displays(0);
}

static WsdWindow *make_root(AreaClient *client, uint32_t slot)
{
    AreaWindow *host = [AreaWindow new];
    host.frame = NSMakeRect(100, 100, 200, 150);
    host.onActiveSpace = YES;
    host.alphaValue = 1;
    host.visible = YES;
    areaApp.keyWindow = (id)host;
    WsdWindow *w = [WsdWindow new];
    w.client = client;
    w.windowId = slot;
    w.window = (id)host;
    host.delegate = w;
    w.view = host.contentView = [[WsdView alloc] initWithFrame:(NSRect){.size = host.frame.size}];
    client.windows[@(slot)] = w;
    return w;
}

static WsdWindow *enter_space(void)
{
    WsdWindow *w = make_root(game, 1);
    AreaWindow *host = (id)w.window;
    phase = "request Space";
    toggle(host, YES);
    areaScreen.visibleFrame = hidden.visible;
    observe("entering Space", expected, Stable);
    host.styleMask |= NSWindowStyleMaskFullScreen;
    [w windowDidEnterFullScreen:[NSNotification notificationWithName:NSWindowDidEnterFullScreenNotification object:host]];
    expect_displays(0);
    return w;
}

static void destroy_window(void)
{
    struct wsd_window remove = {1};
    REQUEST(game, WSD_WINDOW_DESTROY, remove);
    expect_displays(0);
}

static void change_layout(void)
{
    AreaWindow *host = (id)enter_space().window;
    phase = "stretch before Space switch";
    set_mode(&bottom, YES);

    /* The active Space can change before visibleFrame in either direction. */
    host.onActiveSpace = NO;
    observe("desktop active with Space bounds", &bottom.stretched, Stable);
    areaScreen.visibleFrame = bottom.visible;
    observe("desktop bounds restored", &bottom.stretched, Stable);

    /* Hiding the Dock now gives the same rectangle as the fullscreen Space. */
    areaScreen.visibleFrame = hidden.visible;
    observe("desktop Dock hidden", &hidden.stretched, HelloFirst);
    areaScreen.visibleFrame = NSMakeRect(0, 0, 1512, 930);
    observe("desktop menu bar shown", &menuStretched, ScreenFirst);
    areaScreen.visibleFrame = left.visible;
    observe("desktop Dock moved left", &left.stretched, HelloFirst);

    phase = "Space active with desktop bounds";
    host.onActiveSpace = YES;
    screens_changed();
    expect_displays(0);
    set_screen(areaScreen.number, hidden.visible);
    observe("new NSScreen for same display", &left.stretched, Stable);
    set_mode(&left, NO);
    set_screen(2, bottom.visible);
    observe("new primary with same size and backing", &bottom.native, ScreenFirst);
    destroy_window();

    /* Start a fresh Space so the identity change cannot mask a stale scale. */
    enter_space();
    areaScreen.backingScaleFactor = 1;
    areaScreen.visibleFrame = left.visible;
    observe("same primary at 1x", &left1x, HelloFirst);
    destroy_window();
    areaScreen.backingScaleFactor = 2;
    areaScreen.visibleFrame = bottom.visible;
    observe("desktop back at 2x", &bottom.native, ScreenFirst);
}

static void cycle(const Desktop *desktop, const Desktop *next, BOOL destroy)
{
    /* A destroyed owner must stop affecting replies even if still retained. */
    __attribute__((objc_precise_lifetime)) WsdWindow *w = enter_space();
    AreaWindow *host = (id)w.window;
    phase = "stretch in Space";
    set_mode(desktop, YES);
    observe("join during stretch", &desktop->stretched, Stable);

    if (destroy) {
        phase = "destroy Space owner";
        areaScreen.visibleFrame = desktop->visible;
        destroy_window();
        set_mode(desktop, NO);
    } else {
        phase = "exiting Space";
        toggle(host, NO);
        [w windowWillExitFullScreen:[NSNotification notificationWithName:NSWindowWillExitFullScreenNotification object:host]];
        set_mode(desktop, NO);
        areaScreen.visibleFrame = desktop->visible;
        host.styleMask &= ~NSWindowStyleMaskFullScreen;
        [w windowDidExitFullScreen:[NSNotification notificationWithName:NSWindowDidExitFullScreenNotification object:host]];
        expect_displays(0);
    }
    areaScreen.visibleFrame = next->visible;
    observe(destroy ? "desktop after destroy" : "desktop after exit", &next->native, destroy ? HelloFirst : ScreenFirst);
    if (!destroy) destroy_window();
}

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "%s:%d: %s\n", phase, __LINE__, #x); exit(1); } } while (0)
static const uint32_t plain = WSD_STYLE_BORDERLESS | FW_WSD_APPWINDOW;
static const uint32_t layered = WSD_STYLE_BORDERLESS | FW_WSD_APPWINDOW | FW_WSD_LAYERED | FW_WSD_ALPHA_MASK;

static AreaWindow *host(WsdWindow *w) { return (id)w.window; }

static void flag(WsdWindow *w, uint32_t type, uint32_t value)
{
    struct wsd_window_flag request = {w.windowId, value};
    REQUEST(w.client, type, request);
}

static void remove_root(WsdWindow *w)
{
    struct wsd_window request = {w.windowId};
    REQUEST(w.client, WSD_WINDOW_DESTROY, request);
    CHECK(!w.window && g_space_window != w);
}

static void did_enter(WsdWindow *w)
{
    CHECK(g_space_window == w && w.spaceEntering && !w.spaceExiting);
    CHECK(w.window.collectionBehavior & NSWindowCollectionBehaviorFullScreenPrimary);
    host(w).styleMask |= NSWindowStyleMaskFullScreen;
    [w windowDidEnterFullScreen:[NSNotification notificationWithName:NSWindowDidEnterFullScreenNotification object:w.window]];
    CHECK(!w.spaceEntering);
}

static void did_exit(WsdWindow *w)
{
    CHECK(g_space_window == w && w.spaceExiting && !w.spaceEntering);
    [w windowWillExitFullScreen:[NSNotification notificationWithName:NSWindowWillExitFullScreenNotification object:w.window]];
    host(w).styleMask &= ~NSWindowStyleMaskFullScreen;
    [w windowDidExitFullScreen:[NSNotification notificationWithName:NSWindowDidExitFullScreenNotification object:w.window]];
    CHECK(!w.spaceExiting);
}

static void composition(void)
{
    phase = "layered CREATE, SHOW, FULLSCREEN, then source alpha before frame one";
    WsdWindow *a = make_root(peer, 1);
    host(a).visible = NO;
    [a applyComposition:layered]; /* the same composition path as CREATE */
    flag(a, WSD_WINDOW_SHOW, 2);
    flag(a, WSD_WINDOW_FULLSCREEN, 1);
    CHECK(!g_space_window && !host(a).toggles && a.fullscreen && a.restorePending);
    flag(a, WSD_WINDOW_SET_STYLE, layered | FW_WSD_SRC_ALPHA);
    [a frameShownAt:1];
    CHECK(!g_space_window && !host(a).toggles && a.sourceAlpha);
    flag(a, WSD_WINDOW_SHOW, 0);
    [a hideNow]; /* expire the delay without running AppKit */
    WsdWindow *b = make_root(game, 1); /* same slot, different connection */
    flag(b, WSD_WINDOW_FULLSCREEN, 1);
    CHECK(host(b).toggles == 1 && !a.shown);
    did_enter(b);
    flag(a, WSD_WINDOW_SHOW, 2);
    CHECK(g_space_window == b && !host(a).toggles && host(b).toggles == 1);
    remove_root(b);
    CHECK(!g_space_window);
    remove_root(a);

    phase = "opaque layered root, restyle during entry, deferred handoff";
    a = make_root(peer, 1);
    [a applyComposition:layered];
    flag(a, WSD_WINDOW_FULLSCREEN, 1);
    CHECK(!g_space_window && !host(a).toggles);
    [a frameShownAt:1];
    [a frameShownAt:2];
    CHECK(g_space_window == a && a.spaceEntering && host(a).toggles == 1);
    flag(a, WSD_WINDOW_SET_STYLE, layered | FW_WSD_SRC_ALPHA);
    b = make_root(game, 1);
    flag(b, WSD_WINDOW_FULLSCREEN, 1);
    CHECK(!host(b).toggles && host(a).toggles == 1);
    did_enter(a);
    CHECK(a.spaceExiting && host(a).toggles == 2 && !host(b).toggles);
    flag(a, WSD_WINDOW_SET_STYLE, layered | FW_WSD_COLOR_KEY);
    CHECK(host(a).toggles == 2 && g_space_window == a);
    did_exit(a);
    CHECK(host(b).toggles == 1 && a.fullscreen && a.restorePending);
    did_enter(b);
    remove_root(b);
    CHECK(!g_space_window && !a.spaceSuppressed);
    flag(a, WSD_WINDOW_SET_STYLE, FW_WSD_LAYERED | (127u << FW_WSD_ALPHA_SHIFT));
    CHECK(!g_space_window);
    flag(a, WSD_WINDOW_SET_STYLE, plain | WSD_STYLE_NOACTIVATE);
    CHECK(!g_space_window);
    flag(a, WSD_WINDOW_SET_STYLE, plain);
    did_enter(a);
    flag(a, WSD_WINDOW_SET_STYLE, layered | FW_WSD_SRC_ALPHA);
    CHECK(a.spaceExiting && host(a).toggles == 4);
    did_exit(a);
    CHECK(!g_space_window && a.fullscreen && !a.spaceSuppressed);
    flag(a, WSD_WINDOW_FULLSCREEN, 0);
    CHECK(!a.restorePending && NSEqualRects(a.window.frame, NSMakeRect(100, 100, 200, 150)));
    remove_root(a);
}

static void handoff(void)
{
    phase = "cancelled hide, committed hide and AppKit reordering on exit";
    WsdWindow *a = make_root(peer, 1);
    flag(a, WSD_WINDOW_FULLSCREEN, 1);
    did_enter(a);
    flag(a, WSD_WINDOW_SHOW, 0);
    flag(a, WSD_WINDOW_SET_STYLE, plain);
    flag(a, WSD_WINDOW_SHOW, 2);
    flag(a, WSD_WINDOW_SET_STYLE, layered); /* already primary, still opaque */
    flag(a, WSD_WINDOW_SET_STYLE, plain);
    CHECK(host(a).toggles == 1 && !a.spaceExiting);
    WsdWindow *b = make_root(game, 1);
    flag(b, WSD_WINDOW_FULLSCREEN, 1);
    CHECK(!host(b).toggles && !a.spaceExiting); /* no stealing */
    flag(a, WSD_WINDOW_SHOW, 0);
    [a hideNow];
    CHECK(!a.shown && a.spaceExiting && !host(b).toggles);
    WsdWindow *c = make_root(game, 2);
    flag(c, WSD_WINDOW_FULLSCREEN, 1);
    areaApp.keyWindow = b.window; /* not the last request */
    areaApp.mainWindow = c.window;
    host(a).visible = YES;
    did_exit(a);
    CHECK(!a.shown && !host(c).toggles && host(b).toggles == 1);
    areaApp.mainWindow = nil;
    did_enter(b);

    phase = "minimize and restore, owner destroyed while leaving";
    flag(b, WSD_WINDOW_MINIMIZE, 1);
    CHECK(b.minimizedOut && b.spaceExiting && !host(c).toggles);
    host(b).visible = YES;
    did_exit(b);
    CHECK(!b.shown && host(c).toggles == 1);
    did_enter(c);
    CHECK(unminimize_largest(YES)); /* native Dock restore, not a second guest request */
    CHECK(b.shown && !c.spaceExiting);
    flag(c, WSD_WINDOW_FULLSCREEN, 0);
    CHECK(c.spaceExiting && g_space_window == c);
    NSWindow *old = c.window;
    remove_root(c);
    CHECK(g_space_window == b && host(b).toggles == 3);
    [c windowDidExitFullScreen:[NSNotification notificationWithName:NSWindowDidExitFullScreenNotification object:old]];
    CHECK(g_space_window == b && host(b).toggles == 3);
    did_enter(b);
    remove_root(a);
    remove_root(b);

    phase = "guest minimize and restore while AppKit is leaving";
    a = make_root(peer, 1);
    flag(a, WSD_WINDOW_FULLSCREEN, 1);
    did_enter(a);
    flag(a, WSD_WINDOW_MINIMIZE, 1);
    flag(a, WSD_WINDOW_MINIMIZE, 0);
    CHECK(a.shown && a.spaceExiting && host(a).toggles == 2);
    did_exit(a);
    CHECK(a.shown && host(a).toggles == 3);
    did_enter(a);
    remove_root(a);

    phase = "candidate withdrawn, replaced in the same slot, manual exit";
    a = make_root(peer, 1);
    flag(a, WSD_WINDOW_FULLSCREEN, 1);
    did_enter(a);
    b = make_root(game, 1);
    flag(b, WSD_WINDOW_FULLSCREEN, 1);
    [a windowWillExitFullScreen:[NSNotification notificationWithName:NSWindowWillExitFullScreenNotification object:a.window]];
    CHECK(a.spaceSuppressed);
    remove_root(b);
    b = make_root(game, 1);
    did_exit(a);
    CHECK(!g_space_window && !host(b).toggles && a.spaceSuppressed);
    flag(a, WSD_WINDOW_SET_STYLE, plain);
    flag(a, WSD_WINDOW_SHOW, 2);
    CHECK(!g_space_window);
    flag(a, WSD_WINDOW_FULLSCREEN, 0);
    flag(a, WSD_WINDOW_FULLSCREEN, 1);
    CHECK(g_space_window == a && !a.spaceSuppressed);
    flag(b, WSD_WINDOW_FULLSCREEN, 1);
    [a windowDidFailToEnterFullScreen:a.window];
    CHECK(a.spaceSuppressed && host(b).toggles == 1);
    did_enter(b);
    remove_root(b);
    CHECK(!g_space_window);
    remove_root(a);
}

static void ownership(void)
{
    phase = "logical owner before EXPORT; detach after native exit";
    WsdWindow *a = make_root(peer, 1), *b = make_root(game, 1);
    struct fw_surface surface = {.cookie = 37, .root = 123, .slot = 1};
    struct fw_owner owner = {.window_id = 1, .target = surface};
    flag(b, WSD_WINDOW_FULLSCREEN, 1);
    did_enter(b);
    REQUEST(game, FW_WSD_OWNER, owner);
    CHECK(b.spaceExiting && !b.popupOwner && host(b).toggles == 2);
    REQUEST(peer, FW_WSD_EXPORT, surface);
    CHECK(b.popupOwner == a && !b.window.parentWindow);
    did_exit(b);
    CHECK(!g_space_window && b.window.parentWindow == a.window);
    CHECK(b.window.collectionBehavior & NSWindowCollectionBehaviorFullScreenAuxiliary);
    owner.target = (struct fw_surface){0};
    REQUEST(game, FW_WSD_OWNER, owner);
    CHECK(!b.window.parentWindow && host(b).toggles == 3);
    did_enter(b);
    flag(b, WSD_WINDOW_SET_STYLE, plain | WSD_STYLE_NOACTIVATE);
    CHECK(b.spaceExiting);
    host(b).styleMask &= ~NSWindowStyleMaskFullScreen;
    [b windowDidFailToExitFullScreen:b.window];
    CHECK(!g_space_window && !b.spaceExiting);
    remove_root(b);
    remove_root(a);

    phase = "non-Space modes do not acquire a native primary";
    const FWMacFullScreenMode modes[] = {FWMacFullScreenBorderless, FWMacFullScreenExclusive};
    for (unsigned i = 0; i < 2; ++i) {
        g_fullscreen_mode = modes[i];
        a = make_root(peer, 1);
        flag(a, WSD_WINDOW_FULLSCREEN, 1);
        flag(a, WSD_WINDOW_SET_STYLE, layered);
        [a frameShownAt:1];
        CHECK(a.fullscreen && !host(a).toggles && !g_space_window);
        flag(a, WSD_WINDOW_FULLSCREEN, 0);
        CHECK(!a.restorePending);
        remove_root(a);
    }
    g_fullscreen_mode = FWMacFullScreenSpace;
}

/* Drain already-enqueued main-queue work, never a real application event loop. */
static void next_turn(void)
{
    __block BOOL done = NO;
    dispatch_async(dispatch_get_main_queue(), ^{ done = YES; });
    CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + 1;
    while (!done && CFAbsoluteTimeGetCurrent() < deadline) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
    CHECK(done && !NSApp);
}

static void interrupted_transitions(void)
{
    phase = "withdraw entry, defer windowed pixels and retry a refused exit once";
    WsdWindow *a = make_root(peer, 1);
    areaApp.keyWindow = nil; /* non-key games can still enter */
    flag(a, WSD_WINDOW_FULLSCREEN, 1);
    flag(a, WSD_WINDOW_FULLSCREEN, 0);
    struct { struct wsd_window_frame frame; struct fw_frame_order order; } resize = {
        {1, WSD_FRAME_MOVE | WSD_FRAME_SIZE, 160, 120, 400, 300}, {17}
    };
    REQUEST(peer, WSD_WINDOW_SET_FRAME, resize);
    CHECK(a.spaceEntering && a.restorePending && host(a).toggles == 1);
    did_enter(a);
    WsdWindow *b = make_root(game, 1);
    flag(b, WSD_WINDOW_FULLSCREEN, 1);
    CHECK(a.spaceExiting && host(a).toggles == 2 && !host(b).toggles);
    [a windowDidFailToExitFullScreen:a.window];
    CHECK(!a.spaceExiting && g_space_window == a && host(a).toggles == 2);
    next_turn();
    CHECK(a.spaceExiting && host(a).toggles == 3 && !host(b).toggles);
    [a windowDidFailToExitFullScreen:a.window];
    next_turn();
    CHECK(!a.spaceExiting && g_space_window == a && host(a).toggles == 3 && !host(b).toggles);
    host(a).styleMask &= ~NSWindowStyleMaskFullScreen;
    flag(b, WSD_WINDOW_SET_STYLE, plain); /* native bit gone, no animation left */
    CHECK(!a.restorePending && NSEqualRects(a.window.frame, NSMakeRect(80, 739, 200, 150)));
    CHECK(a.clientFrameSerial == 17 && host(b).toggles == 1);
    did_enter(b);
    remove_root(a);
    remove_root(b);

    phase = "AppKit reverses entry; SHOW supersedes hide before exit completes";
    a = make_root(peer, 1);
    flag(a, WSD_WINDOW_FULLSCREEN, 1);
    flag(a, WSD_WINDOW_SHOW, 0);
    [a hideNow];
    CHECK(a.spaceEntering && !a.shown && host(a).toggles == 1);
    [a windowWillExitFullScreen:[NSNotification notificationWithName:NSWindowWillExitFullScreenNotification object:a.window]];
    flag(a, WSD_WINDOW_SHOW, 2);
    CHECK(a.shown && !a.spaceSuppressed && !a.spaceEntering && a.spaceExiting);
    did_exit(a);
    CHECK(host(a).toggles == 2);
    did_enter(a);

    phase = "late completion from a previous cycle must not retire the new Space";
    [a windowDidExitFullScreen:[NSNotification notificationWithName:NSWindowDidExitFullScreenNotification object:a.window]];
    CHECK(g_space_window == a && host(a).toggles == 2);

    phase = "native Dock minimize and main window behind a panel";
    b = make_root(game, 1);
    flag(b, WSD_WINDOW_FULLSCREEN, 1);
    WsdWindow *c = make_root(game, 2);
    flag(c, WSD_WINDOW_FULLSCREEN, 1);
    areaApp.mainWindow = b.window;
    areaApp.keyWindow = nil;
    [a windowWillMiniaturize:[NSNotification notificationWithName:NSWindowWillMiniaturizeNotification object:a.window]];
    host(a).miniaturized = YES;
    [a windowDidMiniaturize:[NSNotification notificationWithName:NSWindowDidMiniaturizeNotification object:a.window]];
    CHECK(a.spaceExiting && !host(b).toggles && !host(c).toggles);
    did_exit(a);
    did_enter(b);
    areaApp.mainWindow = nil;
    host(a).miniaturized = NO;
    [a windowDidDeminiaturize:[NSNotification notificationWithName:NSWindowDidDeminiaturizeNotification object:a.window]];
    CHECK(g_space_window == b && !b.spaceExiting);
    remove_root(c);
    remove_root(b);
    did_enter(a);

    phase = "disconnect while fullscreen; select newest live request without a key";
    b = make_root(game, 1);
    flag(b, WSD_WINDOW_FULLSCREEN, 1);
    c = make_root(game, 2);
    flag(c, WSD_WINDOW_FULLSCREEN, 1);
    WsdWindow *d = make_root(peer, 2);
    flag(d, WSD_WINDOW_FULLSCREEN, 1);
    AreaWindow *discarded = host(d);
    areaApp.keyWindow = nil;
    [peer close];
    CHECK(!discarded.toggles && !host(b).toggles && host(c).toggles == 1);
    flag(b, WSD_WINDOW_SHOW, 0); /* a pending hide vetoes a new primary */
    remove_root(c);
    CHECK(!g_space_window && !host(b).toggles);
    flag(b, WSD_WINDOW_SHOW, 2);
    did_enter(b);
    remove_root(b);
}

int main(void)
{
    @autoreleasepool {
        unsetenv("FINEWINE_KEEP_CAMERA_ROWS");
        set_screen(1, bottom.visible);
        areaApp = [AreaApp new];
        g_clients = [NSMutableSet set];
        g_fullscreen_mode = FWMacFullScreenSpace;
        phase = "initial desktop";
        expected = &bottom.native;
        game = join(1);
        change_layout();
        cycle(&bottom, &left, NO);
        cycle(&left, &hidden, YES);
        composition();
        handoff();
        ownership();
        interrupted_transitions();
        CHECK(!g_space_window && !game.windows.count && !peer.windows.count);
        expect_displays(0);
        [game close];
        CHECK(!NSApp && !g_clients.count);
        printf("space lifecycle: PASS\n");
        printf("work-area: %u errors\n", errors);
        return errors != 0;
    }
}

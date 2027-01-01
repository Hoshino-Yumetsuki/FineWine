/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Check the desktop reported to Wine while a game owns a fullscreen Space.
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
@property(weak) NSWindow *keyWindow;
@property NSApplicationPresentationOptions presentationOptions;
@end
@implementation AreaApp
- (BOOL)isActive { return self.keyWindow != nil; }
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

/* A visible borderless root. WSD must request each native transition. */
@interface AreaWindow : NSObject
@property NSRect frame;
@property NSSize clientFrameSize;
@property NSWindowStyleMask styleMask;
@property NSWindowCollectionBehavior collectionBehavior;
@property NSWindowLevel level;
@property(weak) id<NSWindowDelegate> delegate;
@property(strong) WsdView *contentView;
@property(strong) NSColor *backgroundColor;
@property BOOL opaque, hasShadow;
@property(getter=isOnActiveSpace) BOOL onActiveSpace;
@property unsigned toggles;
@end
@implementation AreaWindow
- (NSScreen *)screen { return (id)areaScreen; }
- (CGFloat)backingScaleFactor { return areaScreen.backingScaleFactor; }
- (NSInteger)windowNumber { return 1; }
- (NSWindow *)parentWindow { return nil; }
- (BOOL)isMiniaturized { return NO; }
- (BOOL)isVisible { return areaApp.keyWindow == (id)self; }
- (BOOL)isKeyWindow { return self.isVisible; }
- (BOOL)canBecomeMainWindow { return YES; }
- (BOOL)canBecomeKeyWindow { return YES; }
- (NSWindowOcclusionState)occlusionState { return NSWindowOcclusionStateVisible; }
- (CGFloat)alphaValue { return 1; }
- (NSRect)contentRectForFrameRect:(NSRect)frame { return frame; }
- (NSRect)frameRectForContentRect:(NSRect)content { return content; }
- (NSRect)convertRectFromScreen:(NSRect)rect { return NSOffsetRect(rect, -NSMinX(_frame), -NSMinY(_frame)); }
- (NSArray *)childWindows { return @[]; }
- (void)setFrame:(NSRect)frame display:(BOOL)display
{
    _frame = frame;
    _contentView.frame = (NSRect){.size = frame.size};
}
- (BOOL)makeFirstResponder:(NSResponder *)responder { return responder == _contentView; }
- (void)toggleFullScreen:(id)sender { ++_toggles; }
- (void)orderOut:(id)sender { areaApp.keyWindow = nil; }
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

static WsdWindow *enter_space(void)
{
    AreaWindow *host = [AreaWindow new];
    host.frame = NSMakeRect(100, 100, 200, 150);
    host.onActiveSpace = YES;
    areaApp.keyWindow = (id)host;
    WsdWindow *w = [WsdWindow new];
    w.client = game;
    w.windowId = 1;
    w.window = (id)host;
    host.delegate = w;
    w.view = host.contentView = [[WsdView alloc] initWithFrame:(NSRect){.size = host.frame.size}];
    game.windows[@1] = w;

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
        [peer close];
        printf("work-area: %u errors\n", errors);
        return errors != 0;
    }
}

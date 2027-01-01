/* SPDX-License-Identifier: LGPL-2.1-or-later
 * fex-camera [--borderless | --exclusive]
 * One real AppKit Space round trip by default. Only the guest mode changes.
 * The desktop controls must not enter a Space or activate the application.
 */
#include "fex-test-window.h"

typedef struct wsd_display_mode ProbeMode;
static const ProbeMode low = {1920, 1080};
static const struct wsd_window_frame baseline = {1, WSD_FRAME_MOVE | WSD_FRAME_SIZE, 96, 144, 336, 192};

typedef struct {
    CGDirectDisplayID number;
    NSRect screen, desktop, ordinary;
    CGFloat backing;
    ProbeMode native;
} ProbeScreen;

@interface CameraClient : TestClient
@property(nonatomic) struct wsd_hello_reply display;
@property(nonatomic) struct wsd_ev_resize resize;
@property(nonatomic) unsigned events;
@property(nonatomic) BOOL outOfOrder;
@end

@implementation CameraClient
- (void)send:(uint32_t)type payload:(const void *)p len:(uint32_t)n extra:(NSData *)extra
{
    if (type == WSD_EV_DISPLAY && n == sizeof(_display)) _display = *(const struct wsd_hello_reply *)p;
    if (type == WSD_EV_RESIZE && n == sizeof(_resize)) _resize = *(const struct wsd_ev_resize *)p;
}
@end

static BOOL transition(CameraClient *client, BOOL enter)
{
    WsdWindow *w = client.windows[@1];
    BOOL space = g_fullscreen_mode == FWMacFullScreenSpace;
    unsigned target = enter ? 2 : 4;
    uint64_t deadline = now_ns() + 4ull * NSEC_PER_SEC;
    client.resize = (struct wsd_ev_resize){0};
    /* Change desktop style while hidden so WSD doesn't hide the menu bar or Dock. */
    if (!space && enter) [w.window orderOut:nil];
    @try {
        [w setFullscreenMode:enter];
    } @catch (NSException *exception) {
        fprintf(stderr, "camera: fullscreen request refused: %s\n", exception.reason.UTF8String);
        return NO;
    }
    if (!space && enter) [w.window orderBack:nil];
    if (space) {
        while (now_ns() < deadline && !client.outOfOrder &&
               (client.events < target || w.spaceEntering || w.spaceExiting)) {
            @autoreleasepool { pump(0.015); }
        }
        if (now_ns() >= deadline || client.outOfOrder || client.events != target) {
            fprintf(stderr, "camera: %s %s, notifications=%u/%u entering=%d exiting=%d\n",
                    enter ? "enter" : "exit", now_ns() >= deadline ? "timed out" : "failed",
                    client.events, target, w.spaceEntering, w.spaceExiting);
            return NO;
        }
    }
    pump(0.10); /* Process layout queued by didEnter/didExit. */
    return YES;
}

static NSRect screenRect(NSView *view, NSRect rect)
{
    return [view.window convertRectToScreen:[view convertRect:rect toView:nil]];
}

/* Check both the geometric edges and the last addressable row and column.
 * The pointer API returns top-down Quartz points, not backing pixels. */
static BOOL pointerMap(WsdWindow *w, NSRect screen, NSRect expected, ProbeMode pixels)
{
    CGFloat x = pixels.width_px, y = pixels.height_px;
    const NSPoint samples[] = {{0, 0}, {x, 0}, {0, y}, {x, y}, {x/2, y/2},
                               {x/2, 0}, {x/2, y}, {0, y/2}, {x, y/2},
                               {x-1, 0}, {0, y-1}, {x-1, y-1}};
    for (size_t i = 0; i < sizeof(samples) / sizeof(samples[0]); ++i) {
        NSPoint p = samples[i];
        CGPoint want = CGPointMake(NSMinX(expected) + p.x * NSWidth(expected) / x,
                                   NSMaxY(screen) - NSMaxY(expected) + p.y * NSHeight(expected) / y);
        CGPoint got = [w screenPointForPixel:p];
        if (fabs(got.x - want.x) < 1e-6 && fabs(got.y - want.y) < 1e-6) continue;
        fprintf(stderr, "camera: pixel (%g,%g) maps to (%g,%g), expected (%g,%g)\n",
                p.x, p.y, got.x, got.y, want.x, want.y);
        return NO;
    }
    return YES;
}

static BOOL measure(CameraClient *client, const ProbeScreen *d, ProbeMode mode, BOOL full, const char *stage)
{
    WsdWindow *w = client.windows[@1];
    NSWindow *window = w.window;
    NSScreen *screen = window.screen;
    NSView *view = w.view, *content = window.contentView;
    CAMetalLayer *metal = w.layer;
    NSRect expected = full ? d->desktop : d->ordinary;
    ProbeMode pixels = full ? mode : (ProbeMode){baseline.width, baseline.height};
    NSRect actual = screenRect(view, view.bounds);
    NSRect visible = screenRect(view, NSIntersectionRect(view.bounds, view.visibleRect));
    /* A translated backing layer can have correct bounds. Measure it through
     * the content layer, independently of the client view's origin. */
    CALayer *ancestor = metal;
    while (ancestor && ancestor != content.layer) ancestor = ancestor.superlayer;
    NSRect surface = NSZeroRect;
    if (ancestor) {
        CGRect rect = [metal convertRect:metal.bounds toLayer:ancestor];
        surface = screenRect(content, [content convertRectFromLayer:rect]);
    }
    NSRect onScreen = NSIntersectionRect(screen.frame, NSIntersectionRect(visible, surface));
    BOOL space = g_fullscreen_mode == FWMacFullScreenSpace;
    BOOL inSpace = space && full;
    BOOL state = window.visible && w.fullscreen == full && !w.spaceEntering && !w.spaceExiting &&
                 (g_space_window == w) == inSpace && !!(window.styleMask & NSWindowStyleMaskFullScreen) == inSpace &&
                 !client.outOfOrder && (space || !client.events) &&
                 ((space && client.events) || (!window.keyWindow && !NSApp.active)) &&
                 [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == d->number &&
                 NSEqualRects(screen.frame, d->screen) && window.backingScaleFactor == d->backing;
    BOOL area = view.window == window && !view.hiddenOrHasHiddenAncestor &&
                NSEqualRects(actual, expected) && NSEqualSizes(view.bounds.size, expected.size) &&
                NSEqualRects(onScreen, expected) && (full || ((window.styleMask & NSWindowStyleMaskTitled) &&
                NSEqualRects([window contentRectForFrameRect:window.frame], d->ordinary)));
    CGFloat sx = pixels.width_px / NSWidth(expected), sy = pixels.height_px / NSHeight(expected);
    BOOL layer = metal == view.layer && !metal.hidden && NSEqualRects(surface, expected) &&
                 NSEqualSizes(metal.frame.size, expected.size) && NSEqualSizes(metal.bounds.size, expected.size) &&
                 fabs(metal.contentsScale - sx) < 1e-6 && CGRectEqualToRect(metal.contentsRect, CGRectMake(0, 0, 1, 1)) &&
                 [metal.contentsGravity isEqualToString:kCAGravityResize];
    WsdScale scale = [w clientScale];
    struct wsd_hello_reply display = client.display;
    struct wsd_ev_resize resize = client.resize;
    BOOL metrics = display.native_width_px == d->native.width_px && display.native_height_px == d->native.height_px &&
                   display.display_width_px == mode.width_px && display.display_height_px == mode.height_px &&
                   resize.window_id == baseline.window_id && resize.width_px == pixels.width_px &&
                   resize.height_px == pixels.height_px && resize.backing_scale_x1000 == lround(sx * 1000) &&
                   fabs(scale.x - sx) < 1e-6 && fabs(scale.y - sy) < 1e-6;
    fprintf(stderr, "camera: %s guest=%ux%u resize=%ux%u outer=%s expected=%s view=%s Metal=%s on-screen=%s\n",
            stage, display.display_width_px, display.display_height_px, resize.width_px, resize.height_px,
            NSStringFromRect(window.frame).UTF8String, NSStringFromRect(expected).UTF8String,
            NSStringFromRect(actual).UTF8String, NSStringFromRect(surface).UTF8String, NSStringFromRect(onScreen).UTF8String);
    if (!state || !area || !layer || !metrics)
        fprintf(stderr, "camera: state=%d area=%d layer=%d metrics=%d scale=(%g,%g)\n", state, area, layer, metrics, scale.x, scale.y);
    return pointerMap(w, d->screen, expected, pixels) && state && area && layer && metrics;
}

static BOOL roundTrip(CameraClient *client, const ProbeScreen *d)
{
    WsdWindow *w = client.windows[@1];
    [w setFramePx:&baseline];
    [w.window orderBack:nil];
    pump(0.10);
    if (!measure(client, d, d->native, NO, "ordinary")) return NO;
    NSRect outer = w.window.frame;
    BOOL ok = NO;
    @try {
        if (!transition(client, YES)) return NO;
        ok = measure(client, d, d->native, YES, "entered");
        for (unsigned i = 0; i < 2; ++i) {
            ProbeMode mode = i ? d->native : low;
            client.display = (struct wsd_hello_reply){0};
            client.resize = (struct wsd_ev_resize){0};
            set_display_mode(client, mode.width_px, mode.height_px);
            pump(0.10);
            ok &= measure(client, d, mode, YES, i ? "native-again" : "1920x1080");
        }
    } @finally {
        if (w.fullscreen || g_space_window == w) ok &= transition(client, NO);
    }
    ok &= measure(client, d, d->native, NO, "restored");
    return ok && NSEqualRects(w.window.frame, outer);
}

int main(int argc, char **argv)
{
    if (argc == 1) g_fullscreen_mode = FWMacFullScreenSpace;
    else if (argc == 2 && !strcmp(argv[1], "--borderless")) g_fullscreen_mode = FWMacFullScreenBorderless;
    else if (argc == 2 && !strcmp(argv[1], "--exclusive")) g_fullscreen_mode = FWMacFullScreenExclusive;
    else { fprintf(stderr, "usage: %s [--borderless | --exclusive]\n", argv[0]); return 2; }
    @autoreleasepool {
        [NSApplication sharedApplication];
        if (![NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory]) return 1;
        [NSApp finishLaunching];
        pump(0.01);
        BOOL space = g_fullscreen_mode == FWMacFullScreenSpace;
        NSScreen *screen = NSScreen.screens.firstObject;
        CGFloat top = 0;
        if (@available(macOS 12.0, *)) top = screen.safeAreaInsets.top;
        CGDirectDisplayID number = [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
        if (top <= 0 || !CGDisplayIsBuiltin(number)) {
            fprintf(stderr, "camera: SKIP: the built-in display with a camera housing must be primary\n");
            return 77;
        }
        /* Freeze the oracle before AppKit animates. Space content starts one
         * point below the housing. Do not use WSD geometry or visibleFrame. */
        CGFloat s = screen.backingScaleFactor;
        ProbeScreen d = {.number = number, .screen = screen.frame, .desktop = screen.frame, .backing = s};
        if (space) d.desktop.size.height -= ceil(top + 1);
        d.ordinary = NSMakeRect(NSMinX(d.desktop) + baseline.x / s, NSMaxY(d.desktop) - (baseline.y + baseline.height) / s,
                                baseline.width / s, baseline.height / s);
        NSSize px = [screen convertRectToBacking:d.desktop].size;
        d.native = (ProbeMode){lround(px.width), lround(px.height)};
        if (px.width < low.width_px || px.height < low.height_px || (px.width == low.width_px && px.height == low.height_px)) {
            fprintf(stderr, "camera: SKIP: %gx%g cannot exercise a distinct 1920x1080 guest mode\n", px.width, px.height);
            return 77;
        }
        g_dev = MTLCreateSystemDefaultDevice();
        if (!g_dev || NSApp.active) { fprintf(stderr, "camera: need Metal and an inactive process\n"); return 1; }
        CameraClient *client = [CameraClient new];
        client.windows = [NSMutableDictionary dictionary];
        g_clients = [NSMutableSet setWithObject:client];
        g_display = display_info();
        client.display = g_display;
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        __block unsigned activated = 0, keyed = 0;
        id active = [center addObserverForName:NSApplicationDidBecomeActiveNotification object:NSApp queue:nil
                                   usingBlock:^(NSNotification *note) { ++activated; }];
        id observer = nil;
        BOOL ok = NO;
        @try {
            /* A Space needs a main-window candidate, but never request activation or key status. */
            struct wsd_window_create create = {1, baseline.width, baseline.height,
                WSD_STYLE_TITLED | WSD_STYLE_RESIZABLE | (space ? 0 : WSD_STYLE_NOACTIVATE)};
            [client createWindow:&create title:@"FineWine camera area"];
            WsdWindow *w = client.windows[@1];
            if (!w.window) { fprintf(stderr, "camera: window creation failed\n"); return 1; }
            w.window.ignoresMouseEvents = YES;
            w.window.acceptsMouseMovedEvents = NO;
            w.window.alphaValue = 0;
            NSArray *order = @[NSWindowWillEnterFullScreenNotification, NSWindowDidEnterFullScreenNotification,
                               NSWindowWillExitFullScreenNotification, NSWindowDidExitFullScreenNotification];
            observer = [center addObserverForName:nil object:w.window queue:nil usingBlock:^(NSNotification *note) {
                if ([note.name isEqualToString:NSWindowDidBecomeKeyNotification]) ++keyed;
                NSUInteger index = [order indexOfObject:note.name];
                if (index == NSNotFound) return;
                if (index != client.events) client.outOfOrder = YES;
                if (index == 0 || index == 2) client.resize = (struct wsd_ev_resize){0};
                ++client.events;
            }];
            ok = roundTrip(client, &d);
        } @finally {
            if (observer) [center removeObserver:observer];
            [center removeObserver:active];
            [client.windows[@1] destroy];
            [client.windows removeObjectForKey:@1];
            [g_clients removeObject:client];
            if (g_mode_owner == client) set_display_mode(nil, 0, 0);
        }
        ok &= !client.outOfOrder && client.events == (space ? 4 : 0) && activated <= (unsigned)space && keyed <= (unsigned)space;
        fprintf(stderr, "camera: %s notifications=%u activated=%u keyed=%u %s\n",
                space ? "space" : argv[1] + 2, client.events, activated, keyed, ok ? "PASS" : "FAIL");
        return !ok;
    }
}

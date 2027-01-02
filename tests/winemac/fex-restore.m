/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Drive Space notifications synchronously with the windows ordered out.
 * Only --drawable shows the test window, after the exit has completed. */
#include "fex-test-window.h"
#include "finewine_display.h"

typedef struct wsd_display_mode GuestMode;
typedef struct wsd_window_frame GuestFrame;
enum { moveOnly = WSD_FRAME_MOVE, sizeOnly = WSD_FRAME_SIZE, both = moveOnly | sizeOnly };

static NSRect test_screen, test_desktop;
static CGFloat test_backing_scale;
static const GuestMode compact = {1440, 900};
/* At 3024x1898 the left edge maps to 197.4 backing px in 1440x900,
 * the right edge to exactly 903. Both edges are whole points at native. */
static const GuestFrame fractional = {1, both, 94, 144, 336, 192};

static GuestMode setup_restore(void)
{
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [NSApp finishLaunching];
    pump(0.01);
    g_clients = [NSMutableSet set];
    g_dev = MTLCreateSystemDefaultDevice();
    g_fullscreen_mode = FWMacFullScreenSpace;
    g_display = display_info();

    /* Measure the primary display independently of WSD, using the shared
     * camera policy: a fullscreen Space begins one point below the housing. */
    NSScreen *screen = NSScreen.screens.firstObject;
    test_screen = screen.frame;
    test_desktop = finewine_screen_frame(screen);
    test_backing_scale = screen.backingScaleFactor;
    NSSize pixels = [screen convertRectToBacking:test_desktop].size;
    GuestMode native = {lround(pixels.width), lround(pixels.height)};
    if (!g_dev || native.width_px <= 640 || native.height_px <= 480) {
        fprintf(stderr, "restore: need Metal and a desktop larger than the minimum guest mode\n");
        exit(1);
    }
    if (g_display.native_width_px != native.width_px || g_display.native_height_px != native.height_px) {
        fprintf(stderr, "restore: WSD native=%ux%u, AppKit desktop=%.3fx%.3f pt @ %.3f = %ux%u backing px\n",
                g_display.native_width_px, g_display.native_height_px, NSWidth(test_desktop), NSHeight(test_desktop),
                test_backing_scale, native.width_px, native.height_px);
        exit(1);
    }
    return native;
}

static GuestMode stretched_mode(GuestMode native)
{
    return (GuestMode){MAX(640u, native.width_px / 2), MAX(480u, native.height_px * 3 / 5)};
}

/* One window per connection. Observe what Wine receives, without requesting
 * a resize ourselves: sendResize would also repair the view and layer. */
@interface GeometryClient : TestClient
@property struct wsd_hello_reply display;
@property struct wsd_ev_resize resize;
@property GuestFrame frame;
@property uint64_t lastOrder;
@property unsigned frameErrors;
@end

@implementation GeometryClient
- (void)send:(uint32_t)type payload:(const void *)p len:(uint32_t)n extra:(NSData *)extra
{
    if (type == WSD_EV_DISPLAY && n == sizeof(_display)) self.display = *(const struct wsd_hello_reply *)p;
    if (type == WSD_EV_RESIZE && n == sizeof(_resize)) self.resize = *(const struct wsd_ev_resize *)p;
    if (type == WSD_EV_FRAME && n == sizeof(_frame)) {
        self.frame = *(const GuestFrame *)p;
        self.lastOrder = 0;
        if (extra.length == sizeof(_lastOrder)) [extra getBytes:&_lastOrder length:sizeof(_lastOrder)];
        else if (extra.length) ++_frameErrors;
    }
    if (type == WSD_EV_ERROR) ++_frameErrors;
}
@end

static GeometryClient *new_client(uint32_t style, GuestFrame initial)
{
    GeometryClient *client = [GeometryClient new];
    client.windows = [NSMutableDictionary dictionary];
    [g_clients addObject:client];
    struct wsd_window_create create = {1, initial.width, initial.height, style | WSD_STYLE_NOACTIVATE};
    [client createWindow:&create title:@""];
    [client.windows[@1] setFramePx:&initial];
    return client;
}

static BOOL same_size(NSSize actual, NSSize expected, CGFloat units)
{
    return fabs(actual.width - expected.width) * units <= 1.000001 &&
           fabs(actual.height - expected.height) * units <= 1.000001;
}

typedef enum {
    CheckControl, CheckFullscreen, CheckSaved, CheckReset, CheckRequest, CheckDrawableStart, CheckDrawableExit
} GeometryStep;

static void trace_size(const char *field, NSSize actual, NSSize expected)
{
    fprintf(stderr, "  %s=%.4fx%.4f expected=%.4fx%.4f pt delta=(%+.4f,%+.4f) backing px\n",
            field, actual.width, actual.height, expected.width, expected.height,
            (actual.width - expected.width) * test_backing_scale, (actual.height - expected.height) * test_backing_scale);
}

/* The guest display can stretch independently along x and y. AppKit backing
 * pixels, unlike the guest pixels in EV_RESIZE, always use the native scale. */
static unsigned check_geometry(GeometryClient *client, GuestMode mode, GuestFrame px, GeometryStep step,
                               uint32_t before, uint32_t after)
{
    WsdWindow *w = client.windows[@1];
    BOOL fullscreen = step == CheckFullscreen;
    CGFloat native = test_backing_scale;
    CGFloat sx = mode.width_px / NSWidth(test_desktop), sy = mode.height_px / NSHeight(test_desktop);
    NSSize view = NSMakeSize(px.width / sx, px.height / sy);
    NSRect expected = fullscreen ? test_screen :
        NSMakeRect(px.x / sx, NSMaxY(test_desktop) - px.y / sy - view.height, view.width, view.height);
    NSRect actual = [w.window contentRectForFrameRect:w.window.frame];
    NSSize root = w.window.contentView.bounds.size;
    NSRect frame = w.view.frame, bounds = w.view.bounds;
    NSSize backing = [w.view convertRectToBacking:bounds].size;
    NSSize expectedBacking = NSMakeSize(view.width * native, view.height * native);
    NSSize guest = NSMakeSize(px.width, px.height);
    WsdScale scale = [w clientScale];
    CGFloat layerScale = w.view.layer.contentsScale;
    struct wsd_ev_resize resize = client.resize;
    BOOL positionError = fabs(NSMinX(actual) - NSMinX(expected)) * native > 1.000001 ||
                         fabs(NSMaxY(actual) - NSMaxY(expected)) * native > 1.000001;
    BOOL contentError = !same_size(actual.size, expected.size, native);
    BOOL rootError = !same_size(root, expected.size, native);
    BOOL originError = !NSEqualPoints(frame.origin, NSZeroPoint);
    BOOL viewError = !same_size(frame.size, view, native);
    BOOL boundsError = !same_size(bounds.size, view, native);
    BOOL backingError = !same_size(backing, expectedBacking, 1);
    BOOL scaleError = fabs(scale.x - sx) > 1e-6 || fabs(scale.y - sy) > 1e-6 || fabs(layerScale - sx) > 1e-6;
    BOOL resizeError = resize.window_id != 1 || resize.backing_scale_x1000 != lround(sx * 1000) ||
                       !same_size(NSMakeSize(resize.width_px, resize.height_px), guest, 1);
    GuestFrame f = {0};
    BOOL frameError = NO;
    if (!fullscreen) {
        /* Ask the normal move notification path for the guest's top-left
         * rectangle. This only reports the frame, it does not alter it. */
        client.frame = (GuestFrame){0};
        [w sendFrame];
        f = client.frame;
        frameError = f.window_id != 1 || f.flags != both || fabs((double)f.x - px.x) > 1 || fabs((double)f.y - px.y) > 1 ||
                     !same_size(NSMakeSize(f.width, f.height), guest, 1);
    }
    unsigned errors = (positionError || contentError || rootError) + (originError || viewError || boundsError || backingError)
                    + scaleError + resizeError + frameError;
    /* Bound repeated control failures separately from the exit being tested.
     * Never round the ideal edges before applying the one-backing-pixel limit. */
    static const char *const names[] = {"control", "fullscreen", "saved", "reset", "request", "drawable-start", "drawable-exit"};
    static unsigned reports[sizeof(names) / sizeof(names[0])];
    if (!errors || reports[step] >= 6) return errors;
    ++reports[step];
    fprintf(stderr, "restore %s mode=%ux%u before=%#x after=%#x expected=(%d,%d %ux%u) guest px "
                    "scale=(%.9f,%.9f) guest px/pt, %.3f backing px/pt\n",
            names[step], mode.width_px, mode.height_px, before, after, px.x, px.y, px.width, px.height, sx, sy, native);
    if (positionError)
        fprintf(stderr, "  content left,top=(%.4f,%.4f) expected=(%.4f,%.4f) pt delta=(%+.4f,%+.4f) backing px\n",
                NSMinX(actual), NSMaxY(actual), NSMinX(expected), NSMaxY(expected),
                (NSMinX(actual) - NSMinX(expected)) * native, (NSMaxY(actual) - NSMaxY(expected)) * native);
    if (contentError) trace_size("content", actual.size, expected.size);
    if (rootError) trace_size("contentView.bounds", root, expected.size);
    if (originError) fprintf(stderr, "  view.frame.origin=(%.4f,%.4f) expected=(0,0) pt\n", NSMinX(frame), NSMinY(frame));
    if (viewError) trace_size("view.frame", frame.size, view);
    if (boundsError) trace_size("view.bounds", bounds.size, view);
    if (backingError)
        fprintf(stderr, "  view backing=%.4fx%.4f expected=%.4fx%.4f backing px\n",
                backing.width, backing.height, expectedBacking.width, expectedBacking.height);
    if (scaleError)
        fprintf(stderr, "  clientScale=(%.9f,%.9f) layer.contentsScale=%.9f expected layer=%.9f guest px/pt\n",
                scale.x, scale.y, layerScale, sx);
    if (resizeError)
        fprintf(stderr, "  EV_RESIZE id=%u expected=1 size=%ux%u guest px scale_x1000=%u expected=%ld\n",
                resize.window_id, resize.width_px, resize.height_px, resize.backing_scale_x1000, lround(sx * 1000));
    if (frameError)
        fprintf(stderr, "  EV_FRAME id=%u flags=%#x expected id=1 flags=%#x frame=(%d,%d %ux%u) guest px\n",
                f.window_id, f.flags, both, f.x, f.y, f.width, f.height);
    return errors;
}

static const GuestFrame ordinary = {1, both, 84, 120, 300, 204};
static const GuestFrame saved = {1, both, 96, 144, 336, 192};
static unsigned display_errors, control_errors, fullscreen_errors, pending_errors;

static BOOL switch_mode(GeometryClient *client, GuestMode mode)
{
    client.display = (struct wsd_hello_reply){0};
    set_display_mode(client, mode.width_px, mode.height_px);
    if (client.display.display_width_px == mode.width_px && client.display.display_height_px == mode.height_px) return YES;
    static unsigned reports;
    if (reports++ < 3)
        fprintf(stderr, "restore EV_DISPLAY=%ux%u expected=%ux%u guest px\n", client.display.display_width_px,
                client.display.display_height_px, mode.width_px, mode.height_px);
    return NO;
}

/* The animation still owns the screen-sized window. It must not become
 * the source or destination of a windowed frame request. */
static BOOL pending_frame_ok(WsdWindow *w, GuestMode mode)
{
    NSRect frame = w.window.frame;
    if (NSEqualRects(frame, test_screen)) return YES;
    static unsigned reports;
    if (reports++ < 3)
        fprintf(stderr, "restore pending mode=%ux%u frame=%s expected=%s pt\n", mode.width_px, mode.height_px,
                NSStringFromRect(frame).UTF8String, NSStringFromRect(test_screen).UTF8String);
    return NO;
}

static void change_mode(GeometryClient *client, GeometryClient *control, GuestMode mode, BOOL pending)
{
    control.resize = (struct wsd_ev_resize){0};
    if (!pending) client.resize = (struct wsd_ev_resize){0};
    if (!switch_mode(client, mode)) ++display_errors;
    control_errors += check_geometry(control, mode, ordinary, CheckControl, 0, 0);
    if (pending) {
        if (!pending_frame_ok(client.windows[@1], mode)) ++pending_errors;
    } else {
        GuestFrame cover = {1, both, 0, 0, mode.width_px, mode.height_px};
        fullscreen_errors += check_geometry(client, mode, cover, CheckFullscreen, 0, 0);
    }
}

static unsigned restore_at(GeometryClient *client, GuestMode mode, GuestFrame first, GuestFrame last, uint32_t style)
{
    WsdWindow *w = client.windows[@1];
    [w setFullscreenMode:YES];
    g_space_window = w;
    [w windowDidEnterFullScreen:[NSNotification notificationWithName:NSWindowDidEnterFullScreenNotification object:w.window]];
    [w setFullscreenMode:NO];
    [w windowWillExitFullScreen:[NSNotification notificationWithName:NSWindowWillExitFullScreenNotification object:w.window]];
    if (style) [w setStyle:style | WSD_STYLE_NOACTIVATE];
    if (first.flags) [w setFramePx:&first];
    unsigned errors = !switch_mode(client, mode);
    if (last.flags) [w setFramePx:&last];
    if (!pending_frame_ok(w, mode)) ++errors;
    client.resize = (struct wsd_ev_resize){0};
    [w windowDidExitFullScreen:[NSNotification notificationWithName:NSWindowDidExitFullScreenNotification object:w.window]];
    return errors;
}

/* Points below use the same top-left origin as the guest. */
static GuestFrame guest_pixels(NSRect points, GuestMode mode)
{
    CGFloat sx = mode.width_px / NSWidth(test_desktop), sy = mode.height_px / NSHeight(test_desktop);
    return (GuestFrame){1, both, lround(NSMinX(points) * sx), lround(NSMinY(points) * sy),
                         lround(NSWidth(points) * sx), lround(NSHeight(points) * sy)};
}

static unsigned check_points(GeometryClient *client, GuestMode mode, NSRect expected, const char *step)
{
    WsdWindow *w = client.windows[@1];
    NSRect actual = [w.window contentRectForFrameRect:w.window.frame];
    actual.origin.y = NSMaxY(test_desktop) - NSMaxY(actual);
    client.frame = (GuestFrame){0};
    [w sendFrame];
    GuestFrame f = client.frame, px = guest_pixels(expected, mode);
    struct wsd_ev_resize r = client.resize;
    if (NSEqualRects(actual, expected) && f.window_id == 1 && f.flags == both &&
        f.x == px.x && f.y == px.y && f.width == px.width && f.height == px.height &&
        r.window_id == 1 && r.width_px == px.width && r.height_px == px.height) return 0;
    fprintf(stderr, "restore %s %ux%u: content=%s expected=%s pt, EV_FRAME=(%d,%d %ux%u) "
                    "EV_RESIZE=%ux%u expected=(%d,%d %ux%u) px\n",
            step, mode.width_px, mode.height_px, NSStringFromRect(actual).UTF8String,
            NSStringFromRect(expected).UTF8String, f.x, f.y, f.width, f.height,
            r.width_px, r.height_px, px.x, px.y, px.width, px.height);
    return 1;
}

static NSRect native_points(GuestFrame px)
{
    return NSMakeRect(px.x / test_backing_scale, px.y / test_backing_scale,
                      px.width / test_backing_scale, px.height / test_backing_scale);
}

/* Prefer 0.5 px/pt: 601 pt reports 301 px and 97 pt reports 49 px.
 * Where the mode floor prevents that, look for the same loss on either
 * axis. The 640x480 floor bounds the search on small desktops. */
static uint32_t reduced_axis(CGFloat points, uint32_t minimum, CGFloat origin, CGFloat length)
{
    uint32_t half = MAX(minimum, (uint32_t)ceil(points / 2));
    for (uint32_t px = half; px < points; ++px) {
        CGFloat scale = px / points;
        if (round(round(length * scale) / scale) != length &&
            round(round(origin * scale) / scale) != origin) return px;
    }
    return half;
}

static unsigned partial_restores(GeometryClient *client, GuestMode native)
{
    WsdWindow *w = client.windows[@1];
    CGFloat width = NSWidth(test_desktop), height = NSHeight(test_desktop);
    NSRect user = NSMakeRect(97, 85, 601, 193);
    GuestMode mode = {reduced_axis(width, 640, NSMinX(user), NSWidth(user)),
                      reduced_axis(height, 480, NSMinY(user), NSHeight(user))};
    CGFloat sx = mode.width_px / width, sy = mode.height_px / height;
    GuestFrame none = {0}, move = {1, moveOnly, 36, 40, 111, 222}, size = {1, sizeOnly, 11, 22, 268, 116};
    unsigned errors = !switch_mode(client, mode);
    NSRect content = user;
    content.origin.y = NSMaxY(test_desktop) - NSMaxY(user);
    [w.window setFrame:[w.window frameRectForContentRect:content] display:NO];
    [w windowDidResize:[NSNotification notificationWithName:NSWindowDidResizeNotification object:w.window]];
    errors += check_points(client, mode, user, "user resize");
    errors += restore_at(client, mode, move, none, 0);
    NSRect moved = user;
    moved.origin = NSMakePoint(round(move.x / sx), NSMaxY(test_desktop) - round(NSMaxY(test_desktop) - move.y / sy));
    errors += check_points(client, mode, moved, "MOVE only");

    [w.window setFrameTopLeftPoint:NSMakePoint(NSMinX(content), NSMaxY(content))];
    [w windowDidMove:[NSNotification notificationWithName:NSWindowDidMoveNotification object:w.window]];
    errors += restore_at(client, mode, none, size, 0);
    NSRect resized = user;
    resized.size = NSMakeSize(round(size.width / sx), round(size.height / sy));
    errors += check_points(client, mode, resized, "SIZE only");

    /* A title bar changes the outer frame, not the saved content rect. */
    const uint32_t styles[] = {WSD_STYLE_TITLED, WSD_STYLE_BORDERLESS};
    for (unsigned i = 0; i < sizeof(styles) / sizeof(styles[0]); ++i) {
        errors += restore_at(client, mode, none, none, styles[i]);
        BOOL titled = (w.window.styleMask & NSWindowStyleMaskTitled) != 0;
        if (titled != (styles[i] == WSD_STYLE_TITLED)) {
            fprintf(stderr, "restore style: title bar unexpectedly %s after exit\n", titled ? "present" : "absent");
            ++errors;
        }
        errors += check_points(client, mode, resized, i ? "remove title bar" : "add title bar");
    }

    /* The user changes both position and size again. The next scale change
     * must carry those pixels, not the previous guest requests. */
    NSRect edited = NSMakeRect(123, 105, 451, 161);
    content = edited;
    content.origin.y = NSMaxY(test_desktop) - NSMaxY(edited);
    [w.window setFrame:[w.window frameRectForContentRect:content] display:NO];
    [w windowDidResize:[NSNotification notificationWithName:NSWindowDidResizeNotification object:w.window]];
    errors += check_points(client, mode, edited, "later user edit");
    errors += restore_at(client, native, none, none, 0);
    errors += check_geometry(client, native, guest_pixels(edited, mode), CheckSaved, 0, 0);
    return errors;
}

static unsigned cycle(GeometryClient *client, GeometryClient *control, GuestMode from, GuestMode to,
                      GuestFrame initial, uint32_t before, uint32_t after)
{
    WsdWindow *w = client.windows[@1];
    [w setFullscreenMode:YES];
    /* Only replace AppKit's asynchronous acquisition of Space ownership.
     * Leave the real saved geometry, exit state and request queue to WSD. */
    g_space_window = w;
    [w windowDidEnterFullScreen:[NSNotification notificationWithName:NSWindowDidEnterFullScreenNotification object:w.window]];
    if (!before && !after) {
        change_mode(client, control, to, NO);
        change_mode(client, control, from, NO);
    }
    [w setFullscreenMode:NO];
    [w windowWillExitFullScreen:[NSNotification notificationWithName:NSWindowWillExitFullScreenNotification object:w.window]];

    /* A small negative x keeps most of the borderless window on the primary
     * display. Deliberately supply different values even for ignored fields. */
    GuestFrame first = {1, before, -36, 96, 384, 216};
    GuestFrame last = {1, after, 132, 108, 408, 252};
    if (before) [w setFramePx:&first];
    change_mode(client, control, to, YES);
    change_mode(client, control, from, YES);
    change_mode(client, control, to, YES);
    if (after) [w setFramePx:&last];
    client.resize = (struct wsd_ev_resize){0};
    [w windowDidExitFullScreen:[NSNotification notificationWithName:NSWindowDidExitFullScreenNotification object:w.window]];

    GuestFrame position = after & moveOnly ? last : before & moveOnly ? first : initial;
    GuestFrame size = after & sizeOnly ? last : before & sizeOnly ? first : initial;
    GuestFrame expected = {1, both, position.x, position.y, size.width, size.height};
    GeometryStep step = before || after ? CheckRequest : CheckSaved;
    unsigned errors = check_geometry(client, to, expected, step, before, after);
    if (step == CheckSaved && !(w.window.styleMask & NSWindowStyleMaskTitled)) {
        fprintf(stderr, "restore saved mode=%ux%u: missing title bar after exit\n", to.width_px, to.height_px);
        ++errors;
    }
    return errors;
}

static void request_size(GeometryClient *client, GuestFrame size)
{
    client.resize = (struct wsd_ev_resize){0};
    client.frame = (GuestFrame){0};
    size.flags = sizeOnly;
    [client.windows[@1] setFramePx:&size];
}

static unsigned size_requests(GeometryClient *client, GuestMode native)
{
    WsdWindow *w = client.windows[@1];
    GuestFrame resized = {1, both, saved.x, saved.y, ordinary.width, ordinary.height};
    [w setFramePx:&saved];
    request_size(client, ordinary);
    unsigned errors = check_geometry(client, native, resized, CheckRequest, 0, sizeOnly);
    NSRect frame = w.window.frame;
    NSSize view = w.view.bounds.size;
    request_size(client, ordinary);
    if (client.resize.window_id || client.frame.window_id || !NSEqualRects(frame, w.window.frame) ||
        !NSEqualSizes(view, w.view.bounds.size)) {
        fprintf(stderr, "restore repeated SIZE: resize=%u correction=%u frame=%s expected=%s\n",
                client.resize.window_id, client.frame.window_id, NSStringFromRect(w.window.frame).UTF8String,
                NSStringFromRect(frame).UTF8String);
        ++errors;
    }

    /* Removing the title bar keeps the client size, but the first SIZE
     * under the new style must publish the geometry again. */
    [w setStyle:WSD_STYLE_BORDERLESS | WSD_STYLE_NOACTIVATE];
    if ((w.window.styleMask & NSWindowStyleMaskTitled) ||
        !NSEqualSizes(view, [w.window contentRectForFrameRect:w.window.frame].size)) {
        fprintf(stderr, "restore restyle: expected borderless window with unchanged client size\n");
        ++errors;
    }
    request_size(client, ordinary);
    errors += check_geometry(client, native, resized, CheckRequest, sizeOnly, sizeOnly);
    [w setFramePx:&ordinary]; /* Same size, different position. */
    errors += check_geometry(client, native, ordinary, CheckRequest, sizeOnly, both);

    if (test_backing_scale == 2) {
        GuestFrame odd = saved;
        ++odd.width;
        for (unsigned i = 0; i < 2; ++i) {
            request_size(client, odd);
            NSSize actual = [w.view convertRectToBacking:w.view.bounds].size;
            struct wsd_ev_resize r = client.resize;
            GuestFrame f = client.frame;
            if (fabs(actual.width - odd.width) != 1 || actual.height != odd.height ||
                (!r.window_id && (!i || !f.window_id)) ||
                (r.window_id && (r.width_px != actual.width || r.height_px != actual.height)) ||
                (f.window_id && (!(f.flags & sizeOnly) || f.width != actual.width || f.height != actual.height))) {
                fprintf(stderr, "restore odd SIZE #%u: backing=%.0fx%.0f resize=%ux%u correction=%ux%u\n",
                        i + 1, actual.width, actual.height, r.width_px, r.height_px, f.width, f.height);
                ++errors;
            }
        }
    }
    return errors;
}

/* Exercise the actual message decoder and the optional reply tail. A
 * legacy client using the same slot on another connection stays untagged. */
static int frame_order(GeometryClient *client, GeometryClient *legacy)
{
    struct { GuestFrame frame; struct fw_frame_order order; } request = { ordinary, {0x100000004ULL} };
    WsdWindow *w = client.windows[@1];
    [client handle:WSD_WINDOW_SET_FRAME data:(const uint8_t *)&request len:sizeof(request)];
    [w sendFrame];
    if (client.frameErrors || client.lastOrder != request.order.serial) return 1;
    [legacy.windows[@1] sendFrame];
    if (legacy.frameErrors || legacy.lastOrder) return 1;
    request.frame.width += 100;
    NSRect before = w.window.frame;
    [client handle:WSD_WINDOW_SET_FRAME data:(const uint8_t *)&request len:sizeof(request)];
    [client handle:WSD_WINDOW_SET_FRAME data:(const uint8_t *)&request len:sizeof(request)-1];
    [client handle:WSD_WINDOW_SET_FRAME data:(const uint8_t *)&request len:sizeof(request.frame)];
    if (client.frameErrors != 3 || !NSEqualRects(before, w.window.frame)) return 1;
    ++request.order.serial;
    [client handle:WSD_WINDOW_SET_FRAME data:(const uint8_t *)&request len:sizeof(request)];
    [w sendFrame];
    if (client.frameErrors != 3 || client.lastOrder != request.order.serial || NSEqualRects(before, w.window.frame)) return 1;
    puts("frame order: independent v1, ordered corrections, malformed and replayed requests passed");
    return 0;
}

static int geometry(void)
{
    @autoreleasepool {
        GuestMode native = setup_restore(), low = stretched_mode(native);
        GuestMode narrow = {low.width_px, native.height_px}, shortMode = {native.width_px, low.height_px};
        GeometryClient *client = new_client(WSD_STYLE_TITLED, saved);
        GeometryClient *control = new_client(WSD_STYLE_BORDERLESS, ordinary);
        WsdWindow *w = client.windows[@1];
        control_errors += check_geometry(control, native, ordinary, CheckControl, 0, 0);
        unsigned saved_errors = check_geometry(client, native, saved, CheckSaved, 0, 0);
        /* Do not reset the window between exits. A saved frame must not grow,
         * including when just one axis changes and the title bar comes back. */
        saved_errors += cycle(client, control, native, low, saved, 0, 0);
        saved_errors += cycle(client, control, low, narrow, saved, 0, 0);
        saved_errors += cycle(client, control, narrow, shortMode, saved, 0, 0);
        saved_errors += cycle(client, control, shortMode, native, saved, 0, 0);
        /* At 3024x1898, HD puts x and width at 75.6 and 264.6 pt. Use
         * the same proportions when HD would not lower the display or
         * would reduce the horizontal scale to one pixel per point or less. */
        GuestMode hd = {1920, 1080};
        if (native.width_px <= hd.width_px || native.height_px <= hd.height_px || NSWidth(test_desktop) >= hd.width_px)
            hd = (GuestMode){MAX(640u, (uint32_t)lround(native.width_px * (1920.0 / 3024))),
                             MAX(480u, (uint32_t)lround(native.height_px * (1080.0 / 1898)))};
        [w setFramePx:&saved];
        for (unsigned pass = 0; pass < 2; ++pass) {
            saved_errors += cycle(client, control, native, hd, saved, 0, 0);
            saved_errors += cycle(client, control, hd, native, saved, 0, 0);
            saved_errors += check_points(client, native, native_points(saved), pass ? "repeat" : "round-trip");
            control_errors += check_points(control, native, native_points(ordinary), "control round-trip");
        }
        if (native.width_px > compact.width_px && native.height_px > compact.height_px) {
            [w setFramePx:&fractional];
            saved_errors += check_geometry(client, native, fractional, CheckReset, 0, 0);
            saved_errors += cycle(client, control, native, compact, fractional, 0, 0);
            saved_errors += cycle(client, control, compact, native, fractional, 0, 0);
        }

        unsigned request_errors = size_requests(client, native);
        const uint32_t requests[] = {0, moveOnly, sizeOnly, both};
        for (size_t i = 0; i < sizeof(requests) / sizeof(requests[0]); ++i)
            for (size_t j = 0; j < sizeof(requests) / sizeof(requests[0]); ++j) {
                if (!i && !j) continue;
                [w setFramePx:&saved];
                request_errors += check_geometry(client, native, saved, CheckReset, requests[i], requests[j]);
                request_errors += cycle(client, control, native, low, saved, requests[i], requests[j]);
                request_errors += cycle(client, control, low, native, saved, requests[i], requests[j]);
            }
        request_errors += partial_restores(client, native);
        request_errors += frame_order(control, client);
        [w destroy];
        [control.windows[@1] destroy];
        printf("restore errors: display=%u control=%u fullscreen=%u pending=%u saved=%u requests=%u\n",
               display_errors, control_errors, fullscreen_errors, pending_errors, saved_errors, request_errors);
        return !!(display_errors || control_errors || fullscreen_errors || pending_errors || saved_errors || request_errors);
    }
}

/* As in fex-redisplay, interpose at the queue, but keep the real layer,
 * command buffer, display link, presentation and completion callbacks. Only
 * one window submits, and we drain each frame before submitting the next. */
@interface DrawableProbe : NSObject
@property(strong) id<MTLCommandQueue> queue;
@property(strong) id<MTLCommandBuffer> command;
@property(weak) CAMetalLayer *ownedLayer;
@property(strong) id<MTLBuffer> readback;
@property NSUInteger width, height, pitch;
@end

@implementation DrawableProbe
- (id<MTLCommandBuffer>)commandBuffer
{
    self.command = [_queue commandBuffer];
    return (id)self;
}
- (id<MTLRenderCommandEncoder>)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)pass
{
    return [_command renderCommandEncoderWithDescriptor:pass];
}
- (void)addCompletedHandler:(MTLCommandBufferHandler)handler { [_command addCompletedHandler:handler]; }
- (void)commit { [_command commit]; }
- (void)presentDrawable:(id<MTLDrawable>)drawable
{
    id<CAMetalDrawable> d = (id)drawable;
    if (!_ownedLayer || d.layer != _ownedLayer || d.texture.pixelFormat != MTLPixelFormatBGRA8Unorm) {
        fprintf(stderr, "drawable: expected the test window's BGRA8 layer\n");
        exit(1);
    }
    id<MTLTexture> t = d.texture;
    _width = t.width;
    _height = t.height;
    _pitch = (_width * 4 + 255) & ~(NSUInteger)255;
    NSUInteger bytes = _pitch * _height;
    if (_readback.length < bytes)
        self.readback = [g_dev newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> blit = [_command blitCommandEncoder];
    if (!_readback || !blit) {
        fprintf(stderr, "drawable: cannot encode readback\n");
        exit(1);
    }
    [blit copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
              sourceSize:MTLSizeMake(_width, _height, 1) toBuffer:_readback destinationOffset:0
     destinationBytesPerRow:_pitch destinationBytesPerImage:bytes];
    [blit endEncoding];
    [_command presentDrawable:drawable];
}
@end

typedef struct {
    const char *name;
    uint32_t before, after;
    GuestFrame expected;
} RestoreCase;

static unsigned run_case(GeometryClient *client, DrawableProbe *probe, GuestMode low, GuestMode native,
                         GuestFrame initial, RestoreCase test, unsigned serial)
{
    WsdWindow *w = client.windows[@1];
    if (w.window.visible || !switch_mode(client, low)) {
        fprintf(stderr, "%s: need an ordered-out window and lowered display\n", test.name);
        exit(1);
    }
    [w setFramePx:&initial];
    unsigned geometry = check_geometry(client, low, initial, CheckDrawableStart, test.before, test.after);
    /* The fields without their flags must not replace a saved or queued axis. */
    GuestFrame first = {1, test.before, 132, 108, 384, 216};
    GuestFrame last = {1, test.after, 156, 96, 408, 252};
    geometry += restore_at(client, native, first, last, 0);

    /* Size the producer from the unsolicited exit event, not our expectation.
     * Do not call sendResize or set the layer's drawableSize to repair it. */
    struct wsd_ev_resize r = client.resize;
    geometry += check_geometry(client, native, test.expected, CheckDrawableExit, test.before, test.after);
    if (g_space_window || w.fullscreen || r.window_id != 1 || !r.width_px || !r.height_px ||
        r.width_px > native.width_px || r.height_px > native.height_px) {
        fprintf(stderr, "%s: no windowed resize, got %ux%u\n", test.name, r.width_px, r.height_px);
        exit(1);
    }
    WsdBuffer *b = [WsdBuffer new];
    b.width = r.width_px; b.height = r.height_px; b.stride = b.width * 4; b.bufferId = serial;
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                     width:b.width height:b.height mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    desc.usage = MTLTextureUsageShaderRead;
    b.texture = [g_dev newTextureWithDescriptor:desc];
    NSMutableData *source = [NSMutableData dataWithLength:(NSUInteger)b.stride * b.height];
    if (!b.texture || !source) {
        fprintf(stderr, "%s: cannot allocate input\n", test.name);
        exit(1);
    }
    /* An asymmetric gradient and one-pixel checker expose flips, stale frames,
     * filtering and channel swaps, including at the four outer edges. */
    uint32_t *pixels = source.mutableBytes;
    for (unsigned y = 0; y < b.height; ++y)
        for (unsigned x = 0; x < b.width; ++x)
            pixels[y * b.width + x] = 0xff000000u | (((x + 37 * serial) & 255) << 16) |
                                      (((y + 53 * serial) & 255) << 8) | (((x ^ y) & 1) ? 0xe1 : 0x1e);
    [b.texture replaceRegion:MTLRegionMake2D(0, 0, b.width, b.height) mipmapLevel:0 withBytes:pixels bytesPerRow:b.stride];
    uint32_t shown = w.nPresented;
    probe.command = nil;
    [w orderInFront:NO];
    struct wsd_present p = {1, b.bufferId, serial, now_ns()};
    [w enqueue:b present:&p];
    uint64_t deadline = now_ns() + 2 * NSEC_PER_SEC;
    while (w.nPresented == shown || w.pendingCommands || w.pendingDrawables) @autoreleasepool {
        if (now_ns() >= deadline || probe.command.status == MTLCommandBufferStatusError) {
            fprintf(stderr, "%s: presentation failed, visible=%d shown=%u status=%lu %s\n", test.name,
                    !!(w.window.occlusionState & NSWindowOcclusionStateVisible), w.nPresented - shown,
                    (unsigned long)probe.command.status, probe.command.error.localizedDescription.UTF8String ?: "");
            exit(1);
        }
        pump(0.01);
    }
    if (probe.command.status != MTLCommandBufferStatusCompleted) {
        fprintf(stderr, "%s: drawable copy did not complete\n", test.name);
        exit(1);
    }
    NSSize backing = [w.view convertRectToBacking:w.view.bounds].size;
    [w hideNow];
    BOOL sizeOK = probe.width == b.width && probe.height == b.height &&
                  probe.width == test.expected.width && probe.height == test.expected.height &&
                  backing.width == probe.width && backing.height == probe.height;
    unsigned bad = 0;
    if (probe.width == b.width && probe.height == b.height) {
        const uint32_t *expected = source.bytes;
        const uint8_t *bytes = probe.readback.contents;
        for (unsigned y = 0; y < b.height; ++y) {
            const uint32_t *row = (const uint32_t *)(bytes + y * probe.pitch);
            for (unsigned x = 0; x < b.width; ++x)
                if (row[x] != expected[y * b.width + x]) ++bad;
        }
    }
    printf("%s: expected=%ux%u resize=%ux%u backing=%.0fx%.0f drawable=%lux%lu shown=%u geometry-errors=%u pixel-errors=%u\n",
           test.name, test.expected.width, test.expected.height, b.width, b.height, backing.width, backing.height,
           (unsigned long)probe.width, (unsigned long)probe.height, w.nPresented - shown, geometry, bad);
    return !sizeOK || geometry || bad;
}

static int drawable(void)
{
    @autoreleasepool {
        GuestMode native = setup_restore();
        DrawableProbe *probe = [DrawableProbe new];
        probe.queue = [g_dev newCommandQueue];
        g_queue = (id)probe;
        if (!probe.queue || test_backing_scale <= 1) {
            fprintf(stderr, "drawable: need Metal and a Retina desktop larger than 640x480\n");
            return 1;
        }
        NSError *error = nil;
        if (!create_pipelines(&error)) { NSLog(@"%@", error); return 1; }
        GuestMode low = stretched_mode(native);
        GeometryClient *client = new_client(WSD_STYLE_BORDERLESS, saved);
        WsdWindow *w = client.windows[@1];
        w.window.ignoresMouseEvents = YES;
        probe.ownedLayer = w.layer;
        w.layer.framebufferOnly = NO; /* allow the test-only pre-present blit */
        const RestoreCase cases[] = {
            {"saved", 0, 0, saved},
            {"move", moveOnly, 0, {1, both, 132, 108, 336, 192}},
            {"size", 0, sizeOnly, {1, both, 96, 144, 408, 252}},
            {"size-move", sizeOnly, moveOnly, {1, both, 156, 96, 384, 216}},
            {"move-size", moveOnly, sizeOnly, {1, both, 132, 108, 408, 252}},
        };
        unsigned failures = 0, serial = 0;
        for (unsigned i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i) @autoreleasepool {
            failures += run_case(client, probe, low, native, saved, cases[i], ++serial);
        }
        if (native.width_px > compact.width_px && native.height_px > compact.height_px) {
            RestoreCase test = {"1440x900-fractional", 0, 0, fractional};
            failures += run_case(client, probe, compact, native, fractional, test, ++serial);
        }
        [w destroy];
        return failures != 0;
    }
}

int main(int argc, char **argv)
{
    if (argc == 1) return geometry();
    if (argc == 2 && !strcmp(argv[1], "--drawable")) return drawable();
    return 2;
}

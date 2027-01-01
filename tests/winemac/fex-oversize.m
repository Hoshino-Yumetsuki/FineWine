/* SPDX-License-Identifier: LGPL-2.1-or-later
 * A temporary guest mode makes the client taller than the screen. Show a
 * transparent, non-activating window so AppKit applies its normal constraints. */
#include "fex-test-window.h"
#include "finewine_display.h"

#define REQUIRE(test) do { if (!(test)) { \
    fprintf(stderr, "oversize:%d: %s\n", __LINE__, #test); \
    return NO; \
} } while (0)
#define REQUEST(type, msg) do { \
    client.handling = YES; \
    [client handle:(type) data:(const uint8_t *)&(msg) len:sizeof(msg)]; \
    client.handling = NO; \
} while (0)

typedef struct wsd_window_frame Frame;
typedef struct wsd_display_mode Mode;
static const uint32_t windowFlags = WSD_STYLE_RESIZABLE | WSD_STYLE_NOACTIVATE | FW_WSD_LAYERED;

@interface OversizeClient : TestClient
@property Frame frame, expected;
@property Mode mode;
@property struct wsd_ev_resize resize;
@property unsigned frames, resizes, nativeResizes;
@property BOOL invalid, handling, gotDisplay;
@end

@implementation OversizeClient
- (NSSize)expectedSize
{
    NSRect desktop = finewine_screen_frame(NSScreen.screens.firstObject);
    CGFloat sx = _mode.width_px / NSWidth(desktop), sy = _mode.height_px / NSHeight(desktop);
    return NSMakeSize(round(_expected.width / sx), round(_expected.height / sy));
}

- (void)checkResize:(NSNotification *)note
{
    NSWindow *window = note.object;
    if (window != self.windows[@1].window) return;
    ++_nativeResizes;
    /* AppKit can reframe in several steps inside SET_STYLE. Outside a
     * request, even a resize repaired by the next SIZE is a failure. */
    if (_handling) return;
    NSSize actual = [window contentRectForFrameRect:window.frame].size, expected = self.expectedSize;
    if (NSEqualSizes(actual, expected)) return;
    fprintf(stderr, "oversize: AppKit resize %s, expected %s pt\n",
            NSStringFromSize(actual).UTF8String, NSStringFromSize(expected).UTF8String);
    _invalid = YES;
}

- (void)checkEvent:(uint32_t)type width:(uint32_t)width height:(uint32_t)height
{
    if (width == _expected.width && height == _expected.height) return;
    fprintf(stderr, "oversize: %s=%ux%u, expected %ux%u px\n",
            type == WSD_EV_FRAME ? "EV_FRAME" : "EV_RESIZE", width, height, _expected.width, _expected.height);
    _invalid = YES;
}

- (void)send:(uint32_t)type payload:(const void *)p len:(uint32_t)n extra:(NSData *)extra
{
    switch (type) {
    case WSD_EV_FRAME:
        if (!p || n != sizeof(_frame)) break;
        _frame = *(const Frame *)p;
        if (_frame.window_id != 1 || _frame.flags != (WSD_FRAME_MOVE | WSD_FRAME_SIZE)) break;
        [self checkEvent:type width:_frame.width height:_frame.height];
        ++_frames;
        return;
    case WSD_EV_RESIZE:
        if (!p || n != sizeof(_resize)) break;
        _resize = *(const struct wsd_ev_resize *)p;
        if (_resize.window_id != 1) break;
        [self checkEvent:type width:_resize.width_px height:_resize.height_px];
        ++_resizes;
        return;
    case WSD_EV_DISPLAY: {
        const struct wsd_hello_reply *d = p;
        if (!d || n != sizeof(*d) || d->display_width_px != _mode.width_px ||
            d->display_height_px != _mode.height_px) break;
        _gotDisplay = YES;
        return;
    }
    case WSD_EV_ERROR: break;
    default: return;
    }
    fprintf(stderr, "oversize: error or malformed event %u (%u bytes)\n", type, n);
    _invalid = YES;
}
@end

static BOOL geometry(OversizeClient *client, BOOL titled)
{
    WsdWindow *w = client.windows[@1];
    NSWindow *window = w.window;
    NSRect frame = window.frame, content = [window contentRectForFrameRect:frame];
    NSRect title = NSMakeRect(NSMinX(frame), NSMaxY(content), NSWidth(frame), NSMaxY(frame) - NSMaxY(content));
    Mode mode = client.mode;
    Frame size = client.expected;
    NSSize expected = client.expectedSize;
    struct wsd_ev_resize resize = client.resize;
    REQUIRE(!client.invalid && window.visible && !window.keyWindow && !w.fullscreen);
    REQUIRE(!window.canBecomeKeyWindow && !window.canBecomeMainWindow && window.alphaValue == 0 &&
            window.ignoresMouseEvents && (window.styleMask & NSWindowStyleMaskResizable));
    REQUIRE(screen_number(window.screen) == screen_number(NSScreen.screens.firstObject));
    REQUIRE(((window.styleMask & NSWindowStyleMaskTitled) != 0) == titled);
    if (titled) REQUIRE(!NSIsEmptyRect(title) && NSContainsRect(window.screen.visibleFrame, title));
    REQUIRE(NSEqualRects(w.view.frame, window.contentView.bounds));
    if (NSEqualSizes(content.size, expected) && NSEqualSizes(window.contentView.bounds.size, expected) &&
        NSEqualSizes(w.view.bounds.size, expected) && resize.window_id == 1 &&
        resize.width_px == size.width && resize.height_px == size.height) return YES;
    fprintf(stderr, "oversize: mode=%ux%u request=%ux%u expected=%s pt content=%s root=%s view=%s EV_RESIZE=%ux%u\n",
            mode.width_px, mode.height_px, size.width, size.height, NSStringFromSize(expected).UTF8String,
            NSStringFromRect(content).UTF8String, NSStringFromSize(window.contentView.bounds.size).UTF8String,
            NSStringFromSize(w.view.bounds.size).UTF8String, resize.width_px, resize.height_px);
    return NO;
}

static BOOL firstUse(OversizeClient *client, BOOL titled)
{
    /* No corrective SET_FRAME between ordering/restyling and these checks. */
    REQUIRE(geometry(client, titled));
    pump(0.025);
    return geometry(client, titled);
}

static BOOL createAndShow(OversizeClient *client, Frame size, BOOL titled)
{
    client.expected = size;
    client.resize = (struct wsd_ev_resize){0};
    struct wsd_window_create create = {1, size.width, size.height,
                                       windowFlags | (titled ? WSD_STYLE_TITLED : WSD_STYLE_BORDERLESS)};
    REQUEST(WSD_WINDOW_CREATE, create);
    NSWindow *window = client.windows[@1].window;
    REQUIRE(window && !window.canBecomeKeyWindow && !window.canBecomeMainWindow && window.alphaValue == 0);
    window.ignoresMouseEvents = YES;
    window.acceptsMouseMovedEvents = NO;
    struct wsd_window_flag show = {1, 2}; /* SWP_NOACTIVATE */
    REQUEST(WSD_WINDOW_SHOW, show);
    return firstUse(client, titled);
}

static BOOL changeMode(OversizeClient *client, Mode mode)
{
    client.mode = mode;
    client.gotDisplay = NO;
    client.resize = (struct wsd_ev_resize){0};
    REQUEST(WSD_SET_DISPLAY_MODE, mode);
    pump(0.025);
    return client.gotDisplay && !client.invalid;
}

static BOOL quiet(OversizeClient *client, Frame size)
{
    /* Allow an initial correction and delayed AppKit notifications. Then
     * keep asking, even if the guest would already have stopped retrying. */
    REQUEST(WSD_WINDOW_SET_FRAME, size);
    pump(0.05);
    client.frames = client.resizes = client.nativeResizes = 0;
    for (unsigned i = 0; i < 8; ++i) {
        REQUEST(WSD_WINDOW_SET_FRAME, size);
        pump(0.01);
    }
    pump(0.05);
    if (!client.frames && !client.resizes && !client.nativeResizes) return YES;
    fprintf(stderr, "oversize: repeated SIZE: EV_FRAME=%u EV_RESIZE=%u AppKit resizes=%u\n",
            client.frames, client.resizes, client.nativeResizes);
    return NO;
}

static BOOL exercise(OversizeClient *client)
{
    NSScreen *screen = NSScreen.screens.firstObject;
    NSRect desktop = finewine_screen_frame(screen), work = NSIntersectionRect(desktop, screen.visibleFrame);
    NSSize pixels = [screen convertRectToBacking:desktop].size;
    CGFloat backing = screen.backingScaleFactor;
    Mode native = {lround(pixels.width), lround(pixels.height)};
    Mode low = {MAX(640u, native.width_px / 2), MAX(480u, native.height_px * 9 / 20)};
    REQUIRE(g_display.display_width_px == native.width_px && g_display.display_height_px == native.height_px);
    REQUIRE(low.width_px <= NSWidth(desktop) && low.height_px <= NSHeight(desktop));

    client.mode = native;
    Frame initial = {1, WSD_FRAME_SIZE, 0, 0, 320, 200};
    REQUIRE(createAndShow(client, initial, YES));
    NSWindow *window = client.windows[@1].window;

    /* Choose even pixels for Retina. At <= 1 guest px/pt every integer
     * pixel size is attainable. Leave room for the title at native scale. */
    CGFloat bar = NSMaxY(window.frame) - NSMaxY([window contentRectForFrameRect:window.frame]);
    CGFloat available = (NSHeight(work) - bar - 16) * backing;
    REQUIRE(available > low.height_px);
    Frame size = {1, WSD_FRAME_SIZE, 0, 0, 2 * floor(NSWidth(work) * low.width_px / NSWidth(desktop) / 4),
                  2 * floor((available + low.height_px) / 4)};
    REQUIRE(size.height > low.height_px);
    Frame place = size;
    place.flags |= WSD_FRAME_MOVE;
    place.x = ceil((NSMinX(work) + 8) * backing);
    place.y = ceil((NSMaxY(desktop) - NSMaxY(work) + bar + 8) * backing);
    client.expected = size;
    REQUEST(WSD_WINDOW_SET_FRAME, place);
    pump(0.025);
    REQUIRE(NSContainsRect(work, window.frame) && geometry(client, YES));

    Mode modes[] = {low, native};
    for (unsigned i = 0; i < 2; ++i) {
        REQUIRE(changeMode(client, modes[i]));
        /* Check the mode change itself, before another SIZE could repair it. */
        REQUIRE(geometry(client, YES));
        if (!i) {
            /* Putting the client at the top would hide its title bar. */
            place.flags = WSD_FRAME_MOVE;
            place.y = 0;
            REQUEST(WSD_WINDOW_SET_FRAME, place);
            pump(0.025);
            REQUIRE(geometry(client, YES));
        }
        REQUIRE(quiet(client, size) && geometry(client, YES));
    }

    /* Silence must not suppress a real native move or resize, or prevent
     * the guest from asking for its previous size again after that resize. */
    NSPoint origin = window.frame.origin;
    client.frame = (Frame){0};
    [window setFrameOrigin:NSMakePoint(origin.x + 16, origin.y)];
    pump(0.025);
    Frame moved = client.frame;
    NSRect content = [window contentRectForFrameRect:window.frame];
    REQUIRE(window.frame.origin.x != origin.x && moved.window_id == 1 && (moved.flags & WSD_FRAME_MOVE) &&
            moved.x == lround(NSMinX(content) * backing));
    Frame smaller = size;
    smaller.height -= lround(16 * backing);
    client.expected = smaller;
    [window setContentSize:NSMakeSize(NSWidth(content), NSHeight(content) - 16)];
    pump(0.025);
    REQUIRE(geometry(client, YES));
    client.expected = size;
    REQUEST(WSD_WINDOW_SET_FRAME, size);
    pump(0.025);
    REQUIRE(geometry(client, YES));

    /* Start oversized rather than scaling an already placed window. */
    struct wsd_window destroy = {1};
    REQUEST(WSD_WINDOW_DESTROY, destroy);
    REQUIRE(changeMode(client, low));
    REQUIRE(createAndShow(client, size, YES));
    REQUEST(WSD_WINDOW_DESTROY, destroy);
    REQUIRE(createAndShow(client, size, NO));
    struct wsd_window_flag style = {1, windowFlags | WSD_STYLE_TITLED};
    REQUEST(WSD_WINDOW_SET_STYLE, style);
    return firstUse(client, YES);
}

int main(void)
{
    @autoreleasepool {
        [NSApplication sharedApplication];
        if (![NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory]) return 1;
        [NSApp finishLaunching];
        g_dev = MTLCreateSystemDefaultDevice();
        if (!g_dev || !NSScreen.screens.firstObject) {
            fprintf(stderr, "oversize: need Metal and a screen\n");
            return 1;
        }
        g_fullscreen_mode = FWMacFullScreenSpace;
        g_display = display_info();
        OversizeClient *client = [OversizeClient new];
        client.windows = [NSMutableDictionary dictionary];
        g_clients = [NSMutableSet setWithObject:client];
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserver:client selector:@selector(checkResize:) name:NSWindowDidResizeNotification object:nil];
        BOOL ok = exercise(client);
        [center removeObserver:client name:NSWindowDidResizeNotification object:nil];
        [client.windows[@1] destroy];
        [client.windows removeObjectForKey:@1];
        [g_clients removeObject:client];
        if (g_mode_owner == client) set_display_mode(nil, 0, 0);
        return !ok || client.invalid;
    }
}

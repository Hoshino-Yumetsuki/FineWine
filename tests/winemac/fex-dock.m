/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Real WSD message dispatch with synthetic exported roots, a memory-only
 * drawing context and a fake Dock. No NSApplication, NSWindow or socket.
 */
#import <Cocoa/Cocoa.h>
#include <assert.h>

@interface DockDouble : NSObject
@property(strong) NSView *contentView;
@property NSUInteger displays;
@end
@implementation DockDouble
- (NSSize)size { return NSMakeSize(128, 128); }
- (void)display { self.displays++; }
@end

@interface IconDouble : NSObject
@property NSUInteger draws;
@end
@implementation IconDouble
- (void)drawInRect:(NSRect)rect fromRect:(NSRect)src operation:(NSCompositingOperation)op fraction:(CGFloat)alpha
{
    assert(NSEqualRects(rect, NSMakeRect(0, 0, 128, 128)) && op == NSCompositingOperationSourceOver && alpha == 1);
    self.draws++;
}
@end

@interface AppDouble : NSObject
@property(strong) DockDouble *dockTile;
@property(strong) NSWindow *keyWindow;
@property(nonatomic, strong) NSImage *applicationIconImage;
@property(nonatomic, readonly) NSUInteger writes;
@end
@implementation AppDouble
- (void)setApplicationIconImage:(NSImage *)icon { _applicationIconImage = icon; ++_writes; }
@end
static AppDouble *app;

#define NSApp ((NSApplication *)(id)app)
#define main wsd_entry_point
#import "wsd.m"
#undef main
#undef NSApp

#undef assert
#define assert(expr) do { if (!(expr)) { fprintf(stderr, "Dock assertion failed at %d: %s\n", __LINE__, #expr); exit(1); } } while (0)

_Static_assert(FW_WSD_CAP_DOCK == 0x20 && FW_WSD_DOCK_PROGRESS == 0x46570060, "Dock wire constants");
_Static_assert(offsetof(struct fw_dock_progress, owner) == 0 && offsetof(struct fw_dock_progress, state) == 4 &&
               offsetof(struct fw_dock_progress, value) == 8, "Dock wire layout");

@interface KeyDouble : NSObject
@end
@implementation KeyDouble
- (BOOL)isKeyWindow { return YES; }
@end
@interface RootDouble : WsdWindow
@end
@implementation RootDouble
- (void)destroy { self.window = nil; }
@end

static WsdClient *connection(void)
{
    WsdClient *c = [WsdClient new];
    c.fd = -1;
    c.windows = [NSMutableDictionary dictionary];
    [g_clients addObject:c];
    return c;
}

static WsdWindow *root(WsdClient *c, uint32_t slot, uint32_t hwnd, uint64_t cookie)
{
    WsdWindow *w = [RootDouble new];
    w.windowId = slot;
    w.client = c;
    w.window = (id)[KeyDouble new];
    c.windows[@(slot)] = w;
    struct fw_surface surface = {cookie, hwnd, slot};
    [c handle:FW_WSD_EXPORT data:(const void *)&surface len:sizeof(surface)];
    assert(w.surface.cookie == cookie);
    return w;
}

static void destroy(WsdWindow *w)
{
    struct wsd_window msg = {w.windowId};
    [w.client handle:WSD_WINDOW_DESTROY data:(const void *)&msg len:sizeof(msg)];
    assert(!w.window && !w.client.windows[@(w.windowId)]);
}

static void progress(WsdClient *c, uint32_t owner, uint32_t state, uint32_t value)
{
    struct fw_dock_progress msg = {owner, state, value};
    uint8_t bytes[sizeof(msg) + 1];
    memcpy(bytes + 1, &msg, sizeof(msg)); /* framed packets need not be aligned */
    [c handle:FW_WSD_DOCK_PROGRESS data:bytes + 1 len:sizeof(msg)];
}

static void expect(WsdWindow *w, uint32_t flag, uint32_t value)
{
    NSView *view = app.dockTile.contentView;
    assert(fw_dock_entries.lastObject.window == w);
    if (!w) { assert(!view && !fw_dock_entries.count); return; }
    assert([view isKindOfClass:FWDockTileView.class]);
    assert([[view valueForKey:@"state"] unsignedIntValue] == flag);
    assert([[view valueForKey:@"value"] doubleValue] == value / 10000.0);
    assert([[view valueForKey:@"timer"] isValid] == (flag == 1));
}

/* The icon double records the draw without setting pixels, so the width of
 * the opaque fill can be measured separately from the translucent track. */
static unsigned paint(IconDouble *icon)
{
    uint8_t pixels[128 * 128 * 4] = {0};
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef bitmap = CGBitmapContextCreate(pixels, 128, 128, 8, 128 * 4, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    assert(bitmap);
    NSUInteger before = icon.draws;
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:bitmap flipped:NO];
    NSView *view = app.dockTile.contentView;
    [view drawRect:view.bounds];
    [NSGraphicsContext restoreGraphicsState];
    CGContextRelease(bitmap);
    CGColorSpaceRelease(space);
    assert(icon.draws == before + 1);
    unsigned filled = 0;
    for (size_t i = 3; i < sizeof(pixels); i += 4) if (pixels[i] > 245) ++filled;
    assert(filled > 0);
    return filled;
}

static const uint32_t a = 0xabc10042, b = 0x20042; /* same low word */

static void invalid_messages(WsdClient *client, WsdWindow *first, WsdClient *other)
{
    NSUInteger before = app.dockTile.displays;
    struct fw_dock_progress msg = {a, 0, 0};
    [client handle:FW_WSD_DOCK_PROGRESS data:NULL len:sizeof(msg)];
    [client handle:FW_WSD_DOCK_PROGRESS data:(const void *)&msg len:sizeof(msg)-1];
    [client handle:FW_WSD_DOCK_PROGRESS data:(const void *)&msg len:sizeof(msg)+1];
    for (unsigned state = 3; state < 32; ++state) if (state != 4 && state != 8) progress(client, a, state, 0);
    progress(client, a, UINT32_MAX, 0);
    progress(client, a, 0, 10001);
    progress(client, a, 2, UINT32_MAX);
    progress(client, 0, 2, 5);
    progress(client, first.windowId, 2, 5);
    progress(client, a & 0xffff, 2, 5);
    progress(other, a, 0, 0);
    progress(other, a, 4, 10000);
    WsdWindow *duplicate = root(client, 3, a, 0x1234);
    progress(client, a, 0, 0);
    destroy(duplicate);
    struct fw_surface saved = first.surface;
    first.surface = (struct fw_surface){0, a, 1};
    progress(client, a, 0, 0);
    first.surface = (struct fw_surface){saved.cookie, a, 2};
    progress(client, a, 0, 0);
    first.surface = saved;
    first.client = other;
    progress(client, a, 0, 0);
    first.client = client;
    first.isOverlay = YES;
    progress(client, a, 4, 500);
    first.isOverlay = NO;
    client.dead = YES;
    progress(client, a, 8, 500);
    client.dead = NO;
    assert(app.dockTile.displays == before && fw_dock_entries.count == 1);
    expect(first, 2, 2500);
}

#ifdef FINEWINE_SHELL_H
/* No real Dock or application. Verify the actual descriptor parser and
 * independent per-owner badge/progress arbitration on the Dock double. */
static void badge(WsdWindow *root, BOOL clear, BOOL stale)
{
    struct fw_surface target = root.surface;
    struct fw_badge packet = {target.cookie + stale, target.root, target.slot, 0, 0};
    WsdClient *c = root.client;
    int fd = -1;
    if (!clear) {
        char path[] = "badge.XXXXXX";
        fd = mkstemp(path);
        assert(fd >= 0 && !unlink(path));
        uint32_t px = 0xff102030;
        assert(write(fd, &px, sizeof(px)) == sizeof(px));
        packet.width = packet.height = 1;
        if (!c.fdQueue) c.fdQueue = [NSMutableArray array];
        [c.fdQueue addObject:@(fd)];
    }
    [c handle:clear ? FW_WSD_BADGE_CLEAR : FW_WSD_BADGE data:(void *)&packet len:sizeof(packet)];
    if (!clear) assert(!c.fdQueue.count && fcntl(fd, F_GETFD) == -1 && errno == EBADF);
}

static void badges(WsdWindow *one, WsdWindow *two)
{
    setenv("FINEWINE_MAC_SHELL", "0", 1);
    badge(one, NO, NO);
    progress(one.client, one.surface.root, 2, 1);
    assert(!fw_badges.count && !fw_dock_entries.count && !app.dockTile.contentView);
    unsetenv("FINEWINE_MAC_SHELL");
    badge(one, NO, YES);
    assert(!fw_badges.count);
    badge(one, NO, NO);
    assert(fw_badges.lastObject.window == one && [app.dockTile.contentView valueForKey:@"overlay"]);
    badge(two, NO, NO);
    assert(fw_badges.lastObject.window == two);
    progress(one.client, one.surface.root, 2, 1);
    assert(fw_badges.lastObject.window == two && fw_dock_entries.lastObject.window == one);
    badge(two, YES, YES);
    assert(fw_badges.lastObject.window == two);
    badge(two, YES, NO);
    assert(fw_badges.lastObject.window == one);
    progress(one.client, one.surface.root, 0, 0);
    assert(!fw_dock_entries.count && fw_badges.lastObject.window == one && app.dockTile.contentView);
    badge(one, YES, NO);
    assert(!fw_badges.count && !app.dockTile.contentView);
}
#endif

int main(void)
{
    @autoreleasepool {
        assert(!NSApp);
        app = [AppDouble new];
        app.dockTile = [DockDouble new];
        g_clients = [NSMutableSet set];
        WsdClient *one = connection(), *two = connection();
        WsdWindow *first = root(one, 1, a, 0x123400000008ULL);
        WsdWindow *second = root(one, 2, b, 0x123400000009ULL);
        IconDouble *red = [IconDouble new], *blue = [IconDouble new];
        one.programIcon = (id)red;
        two.programIcon = (id)blue;
        [one updateAppIcon];
        assert(app.writes == 1 && !app.dockTile.displays);
        progress(one, a, 0, 0); /* an initial reset is not a receipt */
        progress(one, a, 3, 10);
        progress(one, b, 2, 10001);
        progress(one, 0x42, 2, 2500);
        assert(!one.dockProgressLogged && !app.dockTile.displays);
        progress(one, a, 2, 2500);
        assert(one.dockProgressLogged);
        expect(first, 2, 2500);
        unsigned quarter = paint(red);
        invalid_messages(one, first, two);
        assert(!two.dockProgressLogged);
        for (int i = 0; i < 1000; ++i) progress(one, a, 2, 2500);
        [one updateAppIcon];
        assert(app.writes == 1 && app.dockTile.displays == 1);
#ifdef FINEWINE_SHELL_H
        progress(one, a, 0, 0);
        badges(first, second);
        progress(one, a, 2, 2500);
#endif
        progress(one, b, 4, 10000);
        expect(second, 4, 10000);
        assert(paint(red) > quarter * 3);
        progress(one, a, 8, 0);
        expect(first, 8, 0);
        assert(paint(red) < quarter);
        progress(one, b, 4, 10000); /* unchanged amount still selects the latest root */
        expect(second, 4, 10000);
        progress(one, a, 0, 0);
        expect(second, 4, 10000);
        progress(one, a, 1, 0);
        NSTimer *timer = [app.dockTile.contentView valueForKey:@"timer"];
        expect(first, 1, 0);
        NSUInteger displays = app.dockTile.displays;
        [timer fire];
        assert(app.dockTile.displays == displays + 1 && paint(red) > 0);
        progress(one, a, 0, 0);
        assert(!timer.valid);
        expect(second, 4, 10000);

        /* Equal HWND and slot on another connection never merge the records. */
        WsdWindow *other = root(two, 2, b, 0x567800000009ULL);
        progress(two, b, 8, 8000);
        assert(two.dockProgressLogged);
        expect(other, 8, 8000);
        assert(fw_dock_entries.count == 2 && app.writes == 1);
        displays = app.dockTile.displays;
        [two updateAppIcon];
        [two updateAppIcon];
        assert(app.writes == 2 && app.dockTile.displays == displays + 1 && paint(blue) > 0);
        destroy(other);
        expect(second, 4, 10000);
        assert(app.applicationIconImage == (id)blue);
        WsdWindow *reuse = root(two, 2, b, 0xff8800000009ULL);
        progress(two, b, 1, 4000);
        expect(reuse, 1, 4000);
        timer = [app.dockTile.contentView valueForKey:@"timer"];
        root(two, 1, a, 0x701);
        progress(two, a, 1, 4000);
        displays = app.dockTile.displays;
        [two close];
        assert(!timer.valid && app.dockTile.displays == displays + 1 && fw_dock_entries.count == 1);
        progress(two, b, 0, 0);
        expect(second, 4, 10000);
        [one updateAppIcon];
        assert(app.writes == 3 && app.applicationIconImage == (id)red);

        /* A retained object with a changed generation cannot win fallback. */
        progress(one, a, 2, 1);
        struct fw_surface stale = second.surface;
        stale.cookie ^= 1ULL << 47;
        second.surface = stale;
        destroy(first);
        expect(nil, 0, 0);
        progress(one, b, 1, 0);
        timer = [app.dockTile.contentView valueForKey:@"timer"];
        progress(one, b, 0, 0);
        expect(nil, 0, 0);
        assert(!timer.valid && app.writes == 3 && app.applicationIconImage == (id)red);
        progress(one, b, 1, 5000);
        timer = [app.dockTile.contentView valueForKey:@"timer"];
        [one close];
        [one close];
        expect(nil, 0, 0);
        assert(!timer.valid && app.writes == 3);

        WsdClient *last = connection();
        root(last, 1, a, 0x777);
        NSView *foreign = (id)[NSObject new];
        app.dockTile.contentView = foreign;
        displays = app.dockTile.displays;
        assert(!last.dockProgressLogged);
        progress(last, a, 2, 0);
        assert(last.dockProgressLogged);
        [last close];
        assert(!fw_dock_entries.count && app.dockTile.contentView == foreign && app.dockTile.displays == displays);
        assert(!g_clients.count && !NSApp);
        puts("PASS: WSD Dock validation, arbitration, cleanup, animation, 0108 drawing and icon identity");
    }
    return 0;
}

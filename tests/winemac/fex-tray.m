/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Exercise the real WsdClient stream reader, message switch, reply writer,
 * 0017 target/action and image conversion. The menu bar, app, screen and
 * mouse are fixtures. No NSApplication, NSWindow, real events or UI.
 */
#import <Cocoa/Cocoa.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "fex-tray:%d: %s\n", __LINE__, #x); exit(1); } } while (0)

@interface TrayButton : NSObject
@property(weak) id target;
@property SEL action;
@property(strong) NSImage *image;
@property(copy) NSString *toolTip;
@property NSEventMask mask;
@end
@implementation TrayButton
- (NSInteger)sendActionOn:(NSEventMask)mask { self.mask = mask; return 0; }
@end

@interface TrayStatus : NSObject
@property(strong) TrayButton *button;
@property(getter=isVisible) BOOL visible;
@end
@implementation TrayStatus
@end

@interface TrayBar : NSObject
@property(strong) NSMutableSet<TrayStatus *> *items;
@property BOOL noButton;
@property unsigned adds, removes;
@end
static TrayBar *trayBar;
@implementation TrayBar
+ (instancetype)systemStatusBar { return trayBar; }
- (NSStatusItem *)statusItemWithLength:(CGFloat)length
{
    CHECK(length == NSSquareStatusItemLength && NSThread.isMainThread);
    TrayStatus *item = [TrayStatus new];
    if (!self.noButton) item.button = [TrayButton new];
    item.visible = YES;
    [self.items addObject:item];
    self.adds++;
    return (id)item;
}
- (void)removeStatusItem:(NSStatusItem *)item
{
    TrayStatus *status = (id)item;
    CHECK([self.items containsObject:status] && !status.button.target);
    [self.items removeObject:status];
    self.removes++;
}
@end

@interface TrayScreen : NSObject
@end
@implementation TrayScreen
- (NSRect)frame { return NSMakeRect(100, -50, 1000, 800); }
- (NSRect)visibleFrame { return NSMakeRect(100, -50, 1000, 768); }
- (CGFloat)backingScaleFactor { return 2; }
- (NSInteger)maximumFramesPerSecond { return 60; }
- (NSEdgeInsets)safeAreaInsets { return NSEdgeInsetsMake(19, 0, 0, 0); }
@end
static TrayScreen *screen;
@interface NSScreen (TrayFixture)
+ (NSArray<NSScreen *> *)fwTrayScreens;
+ (NSScreen *)fwTrayMainScreen;
@end
@implementation NSScreen (TrayFixture)
+ (NSArray<NSScreen *> *)fwTrayScreens { return @[(id)screen]; }
+ (NSScreen *)fwTrayMainScreen { return (id)screen; }
@end
@interface NSEvent (TrayFixture)
+ (NSPoint)fwTrayMouseLocation;
@end
@implementation NSEvent (TrayFixture)
+ (NSPoint)fwTrayMouseLocation { return NSMakePoint(200.25, 649.75); }
@end
@interface TrayWindow : NSObject
@end
@implementation TrayWindow
- (NSPoint)convertPointToScreen:(NSPoint)pt { return NSMakePoint(80 + pt.x, 700 + pt.y); }
@end
@interface TrayEvent : NSObject
@property NSEventType type;
@property NSInteger buttonNumber, clickCount;
@property(strong) TrayWindow *window;
@property NSPoint locationInWindow;
@end
@implementation TrayEvent
@end
@interface TrayApp : NSObject
@property(strong) TrayEvent *currentEvent;
@end
@implementation TrayApp
@end
static TrayApp *app;

/* Redirect only the dependencies of the actual WSD translation unit. */
#define NSApp ((NSApplication *)(id)app)
#define NSStatusBar TrayBar
#define screens fwTrayScreens
#define mainScreen fwTrayMainScreen
#define mouseLocation fwTrayMouseLocation
#define main wsd_entry_point
#import "wsd.m"
#undef main
#undef mouseLocation
#undef mainScreen
#undef screens
#undef NSStatusBar
#undef NSApp

_Static_assert(FW_WSD_CAP_TRAY == 0x40 && FW_WSD_TRAY_UPDATE == 0x46570070 && FW_WSD_TRAY_IMAGE == 0x46570071 &&
               FW_WSD_TRAY_REMOVE == 0x46570072 && FW_WSD_TRAY_RECEIPT == 0x46570073 && FW_WSD_TRAY_BUTTON == 0x46570074,
               "tray message ids");
_Static_assert(FW_TRAY_LIMIT == 32 && FW_TRAY_ADD == 1 && FW_TRAY_HIDDEN == 2 && FW_TRAY_TIP == 4 && FW_TRAY_CLEAR == 8,
               "tray limits and flags");
_Static_assert(offsetof(struct fw_tray_update, tip) == 24 && offsetof(struct fw_tray_button, x) == 8 &&
               offsetof(struct fw_tray_button, reserved) == 28, "tray field layout");

static const uint64_t token = 0x100000007ull;
static NSString *const tip = @"FW_TRAY_PRIVATE 中🍷";

/* Only the peer end belongs to the harness. No dispatch or send overrides. */
@interface TrayClient : WsdClient
@property int peer;
@end
@implementation TrayClient
- (instancetype)init
{
    if ((self = [super init])) {
        int pair[2], on = 1;
        CHECK(!socketpair(AF_UNIX, SOCK_STREAM, 0, pair));
        self.fd = pair[0];
        self.peer = pair[1];
        CHECK(!setsockopt(self.fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on)));
        CHECK(!fcntl(self.peer, F_SETFL, O_NONBLOCK));
        self.fdQueue = [NSMutableArray array];
        self.inbuf = [NSMutableData data];
        self.outbuf = [NSMutableData data];
        [g_clients addObject:self];
    }
    return self;
}
- (void)silence
{
    char byte;
    CHECK(read(self.peer, &byte, 1) == -1 && errno == EAGAIN);
}
- (void)reply:(uint32_t)type bytes:(void *)bytes length:(size_t)size
{
    struct wsd_hdr h;
    CHECK(read(self.peer, &h, sizeof(h)) == sizeof(h));
    CHECK(h.type == type && h.len == size);
    CHECK(read(self.peer, bytes, size) == size);
}
- (void)receipt:(uint64_t)identifier accepted:(BOOL)accepted
{
    struct fw_tray_receipt r;
    [self reply:FW_WSD_TRAY_RECEIPT bytes:&r length:sizeof(r)];
    CHECK(r.token == identifier && r.accepted == (uint64_t)accepted);
    [self silence];
}
- (void)done
{
    [self close]; [self close];
    CHECK(self.dead && !self.trayItems.count && !self.fdQueue.count && ![g_clients containsObject:self]);
    CHECK(!close(self.peer));
}
@end

static NSData *frame(uint32_t type, const void *data, uint32_t size)
{
    struct wsd_hdr h = {type, size};
    NSMutableData *packet = [NSMutableData dataWithBytes:&h length:sizeof(h)];
    [packet appendBytes:data length:size];
    return packet;
}
static void deliver(TrayClient *c, const void *data, size_t size)
{
    CHECK(write(c.peer, data, size) == size);
    [c readable];
}
static void message(TrayClient *c, uint32_t type, const void *data, uint32_t size)
{
    NSData *packet = frame(type, data, size);
    deliver(c, packet.bytes, packet.length);
    CHECK(!c.inbuf.length && !fw_menu_dispatch_depth);
}
static void hello(TrayClient *c, BOOL extended)
{
    struct { struct wsd_hello h; uint32_t query; } query = {{WSD_PROTOCOL_VERSION, 123}, FW_WSD_CAP_QUERY};
    struct { struct wsd_hello_reply h; uint32_t caps; } reply = {0};
    message(c, WSD_HELLO, &query, sizeof(query.h) + (extended ? 4 : 0));
    [c reply:WSD_EV_HELLO bytes:&reply length:sizeof(reply.h) + (extended ? 4 : 0)];
    CHECK(reply.h.display_width_px == 2000 && reply.h.display_height_px == 1600);
    CHECK(!!(reply.caps & FW_WSD_CAP_TRAY) == extended && !!(reply.caps & FW_WSD_CAP_DOCK) == extended);
    [c silence];
}
static struct fw_tray_update update(uint64_t identifier, uint32_t flags, NSString *text)
{
    struct fw_tray_update u = {.token = identifier, .flags = flags};
    if (text) {
        CHECK(text.length <= 128);
        u.flags |= FW_TRAY_TIP;
        u.tip_len = (uint32_t)text.length;
        [text getCharacters:u.tip range:NSMakeRange(0, u.tip_len)];
    }
    return u;
}
static void modify(TrayClient *c, struct fw_tray_update u)
{
    message(c, FW_WSD_TRAY_UPDATE, &u, sizeof(u));
    if (!(u.flags & FW_TRAY_ADD)) [c silence];
}
static void removeItem(TrayClient *c, uint64_t identifier)
{
    message(c, FW_WSD_TRAY_REMOVE, &identifier, sizeof(identifier));
    [c silence];
}

/* Pass a real descriptor over the private socket. Stop midway through the
 * header so the test can verify the FIFO entry and the received fd's close. */
static int firstFragment(TrayClient *c, const void *bytes, int fd)
{
    unsigned char control[CMSG_SPACE(sizeof(int))] = {0};
    struct iovec iov = {(void *)bytes, 3};
    struct msghdr msg = {.msg_iov = &iov, .msg_iovlen = 1, .msg_control = control, .msg_controllen = sizeof(control)};
    struct cmsghdr *right = CMSG_FIRSTHDR(&msg);
    right->cmsg_level = SOL_SOCKET;
    right->cmsg_type = SCM_RIGHTS;
    right->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(right), &fd, sizeof(fd));
    CHECK(sendmsg(c.peer, &msg, 0) == 3);
    [c readable]; [c silence];
    CHECK(c.inbuf.length == 3 && c.fdQueue.count == 1);
    int copy = c.fdQueue.firstObject.intValue;
    CHECK(copy >= 0 && copy != fd && fcntl(copy, F_GETFD) >= 0);
    CHECK(!close(fd));
    return copy;
}
static void imagePacket(TrayClient *c, const void *payload, uint32_t size, int fd)
{
    NSData *packet = frame(FW_WSD_TRAY_IMAGE, payload, size);
    const uint8_t *bytes = packet.bytes;
    int received = firstFragment(c, bytes, fd);
    size_t split = MIN(13, packet.length - 1);
    deliver(c, bytes + 3, split - 3);
    CHECK(c.fdQueue.count == 1 && c.inbuf.length == split);
    [c silence];
    deliver(c, bytes + split, packet.length - split);
    CHECK(!c.fdQueue.count && !c.inbuf.length && !c.dead);
    CHECK(fcntl(received, F_GETFD) == -1 && errno == EBADF);
}
static int pixels(size_t size)
{
    char name[] = "tray-XXXXXX";
    int fd = mkstemp(name);
    CHECK(fd >= 0 && !unlink(name));
    CHECK(!ftruncate(fd, (off_t)size));
    /* Top-left red, top-right translucent green, bottom-left blue. */
    const uint8_t bgra[] = {0,0,255,255, 0,200,0,128, 255,0,0,255, 0,0,0,0};
    if (size >= sizeof(bgra)) CHECK(write(fd, bgra, sizeof(bgra)) == sizeof(bgra));
    CHECK(lseek(fd, 0, SEEK_END) == (off_t)size); /* host must pread at zero */
    return fd;
}
static void image(TrayClient *c, struct fw_tray_update u, unsigned width, unsigned height)
{
    u.width = width; u.height = height;
    imagePacket(c, &u, sizeof(u), pixels((size_t)width * height * 4));
    if (!(u.flags & FW_TRAY_ADD)) [c silence];
}
static void inspectPixels(NSImage *image)
{
    CHECK(NSEqualSizes(image.size, NSMakeSize(2, 2)) && image.representations.count == 1);
    NSImageRep *rep = image.representations.firstObject;
    CHECK(rep);
    uint8_t rgba[16] = {0};
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(rgba, 2, 2, 8, 8, srgb, kCGBitmapByteOrder32Big | kCGImageAlphaPremultipliedLast);
    CHECK(ctx);
    NSGraphicsContext *graphics = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:NO];
    NSRect rect = NSMakeRect(0, 0, 2, 2);
    CGImageRef cg = [rep CGImageForProposedRect:&rect context:graphics hints:nil];
    CHECK(cg && CGImageGetWidth(cg) == 2 && CGImageGetHeight(cg) == 2);
    CGContextDrawImage(ctx, rect, cg);
    CGContextRelease(ctx);
    CGColorSpaceRelease(srgb);
    CHECK(rgba[0] == 255 && !rgba[1] && !rgba[2] && rgba[3] == 255);
    CHECK(!rgba[4] && abs(rgba[5] - 100) <= 1 && !rgba[6] && rgba[7] == 128);
    CHECK(!rgba[8] && !rgba[9] && rgba[10] == 255 && rgba[11] == 255 && !rgba[15]);
}

/* Invoke the installed selector, not the helper that writes the event. */
static void click(id target, TrayButton *button, NSEventType type, NSInteger number, NSInteger clicks, BOOL local)
{
    CHECK(target && button.action == @selector(statusButtonEvent:) && !app.currentEvent);
    TrayEvent *e = [TrayEvent new];
    e.type = type; e.buttonNumber = number; e.clickCount = clicks;
    e.locationInWindow = NSMakePoint(3.75, 53.25);
    if (local) e.window = [TrayWindow new];
    if (type != NSEventTypeApplicationDefined) app.currentEvent = e;
    IMP action = [target methodForSelector:button.action];
    ((void (*)(id, SEL, id))action)(target, button.action, button);
    app.currentEvent = nil;
}
static void expectButton(TrayClient *c, uint64_t identifier, unsigned button, BOOL down, unsigned clicks, int x, int y)
{
    struct fw_tray_button ev;
    [c reply:FW_WSD_TRAY_BUTTON bytes:&ev length:sizeof(ev)];
    CHECK(ev.token == identifier && ev.button == button && ev.down == down && ev.clicks == clicks);
    CHECK(ev.x == x && ev.y == y && !ev.reserved);
    [c silence];
}
static void buttons(TrayClient *c, TrayButton *b)
{
    const NSEventType types[][2] = {{NSEventTypeLeftMouseDown, NSEventTypeLeftMouseUp},
                                    {NSEventTypeRightMouseDown, NSEventTypeRightMouseUp},
                                    {NSEventTypeOtherMouseDown, NSEventTypeOtherMouseUp}};
    CHECK(b.mask == (NSEventMaskLeftMouseDown | NSEventMaskLeftMouseUp | NSEventMaskRightMouseDown |
                     NSEventMaskRightMouseUp | NSEventMaskOtherMouseDown | NSEventMaskOtherMouseUp));
    for (unsigned i = 0; i < 3; i++) {
        click(b.target, b, types[i][0], i, i + 1, YES);
        expectButton(c, token, i, YES, i + 1, -33, -7);
        click(b.target, b, types[i][1], i, 0, NO);
        expectButton(c, token, i, NO, 1, 201, 201);
    }
    /* Lowered asymmetric desktop mode, then camera-safe Space coordinates. */
    g_mode_width_px = 1500; g_mode_height_px = 800;
    click(b.target, b, NSEventTypeRightMouseDown, 1, 2, YES);
    expectButton(c, token, 1, YES, 2, -24, -3);
    g_mode_width_px = g_mode_height_px = 0;
    g_fullscreen_mode = FWMacFullScreenSpace;
    click(b.target, b, NSEventTypeLeftMouseUp, 0, 1, YES);
    expectButton(c, token, 0, NO, 1, -33, -47);
    g_fullscreen_mode = FWMacFullScreenBorderless;
    for (NSNumber *ignored in @[@(NSEventTypeApplicationDefined), @(NSEventTypeMouseMoved), @(NSEventTypeKeyDown),
                                @(NSEventTypeScrollWheel), @(NSEventTypeLeftMouseDragged)])
        click(b.target, b, ignored.unsignedIntegerValue, 0, 1, YES);
    click(b.target, b, NSEventTypeOtherMouseDown, -1, 1, YES);
    click(b.target, b, NSEventTypeOtherMouseUp, 3, 1, YES);
    [c silence];
}

static void lifecycle(void)
{
    TrayClient *a = [TrayClient new], *b = [TrayClient new];
    hello(a, YES); hello(b, NO); hello(b, YES);
    modify(a, update(token, FW_TRAY_ADD, tip));
    [a receipt:token accepted:YES];
    FWTrayItem *original = a.trayItems[@(token)];
    TrayStatus *s = (id)original.status;
    TrayButton *button = s.button;
    CHECK(original.client == a && original.token == token && button.target == original);
    CHECK(!s.visible && !button.image && [button.toolTip isEqual:tip] && trayBar.items.count == 1);
    click(original, button, NSEventTypeLeftMouseDown, 0, 1, YES); [a silence];
    image(a, update(token, 0, nil), 2, 2);
    CHECK(s.visible && [button.toolTip isEqual:tip]);
    NSImage *first = button.image;
    inspectPixels(first);
    image(b, update(token, FW_TRAY_ADD | FW_TRAY_HIDDEN, @"B"), 48, 24);
    [b receipt:token accepted:YES];
    FWTrayItem *other = b.trayItems[@(token)];
    TrayStatus *t = (id)other.status;
    CHECK(other != original && other.client == b && t != s && !t.visible && trayBar.items.count == 2);
    CHECK(NSEqualSizes(t.button.image.size, NSMakeSize(18, 9)));
    modify(b, update(token, 0, nil));
    CHECK(t.visible && [t.button.toolTip isEqual:@"B"]);
    buttons(a, button); [b silence];
    click(t.button.target, t.button, NSEventTypeRightMouseUp, 1, 2, YES);
    expectButton(b, token, 1, NO, 2, -33, -7); [a silence];
    NSString *longTip = [@"" stringByPaddingToLength:128 withString:@"界" startingAtIndex:0];
    modify(a, update(token, FW_TRAY_HIDDEN, longTip));
    CHECK(!s.visible && button.image == first && [button.toolTip isEqual:longTip]);
    click(original, button, NSEventTypeLeftMouseUp, 0, 1, YES); [a silence];
    modify(a, update(token, 0, @""));
    CHECK(s.visible && !button.toolTip && button.image == first);
    modify(a, update(token, FW_TRAY_CLEAR, tip));
    CHECK(!s.visible && !button.image && [button.toolTip isEqual:tip]);
    image(a, update(token, 0, nil), 128, 256);
    CHECK(s.visible && NSEqualSizes(button.image.size, NSMakeSize(9, 18)) && [button.toolTip isEqual:tip]);
    CHECK(a.trayItems[@(token)] == original && original.status == (id)s && [t.button.toolTip isEqual:@"B"]);
    for (unsigned i = 0; i < 100; ++i) modify(a, update(token, 0, nil));
    CHECK(trayBar.items.count == 2 && trayBar.adds == 2);
    /* The low 32 bits alone must not alias a live 64-bit token. */
    uint64_t low = (uint32_t)token;
    image(a, update(low, FW_TRAY_ADD, @"low"), 2, 2); [a receipt:low accepted:YES];
    TrayButton *peer = (id)a.trayItems[@(low)].status.button;
    CHECK(peer != button && a.trayItems.count == 2 && [button.toolTip isEqual:tip]);
    click(peer.target, peer, NSEventTypeOtherMouseUp, 2, 1, YES);
    expectButton(a, low, 2, NO, 1, -33, -7);
    removeItem(a, low);
    CHECK(!peer.target && button.target == original && s.visible);
    removeItem(a, token); removeItem(a, token);
    CHECK(!button.target && !original.status && !a.trayItems.count && b.trayItems.count == 1 && t.visible);
    image(a, update(token, FW_TRAY_ADD, nil), 2, 2); [a receipt:token accepted:YES];
    CHECK(a.trayItems[@(token)] != original && a.trayItems[@(token)].status.visible);
    click(original, button, NSEventTypeLeftMouseDown, 0, 1, YES); [a silence];
    CHECK(!shutdown(a.peer, SHUT_WR)); [a readable];
    CHECK(a.dead && !a.trayItems.count && trayBar.items.count == 1 && [trayBar.items containsObject:t]);
    [a done];
    click(other, t.button, NSEventTypeLeftMouseDown, 0, 1, NO);
    expectButton(b, token, 0, YES, 1, 201, 201);
    [b done];
    CHECK(!other.status && !t.button.target && !trayBar.items.count);
    inspectPixels(first); /* independent of descriptor, status lifetime and later updates */
}

static void malformed(void)
{
    TrayClient *c = [TrayClient new];
    struct fw_tray_update good = update(token, FW_TRAY_ADD, tip);
    good.width = good.height = 2;
    for (unsigned i = 0; i < 9; ++i) {
        struct fw_tray_update bad = good;
        size_t size = 16;
        switch (i) {
        case 0: bad.token = 0; break;
        case 1: bad.width = 0; break;
        case 2: bad.height = 257; size = 2 * 257 * 4; break;
        case 3: bad.width = UINT32_MAX; break;
        case 4: bad.flags |= FW_TRAY_CLEAR; break;
        case 5: bad.flags |= 0x80000000; break;
        case 6: bad.tip_len = 129; break;
        case 7: bad.flags &= ~FW_TRAY_TIP; break;
        case 8: bad.height = 0; break;
        }
        imagePacket(c, &bad, sizeof(bad), pixels(size));
        [c receipt:bad.token accepted:NO];
        CHECK(!c.trayItems.count && !trayBar.items.count);
    }
    for (unsigned size = 15; size <= 17; size += 2) {
        imagePacket(c, &good, sizeof(good), pixels(size));
        [c receipt:token accepted:NO];
    }
    int pipefd[2]; CHECK(!pipe(pipefd));
    imagePacket(c, &good, sizeof(good), pipefd[0]);
    CHECK(!close(pipefd[1])); [c receipt:token accepted:NO];
    message(c, FW_WSD_TRAY_IMAGE, &good, sizeof(good)); /* missing fd */
    [c receipt:token accepted:NO];
    modify(c, good); /* UPDATE cannot claim dimensions */
    [c receipt:token accepted:NO];
    uint8_t wrong[sizeof(good) + 1] = {0};
    memcpy(wrong, &good, sizeof(good));
    for (unsigned size = sizeof(good) - 1; size <= sizeof(good) + 1; size += 2) {
        imagePacket(c, wrong, size, pixels(16)); [c silence];
        message(c, FW_WSD_TRAY_UPDATE, wrong, size); [c silence];
    }
    image(c, update(token, 0, tip), 2, 2); /* unknown modify with a descriptor */
    CHECK(!trayBar.items.count && !c.trayItems.count);
    trayBar.noButton = YES;
    imagePacket(c, &good, sizeof(good), pixels(16));
    [c receipt:token accepted:NO];
    trayBar.noButton = NO;
    CHECK(!trayBar.items.count && !c.trayItems.count);
    imagePacket(c, &good, sizeof(good), pixels(16));
    [c receipt:token accepted:YES];
    FWTrayItem *saved = c.trayItems[@(token)];
    TrayStatus *s = (id)saved.status;
    NSImage *imageBefore = s.button.image;
    inspectPixels(imageBefore);
    image(c, update(token, FW_TRAY_ADD | FW_TRAY_HIDDEN, @"duplicate"), 8, 8);
    [c receipt:token accepted:NO];
    struct fw_tray_update invalid = update(token, FW_TRAY_HIDDEN, @"bad update");
    invalid.width = invalid.height = 2;
    imagePacket(c, &invalid, sizeof(invalid), pixels(1)); [c silence];
    message(c, FW_WSD_TRAY_REMOVE, &good, 7);
    message(c, FW_WSD_TRAY_REMOVE, &good, 9);
    [c silence];
    CHECK(c.trayItems[@(token)] == saved && s.visible && s.button.image == imageBefore && [s.button.toolTip isEqual:tip]);
    /* A batched REMOVE and subsequent ADD must land on distinct objects. */
    struct fw_tray_update add = update(token, FW_TRAY_ADD, nil);
    NSMutableData *both = [frame(FW_WSD_TRAY_REMOVE, &token, sizeof(token)) mutableCopy];
    [both appendData:frame(FW_WSD_TRAY_UPDATE, &add, sizeof(add))];
    deliver(c, both.bytes, both.length); [c receipt:token accepted:YES];
    CHECK(!saved.status && !s.button.target && !c.trayItems[@(token)].status.visible);
    [c done];
}

static void limitsAndTearDown(void)
{
    TrayClient *c = [TrayClient new], *other = [TrayClient new];
    for (unsigned i = 0; i < FW_TRAY_LIMIT; ++i) {
        modify(c, update(token + i, FW_TRAY_ADD, nil));
        [c receipt:token + i accepted:YES];
    }
    uint64_t extra = token + FW_TRAY_LIMIT;
    image(c, update(extra, FW_TRAY_ADD, nil), 2, 2);
    [c receipt:extra accepted:NO];
    CHECK(c.trayItems.count == FW_TRAY_LIMIT && trayBar.items.count == FW_TRAY_LIMIT);
    image(other, update(extra, FW_TRAY_ADD, nil), 2, 2); [other receipt:extra accepted:YES];
    removeItem(c, token);
    image(c, update(extra, FW_TRAY_ADD, nil), 2, 2); [c receipt:extra accepted:YES];
    CHECK(c.trayItems.count == FW_TRAY_LIMIT && trayBar.items.count == FW_TRAY_LIMIT + 1);
    struct wsd_hdr partial = {FW_WSD_TRAY_IMAGE, sizeof(struct fw_tray_update)};
    int fd = firstFragment(c, &partial, pixels(16));
    CHECK(!shutdown(c.peer, SHUT_WR)); [c readable];
    CHECK(c.dead && !c.fdQueue.count && !c.trayItems.count && trayBar.items.count == 1);
    CHECK(fcntl(fd, F_GETFD) == -1 && errno == EBADF);
    [c done];
    struct wsd_hdr oversized = {FW_WSD_TRAY_IMAGE, WSD_MAX_PAYLOAD + 1};
    fd = firstFragment(other, &oversized, pixels(16));
    deliver(other, (const uint8_t *)&oversized + 3, sizeof(oversized) - 3);
    CHECK(other.dead && !trayBar.items.count && fcntl(fd, F_GETFD) == -1 && errno == EBADF);
    [other done];
    /* ADD's receipt can synchronously fail. Its item and received fd must
     * still be retired even when the peer cannot receive the reply. */
    TrayClient *broken = [TrayClient new];
    struct fw_tray_update u = update(token, FW_TRAY_ADD, nil);
    u.width = u.height = 2;
    NSData *data = frame(FW_WSD_TRAY_IMAGE, &u, sizeof(u));
    fd = firstFragment(broken, data.bytes, pixels(16));
    CHECK(write(broken.peer, (const char *)data.bytes + 3, data.length - 3) == data.length - 3);
    unsigned before = trayBar.adds;
    CHECK(!close(broken.peer));
    [broken readable];
    CHECK(broken.dead && !broken.trayItems.count && !trayBar.items.count && trayBar.adds == before + 1);
    CHECK(fcntl(fd, F_GETFD) == -1 && errno == EBADF);
}

int main(void)
{
    @autoreleasepool {
        CHECK(!NSApp);
        trayBar = [TrayBar new];
        trayBar.items = [NSMutableSet set];
        screen = [TrayScreen new];
        app = [TrayApp new];
        g_clients = [NSMutableSet set];
        g_fullscreen_mode = FWMacFullScreenBorderless;
        lifecycle(); malformed(); limitsAndTearDown();
        CHECK(!trayBar.items.count && trayBar.adds == trayBar.removes && !g_clients.count && !fw_dock_entries.count);
        CHECK(!NSApp && !g_cursor_owner && !g_relative_global && !fw_menu_dispatch_depth);
        printf("PASS: actual WSD tray dispatch, %u/%u status items added/removed, BGRA, UTF-16, buttons, FD and teardown\n",
               trayBar.adds, trayBar.removes);
    }
    return 0;
}

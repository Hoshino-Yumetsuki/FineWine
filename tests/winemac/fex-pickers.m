/* SPDX-License-Identifier: LGPL-2.1-or-later
 * No application, windows or synthesized input. Exercise WSD's actual frame
 * dispatch and writer, singleton arbitration, notifications and sRGB math.
 */
#import <Cocoa/Cocoa.h>
#include <assert.h>

@interface PickerApp : NSObject
@property(strong) NSWindow *keyWindow, *modalWindow;
@property(getter=isActive) BOOL active;
@property(getter=isRunning) BOOL running;
@end
@implementation PickerApp
- (void)activate { self.active = YES; }
@end
static PickerApp *fakeApp;
#define NSApp ((NSApplication *)(id)fakeApp)
#define main wsd_entry_point
#import "wsd.m"
#undef main
#undef NSApp

static const uint64_t token = 0x1000000acull;
static const uint32_t hwnd = 0x20047;
static const struct fw_color_request initial = {token, hwnd, 0x996633};

@interface PickerWindow : NSObject
@property(getter=isVisible) BOOL visible;
@property(getter=isMiniaturized) BOOL miniaturized;
@property(getter=isContinuous) BOOL continuous;
@property BOOL showsAlpha, becomesKeyOnlyIfNeeded, hidesOnDeactivate, invisible;
@property NSWindowLevel level;
@property(weak) PickerWindow *sheetParent;
@property(strong) PickerWindow *attachedSheet;
@property(strong) NSView *accessoryView;
@property(strong) NSColor *color;
@property(copy) void (^completion)(NSModalResponse);
@end
@implementation PickerWindow
- (void)center {}
- (void)makeKeyAndOrderFront:(id)sender { self.visible = !self.invisible; }
- (void)orderOut:(id)sender { self.visible = NO; }
- (void)beginSheet:(PickerWindow *)child completionHandler:(void (^)(NSModalResponse))completion
{
    assert(child && !self.attachedSheet && !child.visible);
    self.attachedSheet = child;
    child.sheetParent = self;
    child.visible = !child.invisible;
    child.completion = completion;
}
- (void)endSheet:(PickerWindow *)child returnCode:(NSModalResponse)code
{
    assert(child && child.sheetParent == self && self.attachedSheet == child);
    self.attachedSheet = nil;
    child.sheetParent = nil;
    child.visible = NO;
    child.completion(code);
}
- (void)loseWindow
{
    [NSNotificationCenter.defaultCenter postNotificationName:NSWindowWillCloseNotification object:self];
}
@end
static PickerWindow *shared;

@interface PickerRoot : WsdWindow
@end
@implementation PickerRoot
- (void)destroy { assert(!self.window.attachedSheet); self.window = nil; }
@end

@interface PickerButton : NSObject
@property(weak) id target;
@end
@implementation PickerButton
@end

@interface PickerDouble : FWNativeColor
@end
@implementation PickerDouble
- (NSColorPanel *)sharedPanel { assert(!NSApp); return (id)shared; }
- (NSView *)buttonsView
{
    assert([labels[@"FW_PICKER_OK"] isEqualToString:@"确定"]);
    assert([labels[@"FW_PICKER_CANCEL"] isEqualToString:@"取消"]);
    okButton = (id)[PickerButton new];
    okButton.target = self;
    return (id)okButton;
}
- (void)confirm { [self ok:okButton]; }
- (void)expire { deadline = now_ns(); [self step]; }
@end

@interface PickerClient : WsdClient
@property int peer;
@property BOOL blocked, failSend;
@end
@implementation PickerClient
- (instancetype)init
{
    if ((self = [super init])) {
        int pair[2];
        assert(!socketpair(AF_UNIX, SOCK_STREAM, 0, pair));
        self.fd = pair[0];
        self.peer = pair[1];
        assert(!fcntl(self.peer, F_SETFL, O_NONBLOCK));
        self.outbuf = [NSMutableData data];
        self.windows = [NSMutableDictionary dictionary];
    }
    return self;
}
- (void)flush
{
    if (self.failSend) [self close];
    else if (!self.blocked) [super flush];
}
- (FWNativeColor *)newColorRequest:(const struct fw_color_request *)request
{
    return [[PickerDouble alloc] initWithRequest:request client:self];
}
- (PickerRoot *)root:(uint32_t)root slot:(uint32_t)slot
{
    PickerRoot *w = [PickerRoot new];
    w.client = self;
    w.windowId = slot;
    w.surface = (struct fw_surface){0x100000000ull + slot, root, slot};
    PickerWindow *parent = [PickerWindow new];
    parent.visible = YES;
    w.window = (id)parent;
    self.windows[@(slot)] = w;
    return w;
}
- (void)expect:(uint32_t)status token:(uint64_t)identifier color:(uint32_t)color
{
    struct { struct wsd_hdr h; struct fw_color_event event; } reply;
    assert(read(self.peer, &reply, sizeof(reply)) == sizeof(reply));
    assert(reply.h.type == FW_WSD_COLOR_EVENT && reply.h.len == sizeof(reply.event));
    assert(reply.event.status == status && reply.event.token == identifier && reply.event.color == color);
}
- (void)silence
{
    char byte;
    assert(read(self.peer, &byte, 1) < 0 && errno == EAGAIN);
}
- (void)done { [self close]; assert(!self.nativeColors.count); close(self.peer); }
@end

static PickerDouble *begin(PickerClient *c, struct fw_color_request request)
{
    uint8_t raw[sizeof(request) + 1];
    memcpy(raw + 1, &request, sizeof(request));
    [c handle:FW_WSD_COLOR_BEGIN data:raw + 1 len:sizeof(request)];
    memset(raw, 0, sizeof(raw));
    return (id)c.nativeColors[@(request.token)];
}
static void end(PickerClient *c)
{
    [c handle:FW_WSD_COLOR_END data:(const void *)&initial len:sizeof(struct fw_color_key)];
}
static PickerDouble *show(PickerClient *c, struct fw_color_request request)
{
    PickerDouble *p = begin(c, request);
    assert(p && fw_active_color == p);
    [p step];
    [c expect:FW_COLOR_SHOWN token:request.token color:0];
    assert(shared.visible && !shared.showsAlpha && !shared.continuous && !shared.becomesKeyOnlyIfNeeded);
    uint32_t color;
    assert(fw_color_to_rgb(shared.color, &color) && color == request.color);
    return p;
}
static void restored(void)
{
    assert(!fw_active_color && !shared.visible && !shared.sheetParent && !shared.accessoryView);
    assert(shared.showsAlpha && shared.continuous && shared.becomesKeyOnlyIfNeeded && shared.hidesOnDeactivate);
    uint32_t color;
    assert(fw_color_to_rgb(shared.color, &color) && color == 0x123456 && shared.level == 7);
}

static void validation(void)
{
    PickerClient *c = [PickerClient new];
    [c handle:FW_WSD_COLOR_BEGIN data:(const void *)&initial len:7];
    [c silence];
    for (unsigned i = 0; i < 6; ++i) {
        struct fw_color_request req = initial;
        unsigned len = sizeof(req);
        if (!i) req.token = 0;
        if (i == 1) len--;
        if (i == 2) len++;
        if (i == 3) req.color |= 0x01000000;
        if (i == 4) len = WSD_MAX_PAYLOAD + 1;
        /* i == 5: no exported root on this connection */
        [c handle:FW_WSD_COLOR_BEGIN data:(const void *)&req len:len];
        [c expect:FW_COLOR_FAILED token:req.token color:0];
        assert(!c.nativeColors.count && !fw_active_color);
    }
    [c root:hwnd slot:1];
    [c root:hwnd slot:2]; /* ambiguous */
    assert(!begin(c, initial));
    [c expect:FW_COLOR_FAILED token:token color:0];
    [c.windows removeObjectForKey:@2];
    PickerDouble *pending = begin(c, initial);
    assert(pending);
    end(c); end(c); [pending step]; [c silence]; restored();
    [begin(c, initial) expire];
    [c expect:FW_COLOR_FAILED token:token color:0];
    shared.visible = YES; /* not ours to dismiss */
    [begin(c, initial) step];
    [c expect:FW_COLOR_FAILED token:token color:0];
    assert(shared.visible); shared.visible = NO;
    shared.invisible = YES;
    PickerDouble *hidden = begin(c, initial);
    [hidden step]; [c silence]; [hidden checkDelivery];
    [c expect:FW_COLOR_FAILED token:token color:0];
    shared.invisible = NO;
    g_cursor_menu_depth = 1;
    [begin(c, initial) step];
    [c expect:FW_COLOR_FAILED token:token color:0];
    g_cursor_menu_depth = 0;
    [c done]; restored();
}

static void ownership(void)
{
    PickerClient *a = [PickerClient new], *b = [PickerClient new];
    PickerRoot *master = [a root:hwnd + 1 slot:1], *popup = [a root:hwnd slot:2];
    popup.popupOwner = master;
    PickerRoot *other = [b root:hwnd slot:2];
    fakeApp.keyWindow = other.window;
    [begin(a, initial) step];
    [a expect:FW_COLOR_FAILED token:token color:0];
    fakeApp.keyWindow = popup.window;
    PickerDouble *first = begin(a, initial);
    assert(!begin(b, initial)); /* global reservation even before presentation */
    [b expect:FW_COLOR_FAILED token:token color:0];
    [first step];
    [a expect:FW_COLOR_SHOWN token:token color:0];
    assert(shared.sheetParent == (id)popup.window && !master.window.attachedSheet);
    assert(!begin(b, initial));
    [b expect:FW_COLOR_FAILED token:token color:0];
    end(b);
    [a handle:FW_WSD_COLOR_END data:(const void *)&initial len:sizeof(initial)];
    [first ok:nil]; [first ok:[NSObject new]]; [a silence];
    assert(fw_active_color == first && shared.visible);
    void (^late)(NSModalResponse) = shared.completion;
    shared.color = fw_color_from_rgb(0x1133fe);
    [first confirm];
    [a expect:FW_COLOR_CHOSEN token:token color:0x1133fe];
    [a silence]; restored();
    fakeApp.keyWindow = nil;
    PickerDouble *second = show(b, initial);
    late(NSModalResponseOK); [first confirm]; [a silence]; [b silence];
    assert(fw_active_color == second);
    [shared.sheetParent endSheet:shared returnCode:NSModalResponseOK]; /* NOT a button */
    [b expect:FW_COLOR_CANCELLED token:token color:0]; restored();
    show(a, initial);
    [(PickerWindow *)(id)popup.window loseWindow];
    [a expect:FW_COLOR_CANCELLED token:token color:0]; restored();
    PickerDouble *stale = show(a, initial);
    popup.surface = (struct fw_surface){99, hwnd, 2};
    [stale confirm];
    [a expect:FW_COLOR_CANCELLED token:token color:0]; restored();
    show(a, initial);
    [a done]; restored();
    [b done];
}

static void ownerless(void)
{
    struct fw_color_request req = initial;
    req.owner = 0;
    PickerClient *c = [PickerClient new];
    req.color = 0; /* ownerless ChooseColorW with flags=0 */
    fakeApp.running = NO;
    PickerDouble *p = begin(c, req);
    [p step]; [c silence];
    assert(p && fw_active_color == p && !shared.visible && !shared.accessoryView);
    fakeApp.running = YES;
    [p step]; [c expect:FW_COLOR_SHOWN token:token color:0];
    assert(!shared.sheetParent && shared.visible);
    [p checkDelivery]; [c silence]; /* no deadline on a delivered request */
    [shared loseWindow];
    [c expect:FW_COLOR_CANCELLED token:token color:0]; restored();
    p = show(c, req);
    [p cancel:nil]; [c expect:FW_COLOR_CANCELLED token:token color:0]; restored();
    p = show(c, req);
    shared.color = nil;
    [p confirm]; [c expect:FW_COLOR_CANCELLED token:token color:0]; restored();
    p = show(c, req);
    shared.color = fw_color_from_rgb(0);
    [p confirm]; [c expect:FW_COLOR_CHOSEN token:token color:0]; restored();
    show(c, req); end(c); [c silence]; restored();
    c.blocked = YES;
    p = begin(c, req); [p step]; [c silence]; [p checkDelivery]; restored();
    c.blocked = NO; [c flush];
    [c expect:FW_COLOR_SHOWN token:token color:0];
    [c expect:FW_COLOR_CANCELLED token:token color:0];
    c.failSend = YES;
    [begin(c, req) step]; assert(c.dead); [c done]; restored();
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        assert(!NSApp && !g_cursor_owner && !g_relative_global);
        fakeApp = [PickerApp new];
        fakeApp.running = YES;
        if (argc == 2 && !strcmp(argv[1], "--missing-label")) {
            assert(!fw_color_labels());
            PickerClient *c = [PickerClient new];
            [c root:hwnd slot:1];
            assert(!begin(c, initial));
            [c expect:FW_COLOR_FAILED token:token color:0]; [c done];
            return 0;
        }
        assert(fw_color_labels());
        shared = [PickerWindow new];
        shared.level = 7;
        shared.showsAlpha = shared.continuous = shared.becomesKeyOnlyIfNeeded = shared.hidesOnDeactivate = YES;
        shared.color = fw_color_from_rgb(0x123456);
        for (uint32_t i = 0; i < 256; i++) {
            uint32_t sample = i | ((255 - i) << 8) | (((i * 37) & 255) << 16), out;
            assert(fw_color_to_rgb(fw_color_from_rgb(sample), &out) && out == sample);
        }
        validation(); ownership(); ownerless();
        assert(!NSApp && !g_cursor_owner && !g_relative_global);
        puts("fex-pickers: PASS (headless WSD frames, singleton, owner, lifetime, sRGB)");
    }
    return 0;
}

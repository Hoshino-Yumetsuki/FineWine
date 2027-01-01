/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Actual WSD frame parsing, delivery and 0103 renderer. Only Foundation
 * stand-ins receive AppKit calls. No NSApplication, NSWindow or input events.
 */
#import <Cocoa/Cocoa.h>
#include <assert.h>
#include <sys/uio.h>

@interface ButtonDouble : NSObject
@property(copy) NSString *title, *keyEquivalent;
@property NSInteger tag;
@end
@implementation ButtonDouble
@end

@interface WindowDouble : NSObject
@property(getter=isVisible) BOOL visible;
@property(getter=isMiniaturized) BOOL miniaturized;
@property NSWindowLevel level;
@property(weak) WindowDouble *sheetParent;
@property(strong) WindowDouble *attachedSheet;
@property(copy) void (^completion)(NSModalResponse);
@property unsigned ordersOut;
@end
@implementation WindowDouble
- (void)orderOut:(id)sender { self.visible = NO; self.ordersOut++; }
- (void)endSheet:(WindowDouble *)sheet returnCode:(NSModalResponse)code
{
    assert(self.attachedSheet == sheet && sheet.sheetParent == self);
    self.attachedSheet = nil;
    sheet.sheetParent = nil;
    sheet.completion(code);
}
- (void)loseWindow
{
    [NSNotificationCenter.defaultCenter postNotificationName:NSWindowWillCloseNotification object:self];
}
@end

@interface AlertDouble : NSObject
@property(copy) NSString *messageText, *informativeText;
@property NSAlertStyle alertStyle;
@property(strong) NSImage *icon;
@property(strong) NSWindow *window;
@property(readonly) WindowDouble *panel;
@property(strong) NSMutableArray<NSButton *> *buttons;
@end
static AlertDouble *latest;
static unsigned creations;
static BOOL invisible, rejectSheet;
@implementation AlertDouble
- (instancetype)init
{
    if ((self = [super init])) {
        self.buttons = [NSMutableArray array];
        self.window = (id)[WindowDouble new];
        ++creations;
        latest = self;
    }
    return self;
}
- (NSButton *)addButtonWithTitle:(NSString *)title
{
    ButtonDouble *b = [ButtonDouble new];
    b.title = title;
    [self.buttons addObject:(id)b];
    return (id)b;
}
- (WindowDouble *)panel { return (id)self.window; }
- (void)layout {}
- (void)beginSheetModalForWindow:(NSWindow *)window completionHandler:(void (^)(NSModalResponse))handler
{
    WindowDouble *parent = (id)window;
    assert(parent && !parent.attachedSheet);
    parent.attachedSheet = self.panel;
    self.panel.sheetParent = parent;
    self.panel.completion = handler;
    if (rejectSheet) [NSException raise:NSInternalInconsistencyException format:@"test rejection"];
    self.panel.visible = !invisible;
}
@end

@interface AppDouble : NSObject
@property(strong) WindowDouble *keyWindow, *modalWindow;
@property(getter=isActive) BOOL active;
@property NSModalResponse response;
@property unsigned sessions, ended;
@end
static AppDouble *app;
@implementation AppDouble
- (void)activate { self.active = YES; }
- (NSModalSession)beginModalSessionForWindow:(WindowDouble *)window
{
    assert(!self.modalWindow);
    self.modalWindow = window;
    self.response = NSModalResponseContinue;
    window.visible = !invisible;
    self.sessions++;
    return (__bridge NSModalSession)window;
}
- (NSModalResponse)runModalSession:(NSModalSession)s
{
    assert(s == (__bridge NSModalSession)self.modalWindow);
    return self.response;
}
- (void)endModalSession:(NSModalSession)s
{
    assert(s == (__bridge NSModalSession)self.modalWindow);
    self.ended++;
    self.modalWindow = nil;
}
@end

#define NSAlert AlertDouble
#define NSApp ((NSApplication *)(id)app)
#define main wsd_entry_point
#import "wsd.m"
#undef main
#undef NSApp
#undef NSAlert

@interface RootDouble : WsdWindow
@end
@implementation RootDouble
- (void)destroy { assert(!self.window.attachedSheet); self.window = nil; }
@end

@interface AlertClient : WsdClient
@property int peer;
@property BOOL blocked;
@end
@implementation AlertClient
- (instancetype)init
{
    if ((self = [super init])) {
        int pair[2];
        assert(!socketpair(AF_UNIX, SOCK_STREAM, 0, pair));
        self.fd = pair[0];
        self.peer = pair[1];
        assert(!fcntl(self.peer, F_SETFL, O_NONBLOCK));
        self.inbuf = [NSMutableData data];
        self.outbuf = [NSMutableData data];
        self.windows = [NSMutableDictionary dictionary];
    }
    return self;
}
- (void)flush { if (!self.blocked) [super flush]; }
- (RootDouble *)root:(uint32_t)hwnd slot:(uint32_t)slot
{
    RootDouble *w = [RootDouble new];
    w.client = self;
    w.windowId = slot;
    w.surface = (struct fw_surface){0x100000000ull + slot, hwnd, slot};
    WindowDouble *window = [WindowDouble new];
    window.visible = YES;
    w.window = (id)window;
    self.windows[@(slot)] = w;
    return w;
}
- (void)expect:(uint32_t)status token:(uint64_t)token
{
    struct { struct wsd_hdr h; struct fw_progress_event event; } reply;
    assert(read(self.peer, &reply, sizeof(reply)) == sizeof(reply));
    assert(reply.h.type == FW_WSD_ALERT_EVENT && reply.h.len == sizeof(reply.event));
    assert(reply.event.status == status && reply.event.token == token && !reply.event.reserved);
}
- (void)silence
{
    char c;
    assert(read(self.peer, &c, 1) < 0 && errno == EAGAIN);
}
- (void)done { [self close]; assert(!self.nativeAlerts.count); close(self.peer); }
@end

/* Encode independently of the parser and use an intentionally unaligned frame. */
static const uint64_t token = 0x1234567800000042ull;
static const uint32_t hwnd = 0x10042;
struct Packet {
    struct fw_progress key;
    struct macdrv_alert_request r;
    unichar title[3], text[4], yes[5], cancel[4];
};
#define OFFSET(field) (offsetof(struct Packet, field) - sizeof(struct fw_progress))
#define SIZE (offsetof(struct Packet, cancel) + sizeof(((struct Packet *)0)->cancel))
static const struct Packet initial = {
    .key.token = token,
    .r = {.size = SIZE - sizeof(struct fw_progress), .owner = hwnd, .icon = MACDRV_ALERT_ICON_STOP,
          .title = OFFSET(title), .text = OFFSET(text), .button_count = 2, .cancel_button = 1,
          .buttons = {OFFSET(yes), OFFSET(cancel)}},
    .title = {0x63d0, 0x793a}, .text = {0xd83d, 0xdef0, '!'},
    .yes = {'&','Y','e','s'}, .cancel = {'N','&','&'}
};
static void submit(AlertClient *c, struct Packet p)
{
    uint8_t data[SIZE + 1];
    memcpy(data + 1, &p, SIZE);
    [c handle:FW_WSD_ALERT_BEGIN data:data + 1 len:SIZE];
    memset(data, 0, sizeof(data));
}
static void end(AlertClient *c)
{
    [c handle:FW_WSD_ALERT_END data:(const void *)&initial.key len:sizeof(initial.key)];
}
static AlertDouble *show(AlertClient *c, struct Packet packet)
{
    submit(c, packet);
    FWNativeAlert *item = c.nativeAlerts[@(packet.key.token)];
    assert(item);
    [item step];
    [c expect:FW_ALERT_SHOWN token:packet.key.token];
    assert(latest.panel.visible);
    return latest;
}

static void checkValidation(void)
{
    AlertClient *c = [AlertClient new];
    [c root:hwnd slot:1];
    for (unsigned i = 0; i < 19; ++i) {
        struct Packet p = initial;
        switch (i) {
        case 0: p.key.token = 0; break;
        case 1: p.r.size -= 2; break;
        case 2: p.r.title = 2; break;
        case 3: ++p.r.text; break;
        case 4: p.r.buttons[0] = UINT32_MAX - 1; break;
        case 5: p.cancel[3] = 'x'; break;
        case 6: p.r.icon = MACDRV_ALERT_ICON_QUESTION + 1; break;
        case 7: p.r.button_count = 0; break;
        case 8: p.r.button_count = 5; break;
        case 9: p.r.cancel_button = 2; break;
        case 10: p.r.buttons[2] = OFFSET(yes); break;
        case 11: p.r.buttons[1] = OFFSET(text); break;
        case 12: p.r.buttons[1] = 0; break;
        case 13: p.cancel[0] = ' '; p.cancel[1] = ' '; break; /* "  &" */
        case 14: p.cancel[0] = '\n'; break;
        case 15: p.text[0] = 'x'; break; /* orphaned low surrogate */
        case 16: p.text[1] = 'x'; break; /* orphaned high surrogate */
        case 17: p.cancel[1] = 0; break; /* unconsumed data */
        case 18: p.r.owner = 1; break; /* client slot, not an HWND */
        }
        submit(c, p);
        [c expect:FW_ALERT_FAILED token:p.key.token];
        assert(!c.nativeAlerts.count && !creations);
    }
    [c handle:FW_WSD_ALERT_BEGIN data:(const void *)&initial len:7];
    [c silence];
    for (unsigned i = 0; i < 3; ++i) {
        unsigned length = i == 0 ? sizeof(initial.key) : i == 1 ? SIZE - 1 : WSD_MAX_PAYLOAD + 2;
        [c handle:FW_WSD_ALERT_BEGIN data:(const void *)&initial len:length];
        [c expect:FW_ALERT_FAILED token:token];
    }
    submit(c, initial);
    end(c); end(c);
    assert(!creations && !c.nativeAlerts.count);
    [c silence];
    [c done];
}

static void checkSheets(void)
{
    AlertClient *a = [AlertClient new], *b = [AlertClient new];
    RootDouble *master = [a root:hwnd + 1 slot:1], *popup = [a root:hwnd slot:2];
    popup.popupOwner = master;
    submit(b, initial); /* the other connection's HWND is not an owner */
    [b expect:FW_ALERT_FAILED token:token];
    RootDouble *other = [b root:hwnd slot:2];
    AlertDouble *first = show(a, initial), *second = show(b, initial);
    assert(first.panel.sheetParent == (id)popup.window && !master.window.attachedSheet);
    assert(second.panel.sheetParent == (id)other.window && first != second);
    assert([first.messageText isEqualToString:@"\u63d0\u793a"] && [first.informativeText isEqualToString:@"\U0001f6f0!"]);
    assert(first.alertStyle == NSAlertStyleCritical && first.buttons.count == 2);
    assert([first.buttons[0].title isEqualToString:@"Yes"] && [first.buttons[1].title isEqualToString:@"N&"]);
    assert([first.buttons[1].keyEquivalent isEqualToString:@"\033"]);
    [a handle:FW_WSD_ALERT_END data:(const void *)&initial len:sizeof(initial.key) + 1];
    assert(a.nativeAlerts.count == 1);
    end(a); end(a);
    assert(!first.panel.visible && second.panel.visible && !a.nativeAlerts.count);
    first.panel.completion(NSAlertFirstButtonReturn); /* late callback after END */
    [a silence];
    [second.panel.sheetParent endSheet:second.panel returnCode:second.buttons[1].tag];
    [b expect:FW_ALERT_ANSWERED + 1 token:token];
    second.panel.completion(NSAlertFirstButtonReturn);
    [b silence];
    assert(!b.nativeAlerts.count && second.panel.ordersOut == 1);
    AlertDouble *replacement = show(a, initial);
    first.panel.completion(NSAlertFirstButtonReturn);
    [a silence];
    [replacement.panel.sheetParent endSheet:replacement.panel returnCode:NSModalResponseCancel];
    [a expect:FW_ALERT_FAILED token:token];
    show(a, initial);
    [(WindowDouble *)(id)popup.window loseWindow];
    [a expect:FW_ALERT_FAILED token:token];
    assert(!a.nativeAlerts.count && !popup.window.attachedSheet);
    show(a, initial);
    submit(a, initial); /* duplicate BEGIN disarms the old sheet */
    [a expect:FW_ALERT_FAILED token:token];
    assert(!a.nativeAlerts.count);
    show(a, initial);
    [a done];
    assert(!latest.panel.visible);
    [b done];
}

/* Exercise the real AF_UNIX reader with a split header, a split payload,
 * and adjacent BEGIN/END. No display, global socket path or guest process. */
static void checkFraming(void)
{
    AlertClient *c = [AlertClient new];
    [c root:hwnd slot:1];
    struct {
        struct wsd_hdr h;
        struct fw_progress key;
        struct macdrv_alert_request r;
        unichar strings[10];
    } begin = {
        .h = {FW_WSD_ALERT_BEGIN, 72}, .key.token = token,
        .r = {.size = 64, .owner = hwnd, .text = 44, .button_count = 4,
              .cancel_button = 0, .buttons = {48, 52, 56, 60}},
        .strings = {'?',0,'C',0,'X',0,'Y',0,'Z',0}
    };
    assert(sizeof(begin) == sizeof(begin.h) + begin.h.len);
    const uint8_t *bytes = (const void *)&begin;
    const unsigned fragments[] = {3, 27, sizeof(begin) - 30};
    for (unsigned i = 0; i < 3; ++i) {
        assert(write(c.peer, bytes, fragments[i]) == fragments[i]);
        bytes += fragments[i];
        [c readable];
        assert(c.nativeAlerts.count == (i == 2));
        [c silence];
    }
    [c.nativeAlerts[@(token)] step];
    [c expect:FW_ALERT_SHOWN token:token];
    assert(latest.buttons.count == 4 && [latest.messageText isEqualToString:@"?"]);
    struct { struct wsd_hdr h; struct wsd_ping ping; } ping = {{WSD_PING, sizeof(struct wsd_ping)}, {3456, 0}};
    assert(write(c.peer, &ping, sizeof(ping)) == sizeof(ping));
    [c readable];
    assert(read(c.peer, &ping, sizeof(ping)) == sizeof(ping));
    assert(ping.h.type == WSD_EV_PONG && ping.ping.token == 3456 && latest.panel.visible);
    [latest.panel.sheetParent endSheet:latest.panel returnCode:latest.buttons[3].tag];
    [c expect:FW_ALERT_ANSWERED + 3 token:token];
    struct { struct wsd_hdr h; struct fw_progress key; } stop = {{FW_WSD_ALERT_END, sizeof(stop.key)}, {token}};
    struct iovec pair[] = {{&begin, sizeof(begin)}, {&stop, sizeof(stop)}};
    assert(writev(c.peer, pair, 2) == sizeof(begin) + sizeof(stop));
    [c readable];
    assert(!c.nativeAlerts.count && !c.inbuf.length);
    [c silence];
    show(c, initial);
    assert(!shutdown(c.peer, SHUT_WR));
    [c readable];
    assert(c.dead && !latest.panel.visible && !c.nativeAlerts.count);
    close(c.peer);
}

static void checkStandalone(void)
{
    AlertClient *c = [AlertClient new];
    struct Packet p = initial;
    p.r.owner = 0;
    p.r.icon = MACDRV_ALERT_ICON_QUESTION;
    p.r.cancel_button = UINT32_MAX;
    app.keyWindow = [WindowDouble new];
    submit(c, p);
    [c.nativeAlerts[@(token)] step];
    [c expect:FW_ALERT_FAILED token:token];
    app.keyWindow = nil;
    for (NSNumber *code in @[@(NSModalResponseStop), @(NSModalResponseAbort), @0, @1,
                            @(NSAlertFirstButtonReturn - 1), @(NSAlertFirstButtonReturn + 2), @(NSIntegerMax)]) {
        AlertDouble *dialog = show(c, p);
        assert(dialog.alertStyle == NSAlertStyleInformational && !dialog.buttons[1].keyEquivalent.length);
        app.response = code.integerValue;
        [c.nativeAlerts[@(token)] step];
        [c expect:FW_ALERT_FAILED token:token];
        assert(!c.nativeAlerts.count && !app.modalWindow);
    }
    AlertDouble *open = show(c, p);
    [open.panel loseWindow];
    [c expect:FW_ALERT_FAILED token:token];
    show(c, p);
    app.response = NSAlertFirstButtonReturn;
    [c.nativeAlerts[@(token)] step];
    [c expect:FW_ALERT_ANSWERED token:token];
    show(c, p);
    [c done];
    assert(!app.modalWindow && app.sessions == app.ended);
}

static void checkAbort(void)
{
    AlertClient *c = [AlertClient new];
    RootDouble *w = [c root:hwnd slot:1];
    rejectSheet = YES;
    submit(c, initial);
    [c.nativeAlerts[@(token)] step];
    [c expect:FW_ALERT_FAILED token:token];
    rejectSheet = NO;
    assert(!w.window.attachedSheet && !c.nativeAlerts.count);
    submit(c, initial);
    w.surface = (struct fw_surface){77, hwnd, 1};
    [c.nativeAlerts[@(token)] step];
    [c expect:FW_ALERT_FAILED token:token];
    AlertDouble *current = show(c, initial);
    w.surface = (struct fw_surface){78, hwnd, 1};
    [current.panel.sheetParent endSheet:current.panel returnCode:NSAlertFirstButtonReturn];
    [c expect:FW_ALERT_FAILED token:token];
    close(c.fd);
    c.fd = -1;
    submit(c, initial);
    [c.nativeAlerts[@(token)] step]; /* fatal write in SHOWN */
    assert(c.dead && !c.nativeAlerts.count && !latest.panel.visible);
    close(c.peer);
}

static void checkDelivery(void)
{
    AlertClient *blocked = [AlertClient new], *drained = [AlertClient new], *hidden = [AlertClient new];
    for (AlertClient *c in @[blocked, drained, hidden]) [c root:hwnd slot:1];
    blocked.blocked = drained.blocked = YES;
    submit(blocked, initial);
    submit(drained, initial);
    dispatch_async(dispatch_get_main_queue(), ^{
        assert(blocked.outbuf.length && drained.outbuf.length);
        drained.blocked = NO;
        [drained flush];
        [drained expect:FW_ALERT_SHOWN token:token];
        invisible = YES;
        submit(hidden, initial);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (FW_PROGRESS_TIMEOUT_MS + 250) * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        assert(!blocked.nativeAlerts.count && !hidden.nativeAlerts.count && drained.nativeAlerts.count == 1);
        [hidden expect:FW_ALERT_FAILED token:token];
        [hidden silence];
        blocked.blocked = NO;
        [blocked flush];
        [blocked expect:FW_ALERT_SHOWN token:token];
        [blocked expect:FW_ALERT_FAILED token:token];
        [blocked silence];
        [drained silence]; /* The timeout is not a default-button timer. */
        end(drained);
        [blocked done]; [drained done]; [hidden done];
        assert(!NSApp && !app.modalWindow && !g_cursor_owner && !g_relative_global);
        puts("fex-alerts: PASS renderer, owner, wire validation, sessions, cancellation, disconnect and delivery");
        exit(0);
    });
}

int main(void)
{
    @autoreleasepool {
        assert(!NSApp);
        app = [AppDouble new];
        checkValidation();
        checkSheets();
        checkFraming();
        checkStandalone();
        checkAbort();
        checkDelivery();
    }
    dispatch_main();
}

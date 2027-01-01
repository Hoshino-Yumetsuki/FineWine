/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Real WSD reader, dispatch, writer and 0109 accessory. Only the AppKit
 * factories are redirected. No application, display, fonts or input needed.
 */
#import <Cocoa/Cocoa.h>
#include <assert.h>

@interface FontApp : NSObject
@property(strong) NSWindow *keyWindow, *modalWindow;
@property(getter=isActive) BOOL active;
@property(getter=isRunning) BOOL running;
@end
@implementation FontApp
- (void)activate { self.active = YES; }
@end
static FontApp *app;

@interface NSScreen (FontFixture)
+ (NSArray<NSScreen *> *)fwFontScreens;
+ (NSScreen *)fwFontMainScreen;
@end
@implementation NSScreen (FontFixture)
+ (NSArray<NSScreen *> *)fwFontScreens { return @[]; }
+ (NSScreen *)fwFontMainScreen { return nil; }
@end

@interface FontButton : NSView
@property NSControlSize controlSize;
@property(weak) id target;
@property SEL action;
@property(copy) NSString *title, *keyEquivalent;
@end
@implementation FontButton
- (void)sizeToFit
{
    assert(self.controlSize == NSControlSizeSmall);
    [self setFrameSize:NSMakeSize(self.action == @selector(ok:) ? 54 : 82, 24)];
}
@end
@interface NSButton (FontFixture)
+ (NSButton *)fwFontButton:(NSString *)title target:(id)target action:(SEL)action;
@end
@implementation NSButton (FontFixture)
+ (NSButton *)fwFontButton:(NSString *)title target:(id)target action:(SEL)action
{
    FontButton *button = [FontButton new];
    button.title = title;
    button.target = target;
    button.action = action;
    return (id)button;
}
@end

typedef NS_ENUM(NSInteger, AccessoryReset) { ClearAccessory, RetainAccessory, ReplaceWithPlaceholder };

@interface FontWindow : NSObject
@property(getter=isVisible) BOOL visible;
@property(getter=isMiniaturized) BOOL miniaturized;
@property(getter=isEnabled) BOOL enabled;
@property BOOL becomesKeyOnlyIfNeeded, hidesOnDeactivate, invisible;
@property NSWindowLevel level;
@property(weak) FontWindow *sheetParent;
@property(strong) FontWindow *attachedSheet;
@property(nonatomic, strong) NSView *accessoryView;
@property(readonly) FontButton *ok, *cancel;
@property(strong) id panelFont, pendingEdit, committedEdit;
@property AccessoryReset accessoryReset;
@property BOOL vetoEdit;
@property(copy) void (^onCommit)(void);
@property(copy) void (^completion)(NSModalResponse);
@end
@implementation FontWindow
- (void)setAccessoryView:(NSView *)view
{
    if (view || self.accessoryReset == ClearAccessory) _accessoryView = view;
    else if (self.accessoryReset == ReplaceWithPlaceholder)
        _accessoryView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 300, 0)];
}
- (FontButton *)cancel { return (id)self.accessoryView.subviews.firstObject; }
- (FontButton *)ok { return (id)self.accessoryView.subviews.lastObject; }
- (void)setPanelFont:(id)font isMultiple:(BOOL)multiple { assert(font && !multiple); self.panelFont = font; }
- (BOOL)makeFirstResponder:(id)responder
{
    assert(!responder && self.visible);
    if (self.vetoEdit) return NO;
    self.committedEdit = self.pendingEdit;
    self.pendingEdit = nil;
    if (self.onCommit) self.onCommit();
    return YES;
}
- (id)panelConvertFont:(id)font
{
    assert(font && !self.pendingEdit && self.visible);
    return self.committedEdit ?: font;
}
- (void)center {}
- (void)makeKeyAndOrderFront:(id)sender { self.visible = !self.invisible; }
- (void)orderOut:(id)sender { self.visible = NO; }
- (void)beginSheet:(FontWindow *)child completionHandler:(void (^)(NSModalResponse))completion
{
    assert(!self.attachedSheet && !child.sheetParent && !child.visible);
    self.attachedSheet = child;
    child.sheetParent = self;
    child.completion = completion;
    child.visible = !child.invisible;
}
- (void)endSheet:(FontWindow *)child returnCode:(NSModalResponse)response
{
    assert(child.sheetParent == self && self.attachedSheet == child);
    self.attachedSheet = nil;
    child.sheetParent = nil;
    child.visible = NO;
    child.completion(response); /* deliberately reentrant */
}
- (void)loseWindow
{
    [NSNotificationCenter.defaultCenter postNotificationName:NSWindowWillCloseNotification object:self];
}
@end
static FontWindow *testPanel;

@interface FontChoice : NSObject
@property(copy) NSString *familyName, *fontName;
@property CGFloat pointSize;
@property NSInteger weight;
@property NSFontTraitMask traits;
@end
@implementation FontChoice
@end
static FontChoice *choice(NSString *name, CGFloat size, NSInteger weight, NSFontTraitMask traits)
{
    FontChoice *font = [FontChoice new];
    font.familyName = name;
    font.pointSize = size;
    font.weight = weight;
    font.traits = traits;
    return font;
}
@interface NSFont (FontFixture)
+ (NSFont *)fwNamedFont:(NSString *)name size:(CGFloat)size;
+ (NSFont *)fwSystemFont:(CGFloat)size;
@end
@implementation NSFont (FontFixture)
+ (NSFont *)fwNamedFont:(NSString *)name size:(CGFloat)size
{
    return [name isEqualToString:@"Exact"] ? (id)choice(name, size, 5, 0) : nil;
}
+ (NSFont *)fwSystemFont:(CGFloat)size { return (id)choice(@"Default", size, 5, 0); }
@end

@interface FontManager : NSObject
@property(weak) id target;
@property SEL action;
@property(getter=isEnabled) BOOL enabled;
@property(getter=isMultiple) BOOL multiple;
@property(strong) FontChoice *selectedFont, *next;
@end
@implementation FontManager
- (FontWindow *)fontPanel:(BOOL)create { assert(create && !NSApp && NSThread.isMainThread); return testPanel; }
- (void)setSelectedFont:(FontChoice *)font isMultiple:(BOOL)multiple
{
    assert(font);
    self.selectedFont = font;
    self.multiple = multiple;
}
- (FontChoice *)fontWithFamily:(NSString *)name traits:(NSFontTraitMask)traits weight:(NSInteger)weight size:(CGFloat)size
{
    assert(!traits && weight == 5);
    return [name isEqualToString:@"FW_FONT_PRIVATE中🍷"] ? choice(name, size, weight, traits) : nil;
}
- (FontChoice *)convertFont:(FontChoice *)font toHaveTrait:(NSFontTraitMask)trait
{
    font.traits |= trait;
    if (trait & NSBoldFontMask) font.weight = 9;
    return font;
}
- (FontChoice *)convertFont:(FontChoice *)font { assert(font); return self.next; }
- (NSInteger)weightOfFont:(FontChoice *)font { return font.weight; }
- (NSFontTraitMask)traitsOfFont:(FontChoice *)font { return font.traits; }
@end
static FontManager *fakeManager;
static FontChoice *previous;

#define NSApp ((NSApplication *)(id)app)
#define screens fwFontScreens
#define mainScreen fwFontMainScreen
#define buttonWithTitle fwFontButton
#define fontWithName fwNamedFont
#define systemFontOfSize fwSystemFont
#define main wsd_entry_point
#import "wsd.m"
#undef main
#undef systemFontOfSize
#undef fontWithName
#undef buttonWithTitle
#undef mainScreen
#undef screens
#undef NSApp

_Static_assert(FW_WSD_CAP_FONT == 0x100u && FW_WSD_CAP_COLOR == 0x10u, "independent picker capabilities");
_Static_assert(offsetof(struct fw_font_request, font) == 20 && offsetof(struct fw_font_event, font) == 12 &&
               offsetof(struct fw_font_value, face) == 12, "font wire offsets");

@interface FontPicker : FWNativeFont
@end
@implementation FontPicker
- (NSFontManager *)fontManager { assert(!NSApp); return (id)fakeManager; }
- (void)expire { deadline = now_ns(); [self step]; }
@end
@interface FontRoot : WsdWindow
@end
@implementation FontRoot
- (void)destroy { assert(!self.window.attachedSheet); self.window = nil; }
@end

static const uint64_t token = 0x10000000aull;
static const uint32_t hwnd = 0x20047;
static struct fw_font_request initial = {token, hwnd, 8, 18, {125, 600, 1}};
static const struct fw_color_request color = {token, 0, 0x345678};

@interface FontClient : WsdClient
@property int peer;
@property BOOL blocked;
@end
@implementation FontClient
- (instancetype)init
{
    if ((self = [super init])) {
        int pair[2], on = 1;
        assert(!socketpair(AF_UNIX, SOCK_STREAM, 0, pair));
        self.fd = pair[0];
        self.peer = pair[1];
        assert(!setsockopt(self.fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on)));
        assert(!fcntl(self.peer, F_SETFL, O_NONBLOCK));
        self.windows = [NSMutableDictionary dictionary];
        self.inbuf = [NSMutableData data];
        self.outbuf = [NSMutableData data];
    }
    return self;
}
- (void)flush { if (!self.blocked) [super flush]; }
- (FWNativeFont *)newFontRequest:(const struct fw_font_request *)request
{
    return [[FontPicker alloc] initWithFontRequest:request client:self];
}
- (FontRoot *)root:(uint32_t)slot
{
    FontRoot *w = [FontRoot new];
    w.client = self;
    w.windowId = slot;
    w.surface = (struct fw_surface){0x100000000ull + slot, hwnd, slot};
    FontWindow *window = [FontWindow new];
    window.visible = YES;
    w.window = (id)window;
    self.windows[@(slot)] = w;
    return w;
}
- (void)message:(uint32_t)type bytes:(const void *)bytes length:(uint32_t)length
{
    struct wsd_hdr h = {type, length};
    NSMutableData *data = [NSMutableData dataWithBytes:&h length:sizeof(h)];
    [data appendBytes:bytes length:length];
    assert(write(self.peer, data.bytes, data.length) == data.length);
    [self readable];
    assert(!self.inbuf.length && !fw_menu_dispatch_depth);
}
- (void)reply:(uint32_t)type bytes:(void *)bytes length:(uint32_t)length
{
    struct wsd_hdr h;
    assert(read(self.peer, &h, sizeof(h)) == sizeof(h));
    assert(h.type == type && h.len == length);
    assert(read(self.peer, bytes, length) == length);
}
- (void)silence
{
    char byte;
    assert(read(self.peer, &byte, 1) == -1 && errno == EAGAIN);
}
- (void)expect:(uint32_t)status token:(uint64_t)identifier value:(struct fw_font_value)value
{
    struct fw_font_event e;
    [self reply:FW_WSD_FONT_EVENT bytes:&e length:sizeof(e)];
    assert(e.status == status && e.token == identifier && !memcmp(&e.font, &value, sizeof(value)));
}
- (void)expect:(uint32_t)status { [self expect:status token:token value:(struct fw_font_value){0}]; }
- (void)done
{
    [self close];
    assert(!self.nativeFont && !self.nativeColors.count);
    assert(!close(self.peer));
}
@end

static void hello(FontClient *c, BOOL labels)
{
    struct { struct wsd_hello h; uint32_t query; } request = {{WSD_PROTOCOL_VERSION, 42}, FW_WSD_CAP_QUERY};
    struct { struct wsd_hello_reply h; uint32_t caps; } reply = {0};
    [c message:WSD_HELLO bytes:&request length:sizeof(request.h)];
    [c reply:WSD_EV_HELLO bytes:&reply length:sizeof(reply.h)]; [c silence];
    [c message:WSD_HELLO bytes:&request length:sizeof(request)];
    [c reply:WSD_EV_HELLO bytes:&reply length:sizeof(reply)]; [c silence];
    assert(!!(reply.caps & FW_WSD_CAP_COLOR) == labels && !!(reply.caps & FW_WSD_CAP_FONT) == labels);
    assert(reply.caps & FW_WSD_CAP_ALERT);
}
static FontPicker *begin(FontClient *c, struct fw_font_request r)
{
    [c message:FW_WSD_FONT_BEGIN bytes:&r length:sizeof(r)];
    return (id)c.nativeFont;
}
static void end(FontClient *c, uint32_t type, uint64_t identifier)
{
    struct fw_color_key key = {identifier};
    [c message:type bytes:&key length:sizeof(key)];
    [c silence];
}
static FontPicker *show(FontClient *c, struct fw_font_request r)
{
    FontPicker *p = begin(c, r);
    assert(p && fw_active_color == p && !testPanel.visible);
    [p step]; [c expect:FW_FONT_SHOWN]; [c silence];
    assert(testPanel.visible && testPanel.enabled && !testPanel.becomesKeyOnlyIfNeeded && !testPanel.hidesOnDeactivate);
    assert(fakeManager.enabled && fakeManager.target == p && fakeManager.action == @selector(changeFont:) && !fakeManager.multiple);
    assert(testPanel.ok.target == p && testPanel.cancel.target == p);
    assert([testPanel.ok.title isEqualToString:@"确定"] && [testPanel.ok.keyEquivalent isEqualToString:@"\r"]);
    assert([testPanel.cancel.title isEqualToString:@"取消"] && [testPanel.cancel.keyEquivalent isEqualToString:@"\033"]);
    assert(testPanel.ok.action == @selector(ok:) && testPanel.cancel.action == @selector(cancel:));
    assert(!([p validModesForFontPanel:(id)testPanel] & NSFontPanelModeMaskAllEffects));
    return p;
}
static void restored(void)
{
    assert(!fw_active_color && !testPanel.visible && !testPanel.sheetParent);
    if (testPanel.accessoryReset == RetainAccessory) {
        assert(testPanel.accessoryView.hidden && !testPanel.ok.target && !testPanel.cancel.target);
    } else if (testPanel.accessoryReset == ReplaceWithPlaceholder) {
        assert(testPanel.accessoryView && !testPanel.accessoryView.subviews.count && !NSHeight(testPanel.accessoryView.frame));
    } else assert(!testPanel.accessoryView);
    assert(!testPanel.enabled && testPanel.becomesKeyOnlyIfNeeded && testPanel.hidesOnDeactivate && testPanel.level == 7);
    assert(fakeManager.target == app && fakeManager.action == @selector(activate) && !fakeManager.enabled);
    assert(fakeManager.selectedFont == previous && fakeManager.multiple == (previous != nil));
}
static void change(FontChoice *font)
{
    fakeManager.next = font;
    [(FontPicker *)fakeManager.target changeFont:(id)fakeManager];
}
static void confirm(FontClient *c, NSString *name, uint32_t size, uint32_t weight, uint32_t italic)
{
    struct fw_font_value expected = {size, weight, italic};
    assert(name.length < 32);
    [name getCharacters:expected.face range:NSMakeRange(0, name.length)];
    FontButton *button = testPanel.ok;
    [(FontPicker *)button.target ok:button];
    [c expect:FW_FONT_CHOSEN token:token value:expected];
    assert(!button.target);
    [c silence]; restored();
}

/* Exercise actual NSView resizing in isolation. No NSWindow or NSApplication. */
static void button_layout(FontClient *c)
{
    FontPicker *p = show(c, initial);
    NSView *row = testPanel.accessoryView;
    assert(!row.window && row.subviews.count == 2 && row.autoresizingMask == NSViewWidthSizable);
    assert(row.intrinsicContentSize.width == NSViewNoIntrinsicMetric && row.fittingSize.height == 36);
    assert(row.intrinsicContentSize.height == row.fittingSize.height && row.fittingSize.width < 220);
    for (NSNumber *width in @[@480, @164, @148, @116, @82, @300]) {
        [row setFrameSize:NSMakeSize(width.doubleValue, row.fittingSize.height)];
        [row layoutSubtreeIfNeeded];
        NSRect a = testPanel.cancel.frame, b = testPanel.ok.frame;
        assert(NSContainsRect(row.bounds, a) && NSContainsRect(row.bounds, b));
        assert(NSMinX(a) >= 6 && NSMaxX(a) < NSMinX(b) && NSMaxX(b) <= NSWidth(row.bounds) - 6);
        assert(NSWidth(a) <= 82 && NSWidth(b) <= 54 && NSHeight(a) == 24 && NSHeight(b) == 24);
        if (width.doubleValue >= row.fittingSize.width) assert(NSWidth(a) == 82 && NSWidth(b) == 54);
    }
    [p cancel:testPanel.cancel]; [c expect:FW_FONT_CANCELLED]; restored();
}

static void reopen(FontClient *c)
{
    struct fw_font_request r = {.token = token, .font = {120, 400, 0}};
    testPanel.accessoryReset = RetainAccessory;
    FontPicker *old = show(c, r);
    NSView *retired = testPanel.accessoryView;
    FontButton *oldOK = testPanel.ok;
    change(choice(@"Helvetica", 12, 5, 0));
    testPanel.pendingEdit = choice(@"Helvetica", 18, 5, 0); /* no second changeFont: */
    testPanel.vetoEdit = YES;
    [old ok:oldOK]; [c silence]; assert(testPanel.visible && testPanel.pendingEdit);
    testPanel.vetoEdit = NO;
    confirm(c, @"Helvetica", 180, 400, 0);
    assert(testPanel.accessoryView == retired);
    app.keyWindow = c.windows[@1].window;
    FontPicker *owned = show(c, initial);
    assert(testPanel.sheetParent == (id)app.keyWindow && testPanel.accessoryView != retired);
    [old ok:oldOK]; [owned ok:oldOK]; [c silence];
    [owned cancel:testPanel.cancel]; [c expect:FW_FONT_CANCELLED]; restored();
    app.keyWindow = nil;
    testPanel.accessoryReset = ClearAccessory;
    NSView *foreign = [NSView new];
    testPanel.accessoryView = foreign;
    [begin(c, initial) step]; [c expect:FW_FONT_FAILED]; assert(testPanel.accessoryView == foreign);
    testPanel.accessoryView = nil;
    FontPicker *p = show(c, initial);
    testPanel.accessoryView = foreign; /* replacement during a live request */
    [p step]; [c expect:FW_FONT_CANCELLED]; assert(testPanel.accessoryView == foreign);
    testPanel.accessoryView = nil; restored();
    p = show(c, initial);
    testPanel.onCommit = ^{ [p cancel:nil]; };
    [p ok:testPanel.ok]; [c expect:FW_FONT_CANCELLED]; [c silence]; restored();
    testPanel.onCommit = nil;
}

static void placeholder(FontClient *c)
{
    /* Real NSFontPanel returned a fresh empty NSView synchronously on each
     * reset. A different but indistinguishable NSView must remain foreign. */
    testPanel.accessoryReset = ReplaceWithPlaceholder;
    struct fw_font_request r = {.token = token, .font = {120, 400, 0}};
    show(c, r);
    NSView *buttons = testPanel.accessoryView;
    confirm(c, @"Default", 120, 400, 0);
    NSView *first = testPanel.accessoryView;
    assert(first != buttons);
    app.keyWindow = c.windows[@1].window;
    FontPicker *p = show(c, initial);
    assert(testPanel.sheetParent == (id)app.keyWindow);
    [p cancel:testPanel.cancel]; [c expect:FW_FONT_CANCELLED]; restored();
    app.keyWindow = nil;
    NSView *second = testPanel.accessoryView;
    assert(first != second);
    NSView *foreign = [[NSView alloc] initWithFrame:second.frame];
    for (NSView *other in @[foreign, first]) {
        testPanel.accessoryView = other;
        [begin(c, initial) step]; [c expect:FW_FONT_FAILED];
        assert(testPanel.accessoryView == other && !testPanel.visible);
    }
    testPanel.accessoryView = second;
    testPanel.accessoryReset = ClearAccessory;
    show(c, initial); end(c, FW_WSD_FONT_END, token); restored();
}

static void validation(FontClient *c)
{
    [c message:FW_WSD_FONT_BEGIN bytes:&initial length:sizeof(struct fw_color_key) - 1]; [c silence];
    for (unsigned i = 0; i < 16; ++i) {
        struct fw_font_request r = initial;
        unsigned length = sizeof(r);
        switch (i) {
        case 0: r.token = 0; break;
        case 1: --length; break;
        case 2: ++length; break;
        case 3: r.font.italic = 2; break;
        case 4: r.font.weight = 1001; break;
        case 5: r.font.size = 0; break;
        case 6: r.font.size = UINT32_MAX; r.min_size = r.max_size = 0; break;
        case 7: r.min_size = 0; break;
        case 8: r.min_size = 19; break;
        case 9: r.max_size = UINT32_MAX; break;
        case 10: r.font.size = 79; break;
        case 11: r.font.size = 181; break;
        case 12: memset(r.font.face, 'a', sizeof(r.font.face)); break;
        case 13: r.font.face[0] = 0xd800; break;
        case 14: r.font.face[0] = 0xdc00; break;
        case 15: r.owner++; break;
        }
        uint8_t bytes[sizeof(r) + 2] = {0}; /* deliberately unaligned, including the oversized request */
        memcpy(bytes + 1, &r, sizeof(r));
        [c handle:FW_WSD_FONT_BEGIN data:bytes + 1 len:length];
        [c expect:FW_FONT_FAILED token:r.token value:(struct fw_font_value){0}];
        assert(!c.nativeFont); restored();
    }
    [c root:2]; /* ambiguous HWND */
    assert(!begin(c, initial)); [c expect:FW_FONT_FAILED]; [c.windows removeObjectForKey:@2];
    [begin(c, initial) expire]; [c expect:FW_FONT_FAILED];
    testPanel.visible = YES;
    [begin(c, initial) step]; [c expect:FW_FONT_FAILED]; assert(testPanel.visible); testPanel.visible = NO;
    testPanel.accessoryView = [NSView new];
    [begin(c, initial) step]; [c expect:FW_FONT_FAILED]; assert(testPanel.accessoryView); testPanel.accessoryView = nil;
    testPanel.invisible = YES;
    FontPicker *pending = begin(c, initial);
    [pending step]; [c silence]; [pending checkDelivery]; [c expect:FW_FONT_FAILED];
    testPanel.invisible = NO;
    app.modalWindow = (id)testPanel;
    [begin(c, initial) step]; [c expect:FW_FONT_FAILED]; app.modalWindow = nil;
    g_cursor_menu_depth = 1;
    [begin(c, initial) step]; [c expect:FW_FONT_FAILED]; g_cursor_menu_depth = 0;
    [c silence]; restored();
}

static void arbitration(FontClient *a, FontClient *b)
{
    FontPicker *p = begin(a, initial);
    assert(p && !begin(b, initial)); [b expect:FW_FONT_FAILED];
    [a message:FW_WSD_COLOR_BEGIN bytes:&color length:sizeof(color)];
    struct fw_color_event rgb;
    [a reply:FW_WSD_COLOR_EVENT bytes:&rgb length:sizeof(rgb)];
    assert(rgb.status == FW_COLOR_FAILED && rgb.token == token && !rgb.color);
    end(a, FW_WSD_COLOR_END, token); end(b, FW_WSD_FONT_END, token);
    end(a, FW_WSD_FONT_END, token + 1);
    [a message:FW_WSD_FONT_END bytes:&initial length:sizeof(initial)];
    assert(a.nativeFont == p && fw_active_color == p);
    end(a, FW_WSD_FONT_END, token); end(a, FW_WSD_FONT_END, token); [p step]; [a silence]; restored();

    [a message:FW_WSD_COLOR_BEGIN bytes:&color length:sizeof(color)];
    FWNativeColor *picker = a.nativeColors[@(token)];
    assert(picker && fw_active_color == picker);
    assert(!begin(a, initial)); [a expect:FW_FONT_FAILED];
    assert(!begin(b, initial)); [b expect:FW_FONT_FAILED];
    end(a, FW_WSD_FONT_END, token); assert(fw_active_color == picker);
    end(a, FW_WSD_COLOR_END, token); restored();
}

static void owned(FontClient *a, FontClient *b)
{
    WsdWindow *root = a.windows[@1];
    app.keyWindow = b.windows[@1].window;
    [begin(a, initial) step]; [a expect:FW_FONT_FAILED];
    app.keyWindow = root.window;
    FontPicker *p = show(a, initial);
    assert(testPanel.sheetParent == (id)root.window && fakeManager.selectedFont.pointSize == 12.5);
    assert([fakeManager.selectedFont.familyName isEqualToString:@"FW_FONT_PRIVATE中🍷"]);
    assert(fakeManager.selectedFont.traits == (NSBoldFontMask | NSItalicFontMask));
    [p ok:nil]; [p ok:[NSObject new]]; [p changeFont:(id)app]; [p checkDelivery]; [a silence];
    assert(!begin(b, initial)); [b expect:FW_FONT_FAILED];
    void (^late)(NSModalResponse) = testPanel.completion;
    change(choice(@"Family中🍷", 13.75, 7, NSItalicFontMask)); [a silence];
    confirm(a, @"Family中🍷", 138, 600, 1);
    app.keyWindow = nil;
    show(b, initial); late(NSModalResponseOK); [p cancel:nil]; [a silence]; [b silence];
    [testPanel.sheetParent endSheet:testPanel returnCode:NSModalResponseOK];
    [b expect:FW_FONT_CANCELLED]; restored();
    show(a, initial); [(FontWindow *)(id)root.window loseWindow]; [a expect:FW_FONT_CANCELLED]; restored();
    p = show(a, initial);
    root.surface = (struct fw_surface){99, hwnd, 1}; /* recycled HWND */
    [p ok:testPanel.ok]; [a expect:FW_FONT_CANCELLED]; restored();
    p = show(a, initial); root.minimizedOut = YES; [p step]; root.minimizedOut = NO;
    [a expect:FW_FONT_CANCELLED]; restored();
    p = show(a, initial); [a.windows removeObjectForKey:@1]; [p step]; a.windows[@1] = root;
    [a expect:FW_FONT_CANCELLED]; restored();
    show(a, initial); change(choice(@"Short", 5, -1, 0)); confirm(a, @"Short", 80, 100, 0);
    show(a, initial); change(choice(@"Tall", 30, 30, NSBoldFontMask)); confirm(a, @"Tall", 180, 900, 0);
    show(a, initial); assert(!shutdown(a.peer, SHUT_WR)); [a readable];
    assert(a.dead); [a done]; restored(); /* EOF detaches before destroying the owner */
}

static void ownerless(FontClient *c)
{
    struct fw_font_request r = {.token = token, .font = {120, 0, 0}};
    app.running = NO;
    FontPicker *p = begin(c, r);
    [p step]; [c silence]; assert(!testPanel.visible && fakeManager.target == app);
    app.running = YES;
    /* Let the inherited main-queue start present this one, not a manual step. */
    uint64_t until = now_ns() + NSEC_PER_SEC;
    while (!testPanel.visible && now_ns() < until) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false);
    [c expect:FW_FONT_SHOWN];
    assert(!testPanel.sheetParent && testPanel.visible && app.active);
    confirm(c, @"Default", 120, 400, 0);
    r.font.weight = 1000;
    [@"Exact" getCharacters:r.font.face range:NSMakeRange(0, 5)];
    show(c, r); confirm(c, @"Exact", 120, 700, 0);
    show(c, r);
    NSString *prefix = [@"" stringByPaddingToLength:30 withString:@"x" startingAtIndex:0];
    FontChoice *longName = choice(nil, 42.5, 10, 0);
    longName.fontName = [prefix stringByAppendingString:@"🍷tail"];
    change(longName); confirm(c, prefix, 425, 800, 0);
    show(c, r); [testPanel loseWindow]; [c expect:FW_FONT_CANCELLED]; restored();
    p = show(c, r); [p cancel:testPanel.cancel]; [c expect:FW_FONT_CANCELLED]; restored();
    p = show(c, r); testPanel.visible = NO; [p step]; [c expect:FW_FONT_CANCELLED]; restored();
    p = show(c, r); change(choice(@"Bad", NAN, 5, 0)); [p ok:testPanel.ok];
    [c expect:FW_FONT_CANCELLED]; restored();
    show(c, r); change(nil); [c expect:FW_FONT_CANCELLED]; restored();
    show(c, r); end(c, FW_WSD_FONT_END, token); restored();
    show(c, r); assert(!begin(c, r)); [c expect:FW_FONT_CANCELLED]; restored();
    previous = fakeManager.selectedFont = nil;
    fakeManager.multiple = NO;
    show(c, r); assert(testPanel.panelFont && !fakeManager.selectedFont);
    testPanel.pendingEdit = choice(@"New", 18, 9, NSItalicFontMask);
    confirm(c, @"New", 180, 700, 1);
    c.blocked = YES;
    p = begin(c, r); [p step]; [c silence]; [p checkDelivery]; restored();
    c.blocked = NO; [c flush]; [c expect:FW_FONT_SHOWN]; [c expect:FW_FONT_CANCELLED]; [c silence];
    c.blocked = YES;
    p = begin(c, r); [p step]; [p ok:testPanel.ok]; [c silence]; restored();
    c.blocked = NO; [c flush]; [c expect:FW_FONT_SHOWN]; [c expect:FW_FONT_CANCELLED]; [c silence];
    p = begin(c, r); assert(!shutdown(c.fd, SHUT_WR)); [p step]; /* synchronous send failure */
    assert(c.dead); [c done]; restored();
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        assert(!NSApp && NSThread.isMainThread);
        app = [FontApp new]; app.running = YES;
        FontClient *a = [FontClient new];
        [a root:1];
        if (argc == 2 && !strcmp(argv[1], "--missing-label")) {
            hello(a, NO); assert(!begin(a, initial)); [a expect:FW_FONT_FAILED]; [a done];
            return 0;
        }
        hello(a, YES);
        testPanel = [FontWindow new];
        testPanel.level = 7;
        testPanel.becomesKeyOnlyIfNeeded = testPanel.hidesOnDeactivate = YES;
        fakeManager = [FontManager new];
        fakeManager.target = app;
        fakeManager.action = @selector(activate);
        previous = choice(@"Prior", 11, 5, 0);
        [fakeManager setSelectedFont:previous isMultiple:YES];
        NSString *name = @"FW_FONT_PRIVATE中🍷";
        [name getCharacters:initial.font.face range:NSMakeRange(0, name.length)];
        FontClient *b = [FontClient new]; [b root:1];
        validation(a); button_layout(a); reopen(a); placeholder(a); arbitration(a, b); owned(a, b); ownerless(b);
        assert(!NSApp && !g_cursor_owner && !g_relative_global);
        puts("fex-font-picker: PASS (headless WSD, layout, editor commit, accessory identity, owner, delivery, RGB exclusion)");
    }
    return 0;
}

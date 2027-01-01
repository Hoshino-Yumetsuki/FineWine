/* SPDX-License-Identifier: LGPL-2.1-or-later
 * AppKit routing and the text provider are local to this process. No posted events,
 * real windows, system pasteboard or socket. Capture the actual serialized WSD frames. */
#import <Cocoa/Cocoa.h>
#include <assert.h>

@interface PasteFixture : NSObject
@property(getter=isActive) BOOL active;
@property(getter=isKeyWindow) BOOL key;
@property(getter=isVisible) BOOL visible;
@property(getter=isOnActiveSpace) BOOL onActiveSpace;
@property(getter=isMiniaturized) BOOL miniaturized;
@property CGFloat alphaValue;
@property NSWindowOcclusionState occlusionState;
@property NSInteger windowNumber;
@property NSInteger changeCount;
@property NSResponder *firstResponder;
@property NSEvent *currentEvent;
@property NSString *text;
@property NSString *replacement;
@property BOOL offersText;
@property(copy) void (^onRead)(void);
@end
static PasteFixture *fixture;
static unsigned reads, contentReads;

static void setBoard(NSString *text, BOOL offersText) {
    fixture.text = text;
    fixture.offersText = offersText;
    ++fixture.changeCount;
}

@implementation PasteFixture
+ (instancetype)generalPasteboard { ++reads; return fixture; }
- (NSPasteboardType)availableTypeFromArray:(NSArray *)types {
    assert([types isEqual:@[NSPasteboardTypeString]]);
    ++contentReads;
    return self.offersText ? NSPasteboardTypeString : nil;
}
- (NSString *)stringForType:(NSPasteboardType)type {
    assert([type isEqual:NSPasteboardTypeString]);
    ++contentReads;
    NSString *text = self.text;
    if (self.replacement) {
        setBoard(self.replacement, YES);
        self.replacement = nil;
    }
    if (self.onRead) self.onRead();
    return text;
}
@end

#define NSApp ((NSApplication *)(id)fixture)
#define NSPasteboard PasteFixture
#define main wsd_entry_point
#import "wsd.m"
#undef main
#undef NSPasteboard
#undef NSApp

@interface PasteView : WsdView
@end
@implementation PasteView
- (NSWindow *)window { return (NSWindow *)(id)fixture; }
@end

static NSMutableArray<NSData *> *frames;
static uint64_t lastImport;
@interface PasteClient : WsdClient
@end
@implementation PasteClient
- (void)flush {
    [frames addObject:self.outbuf];
    self.outbuf = [NSMutableData data];
}
@end

/* Only construct events. Never submit them to AppKit or the HID system. */
static NSEvent *key(CGKeyCode code, CGEventFlags flags, BOOL down, BOOL repeat, CGEventSourceStateID state, pid_t pid) {
    CGEventSourceRef source = CGEventSourceCreate(state);
    CGEventRef cg = CGEventCreateKeyboardEvent(source, code, down);
    if (code == kVK_Control) CGEventSetType(cg, kCGEventFlagsChanged);
    CGEventSetIntegerValueField(cg, kCGKeyboardEventKeyboardType, 0);
    CGEventSetFlags(cg, flags);
    CGEventSetIntegerValueField(cg, kCGKeyboardEventAutorepeat, repeat);
    CGEventSetIntegerValueField(cg, kCGEventSourceUnixProcessID, pid);
    NSEvent *e = [NSEvent eventWithCGEvent:cg];
    CFRelease(cg);
    CFRelease(source);
    return e;
}

static void chord(CGKeyCode code, NSData *press, NSData *release) {
    assert(frames.count == 4);
    for (unsigned i = 0; i < 4; ++i) {
        const struct wsd_hdr *h = frames[i].bytes;
        const struct wsd_ev_key *k = (const void *)(h + 1);
        NSData *expected = i == 1 ? press : i == 2 ? release : nil;
        NSUInteger extra = expected.length;
        assert(h->type == WSD_EV_KEY && h->len == sizeof(*k) + extra && frames[i].length == sizeof(*h) + h->len);
        assert(k->window_id == 7 && k->mac_keycode == (i == 1 || i == 2 ? code : kVK_Control));
        assert(k->modifiers == (i < 3 ? NSEventModifierFlagControl >> 16 : 0));
        assert(k->flags == ((i < 2 ? WSD_KEY_DOWN : 0) | (code == kVK_ANSI_V && extra ? WSD_KEY_PASTE : 0)));
        if (extra) assert(!memcmp(k + 1, expected.bytes, extra));
        if (k->flags & WSD_KEY_PASTE) lastImport = k->time_ns;
    }
    [frames removeAllObjects];
}

static void imported(WsdClient *client, uint64_t stamp) {
    [client handle:FW_WSD_PASTE_IMPORTED data:(const uint8_t *)&stamp len:sizeof(stamp)];
    assert(!frames.count);
}

static void commandKey(PasteView *view, CGKeyCode code, NSData *expected) {
    const CGEventSourceStateID hid = kCGEventSourceStateHIDSystemState;
    fixture.currentEvent = key(code, kCGEventFlagMaskCommand, YES, NO, hid, 0);
    assert([view performKeyEquivalent:fixture.currentEvent]);
    [view keyUp:(fixture.currentEvent = key(code, kCGEventFlagMaskCommand, NO, NO, hid, 0))];
    chord(code, expected, nil);
}

static void sendControlKey(PasteView *view, CGKeyCode code) {
    const CGEventSourceStateID hid = kCGEventSourceStateHIDSystemState;
    const CGEventFlags ctrl = kCGEventFlagMaskControl;
    NSEvent *down = key(code, ctrl, YES, NO, hid, 0);
    NSEvent *up = key(code, ctrl, NO, NO, hid, 0);
    [view flagsChanged:(fixture.currentEvent = key(kVK_Control, ctrl, YES, NO, hid, 0))];
    [view keyDown:(fixture.currentEvent = down)];
    [view keyUp:(fixture.currentEvent = up)];
    [view flagsChanged:(fixture.currentEvent = key(kVK_Control, 0, NO, NO, hid, 0))];
    /* Unlike translated chords, ordinary keys also forward their UTF-8 characters. */
    chord(code, [down.characters dataUsingEncoding:NSUTF8StringEncoding],
                [up.characters dataUsingEncoding:NSUTF8StringEncoding]);
}

static void localEdit(PasteView *view, CGKeyCode code, BOOL command, NSString *old, NSData *fresh) {
    setBoard(old, YES);
    unsigned before = contentReads;
    if (command) commandKey(view, code, nil);
    else sendControlKey(view, code);
    commandKey(view, kVK_ANSI_V, nil);
    commandKey(view, kVK_ANSI_V, nil);
    assert(contentReads == before);

    setBoard(@"new", YES);
    commandKey(view, kVK_ANSI_V, fresh);
    assert(contentReads > before);
    imported(view.ww.client, lastImport);
    before = contentReads;
    commandKey(view, kVK_ANSI_V, nil);
    assert(contentReads == before);
}

int main(void) {
    @autoreleasepool {
        unsetenv("FINEWINE_COMMAND_SHORTCUTS");
        frames = [NSMutableArray array];
        PasteClient *client = [PasteClient new];
        client.outbuf = [NSMutableData data];
        WsdWindow *window = [WsdWindow new];
        window.client = client;
        window.windowId = 7;
        PasteView *view = [[PasteView alloc] initWithFrame:NSZeroRect];
        view.owner = window;
        window.view = view;
        fixture = [PasteFixture new];
        window.window = view.window;
        fixture.active = fixture.key = fixture.visible = YES;
        fixture.onActiveSpace = YES;
        fixture.alphaValue = 1;
        fixture.occlusionState = NSWindowOcclusionStateVisible;
        fixture.firstResponder = view;
        setBoard(@"A\n\u03b2\r\U0001d11e\r\nx", YES);
        const unichar normalized[] = {'A','\r','\n',0x03b2,'\r','\n',0xd834,0xdd1e,'\r','\n','x',0};
        const CGEventSourceStateID hid = kCGEventSourceStateHIDSystemState;
        const CGEventFlags cmd = kCGEventFlagMaskCommand;
        NSEvent *v = key(kVK_ANSI_V, cmd, YES, NO, hid, 0);
        fixture.currentEvent = v;
        fixture.windowNumber = v.windowNumber;
        assert([view performKeyEquivalent:v]);
        chord(kVK_ANSI_V, [NSData dataWithBytes:normalized length:sizeof(normalized)], nil);
        [view keyDown:(fixture.currentEvent = key(kVK_ANSI_V, cmd, YES, YES, hid, 0))];
        [view keyUp:(fixture.currentEvent = key(kVK_ANSI_V, cmd, NO, NO, hid, 0))];
        assert(reads == 1 && !frames.count && !window.heldKeys.count);

        /* Keep the text available throughout the negative cases. */
        setBoard(@"private", YES);
        g_injecting = YES;
        [view keyDown:(fixture.currentEvent = v)];
        g_injecting = NO;
        fixture.active = NO;
        [view keyDown:v];
        fixture.active = YES;
        fixture.key = NO;
        [view keyDown:v];
        fixture.key = YES;
        fixture.firstResponder = nil;
        [view keyDown:v];
        fixture.firstResponder = view;
        fixture.windowNumber++;
        [view keyDown:v];
        fixture.windowNumber--;
        fixture.currentEvent = nil;
        [view keyDown:v];
        [view keyDown:(fixture.currentEvent = key(kVK_ANSI_V, cmd, YES, NO, hid, getpid()))];
        [view keyDown:(fixture.currentEvent = key(kVK_ANSI_V, cmd, YES, NO, kCGEventSourceStateCombinedSessionState, 0))];
        [view keyDown:(fixture.currentEvent = key(kVK_ANSI_V, cmd | kCGEventFlagMaskShift, YES, NO, hid, 0))];
        [view keyDown:(fixture.currentEvent = key(kVK_ANSI_V, kCGEventFlagMaskControl, YES, NO, hid, 0))];
        setenv("FINEWINE_COMMAND_SHORTCUTS", "0", 1);
        [view keyDown:(fixture.currentEvent = v)];
        unsetenv("FINEWINE_COMMAND_SHORTCUTS");
        assert(reads == 1);
        [frames removeAllObjects];

        setBoard(nil, NO);
        [view keyDown:v];
        chord(kVK_ANSI_V, nil, nil);
        setBoard(@"", YES);
        [view keyDown:v];
        chord(kVK_ANSI_V, nil, nil);
        NSString *prefix = [@"" stringByPaddingToLength:2033 withString:@"a" startingAtIndex:0];
        setBoard([prefix stringByAppendingString:@"\n"], YES);
        [view keyDown:v];
        chord(kVK_ANSI_V, [[prefix stringByAppendingString:@"\r\n\0"] dataUsingEncoding:NSUTF16LittleEndianStringEncoding], nil);
        for (NSString *invalid in @[[prefix stringByAppendingString:@"\nx"], [prefix stringByAppendingString:@"xxx"],
                                    @"a\0b", [NSString stringWithCharacters:(unichar[]){0xd800} length:1],
                                    [NSString stringWithCharacters:(unichar[]){0xdc00} length:1]]) {
            setBoard(invalid, YES);
            [view keyDown:v];
            assert(!frames.count);
        }
        setBoard(nil, YES); /* Promised text failed to materialize. */
        [view keyDown:v];
        assert(!frames.count);

        /* Older Mac contents must neither overwrite a guest edit nor suppress local paste. */
        NSData *fresh = [@"new\0" dataUsingEncoding:NSUTF16LittleEndianStringEncoding];
        setBoard(@"new", YES);
        commandKey(view, kVK_ANSI_V, fresh);
        uint64_t first = lastImport;
        /* A refusal, busy clipboard or missing reply must leave the text retryable. */
        commandKey(view, kVK_ANSI_V, fresh);
        assert(first != lastImport);
        imported([PasteClient new], lastImport);
        imported(client, first);
        commandKey(view, kVK_ANSI_V, fresh);
        imported(client, lastImport);
        commandKey(view, kVK_ANSI_V, nil);

        /* A delayed success cannot supersede a newer Windows copy. */
        setBoard(@"new", YES);
        commandKey(view, kVK_ANSI_V, fresh);
        setBoard(@"newer", YES);
        commandKey(view, kVK_ANSI_C, nil);
        imported(client, lastImport);
        commandKey(view, kVK_ANSI_V, nil);

        for (NSString *old in @[@"old", [prefix stringByAppendingString:@"xxx"], @"a\0b"]) {
            localEdit(view, kVK_ANSI_X, YES, old, fresh);
            localEdit(view, kVK_ANSI_C, YES, old, fresh);
            localEdit(view, kVK_ANSI_C, NO, old, fresh);
            localEdit(view, kVK_ANSI_X, NO, old, fresh);
        }

        /* A Mac copy can also precede the very first paste after cutting in Windows. */
        setBoard(@"older", YES);
        commandKey(view, kVK_ANSI_X, nil);
        setBoard(@"first", YES);
        commandKey(view, kVK_ANSI_V, [@"first\0" dataUsingEncoding:NSUTF16LittleEndianStringEncoding]);

        /* The provider returns the old value after a different owner replaces the board. */
        setBoard(@"obsolete", YES);
        fixture.replacement = @"replacement";
        [view keyDown:(fixture.currentEvent = v)];
        assert(!fixture.replacement && !frames.count && !window.heldKeys.count);
        [view keyDown:(fixture.currentEvent = key(kVK_ANSI_V, cmd, YES, YES, hid, 0))];
        [view keyUp:(fixture.currentEvent = key(kVK_ANSI_V, cmd, NO, NO, hid, 0))];
        assert(!frames.count && !window.heldKeys.count);
        commandKey(view, kVK_ANSI_V, [@"replacement\0" dataUsingEncoding:NSUTF16LittleEndianStringEncoding]);

        /* A hidden target must not sample the board. Losing it in a nested
         * provider callback must also suppress the remainder of the chord. */
        void (^changes[])(BOOL) = {
            ^(BOOL lost) { fixture.key = !lost; },
            ^(BOOL lost) { fixture.visible = !lost; },
            ^(BOOL lost) { fixture.onActiveSpace = !lost; },
            ^(BOOL lost) { fixture.miniaturized = lost; },
            ^(BOOL lost) { fixture.alphaValue = lost ? 0 : 1; },
            ^(BOOL lost) { fixture.occlusionState = lost ? 0 : NSWindowOcclusionStateVisible; },
            ^(BOOL lost) { window.minimizedOut = lost; },
            ^(BOOL lost) { window.pendingHide = lost; },
        };
        for (unsigned i = 0; i < sizeof(changes) / sizeof(changes[0]); ++i) {
            void (^change)(BOOL) = changes[i];
            unsigned before = reads;
            setBoard(@"new", YES);
            change(YES);
            [view keyDown:(fixture.currentEvent = v)];
            [view keyUp:(fixture.currentEvent = key(kVK_ANSI_V, cmd, NO, NO, hid, 0))];
            chord(kVK_ANSI_V, nil, nil);
            assert(reads == before);
            change(NO);
            fixture.onRead = ^{ change(YES); };
            [view keyDown:(fixture.currentEvent = v)];
            fixture.onRead = nil;
            assert(reads == before + 1 && !frames.count && !window.heldKeys.count);
            change(NO);
            [view keyDown:(fixture.currentEvent = key(kVK_ANSI_V, cmd, YES, YES, hid, 0))];
            [view keyUp:(fixture.currentEvent = key(kVK_ANSI_V, cmd, NO, NO, hid, 0))];
            assert(!frames.count && !window.heldKeys.count);
            commandKey(view, kVK_ANSI_V, fresh);
        }
        puts("WSD focused text paste: PASS");
    }
    return 0;
}

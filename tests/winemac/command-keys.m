/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Exercise both implementations at their output boundary. Events never leave this process. */
#import "FineWineMacKeys.h"
#include <assert.h>

static const NSUInteger cmd = NSEventModifierFlagCommand | NX_DEVICELCMDKEYMASK;
static const NSUInteger right = NSEventModifierFlagCommand | NX_DEVICERCMDKEYMASK;
static const NSUInteger ctrl = NSEventModifierFlagControl | NX_DEVICELCTLKEYMASK;
static const NSUInteger shift = NSEventModifierFlagShift | NX_DEVICERSHIFTKEYMASK;
static const NSUInteger opt = NSEventModifierFlagOption | NX_DEVICELALTKEYMASK;
static struct { unsigned code; BOOL down; NSUInteger mods; } keys[64];
static unsigned count;

static void record(unsigned code, BOOL down, NSUInteger mods)
{
    assert(count < sizeof(keys) / sizeof(keys[0]));
    keys[count++] = (typeof(keys[0])){code, down, mods};
}

static NSEvent *event(NSEventType type, unsigned code, NSUInteger flags, BOOL repeat)
{
    return [NSEvent keyEventWithType:type location:NSZeroPoint modifierFlags:flags timestamp:42
                       windowNumber:0 context:nil characters:@"a" charactersIgnoringModifiers:@"a"
                          isARepeat:repeat keyCode:code];
}

#if __has_feature(objc_arc)
#define main wsd_entry_point
#import "wsd.m"
#undef main

/* Supply the two responder queries only while routing a key equivalent. */
@interface TestView : WsdView
@property BOOL focused;
@end
@implementation TestView
- (NSWindow *)window { return self.focused ? (NSWindow *)(id)self : [super window]; }
- (BOOL)isKeyWindow { return self.focused; }
- (NSResponder *)firstResponder { return self; }
@end

static BOOL expectChord;
static unsigned repeats, textEvents;
@interface Recorder : WsdWindow
@end
@implementation Recorder
- (void)sendEvent:(uint32_t)type payload:(const void *)payload len:(uint32_t)len extra:(NSData *)extra
{
    if (type == WSD_EV_FOCUS) return;
    assert(type == WSD_EV_KEY && len == sizeof(struct wsd_ev_key));
    const struct wsd_ev_key *key = payload;
    assert(key->window_id == self.windowId);
    if (expectChord)
    {
        assert(!extra.length && key->time_ns == 42000000000ULL);
        assert((key->flags & ~WSD_KEY_DOWN) == WSD_KEY_SYNTHETIC);
    }
    if (key->flags & WSD_KEY_REPEAT) ++repeats;
    if (extra.length) ++textEvents;
    record(key->mac_keycode, !!(key->flags & WSD_KEY_DOWN), (NSUInteger)key->modifiers << 16);
}
@end
static Recorder *makeRecorder(void)
{
    Recorder *w = [Recorder new];
    w.windowId = 7;
    w.view = [[TestView alloc] initWithFrame:NSZeroRect];
    w.view.owner = w;
    return w;
}
static void deliver(Recorder *w, NSEvent *e)
{
    if (e.type == NSEventTypeFlagsChanged) [w.view flagsChanged:e];
    else if (e.type == NSEventTypeKeyDown) [w.view keyDown:e];
    else [w.view keyUp:e];
}
#else
static BOOL left_command_is_ctrl, right_command_is_ctrl, left_option_is_alt, right_option_is_alt;
#include "modifiers.inc"
#define TRACE(...) ((void)0)
#define macdrv_finewine_game_window_state_changed() ((void)0)
#define macdrv_update_menu_bar() ((void)0)
#define macdrv_window_lost_focus(hwnd) ((void)0)
static BOOL causing_becomeKeyWindow;
@interface Recorder : NSObject {
    FWMacCommandKeys commandKeys;
    NSUInteger lastModifierFlags;
}
@end
@implementation Recorder
- (void)postKey:(uint16_t)code pressed:(BOOL)down modifiers:(NSUInteger)mods event:(NSEvent *)e
{
    assert(e.timestamp == 42);
    record(code, down, mods);
}
#include "dispatch.inc"
@end
static Recorder *makeRecorder(void) { return [[Recorder new] autorelease]; }
static void deliver(Recorder *w, NSEvent *e)
{
    if (e.type == NSEventTypeFlagsChanged) [w flagsChanged:e];
    else [w postKeyEvent:e];
}
#endif

static void flag(Recorder *w, unsigned code, NSUInteger mods) { deliver(w, event(NSEventTypeFlagsChanged, code, mods, NO)); }
static void press(Recorder *w, unsigned code, NSUInteger mods) { deliver(w, event(NSEventTypeKeyDown, code, mods, NO)); }
static void releaseKey(Recorder *w, unsigned code, NSUInteger mods) { deliver(w, event(NSEventTypeKeyUp, code, mods, NO)); }

static void expect(unsigned i, unsigned code, BOOL down, NSUInteger mods)
{
#if __has_feature(objc_arc)
    mods &= NSEventModifierFlagDeviceIndependentFlagsMask;
#endif
    assert(i < count);
    if (keys[i].code != code || keys[i].down != down || keys[i].mods != mods) {
        fprintf(stderr, "event %u: expected key=%#x down=%d mods=%#lx, got key=%#x down=%d mods=%#lx\n",
                i, code, down, mods, keys[i].code, keys[i].down, keys[i].mods);
        exit(1);
    }
}

static void chord(unsigned i, unsigned code, NSUInteger mods)
{
    expect(i, kVK_Control, YES, mods | ctrl);
    expect(i + 1, code, YES, mods | ctrl);
    expect(i + 2, code, NO, mods | ctrl);
    expect(i + 3, kVK_Control, NO, mods);
}

int main(void)
{
    @autoreleasepool {
        unsetenv("FINEWINE_COMMAND_SHORTCUTS");
        Recorder *w = makeRecorder();
        NSNotification *lost = [NSNotification notificationWithName:NSWindowDidResignKeyNotification object:w];
        const unsigned edits[] = {kVK_ANSI_C, kVK_ANSI_V, kVK_ANSI_X, kVK_ANSI_A, kVK_ANSI_Z};
        for (unsigned i = 0; i < sizeof(edits) / sizeof(edits[0]); ++i) {
            NSUInteger mods = i & 1 ? right : cmd;
            unsigned side = i & 1 ? kVK_RightCommand : kVK_Command;
            unsigned key = edits[i];
            count = 0;
            flag(w, side, mods);
            expect(0, side, YES, mods);
            press(w, key, mods);
            expect(1, side, NO, 0);
            chord(2, key, 0);
            deliver(w, event(NSEventTypeKeyDown, key, mods, YES));
            flag(w, side, 0);
            deliver(w, event(NSEventTypeKeyDown, key, 0, YES));
            releaseKey(w, key, 0);
            assert(count == 6);
        }

        /* Shift survives Command-Z, including a Shift release before Command. */
        count = 0;
        flag(w, kVK_RightShift, shift);
        flag(w, kVK_Command, shift | cmd);
        press(w, kVK_ANSI_Z, shift | cmd);
        expect(2, kVK_Command, NO, shift);
        chord(3, kVK_ANSI_Z, shift);
        flag(w, kVK_RightShift, cmd);
        expect(7, kVK_RightShift, NO, 0);
        press(w, kVK_ANSI_C, cmd);
        chord(8, kVK_ANSI_C, 0);
        press(w, kVK_ANSI_B, cmd);
        expect(12, kVK_Command, YES, cmd);
        expect(13, kVK_ANSI_B, YES, cmd);
        releaseKey(w, kVK_ANSI_B, cmd);
        flag(w, kVK_Command, 0);
        expect(15, kVK_Command, NO, 0);
        assert(count == 16);

        /* Releasing the left key while the right key is still down must
         * not generate another left down or leave either side held. */
        count = 0;
        flag(w, kVK_Command, cmd);
        flag(w, kVK_RightCommand, cmd | right);
        flag(w, kVK_Command, right);
        expect(2, kVK_Command, NO, right);
        press(w, kVK_ANSI_X, right);
        expect(3, kVK_RightCommand, NO, 0);
        chord(4, kVK_ANSI_X, 0);
        flag(w, kVK_RightCommand, 0);
        assert(count == 8);

        count = 0;
        flag(w, kVK_Command, cmd);
        flag(w, kVK_RightCommand, cmd | right);
        press(w, kVK_ANSI_C, cmd | right);
        expect(2, kVK_Command, NO, right);
        expect(3, kVK_RightCommand, NO, 0);
        chord(4, kVK_ANSI_C, 0);
        releaseKey(w, kVK_ANSI_C, cmd | right);
        flag(w, kVK_RightCommand, cmd);
        flag(w, kVK_Command, 0);
        assert(count == 8);

        /* Do not release a real Control or Option to synthesize an edit. */
        for (int i = 0; i < 2; ++i) {
            unsigned key = i ? kVK_Option : kVK_Control;
            NSUInteger mods = i ? opt : ctrl;
            count = 0;
            flag(w, key, mods);
            flag(w, kVK_Command, mods | cmd);
            press(w, kVK_ANSI_V, mods | cmd);
            releaseKey(w, kVK_ANSI_V, mods | cmd);
            flag(w, kVK_Command, mods);
            flag(w, key, 0);
            expect(2, kVK_ANSI_V, YES, mods | cmd);
            expect(3, kVK_ANSI_V, NO, mods | cmd);
            expect(4, kVK_Command, NO, mods);
            expect(5, key, NO, 0);
            assert(count == 6);
        }

        /* 0061: a missed key-up must not swallow a new plain press, its
         * repeats, or the release of a movement key held before Command. */
        count = 0;
        press(w, kVK_ANSI_A, cmd);
        chord(0, kVK_ANSI_A, 0);
        press(w, kVK_ANSI_A, 0);
        flag(w, kVK_Command, cmd);
        deliver(w, event(NSEventTypeKeyDown, kVK_ANSI_A, cmd, YES));
        releaseKey(w, kVK_ANSI_A, cmd);
        expect(4, kVK_ANSI_A, YES, 0);
        expect(6, kVK_ANSI_A, YES, cmd);
        expect(7, kVK_ANSI_A, NO, cmd);
        flag(w, kVK_Command, 0);
        assert(count == 9);

        /* Neither native menu equivalents nor real Control/Option chords
         * are edits. Only the five Carbon hardware codes are eligible. */
        for (unsigned i = 0; i < 128; ++i) {
            BOOL edit = i == 0 || i == 6 || i == 7 || i == 8 || i == 9;
            assert(FWMacIsEditingChord(event(NSEventTypeKeyDown, i, cmd, NO), NO) == edit);
        }
        assert(!FWMacIsEditingChord(event(NSEventTypeKeyDown, kVK_ANSI_C, cmd | ctrl, NO), NO));
        assert(!FWMacIsEditingChord(event(NSEventTypeKeyDown, kVK_ANSI_V, cmd | opt, NO), NO));
        assert(!FWMacIsEditingChord(event(NSEventTypeKeyDown, kVK_ANSI_Z, cmd, NO), YES));
        assert(!FWMacIsEditingChord(event(NSEventTypeKeyDown, kVK_ANSI_H, cmd | ctrl, NO), NO));
        setenv("FINEWINE_COMMAND_SHORTCUTS", "0", 1);
        count = 0;
        flag(w, kVK_Command, cmd);
        press(w, kVK_ANSI_C, cmd);
        releaseKey(w, kVK_ANSI_C, cmd);
        flag(w, kVK_Command, 0);
        expect(1, kVK_ANSI_C, YES, cmd);
        expect(2, kVK_ANSI_C, NO, cmd);
        assert(count == 4);
        unsetenv("FINEWINE_COMMAND_SHORTCUTS");

        /* Same key, different windows; no shared pending release. */
        Recorder *other = makeRecorder();
        count = 0;
        press(other, kVK_ANSI_A, 0);
        press(w, kVK_ANSI_A, cmd);
        releaseKey(other, kVK_ANSI_A, 0);
        expect(5, kVK_ANSI_A, NO, 0);
        [w windowDidResignKey:lost];
        count = 0;
        flag(w, kVK_Command, cmd);
        flag(w, kVK_Command, 0);
        expect(0, kVK_Command, YES, cmd);
        expect(1, kVK_Command, NO, 0);
        assert(count == 2);
#if __has_feature(objc_arc)
        assert(!w.heldKeys.count && !other.heldKeys.count && textEvents && repeats == 1);
        count = 0;
        flag(w, kVK_Shift, NSEventModifierFlagShift | NX_DEVICELSHIFTKEYMASK);
        flag(w, kVK_RightShift, shift | NX_DEVICELSHIFTKEYMASK);
        flag(w, kVK_Shift, shift);
        expect(2, kVK_Shift, NO, shift);
        flag(w, kVK_RightShift, 0);
        assert(count == 4 && !w.heldKeys.count);

        TestView *v = (TestView *)w.view;
        NSEvent *paste = event(NSEventTypeKeyDown, kVK_ANSI_V, right, NO);
        count = 0;
        assert(![v performKeyEquivalent:paste]);
        v.focused = YES;
        g_injecting = expectChord = YES;
        flag(w, kVK_RightCommand, right);
        assert([v performKeyEquivalent:paste]);
        v.focused = NO;
        chord(2, kVK_ANSI_V, 0);
        g_injecting = expectChord = NO;
        assert(count == 6 && !w.heldKeys.count);
        flag(w, kVK_RightCommand, 0);
        press(w, kVK_ANSI_W, 0);
        flag(w, kVK_Command, cmd);
        [w windowDidResignKey:lost];
        assert(!w.heldKeys.count && count == 10);
        releaseKey(w, kVK_ANSI_W, 0);
        assert(count == 10);
        /* An event source supplying no side bits must still release right Command. */
        count = 0;
        flag(w, kVK_RightCommand, NSEventModifierFlagCommand);
        press(w, kVK_ANSI_V, NSEventModifierFlagCommand);
        flag(w, kVK_RightCommand, 0);
        expect(0, kVK_RightCommand, YES, right);
        expect(1, kVK_RightCommand, NO, 0);
        chord(2, kVK_ANSI_V, 0);
        assert(count == 6 && !w.heldKeys.count);
        puts("WSD command keys: PASS");
#else
        left_command_is_ctrl = YES;
        count = 0;
        flag(w, kVK_Command, cmd);
        press(w, kVK_ANSI_V, cmd);
        releaseKey(w, kVK_ANSI_V, cmd);
        flag(w, kVK_Command, 0);
        expect(0, kVK_Control, YES, ctrl);
        expect(1, kVK_ANSI_V, YES, ctrl);
        expect(2, kVK_ANSI_V, NO, ctrl);
        expect(3, kVK_Control, NO, 0);
        assert(count == 4);
        puts("winemac command keys: PASS");
#endif
    }
    return 0;
}

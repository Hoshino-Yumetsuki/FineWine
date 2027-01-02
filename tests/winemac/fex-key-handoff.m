/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Foundation-only test of the prepared keyboard code, including the Wine
 * server's interpretation of Obelisk's emitted scan and extended bit.
 */
#import <Foundation/Foundation.h>
#include <assert.h>
#include "wsd_protocol.h"
#include "win-keys.inc"

typedef uint16_t WORD;
typedef uint32_t UINT;
typedef uintptr_t HWND, lparam_t;
typedef struct { int type; struct { WORD wVk, wScan; UINT dwFlags; } ki; } INPUT;
enum { INPUT_KEYBOARD = 1 };
#define TRACE(...) ((void)0)
#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))
#include "state.inc"

static unsigned char state[256];
static struct { UINT vk, scan, flags, wire; } records[64];
static unsigned count;
static void NtUserSendHardwareInput(HWND hwnd, UINT flags, const INPUT *in, lparam_t extra)
{
    assert(hwnd && !flags && !extra && in->type == INPUT_KEYBOARD && count < ARRAY_SIZE(records));
    struct { struct { UINT vkey, flags; } kbd; } value = {{in->ki.wVk, in->ki.dwFlags}}, *input = &value;
    unsigned char vkey = input->kbd.vkey, hook_vkey = vkey;
    BOOL unicode = NO;
#include "normalize.inc"
    (void)hook_vkey;
    records[count].vk = vkey;
    records[count].scan = in->ki.wScan;
    records[count].flags = in->ki.dwFlags;
    update_key_state(state, in->ki.dwFlags & KEYEVENTF_KEYUP ? WM_KEYUP : WM_KEYDOWN, vkey, 0);
    ++count;
}
#include "driver.inc"

/* Only these fake sources supply event metadata and held modifier state. */
typedef NSUInteger NSEventModifierFlags;
enum { kVK_ANSI_A = 0, kVK_ANSI_Z = 6, kVK_ANSI_X = 7, kVK_ANSI_C = 8, kVK_ANSI_V = 9,
       kVK_ISO_Section = 0x0a, kVK_ANSI_Grave = 0x32, kVK_RightCommand = 0x36, kVK_Command,
       kVK_Shift, kVK_CapsLock, kVK_Option, kVK_Control, kVK_RightShift, kVK_RightOption, kVK_RightControl, kVK_Function };
enum { NX_DEVICELCTLKEYMASK = 1, NX_DEVICELSHIFTKEYMASK = 2, NX_DEVICERSHIFTKEYMASK = 4,
       NX_DEVICELCMDKEYMASK = 8, NX_DEVICERCMDKEYMASK = 16, NX_DEVICELALTKEYMASK = 32,
       NX_DEVICERALTKEYMASK = 64, NX_DEVICERCTLKEYMASK = 0x2000,
       NSEventModifierFlagCapsLock = 1 << 16, NSEventModifierFlagShift = 1 << 17,
       NSEventModifierFlagControl = 1 << 18, NSEventModifierFlagOption = 1 << 19,
       NSEventModifierFlagCommand = 1 << 20, NSEventModifierFlagFunction = 1 << 23,
       NSEventTypeKeyDown, NSEventTypeKeyUp, kCGEventSourceStateHIDSystemState };
static uint64_t now_ns(void) { return 42; }
static BOOL physical[128];
static BOOL CGEventSourceKeyState(int source, uint16_t code)
{
    assert(source == kCGEventSourceStateHIDSystemState && code < ARRAY_SIZE(physical));
    return physical[code];
}
#define NSEvent FakeEvent
@interface NSEvent : NSObject
@property uint16_t keyCode;
@property unsigned type;
@property BOOL isARepeat, iso;
@property NSEventModifierFlags modifierFlags;
@property(copy) NSString *characters;
@end
@implementation NSEvent
+ (NSEventModifierFlags)modifierFlags { return 0; }
@end
#include "keys.inc"

/* The shared producer records a copy generation for paste events. No
 * pasteboard is involved in physical modifier and focus transitions. */
static __weak id g_paste_client __attribute__((unused));
static uint64_t g_paste_event __attribute__((unused));
@class WsdView;
@interface WsdWindow : NSObject
@property uint32_t windowId;
@property(strong) id client;
@property(strong) WsdView *view;
@property(strong) NSMutableIndexSet *heldKeys, *heldISOKeys;
- (void)noteKey:(uint32_t)code down:(BOOL)down;
- (void)sendEvent:(uint32_t)type payload:(const void *)p len:(uint32_t)size extra:(NSData *)data;
- (void)syncCapsLock:(BOOL)on;
@end
static WsdWindow *g_cursor_owner;
static void restore_input_state(void) { abort(); } /* cursor ownership has a separate harness */
@interface WsdView : NSObject {
    FWMacCommandKeys commandKeys;
    NSEventModifierFlags commandSides;
}
@property(weak) WsdWindow *ww;
@end
@implementation WsdView
- (BOOL)editingKey:(NSEvent *)e { assert(!FWMacIsEditingChord(e, NO)); return NO; }
- (uint32_t)iso:(NSEvent *)e { return e.iso ? WSD_KEY_ISO : 0; }
- (uint32_t)synth { return 0; }
- (uint64_t)evNs:(NSEvent *)e { return 123; }
#include "view.inc"
@end
@implementation WsdWindow
- (void)syncCapsLock:(BOOL)on { abort(); }
- (void)sendEvent:(uint32_t)type payload:(const void *)p len:(uint32_t)size extra:(NSData *)data
{
    if (type == WSD_EV_FOCUS) { assert(!self.heldKeys.count && !self.heldISOKeys.count); return; }
    const struct wsd_ev_key *k = p;
    assert(type == WSD_EV_KEY && size == sizeof(*k) && k->window_id == self.windowId);
    if (k->time_ns == 42) assert(!data && !(k->flags & ~(WSD_KEY_ISO | WSD_KEY_DOWN)));
    assert(count < ARRAY_SIZE(records));
    records[count].wire = k->flags;
    send_key(self.windowId, k);
}
#include "window.inc"
@end

static WsdWindow *window(void)
{
    WsdWindow *w = [WsdWindow new];
    w.client = [NSObject new];
    w.windowId = 1; /* separate connections may share this slot */
    w.view = [WsdView new];
    w.view.ww = w;
    return w;
}
static void change(WsdWindow *w, uint16_t key, unsigned mask)
{
    NSEvent *e = [NSEvent new];
    e.keyCode = key;
    e.modifierFlags = mask;
    [w.view flagsChanged:e];
}
static void key(WsdWindow *w, uint16_t code, BOOL down, BOOL iso, BOOL repeat)
{
    NSEvent *e = [NSEvent new];
    e.keyCode = code;
    e.type = down ? NSEventTypeKeyDown : NSEventTypeKeyUp;
    e.iso = iso;
    e.isARepeat = repeat;
    e.characters = @"x";
    if (down) [w.view keyDown:e]; else [w.view keyUp:e];
}
static BOOL pressed(unsigned vk) { return !!(state[vk] & 0x80); }
static void expect(unsigned i, UINT vk, UINT scan, BOOL down, BOOL extended)
{
    assert(i < count && records[i].vk == vk && records[i].scan == scan);
    assert(records[i].flags == ((down ? 0 : KEYEVENTF_KEYUP) | (extended ? KEYEVENTF_EXTENDEDKEY : 0)));
}

static void modifiers(WsdWindow *w)
{
    const struct { unsigned generic, mask[2], code[2], combined, vk[2], scan[2]; } groups[] = {
        {NSEventModifierFlagShift, {NX_DEVICELSHIFTKEYMASK, NX_DEVICERSHIFTKEYMASK}, {kVK_Shift, kVK_RightShift},
         VK_SHIFT, {VK_LSHIFT, VK_RSHIFT}, {0x2a, 0x36}},
        {NSEventModifierFlagControl, {NX_DEVICELCTLKEYMASK, NX_DEVICERCTLKEYMASK}, {kVK_Control, kVK_RightControl},
         VK_CONTROL, {VK_LCONTROL, VK_RCONTROL}, {0x1d, 0x1d}},
        {NSEventModifierFlagOption, {NX_DEVICELALTKEYMASK, NX_DEVICERALTKEYMASK}, {kVK_Option, kVK_RightOption},
         VK_MENU, {VK_LMENU, VK_RMENU}, {0x38, 0x38}},
    };
    for (unsigned i = 0; i < ARRAY_SIZE(groups); ++i) {
        const typeof(groups[0]) *g = &groups[i];
        for (unsigned generic = 0; generic < 2; ++generic)
        for (unsigned first = 0; first < 2; ++first)
        for (unsigned lift = 0; lift < 2; ++lift) {
            count = 0;
            change(w, g->code[first], g->generic | (generic ? 0 : g->mask[first]));
            expect(0, g->vk[first], g->scan[first], YES, first);
            change(w, g->code[1-first], g->generic | (generic ? 0 : g->mask[0] | g->mask[1]));
            expect(1, g->vk[1-first], g->scan[1-first], YES, !first);
            assert(pressed(g->vk[0]) && pressed(g->vk[1]) && pressed(g->combined));
            change(w, g->code[lift], g->generic | (generic ? 0 : g->mask[1-lift]));
            expect(2, g->vk[lift], g->scan[lift], NO, lift);
            assert(!pressed(g->vk[lift]) && pressed(g->vk[1-lift]) && pressed(g->combined));
            change(w, g->code[1-lift], 0);
            expect(3, g->vk[1-lift], g->scan[1-lift], NO, !lift);
            assert(count == 4 && !w.heldKeys.count && !pressed(g->combined));
        }
        count = 0;
        physical[g->code[1]] = YES;
        [w pressHeldModifiers]; [w pressHeldModifiers];
        expect(0, g->vk[1], g->scan[1], YES, YES);
        [w windowDidResignKey:nil];
        physical[g->code[1]] = NO;
        expect(1, g->vk[1], g->scan[1], NO, YES);
        assert(count == 2 && !pressed(g->combined));
    }
}

static void layouts(WsdWindow *w)
{
    WsdWindow *other = window();
    for (unsigned side = 0; side < 2; ++side) {
        unsigned code = side ? kVK_ANSI_Grave : kVK_ISO_Section;
        unsigned iso = side ? VK_OEM_102 : VK_OEM_3, ansi = side ? VK_OEM_3 : VK_OEM_102;
        unsigned iscan = side ? 0x56 : 0x29, ascan = side ? 0x29 : 0x56;
        count = 0;
        key(w, code, YES, YES, NO);
        key(w, code, YES, NO, YES); /* a repeat with no keyboard type */
        key(other, code, YES, NO, NO);
        [w windowDidResignKey:nil];
        expect(0, iso, iscan, YES, NO); expect(1, iso, iscan, YES, NO);
        assert(records[1].wire == (WSD_KEY_DOWN | WSD_KEY_ISO | WSD_KEY_REPEAT));
        expect(2, ansi, ascan, YES, NO); expect(3, iso, iscan, NO, NO);
        assert(records[3].wire == WSD_KEY_ISO && !pressed(iso) && pressed(ansi));
        key(w, code, NO, YES, NO); /* late up cannot release another window */
        [w windowDidResignKey:nil];
        assert(count == 4 && other.heldKeys.count == 1);
        key(other, code, NO, YES, NO);
        expect(4, ansi, ascan, NO, NO);
        assert(!pressed(ansi) && !other.heldKeys.count);
        key(w, code, YES, NO, NO); /* no stale ISO state on the next press */
        [w windowDidResignKey:nil];
        expect(5, ansi, ascan, YES, NO); expect(6, ansi, ascan, NO, NO);
        key(w, code, YES, YES, NO);
        key(w, code, NO, NO, NO);
        expect(7, iso, iscan, YES, NO); expect(8, iso, iscan, NO, NO);
        assert(count == 9 && !pressed(iso) && !w.heldISOKeys.count);
    }
}

int main(void)
{
    @autoreleasepool {
        WsdWindow *w = window();
        modifiers(w);
        layouts(w);
        for (unsigned i = 0; i < ARRAY_SIZE(state); ++i) assert(!pressed(i));
        puts("fex-key-handoff: PASS (24 modifier sequences, refocus, ISO/ANSI repeat, release and isolation)");
    }
    return 0;
}

/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Foundation-only doubles. Not linked to AppKit or CoreGraphics. The .inc
 * files are the prepared server's policy, handlers and delegate methods. */
#import <Foundation/Foundation.h>
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include "wsd_protocol.h"

#define NSCursor FakeCursor
#define NSWindow FakeWindow
#define NSEvent FakeEvent
#define LOG(...) do { if (0) fprintf(stderr, __VA_ARGS__); } while (0)
#define STALL_NS (5 * NSEC_PER_SEC)
#define NSWindowOcclusionStateVisible 1
#define NSEventModifierFlagCapsLock 1
#define kCGErrorSuccess 0
#define CGPointZero ((CGPoint){0, 0})
typedef int CGError;
typedef void *CGEventRef;
static unsigned takes, releases, warps, relativeEvents, motionEvents, errors;
static BOOL g_injecting, rejectCapture;
static NSTimeInterval g_warp_time;
static CGPoint g_warp_jump, lastWarp;
static NSPoint mouse;
static NSInteger front;
static uint64_t clock_ns;
static uint64_t now_ns(void) { return clock_ns; }
/* Display reconfiguration is deferred to the main queue. Pointer release
 * must not wait for that work or for a subsequent Dock animation. */
static BOOL displayPending;
static void fw_schedule_native_modes(void) { displayPending = YES; }
static CGError CGAssociateMouseAndMouseCursorPosition(bool associate)
{
    if (!associate && rejectCapture) return 1;
    if (associate) ++releases; else ++takes;
    assert(releases <= takes && takes - releases <= 1);
    return 0;
}
static CGError CGWarpMouseCursorPosition(CGPoint p) { ++warps; lastWarp = p; return 0; }
static CGEventRef CGEventCreate(void *unused) { return &mouse; }
static CGPoint CGEventGetLocation(CGEventRef unused) { return mouse; }
#define CFRelease(obj) ((void)(obj))
#define CGSetLocalEventsSuppressionInterval(x) ((void)(x))

@class WsdClient, WsdWindow, WsdView;
@interface NSWindow : NSObject
@property double alphaValue;
@property BOOL ignoresMouseEvents, keyWindow, canBecomeKeyWindow, miniaturized, visible, onActiveSpace;
@property NSInteger windowNumber, occlusionState;
@property(weak) WsdWindow *delegate;
@property NSRect frame;
@end
@implementation NSWindow
+ (NSInteger)windowNumberAtPoint:(NSPoint)p belowWindowWithWindowNumber:(NSInteger)n
{
    assert(!n);
    return p.x >= 85 ? 999 : front; /* another window covers this strip */
}
- (NSPoint)convertPointFromScreen:(NSPoint)p { return p; }
@end
@interface WsdNSWindow : NSWindow @end
@implementation WsdNSWindow @end
@interface FakeApp : NSObject
@property BOOL active, hidden;
@property(strong) NSWindow *keyWindow;
@end
@implementation FakeApp @end
static FakeApp *NSApp;
static NSWindow *screen;
static NSWindow *primary_screen(void) { return screen; }
@interface NSEvent : NSObject
@property NSPoint locationInWindow;
@property double deltaX, deltaY, timestamp;
@end
@implementation NSEvent
+ (NSPoint)mouseLocation { return mouse; }
+ (NSUInteger)modifierFlags { return 0; }
@end
@interface NSCursor : NSObject @end
static NSCursor *arrow, *blank, *custom, *current;
@implementation NSCursor
+ (NSCursor *)arrowCursor { return arrow; }
+ (NSCursor *)currentCursor { return current; }
- (void)set { current = self; }
@end
static NSCursor *empty_cursor(void) { return blank; }
static NSCursor *system_cursor(uint32_t number) { return number == WSD_CURSOR_ARROW ? arrow : custom; }
static CGPoint warp_point(WsdClient *client, int32_t x, int32_t y) { return CGPointMake(x, y); }
@interface WsdClient : NSObject
@property BOOL dead;
@property(strong) NSCursor *cursor;
@property(strong) NSMutableDictionary<NSNumber *, NSCursor *> *cursors;
@property(strong) NSMutableDictionary<NSNumber *, WsdWindow *> *windows;
- (void)updateAppIcon;
@end
@interface WsdWindow : NSObject
@property uint32_t windowId, nPresented;
@property(strong) WsdWindow *overlay;
@property(weak) WsdClient *client;
@property(strong) NSWindow *window;
@property(strong) WsdView *view;
@property BOOL cursorHidden, relative, clip, stalled, minimizedOut, miniaturizing, fullscreen, layered;
@property BOOL clientMiniaturizing, clientMinimized;
@property unsigned restoreRequests;
@property NSRect clipPx;
@property uint64_t pendingHide, shownNs;
@property(readonly) BOOL shown;
- (CGPoint)screenPointForPixel:(NSPoint)p;
- (void)sendEvent:(uint32_t)t payload:(const void *)p len:(uint32_t)n extra:(NSData *)extra;
@end
@interface WsdView : NSObject
@property(weak) NSWindow *window;
@property(weak) WsdWindow *ww;
@property BOOL hiddenOrHasHiddenAncestor;
@property NSRect visibleRect;
- (NSPoint)convertPoint:(NSPoint)p fromView:(id)view;
@end
static __weak WsdWindow *g_focus_plane __attribute__((unused));
#include "policy.inc"

@implementation WsdView
- (NSPoint)convertPoint:(NSPoint)p fromView:(id)view { return p; }
- (uint32_t)synth { return 0; }
- (uint64_t)evNs:(NSEvent *)event { return event.timestamp * 1e9; }
- (void)pixelPoint:(NSEvent *)e x:(float *)x y:(float *)y { *x = e.locationInWindow.x; *y = e.locationInWindow.y; }
#include "motion.inc"
@end
@implementation WsdWindow
- (CGPoint)screenPointForPixel:(NSPoint)p { return p; }
- (void)updateSpace {} /* tested separately by fex-work-area.m */
- (void)pressHeldModifiers {}
- (void)releaseHeldKeys {}
- (void)syncCapsLock:(BOOL)on {}
- (void)minimize:(BOOL)on
{
    assert(!on && self.window.miniaturized);
    assert(!g_relative_global && !g_cursor_owner && current != blank);
    ++self.restoreRequests;
}
- (void)sendEvent:(uint32_t)t payload:(const void *)p len:(uint32_t)n extra:(NSData *)extra
{
    if (t == WSD_EV_RELATIVE) ++relativeEvents;
    if (t == WSD_EV_MOTION) ++motionEvents;
}
#include "window.inc"
@end
@implementation WsdClient
- (void)updateAppIcon {}
- (void)error:(uint32_t)type code:(int32_t)code { ++errors; }
- (WsdWindow *)win:(uint32_t)wid req:(uint32_t)type
{
    WsdWindow *w = self.windows[@(wid)];
    if (!w) [self error:type code:-ENOENT];
    return w;
}
- (void)handle:(uint32_t)type data:(const void *)d len:(uint32_t)n
{
    switch (type) {
#include "requests.inc"
    default: assert(0);
    }
}
@end

#define REQUEST(c,t,p) [(c) handle:(t) data:&(p) len:sizeof(p)]
static void flag(WsdClient *client, uint32_t type, uint32_t slot, BOOL on)
{
    struct wsd_window_flag f = {slot, on};
    REQUEST(client, type, f);
}
static WsdWindow *create(WsdClient *client, unsigned slot, int number)
{
    WsdWindow *w = [WsdWindow new];
    w.windowId = slot;
    w.client = client;
    w.window = [WsdNSWindow new];
    w.window.alphaValue = 1;
    w.window.windowNumber = number;
    w.window.delegate = w;
    w.window.visible = w.window.onActiveSpace = w.window.canBecomeKeyWindow = YES;
    w.window.occlusionState = NSWindowOcclusionStateVisible;
    w.view = [WsdView new];
    w.view.window = w.window;
    w.view.ww = w;
    w.view.visibleRect = NSMakeRect(0, 0, 100, 80);
    if (!client.windows) client.windows = [NSMutableDictionary dictionary];
    client.windows[@(slot)] = w;
    return w;
}
static void focus(WsdWindow *w)
{
    NSWindow *old = NSApp.keyWindow;
    old.keyWindow = NO;
    [old.delegate windowDidResignKey:nil];
    NSApp.keyWindow = w.window;
    w.window.keyWindow = YES;
    front = w.window.windowNumber;
    [w windowDidBecomeKey:nil];
}
static void free_pointer(void)
{
    assert(!g_relative_global && !g_cursor_owner && !g_warp_time && CGPointEqualToPoint(g_warp_jump, CGPointZero));
    assert(current != blank && takes == releases);
}
/* The sampling callback belongs to the applied capture, not to a pending
 * request. Exercise window switches without querying the actual pointer. */
static BOOL sampling;
static void record_sampling(BOOL active) { sampling = active; }
static void handoff(WsdWindow *a, WsdWindow *b, WsdWindow *popup, NSEvent *move)
{
    unsigned before = relativeEvents, oldWarps = warps;
    assert(a.client != b.client && a.windowId == b.windowId && a.client == popup.client);
    g_relative_sampling = record_sampling;
    flag(a.client, WSD_CURSOR_VISIBLE, a.windowId, NO);
    flag(a.client, WSD_RELATIVE_MOUSE, a.windowId, YES);
    flag(b.client, WSD_CURSOR_VISIBLE, b.windowId, NO);
    flag(b.client, WSD_RELATIVE_MOUSE, b.windowId, YES);
    assert(g_cursor_owner == a && g_relative_global && sampling && current == blank);
    unsigned acquired = takes, returned = releases;
    focus(b);
    assert(g_cursor_owner == b && g_relative_global && current == blank && sampling);
    assert(takes == acquired + 1 && releases == returned + 1);
    [a windowDidResignKey:nil]; /* late resign cannot tear down B's capture */
    [a.view mouseDragged:move]; [b.view mouseMoved:move];
    assert(g_cursor_owner == b && relativeEvents == before + 1 && sampling);
    focus(popup);
    assert(g_cursor_owner == popup && !g_relative_global && current == arrow && !sampling);
    [b.view mouseDragged:move]; [a.view mouseDragged:move];
    assert(relativeEvents == before + 1 && warps == oldWarps);
    focus(a);
    assert(g_cursor_owner == a && g_relative_global && sampling);
    /* A native sheet has no WsdWindow, even while its parent remains visible. */
    a.window.keyWindow = NO;
    [a windowDidResignKey:nil];
    NSApp.keyWindow = [NSWindow new];
    sync_cursor(); free_pointer(); assert(!sampling);
    [a.view mouseDragged:move]; [b.view mouseDragged:move];
    assert(relativeEvents == before + 1 && warps == oldWarps);
    fw_cursor_menu_tracking(YES);
    focus(b); free_pointer(); assert(!sampling);
    flag(b.client, WSD_RELATIVE_MOUSE, b.windowId, NO);
    flag(b.client, WSD_CURSOR_VISIBLE, b.windowId, YES);
    fw_cursor_menu_tracking(NO);
    assert(g_cursor_owner == b && !g_relative_global && !sampling && current == custom);
    focus(a);
    assert(g_cursor_owner == a && g_relative_global && current == blank && sampling);
    flag(a.client, WSD_RELATIVE_MOUSE, a.windowId, NO);
    assert(!sampling && !g_relative_global);
    g_relative_sampling = NULL;
}
int main(void)
{
    @autoreleasepool {
        NSApp = [FakeApp new];
        NSApp.active = YES;
        screen = [NSWindow new];
        screen.frame = NSMakeRect(0, 0, 120, 100);
        mouse = NSMakePoint(50, 50);
        arrow = current = [NSCursor new]; blank = [NSCursor new]; custom = [NSCursor new];
        WsdClient *a = [WsdClient new], *b = [WsdClient new];
        WsdWindow *game = create(a, 1, 11), *popup = create(a, 2, 12), *other = create(b, 1, 21);
        NSEvent *move = [NSEvent new];
        move.locationInWindow = mouse;
        move.timestamp = 1;
        struct wsd_cursor_pos pos = {30, 40};
        struct wsd_cursor_set hand = {WSD_CURSOR_POINTING_HAND};
        struct wsd_cursor_clip clip = {1, 1, 20, 30, 1, 1};
        focus(game);
        flag(a, WSD_CURSOR_VISIBLE, 1, NO);
        assert(current == blank && !takes); /* windowed hide alone is not a lock */
        flag(b, WSD_CURSOR_VISIBLE, 0, YES);
        flag(b, WSD_CURSOR_VISIBLE, 1, YES);
        REQUEST(b, WSD_CURSOR_SET, hand);
        assert(current == blank);
        focus(other);
        assert(current == custom && !takes);
        focus(popup);
        assert(current == arrow);
        focus(game);
        assert(current == blank);
        mouse.y = 90; [game.view mouseExited:nil]; free_pointer(); /* title bar */
        mouse.y = 50; [game.view mouseEntered:nil]; assert(current == blank);
        front = 0; [game.view cursorUpdate:nil]; free_pointer(); /* desktop */
        front = 11; [game.view mouseEntered:nil];
        flag(a, WSD_RELATIVE_MOUSE, 1, YES);
        assert(current == blank && takes == 1);
        flag(b, WSD_RELATIVE_MOUSE, 1, YES);
        flag(b, WSD_RELATIVE_MOUSE, 1, NO);
        [other windowDidResignKey:nil];
        assert(takes == 1 && !releases);
        [game.view mouseMoved:move]; [other.view mouseMoved:move];
        assert(relativeEvents == 1);
        REQUEST(a, WSD_CURSOR_WARP, pos); assert(!warps);
        fw_cursor_menu_tracking(YES); fw_cursor_menu_tracking(YES); free_pointer();
        [game.view cursorUpdate:nil]; [game.view mouseDragged:move];
        flag(a, WSD_RELATIVE_MOUSE, 1, YES);
        fw_cursor_menu_tracking(NO); free_pointer();
        assert(relativeEvents == 1);
        focus(other); fw_cursor_menu_tracking(NO); assert(!g_relative_global && current == custom);
        focus(game); assert(g_relative_global && current == blank);
        game.fullscreen = YES;
        fw_cursor_menu_tracking(YES); free_pointer(); fw_cursor_menu_tracking(NO);
        assert(g_relative_global && current == blank);
        [game windowWillMiniaturize:nil]; free_pointer();
        game.window.miniaturized = YES; [game windowDidMiniaturize:nil]; free_pointer();
        game.window.miniaturized = NO; sync_cursor(); assert(g_relative_global);
        /* A restore was requested before the client minimize finished. */
        game.clientMiniaturizing = YES;
        displayPending = NO;
        [game windowWillMiniaturize:nil]; free_pointer();
        game.window.miniaturized = YES;
        [game windowDidMiniaturize:nil]; free_pointer();
        assert(displayPending && game.restoreRequests == 1);
        game.window.miniaturized = NO; sync_cursor(); assert(g_relative_global);
#define SUSPEND(field, v) do { __auto_type old = (field); (field) = (v); sync_cursor(); free_pointer(); \
        (field) = old; sync_cursor(); assert(g_relative_global && current == blank); } while (0)
        SUSPEND(game.pendingHide, 7); SUSPEND(game.window.visible, NO);
        SUSPEND(NSApp.hidden, YES); SUSPEND(game.window.ignoresMouseEvents, YES); SUSPEND(game.window.alphaValue, 0);
        SUSPEND(game.minimizedOut, YES); SUSPEND(game.view.hiddenOrHasHiddenAncestor, YES);
        SUSPEND(game.window.canBecomeKeyWindow, NO); SUSPEND(game.window.keyWindow, NO);
        SUSPEND(game.window.onActiveSpace, NO); SUSPEND(game.window.occlusionState, 0);
        SUSPEND(front, 12); SUSPEND(NSApp.active, NO); SUSPEND(g_cursor_resigning, YES);
        SUSPEND(a.dead, YES); SUSPEND(game.window.delegate, nil);
        game.shownNs = 1; [game checkStalled:STALL_NS + 1]; free_pointer();
        [game frameShownAt:STALL_NS + 2]; assert(g_relative_global);
        other.stalled = YES; sync_cursor(); assert(g_relative_global);
        flag(a, WSD_RELATIVE_MOUSE, 1, NO);
        flag(a, WSD_CURSOR_VISIBLE, 0, YES); assert(current == arrow && !g_relative_global);
        REQUEST(b, WSD_CURSOR_WARP, pos); assert(!warps);
        pos.x = 95; REQUEST(a, WSD_CURSOR_WARP, pos); assert(!warps); /* covered destination */
        pos.x = 30; REQUEST(a, WSD_CURSOR_WARP, pos); assert(warps == 1 && g_warp_time);
        [other.view mouseMoved:move]; assert(g_warp_time);
        flag(a, WSD_RELATIVE_MOUSE, 1, YES);
        move.timestamp = g_warp_time; [game.view mouseMoved:move]; assert(relativeEvents == 1);
        move.timestamp += 1; [game.view mouseMoved:move]; assert(relativeEvents == 2 && !g_warp_time);
        flag(a, WSD_RELATIVE_MOUSE, 1, NO);
        REQUEST(a, WSD_CURSOR_WARP, pos); assert(warps == 2 && g_warp_time);
        focus(popup); assert(!g_warp_time && CGPointEqualToPoint(g_warp_jump, CGPointZero));
        focus(game); REQUEST(a, WSD_CURSOR_CLIP, clip);
        [game.view mouseDragged:move]; assert(warps == 3 && lastWarp.x == 20 && lastWarp.y == 30);
        fw_cursor_menu_tracking(YES); REQUEST(a, WSD_CURSOR_WARP, pos); [game.view mouseDragged:move];
        assert(warps == 3); fw_cursor_menu_tracking(NO);
        mouse.y = 90; move.locationInWindow = mouse; [game.view mouseDragged:move];
        assert(warps == 3); free_pointer();
        mouse.y = 50; move.locationInWindow = mouse; [game.view mouseEntered:nil];
        rejectCapture = YES; flag(a, WSD_RELATIVE_MOUSE, 1, YES);
        assert(errors == 1 && !g_relative_global); rejectCapture = NO;
        sync_cursor(); assert(g_relative_global);
        WsdWindow *next = create(a, 1, 31); /* old window loses its registration */
        sync_cursor(); free_pointer(); focus(next); assert(current == arrow && !g_relative_global);
        flag(a, WSD_CURSOR_VISIBLE, 9, NO); assert(errors == 2 && current == arrow);
        other.stalled = NO;
        handoff(next, other, popup, move);
        assert(motionEvents && takes == releases);
        printf("fex-cursor: %u simulated capture/release pairs; focus, lifecycle, menu, hit testing and warps passed\n", takes);
    }
    return 0;
}

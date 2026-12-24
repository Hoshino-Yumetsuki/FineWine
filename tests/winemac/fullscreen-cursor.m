/* Run with run-fullscreen-cursor.sh. Use Wine's server policy, win32u dispatch,
 * AppKit controller and confinement handler, without taking focus or moving the mouse. */
#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>
#import "cocoa_cursorclipping.h"
#include <assert.h>
#include "flags.inc"

static BOOL retina_on, use_confinement_cursor_clipping = YES, cursor_clipping_locks_windows = YES;
static CGRect cgrect_mac_from_win(CGRect r)
{
    if (!retina_on) return r;
    return CGRectMake(r.origin.x / 2, r.origin.y / 2, r.size.width / 2, r.size.height / 2);
}
static int macdrv_finewine_display_top_inset(unsigned display) { return display == 1 ? 33 : 0; }

static NSArray *screens;
@interface FakeScreen : NSObject
@property NSRect frame;
@property (retain) NSDictionary *deviceDescription;
@end
@implementation FakeScreen
+ (NSArray*)screens { return screens; }
@end
#define NSScreen FakeScreen

@interface WineContentView : NSObject
@property (retain) NSArray *subviews;
@property BOOL metalView, everHadGLContext;
@end
@implementation WineContentView
#include "metal.inc"
@end

@interface WineWindow : NSObject {
@public
    BOOL fullscreen, enteringFullScreen, exitingFullScreen;
}
@property NSInteger windowNumber;
@property (retain) FakeScreen *screen;
@property (retain) WineContentView *contentView;
@property BOOL isVisible, isMiniaturized, isOnActiveSpace, disabled, noForeground;
@property BOOL preventsAppActivation;
@property (retain) WineWindow *attachedSheet;
@property NSWindowStyleMask styleMask;
@property NSInteger level;
@property (nonatomic) NSRect frame, mouseConfinementRect;
@property CGFloat titleHeight;
@property int writes;
@end
@implementation WineWindow
#include "window.inc"
+ (NSArray *)windowNumbersWithOptions:(NSUInteger)options { return @[]; }
- (NSButton *)standardWindowButton:(NSWindowButton)button { return nil; }
- (WineWindow *)ancestorWineWindow { return self; }
- (void)postBroughtForwardEvent { assert(0); }
- (BOOL)isKeyWindow { return YES; }
+ (NSInteger)windowNumberAtPoint:(NSPoint)pt belowWindowWithWindowNumber:(NSInteger)n { return 17; }
- (NSRect)contentRectForFrameRect:(NSRect)frame { frame.size.height -= self.titleHeight; return frame; }
- (NSRect)convertRectFromScreen:(NSRect)r { return NSOffsetRect(r, -self.frame.origin.x, -self.frame.origin.y); }
- (void)setMouseConfinementRect:(NSRect)rect { self.writes++; _mouseConfinementRect = rect; }
@end
#define NSWindow WineWindow
@interface FakeApp : NSObject
@property (retain) WineWindow *keyWindow, *modalWindow;
@property (retain) NSArray *windows;
@property BOOL isActive;
@end
@implementation FakeApp
- (WineWindow*)windowWithWindowNumber:(NSInteger)n
{
    for (WineWindow *w in self.windows) if (w.windowNumber == n) return w;
    return nil;
}
@end
static FakeApp *app;
#undef NSApp
#define NSApp app
/* No WindowServer calls: fake the cursor, physical pointer and event stream. */
@interface FakeCursor : NSObject
@end
static FakeCursor *arrow, *invisible, *currentCursor;
@implementation FakeCursor
+ (instancetype)arrowCursor { return arrow; }
+ (instancetype)currentCursor { return currentCursor; }
+ (void)hide { assert(0); }
+ (void)unhide { assert(0); }
- (void)set { currentCursor = self; }
@end
#define NSCursor FakeCursor
static BOOL use_transparent_cursor(void) { return YES; }
static NSCursor *transparent_cursor(void) { return invisible; }
static int warps, geometryUpdates, detaches, sends, sentX, sentY, associatedWarps;
static BOOL raw_mouse, associated = YES, coalescing = YES, failWarp, failDetach;
static CGPoint pointer = {300, 649};
static unsigned sentFlags;
static NSInteger sentWindow, focusTarget, requestedAtSend;
static int focusRequests, keyRequests;
static WineWindow *frontWindow;
static BOOL rejectKey, activationFixes = YES;
static BOOL macdrv_finewine_activation_fixes(void) { return activationFixes; }
/* A successful makeKeyWindow sends windowDidBecomeKey to the driver. */
@interface WineWindow (ClickFocus)
- (BOOL)canBecomeKeyWindow;
- (void)makeKeyWindow;
@end
@implementation WineWindow (ClickFocus)
- (BOOL)canBecomeKeyWindow { return !rejectKey; }
- (void)makeKeyWindow
{
    keyRequests++;
    app.keyWindow = self;
    focusRequests++;
    focusTarget = self.windowNumber;
}
@end
@interface Mouse : NSObject
@property CGFloat deltaX, deltaY;
@property NSEventType type;
@property BOOL wine_commandKeyDown;
@property NSPoint locationInWindow;
@property NSInteger buttonNumber;
@property NSTimeInterval timestamp;
@property (retain) WineWindow *window;
@end
@implementation Mouse
+ (NSPoint)mouseLocation { return NSMakePoint(pointer.x, 949 - pointer.y); }
+ (BOOL)isMouseCoalescingEnabled { return coalescing; }
+ (void)setMouseCoalescingEnabled:(BOOL)enabled { coalescing = enabled; }
@end
#define NSEvent Mouse
#define CGEventGetLocation(event) pointer
#define CGSetLocalEventsSuppressionInterval(interval) ((void)0)
#define CGWarpMouseCursorPosition(pos) fake_warp(pos)
#define CGAssociateMouseAndMouseCursorPosition(attach) fake_associate(attach)
static CGError fake_warp(CGPoint pos)
{
    if (failWarp) return kCGErrorFailure;
    pointer = pos;
    if (associated) associatedWarps++;
    warps++;
    return kCGErrorSuccess;
}
static CGError fake_associate(BOOL attach)
{
    if (!attach && failDetach) return kCGErrorFailure;
    associated = attach;
    if (!attach) detaches++;
    return kCGErrorSuccess;
}
#define MOUSEEVENTF_MOVE_NOCOALESCE 0x2000
#define MOUSEEVENTF_ABSOLUTE 0x8000
#define MOUSEEVENTF_LEFTDOWN 2
#define MOUSEEVENTF_LEFTUP 4
#define MOUSEEVENTF_RIGHTDOWN 8
#define MOUSEEVENTF_RIGHTUP 16
#define MOUSEEVENTF_MIDDLEDOWN 32
#define MOUSEEVENTF_MIDDLEUP 64
#define MOUSEEVENTF_XDOWN 128
#define MOUSEEVENTF_XUP 256
#define HIThemeGetGrowBoxBounds(origin, info, bounds) ((void)(origin), (void)(info), (void)(bounds), -1)
static CGPoint cgpoint_win_from_mac(CGPoint pt) { return retina_on ? CGPointMake(pt.x * 2, pt.y * 2) : pt; }
static void macdrv_send_mouse_input(NSInteger win, unsigned flags, int x, int y, unsigned data, unsigned long t, void *raw)
{
    sends++;
    requestedAtSend = focusTarget;
    sentWindow = win;
    sentFlags = flags;
    sentX = x;
    sentY = y;
}
static dispatch_block_t pending;
static void enqueue(dispatch_block_t block) { assert(!pending); pending = [block copy]; }
#define dispatch_after(when, queue, block) enqueue(block)
static void advance(void)
{
    dispatch_block_t block = pending;
    assert(block);
    pending = nil;
    block();
    [block release];
}

/* Simulate the server transport, not the decision to save, replace or restore a clip. */
typedef CGRect RECT;
typedef void *HWND;
typedef unsigned int UINT;
static CGRect desktop, request;
static BOOL process_wine_clipcursor(HWND, UINT, BOOL);
struct set_cursor_request { UINT flags; NSInteger handle; RECT clip; };
struct thread_input {
    struct desktop *desktop;
    struct active_window { NSInteger active; } *shared;
    NSInteger suspended_clip_window;
    RECT suspended_clip;
};
static struct desktop {
    struct thread_input *foreground_input;
    int foreground_pid;
    UINT clip_flags;
    struct shared_desktop { struct { RECT clip; } cursor; } *shared;
} server;
static struct thread_input game, sender;
static struct { struct process { int id; } *process; } thread, *current = &thread;
static void set_clip_rectangle(struct desktop *d, const RECT *r, UINT flags, BOOL reset)
{
    d->clip_flags = flags;
    d->shared->cursor.clip = request = r ? *r : desktop;
    if (d->foreground_input == &game) assert(process_wine_clipcursor(NULL, flags, reset));
}
#define STATUS_RETRY 1
#define STATUS_NOT_FOUND 2
static unsigned int error;
#define set_error(n) (error = (n))
#include "server.inc"
static unsigned int restore(struct set_cursor_request *req)
{
    error = 0;
    update_cursor_clip(&sender, req);
    return error;
}
#define NtUserGetForegroundWindow() (server.foreground_input ? server.foreground_input->shared->active : 0)
#define SERVER_START_REQ(name) do { struct set_cursor_request msg = {0}, *req = &msg;
#define SERVER_END_REQ } while (0)
#define wine_server_call(req) restore(req)
#define wine_server_user_handle(hwnd) (hwnd)
#define macdrv_get_window_hwnd(w) ((w).windowNumber)

@interface WineApplicationController : NSObject {
@public
    CGRect wineCursorClip;
    NSInteger wineCursorWindow, suspendedCursorWindow, centeredCursorWindow;
    NSUInteger cursorClickSerial, unmatchedMouseDowns;
    BOOL clientWantsCursorHidden, forceNextMouseMoveAbsolute, cursorGuard, cursorUnlocked;
    BOOL mouseLook, mouseLookPendingWarp, mouseLookCoalescingWas, cursorIsCurrent, cursorHidden;
    NSCursor *cursor;
    CGPoint mouseLookLastPos;
    CGFloat mouseLookWarpDeltaX, mouseLookWarpDeltaY;
    double mouseMoveDeltaX, mouseMoveDeltaY;
    NSTimeInterval lastSetCursorPositionTime, lastCursorWarpTime;
    WineWindow *lastTargetWindow, *mouseCaptureWindow;
    NSSet *windowsBeingDragged;
    NSData *screenFrameCGRects;
    id<WineClipCursorHandler> clipCursorHandler;
}
@property (readonly) BOOL clippingCursor, cursorClipLocksWindows;
+ (instancetype)sharedController;
- (void)flipRect:(NSRect*)rect;
@end
static WineApplicationController *controller;
#include "handler.inc"

/* The event tap isn't installed by the native-only guard. */
#define WineEventTapClipCursorHandler NSClassFromString(@"WineEventTapClipCursorHandler")
@implementation WineApplicationController
- (WineWindow *)frontWineWindow { return frontWindow; }
- (void)windowGotFocus:(WineWindow *)window { focusRequests++; focusTarget = window.windowNumber; }
+ (instancetype)sharedController { return controller; }
- (void)flipRect:(NSRect*)rect { rect->origin.y = 949 - NSMaxY(*rect); }
- (NSPoint)flippedMouseLocation:(NSPoint)pt { return NSMakePoint(pt.x, 949 - pt.y); }
- (void)updateWindowsForCursorClipping { geometryUpdates++; }
- (double)ticksForEventTime:(double)t { return t; }
- (CGFloat)primaryScreenHeight { return 949; }
#include "mac.inc"
/* Cases below that exercise just the post-delivery clip/warp step. */
- (void)checkPostClick:(WineWindow *)window
{
    [self finewineCursorClick:window serial:++cursorClickSerial retries:20 requestFocus:YES];
}
@end

static BOOL grab_pointer = YES;
static int clipping_cursor;
static struct user_thread_info { int clipping_reset; BOOL clipping_cursor; } fake_thread;
#define get_user_thread_info() (&fake_thread)
#define get_virtual_screen_rect(dpi, type) desktop
#define get_clip_cursor(rect, dpi, type) (*(rect) = request)
#define EqualRect(a,b) CGRectEqualToRect(*(a), *(b))
#define intersect_rect(dst,a,b) (*(dst) = CGRectIntersection(*(a), *(b)))
#define TRACE(...) ((void)0)
#define NtGetTickCount() 1
#define InterlockedIncrement(i) (++*(i))
#define InterlockedDecrement(i) (--*(i))
static BOOL macdrv_clip_cursor(CGRect r) { return [controller finewineUpdateCursorClip:&r]; }
/* Exercise the real Mac driver handoff, mapping the fixture's CGRect to RECT. */
#define max MAX
#define left origin.x
#define top origin.y
#define right origin.x + clip->size.width
#define bottom origin.y + clip->size.height
#include "driver.inc"
#undef max
#undef left
#undef top
#undef right
#undef bottom
static struct { BOOL (*pClipCursor)(const RECT*, BOOL); } driver = {macdrv_ClipCursor}, *user_driver = &driver;
#include "win.inc"

static void send_clip(UINT flags, CGRect r)
{
    struct set_cursor_request req = {.flags = flags, .clip = r};
    update_cursor_clip(&game, &req);
}
static void unlock(void) { send_clip(SET_CURSOR_NOCLIP, CGRectZero); }
static void check_rect(WineWindow *w, NSRect expected)
{
    assert(NSEqualRects(w.mouseConfinementRect, expected));
    assert(controller.clippingCursor == !NSIsEmptyRect(expected));
}
static void leave_game(WineWindow *key)
{
    app.isActive = NO;
    [controller finewineUpdateCursorClip:&CGRectInfinite];
    suspend_cursor_clip(&server);
    check_rect(key, NSZeroRect);
    assert(!clipping_cursor && CGRectEqualToRect(request, desktop));
    app.isActive = YES;
}

int main(void)
{
    @autoreleasepool {
        FakeScreen *primary = [FakeScreen new], *other = [FakeScreen new];
        primary.frame = NSMakeRect(0, 0, 1512, 982);
        primary.deviceDescription = @{@"NSScreenNumber": @1};
        other.frame = NSMakeRect(-1920, -131, 1920, 1080);
        other.deviceDescription = @{@"NSScreenNumber": @2};
        screens = @[primary];
        WineWindow *key = [WineWindow new], *panel = [WineWindow new];
        key.windowNumber = 17;
        key.contentView = [WineContentView new];
        WineContentView *surface = [WineContentView new];
        key.contentView.subviews = @[surface];
        surface.metalView = YES;
        key.styleMask = NSWindowStyleMaskFullScreen;
        key.screen = primary;
        key.frame = NSMakeRect(0, 0, 1512, 949);
        panel.windowNumber = 23;
        panel.frame = NSMakeRect(0, 917, 1512, 32);
        panel.screen = primary;
        key.isVisible = key.isOnActiveSpace = panel.isVisible = panel.isOnActiveSpace = YES;
        app = [FakeApp new];
        app.isActive = YES;
        app.windows = @[panel, key];
        frontWindow = key;
        app.keyWindow = key;
        arrow = currentCursor = [NSCursor new];
        invisible = [NSCursor new];
        controller = [WineApplicationController new];
        controller->wineCursorClip = CGRectInfinite;
        struct active_window active = {key.windowNumber};
        struct shared_desktop shared = {0};
        struct process process = {43};
        thread.process = &process;
        server.foreground_pid = process.id;
        server.foreground_input = &game;
        server.shared = &shared;
        game.shared = &active;
        game.desktop = sender.desktop = &server;
        retina_on = YES;
        desktop = CGRectMake(0, 0, 3024, 1898);
        NSRect inner = NSMakeRect(2, 2, 1508, 945);
        /* The first input is a stationary click: no motion, key event or clip.
         * AppKit is already key, but Wine hasn't activated the game. */
        Mouse *button = [Mouse new];
        button.window = key;
        button.type = NSEventTypeLeftMouseDown;
        button.timestamp = 1;
        active.active = 0;
        assert(!controller->lastTargetWindow);
        [controller handleMouseButton:button];
        assert(sends == 1 && sentFlags == (MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_LEFTDOWN));
        assert(sentWindow == key.windowNumber && sentX == 600 && sentY == 1298);
        assert(focusRequests == 1 && focusTarget == key.windowNumber && controller->lastTargetWindow == key);
        /* Raw input uses the server foreground queue at send time. */
        assert(requestedAtSend == key.windowNumber);
        assert(!warps && associated);
        active.active = key.windowNumber;
        if (pending) advance();
        assert(currentCursor == arrow && associated && !warps);
        button.type = NSEventTypeLeftMouseUp;
        [controller handleMouseButton:button];
        assert(sends == 2 && sentFlags == (MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_LEFTUP));
        /* The launcher handed off to a visible app with no key window.
         * Nothing else will make it key: no keyboard, motion or Cmd-Tab. */
        active.active = panel.windowNumber;
        app.keyWindow = nil;
        focusTarget = panel.windowNumber;
        button.type = NSEventTypeLeftMouseDown;
        [controller handleMouseButton:button];
        assert(app.keyWindow == key && keyRequests == 1);
        assert(focusRequests == 2 && requestedAtSend == key.windowNumber);
        assert(sends == 3 && sentX == 600 && sentY == 1298 && !warps);
        active.active = key.windowNumber;
        if (pending) advance();
        button.type = NSEventTypeLeftMouseUp;
        [controller handleMouseButton:button];
        assert(sends == 4 && sentFlags == (MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_LEFTUP));
        assert(!pending && associated && !warps);

        /* The click can also beat activation. AppKit never chooses a key
         * window on its own when mouse look consumes the event. */
        app.isActive = NO;
        app.keyWindow = nil;
        active.active = panel.windowNumber;
        button.type = NSEventTypeLeftMouseDown;
        [controller handleMouseButton:button];
        assert(pending && !app.keyWindow && keyRequests == 1 && sends == 5);
        app.isActive = YES;
        advance();
        assert(app.keyWindow == key && keyRequests == 2 && focusRequests == 3);
        active.active = key.windowNumber;
        if (pending) advance();
        button.type = NSEventTypeLeftMouseUp;
        [controller handleMouseButton:button];
        assert(!pending && sends == 6 && !warps && associated);

        /* A deferred activation/Metal callback must not manufacture a click,
         * choose a window, or steal an existing capture or dialog's focus. */
        active.active = panel.windowNumber;
        app.keyWindow = nil;
        assert(![controller finewineSyncGameFocus:nil] && !app.keyWindow);
        rejectKey = YES;
        assert(![controller finewineSyncGameFocus:key] && !app.keyWindow);
        rejectKey = NO;
        app.keyWindow = panel;
        assert(![controller finewineSyncGameFocus:key] && app.keyWindow == panel);
        app.keyWindow = key;
        app.isActive = NO;
        assert(![controller finewineSyncGameFocus:nil]);
        app.isActive = YES;
        activationFixes = NO;
        assert(![controller finewineSyncGameFocus:nil]);
        activationFixes = YES;
        key.disabled = YES;
        assert(![controller finewineSyncGameFocus:nil]);
        key.disabled = NO;
        key.preventsAppActivation = YES;
        assert(![controller finewineSyncGameFocus:nil]);
        key.preventsAppActivation = NO;
        controller->mouseCaptureWindow = panel;
        assert(![controller finewineSyncGameFocus:nil]);
        controller->mouseCaptureWindow = nil;
        controller->windowsBeingDragged = [NSSet setWithObject:key];
        assert(![controller finewineSyncGameFocus:nil]);
        controller->windowsBeingDragged = nil;
        app.modalWindow = panel;
        assert(![controller finewineSyncGameFocus:nil]);
        app.modalWindow = nil;
        key.attachedSheet = panel;
        assert(![controller finewineSyncGameFocus:nil]);
        key.attachedSheet = nil;
        key->enteringFullScreen = YES;
        assert(![controller finewineSyncGameFocus:nil]);
        key->enteringFullScreen = NO;
        surface.metalView = NO;
        assert(![controller finewineSyncGameFocus:nil]);
        surface.metalView = YES;
        assert(focusRequests == 3 && keyRequests == 2 && sends == 6);
        assert([controller finewineSyncGameFocus:nil]);
        active.active = key.windowNumber;
        assert(![controller finewineSyncGameFocus:nil]);
        assert(focusRequests == 4 && keyRequests == 2 && sends == 6 && !warps);

        /* A different window coming forward, then a modal dialog, must
         * prevent a late activation retry from selecting the old game. */
        app.keyWindow = nil;
        app.isActive = NO;
        button.type = NSEventTypeLeftMouseDown;
        [controller handleMouseButton:button];
        frontWindow = panel;
        app.isActive = YES;
        advance();
        assert(!app.keyWindow && pending && keyRequests == 2);
        app.modalWindow = panel;
        frontWindow = key;
        advance();
        assert(!app.keyWindow && !pending && keyRequests == 2);
        app.modalWindow = nil;
        button.type = NSEventTypeLeftMouseUp;
        [controller handleMouseButton:button];
        button.wine_commandKeyDown = YES;
        button.type = NSEventTypeLeftMouseDown;
        [controller handleMouseButton:button];
        button.type = NSEventTypeLeftMouseUp;
        [controller handleMouseButton:button];
        assert(!app.keyWindow && !pending && focusRequests == 4 && sends == 10);
        button.wine_commandKeyDown = NO;
        app.keyWindow = key;
        sends = 0;
        send_clip(SET_CURSOR_CLIP | SET_CURSOR_FSCLIP, desktop);
        [controller checkPostClick:key];
        check_rect(key, NSZeroRect);
        [controller hideCursor];
        check_rect(key, NSMakeRect(755.5, 474, 1, 1));
        assert(CGRectEqualToRect(controller->clipCursorHandler.cursorClipRect, NSRectToCGRect(inner)));
        CGPoint center = CGPointMake(756, 474.5);
        assert(!raw_mouse && !controller.cursorClipLocksWindows && !geometryUpdates);
        assert(!associated && !coalescing && warps == 1 && CGPointEqualToPoint(pointer, center));
        [controller finewineUpdateCursorClip:NULL];
        assert(detaches == 1);
        associated = YES; /* a system grab ended, but the pointer didn't move */
        [controller checkPostClick:key];
        assert(warps == 1 && detaches == 2 && !associated);
        Mouse *move = [Mouse new];
        move.type = NSEventTypeMouseMoved;
        move.timestamp = controller->lastSetCursorPositionTime + 1;
        move.deltaX = 1.25;
        move.deltaY = -2.75;
        [controller handleMouseMove:move];
        assert(sends == 1 && sentWindow == key.windowNumber && !(sentFlags & MOUSEEVENTF_ABSOLUTE));
        assert(sentX == 2 && sentY == -5);
        [controller handleMouseMove:move];
        assert(sentX == 3 && sentY == -6);
        pointer = CGPointMake(800, 946); /* stale lock after the pointer escaped */
        [controller checkPostClick:key];
        assert(warps == 2 && !associated && CGPointEqualToPoint(pointer, center));
        [controller setCursorPosition:CGPointMake(100, 225)];
        assert(warps == 2 && CGPointEqualToPoint(pointer, center));
        [controller unhideCursor];
        assert(associated && coalescing && CGPointEqualToPoint(pointer, CGPointMake(100, 225)));
        check_rect(key, NSZeroRect);
        warps = 0;
        send_clip(SET_CURSOR_CLIP, desktop);
        check_rect(key, inner);
        int writes = key.writes;
        send_clip(SET_CURSOR_CLIP, desktop);
        [controller checkPostClick:key];
        assert(key.writes == writes && !warps);
        key.mouseConfinementRect = NSZeroRect;
        [controller checkPostClick:key];
        check_rect(key, inner);
        leave_game(key);
        send_clip(SET_CURSOR_CLIP | SET_CURSOR_FSCLIP, desktop);
        [controller checkPostClick:key];
        check_rect(key, inner);
        assert(server.clip_flags == SET_CURSOR_CLIP && !panel.writes);
        unlock();
        [controller checkPostClick:key];
        check_rect(key, NSZeroRect);

        CGRect tight = CGRectMake(1511, 948, 2, 2);
        send_clip(SET_CURSOR_CLIP, tight);
        NSRect local = NSMakeRect(755.5, 474, 1, 1);
        check_rect(key, local);
        assert(controller.cursorClipLocksWindows && warps == 1);
        [controller hideCursor];
        key.mouseConfinementRect = NSZeroRect;
        [controller checkPostClick:key];
        check_rect(key, local);
        assert(warps == 1 && !panel.writes);
        send_clip(SET_CURSOR_CLIP | SET_CURSOR_FSCLIP, desktop);
        assert(CGRectEqualToRect(request, tight));
        [controller unhideCursor];
        leave_game(key);
        app.keyWindow = panel;
        [controller checkPostClick:panel];
        check_rect(panel, NSZeroRect);
        app.keyWindow = key;
        [controller finewineUpdateCursorClip:NULL];
        check_rect(key, NSZeroRect);
        [controller checkPostClick:key];
        check_rect(key, local);
        assert(CGRectEqualToRect(request, tight));
        leave_game(key);
        unlock(); /* release from the game while no native clip is installed */
        [controller checkPostClick:key];
        check_rect(key, NSZeroRect);
        send_clip(SET_CURSOR_CLIP, tight);
        leave_game(key);
        CGRect pixel = CGRectMake(1511, 949, 1, 1);
        send_clip(SET_CURSOR_CLIP, pixel);
        [controller checkPostClick:key];
        check_rect(key, NSMakeRect(755.5, 474, 0.5, 0.5));
        CGPoint point = CGPointMake(-50, 1000);
        [controller->clipCursorHandler clipCursorLocation:&point];
        assert(CGPointEqualToPoint(point, CGPointMake(755.5, 474.5)));
        leave_game(key);
        server.foreground_pid++;
        [controller checkPostClick:key];
        check_rect(key, NSZeroRect);
        server.foreground_pid--;
        unlock();
        advance();
        check_rect(key, NSZeroRect);

        key.styleMask = 0;
        key.frame = NSMakeRect(100, 120, 800, 632);
        key.titleHeight = 32;
        [controller hideCursor];
        check_rect(key, NSMakeRect(0, 0, 800, 600));
        assert(associated && coalescing);
        assert(!controller.cursorClipLocksWindows);
        key.frame = NSMakeRect(200, 100, 640, 512);
        [controller finewineUpdateCursorClip:NULL];
        check_rect(key, NSMakeRect(0, 0, 640, 480));
        assert(CGRectEqualToRect(controller->clipCursorHandler.cursorClipRect, CGRectMake(200, 369, 640, 480)));
        key->enteringFullScreen = YES;
        [controller finewineUpdateCursorClip:NULL];
        check_rect(key, NSZeroRect);
        key->enteringFullScreen = NO;
        key.isMiniaturized = YES;
        [controller checkPostClick:key];
        check_rect(key, NSZeroRect);
        key.isMiniaturized = NO;
        surface.metalView = NO;
        [controller finewineUpdateCursorClip:NULL];
        check_rect(key, NSZeroRect);
        surface.metalView = YES;
        [controller checkPostClick:key];
        check_rect(key, NSMakeRect(0, 0, 640, 480));
        [controller unhideCursor];
        check_rect(key, NSZeroRect);
        app.keyWindow = nil; /* request before AppKit finishes activating */
        send_clip(SET_CURSOR_CLIP, CGRectMake(300, 600, 400, 400));
        check_rect(key, NSZeroRect);
        app.keyWindow = key;
        [controller checkPostClick:key];
        check_rect(key, NSMakeRect(0, 349, 150, 131));
        key.frame = NSMakeRect(210, 100, 640, 512);
        [controller finewineUpdateCursorClip:NULL];
        check_rect(key, NSMakeRect(0, 349, 140, 131));
        unlock();
        [controller checkPostClick:key];
        check_rect(key, NSZeroRect);

        screens = @[primary, other];
        key.screen = other;
        key.titleHeight = 0;
        key.frame = other.frame;
        key->fullscreen = YES;
        retina_on = NO;
        desktop = CGRectMake(-1920, 0, 3432, 1080);
        send_clip(SET_CURSOR_CLIP, CGRectMake(-1920, 0, 1920, 1080));
        check_rect(key, NSMakeRect(2, 2, 1916, 1076));
        assert(CGRectEqualToRect(controller->clipCursorHandler.cursorClipRect, CGRectMake(-1918, 2, 1916, 1076)));
        app.keyWindow = nil;
        [controller finewineUpdateCursorClip:NULL];
        check_rect(key, NSZeroRect);
        app.keyWindow = key;
        [controller checkPostClick:key];
        check_rect(key, NSMakeRect(2, 2, 1916, 1076));
        unlock();
        check_rect(key, NSZeroRect);
        [controller hideCursor];
        assert(!associated && CGPointEqualToPoint(pointer, CGPointMake(-960, 540)));
        key.isOnActiveSpace = NO;
        [controller finewineUpdateCursorClip:NULL];
        check_rect(key, NSZeroRect);
        assert(associated && coalescing);
        key.isOnActiveSpace = YES;
        [controller finewineUpdateCursorClip:NULL];
        assert(!associated);
        key->enteringFullScreen = YES;
        [controller finewineUpdateCursorClip:NULL];
        check_rect(key, NSZeroRect);
        assert(associated);
        key->enteringFullScreen = NO;
        [controller checkPostClick:key];
        assert(!associated);
        unlock();
        send_clip(SET_CURSOR_CLIP | SET_CURSOR_FSCLIP, desktop);
        [controller checkPostClick:key];
        check_rect(key, NSZeroRect);
        assert(associated && coalescing);
        [controller unhideCursor];

        /* First AppKit, then Wine activates the game, on different turns. */
        CGRect monitor = CGRectMake(-1920, 0, 1920, 1080);
        send_clip(SET_CURSOR_CLIP, monitor);
        [controller hideCursor];
        leave_game(key);
        app.isActive = NO;
        app.keyWindow = nil;
        active.active = 0;
        controller->lastTargetWindow = panel;
        button.type = NSEventTypeLeftMouseDown;
        button.timestamp = controller->lastCursorWarpTime + 1;
        int clicks = sends, focusBefore = focusRequests;
        [controller handleMouseButton:button];
        assert(sends == clicks + 1 && sentWindow == key.windowNumber && (sentFlags & MOUSEEVENTF_LEFTDOWN));
        assert(associated && pending && focusRequests == focusBefore);
        app.isActive = YES;
        app.keyWindow = key;
        advance();
        assert(associated && pending && game.suspended_clip_window == key.windowNumber);
        assert(focusRequests == focusBefore + 1 && controller->lastTargetWindow == key);
        advance();
        assert(focusRequests == focusBefore + 1 && pending);
        active.active = key.windowNumber;
        advance();
        assert(!pending && !associated && !game.suspended_clip_window);
        assert(CGRectEqualToRect(request, monitor));
        button.type = NSEventTypeLeftMouseUp;
        [controller handleMouseButton:button];
        assert(sends == clicks + 2 && sentFlags == MOUSEEVENTF_LEFTUP);

        CGRect narrow = CGRectMake(-485, 400, 1, 1);
        send_clip(SET_CURSOR_CLIP, narrow);
        assert(associated && CGPointEqualToPoint(pointer, narrow.origin));
        check_rect(key, NSMakeRect(1435, 679, 1, 1));
        leave_game(key);
        active.active = 0;
        [controller checkPostClick:key];
        assert(pending);
        unlock();
        active.active = key.windowNumber;
        advance();
        assert(!pending && associated);
        check_rect(key, NSZeroRect);
        send_clip(SET_CURSOR_CLIP, narrow);
        leave_game(key);
        server.foreground_input = NULL;
        unlock(); /* server sees the release, foreground driver does not */
        server.foreground_input = &game;
        [controller finewineUpdateCursorClip:NULL];
        assert(associated);
        [controller checkPostClick:key];
        check_rect(key, NSZeroRect);
        assert(associated && !game.suspended_clip_window);
        [controller unhideCursor];
        failWarp = YES;
        [controller hideCursor];
        assert(associated && ![controller mouseLookActive]);
        failWarp = NO;
        failDetach = YES;
        [controller checkPostClick:key];
        assert(associated && ![controller mouseLookActive]);
        failDetach = NO;
        [controller checkPostClick:key];
        assert(!associated && [controller mouseLookActive]);
        [controller unhideCursor];
        assert(associated && coalescing);
        /* No saved Wine clip, no move and no key input. A stationary press
         * must reach the game before camera capture, even at the Dock edge. */
        active.active = 0;
        pointer = CGPointMake(-800, 1074);
        [controller hideCursor];
        assert(associated && !controller->suspendedCursorWindow);
        controller->lastTargetWindow = nil;
        button.type = NSEventTypeLeftMouseDown;
        button.timestamp = controller->lastCursorWarpTime + 1;
        clicks = sends;
        focusBefore = focusRequests;
        [controller handleMouseButton:button];
        assert(sends == clicks + 1 && sentWindow == key.windowNumber && sentX == -800 && sentY == 1074);
        assert(sentFlags == (MOUSEEVENTF_LEFTDOWN | MOUSEEVENTF_ABSOLUTE));
        assert(associated && pending && focusRequests == focusBefore + 1);
        active.active = key.windowNumber;
        advance();
        assert(!pending && !associated && CGPointEqualToPoint(pointer, CGPointMake(-960, 540)));
        assert(sends == clicks + 1 && controller->lastTargetWindow == key);
        button.type = NSEventTypeLeftMouseUp;
        [controller handleMouseButton:button];
        assert(sends == clicks + 2 && sentFlags == MOUSEEVENTF_LEFTUP);
        [controller unhideCursor];
        /* The game hides the cursor after the click, before Wine's foreground
         * catches up. There may be no more AppKit events until the next move. */
        active.active = 0;
        pointer = CGPointMake(-12, 441);
        button.type = NSEventTypeLeftMouseDown;
        button.timestamp = controller->lastCursorWarpTime + 1;
        int attachedBefore = associatedWarps;
        [controller handleMouseButton:button];
        [controller hideCursor];
        assert(associated && currentCursor == invisible);
        active.active = key.windowNumber;
        if (pending) advance();
        assert(!associated && CGPointEqualToPoint(pointer, CGPointMake(-960, 540)));
        assert(associatedWarps == attachedBefore && !pending);
        /* An AppKit grab restores its arrow and association without notifying
         * Wine. A stationary press must restore both, without a second warp. */
        associated = YES;
        currentCursor = arrow;
        int beforeWarps = warps;
        [controller handleMouseButton:button];
        assert(!associated && currentCursor == invisible && warps == beforeWarps);
        [controller setCursorPosition:CGPointMake(-300, 420)];
        /* Also recover if no button/key or visibility transition follows a grab. */
        associated = YES;
        currentCursor = arrow;
        pointer = CGPointMake(-910, 546);
        move.timestamp = controller->lastCursorWarpTime + 1;
        move.deltaX = 50;
        move.deltaY = 6;
        clicks = sends;
        [controller handleMouseMove:move];
        assert(sends == clicks + 1 && sentX == 50 && sentY == 6 && !(sentFlags & MOUSEEVENTF_ABSOLUTE));
        assert(!associated && currentCursor == invisible && CGPointEqualToPoint(pointer, CGPointMake(-960, 540)));
        assert(warps == beforeWarps + 1 && associatedWarps == attachedBefore);
        [controller unhideCursor];
        assert(associated && currentCursor == arrow && CGPointEqualToPoint(pointer, CGPointMake(-300, 420)));
        /* A new request can arrive between the press and Wine activation.
         * The game uses the last pixel for the bottom and right edges. */
        CGRect lastPixel = CGRectMake(-1920, 0, 1919, 1079);
        active.active = 0;
        [controller handleMouseButton:button];
        assert(pending);
        send_clip(SET_CURSOR_CLIP, lastPixel);
        [controller hideCursor];
        assert(associated);
        active.active = key.windowNumber;
        advance();
        check_rect(key, NSMakeRect(959.5, 539.5, 1, 1));
        assert(!associated && !pending && CGRectEqualToRect(request, lastPixel));
        assert(CGPointEqualToPoint(pointer, CGPointMake(-960, 540)));
        [controller unhideCursor];
        check_rect(key, NSMakeRect(0, 1, 1919, 1079));
        assert(associated && currentCursor == arrow);
        [controller hideCursor];
        active.active = 0;
        [controller checkPostClick:key];
        assert(pending);
        unlock();
        active.active = key.windowNumber;
        advance();
        [controller checkPostClick:key];
        check_rect(key, NSZeroRect);
        assert(associated && !pending && coalescing);
        [controller unhideCursor];
        raw_mouse = YES;
        int before = detaches;
        [controller hideCursor];
        assert(detaches == before + 1 && !associated);
        [controller unhideCursor];
        assert(associated && coalescing);
        puts("Launch focus, windowed and fullscreen cursor, center lock, relative motion, click recovery and release checks passed");
    }
    return 0;
}

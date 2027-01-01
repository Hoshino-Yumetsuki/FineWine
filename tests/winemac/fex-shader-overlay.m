/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Run the staged ARC host with a private counter file. No game, user
 * preferences, system notification names, activation, input or capture. */
#include <notify.h>
#include <string.h>
#include <stdlib.h>

static const char testName[] = "self.finewine.shader-overlay.test";
static unsigned registrations;
static uint32_t register_test_name(const char *name, int *token)
{
    if (strcmp(name, testName)) abort();
    ++registrations;
    return notify_register_check(name, token);
}

#define notify_register_check register_test_name
#define main wsd_entry_point
#import "wsd.m"
#undef main
#undef notify_register_check

#define CHECK(test) do { if (!(test)) { fprintf(stderr, "overlay:%d failed: %s\n", __LINE__, #test); return 1; } } while (0)
#define WAIT(test, seconds) do { double deadline = now() + (seconds); \
    while (!(test) && now() < deadline) pump(0.02); CHECK(test); } while (0)
#define ADD(field, n) __atomic_fetch_add(&writer->field, n, __ATOMIC_RELEASE)

static void pump(double seconds)
{
    @autoreleasepool {
        NSDate *until = [NSDate dateWithTimeIntervalSinceNow:seconds];
        if (!NSApp) [NSRunLoop.mainRunLoop runUntilDate:until];
        else while (until.timeIntervalSinceNow > 0) {
            NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until
                                   inMode:NSDefaultRunLoopMode dequeue:YES];
            if (event) [NSApp sendEvent:event];
            [NSApp updateWindows];
        }
    }
}

static int activity(FWShaderCounters *writer, int token)
{
    /* A completed one-off counts, but Compact must not even build a view. */
    ADD(started, 1);
    ADD(finished, 1);
    WAIT(seen_finished == 1 && !tick_timer, 1);
    CHECK(!panel && !registrations);
    ADD(pipelines_started, 31);
    ADD(pipelines_cached, 31);
    ADD(pipelines_finished, 31);
    WAIT(seen_p_cached == 31 && !tick_timer, 1);
    CHECK(!panel && !compact_ready);
    ADD(started, 2);
    WAIT(compact_ready && seen_started == 3, 1);
    CHECK(!panel && !seen_queued && [[FWShaderOverlay text] containsString:@"1 (2 waiting)"]);

    /* Accelerate only the 60-second gap. A subsequent start must still wake. */
    last_change -= 61;
    [FWShaderOverlay tick:tick_timer];
    CHECK(!tick_timer && stuck_allowance == 2);
    ADD(started, 1);
    WAIT(compact_ready && seen_started == 4, 1);
    ADD(finished, 2);
    WAIT(seen_finished == 3, 1);
    CHECK(!stuck_allowance && [[FWShaderOverlay text] containsString:@"3 (1 waiting)"]);
    CHECK(!registrations && token == NOTIFY_TOKEN_INVALID);
    return 0;
}

static int detailed(FWShaderCounters *writer, int token)
{
    ADD(pipelines_started, 5);
    ADD(pipelines_finished, 4);
    ADD(pipelines_cached, 3);
    WAIT(seen_p_finished == 4 && shown_mode == mode_detailed, 1);
    CHECK(!panel && [[FWShaderOverlay text] isEqual:@"Building pipelines… 4 · 3 from cache · 1 in progress"]);
    CHECK(notify_set_state(token, mode_off) == NOTIFY_STATUS_OK);
    WAIT(shown_mode == mode_off, 1);
    ADD(started, 2);
    WAIT(seen_started == 2, 1);
    CHECK(!panel && notify_set_state(token, mode_compact) == NOTIFY_STATUS_OK);
    WAIT(shown_mode == mode_compact && compact_ready, 1);
    CHECK(!panel && registrations == 1);
    return 0;
}

/* WSD normally allows its root to become key. This test root never can. */
@interface ShaderWindow : WsdNSWindow
@end
@implementation ShaderWindow
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

static WsdWindow *test_root(WsdClient *client, NSRect rect)
{
    WsdWindow *w = [WsdWindow new];
    w.client = client;
    w.windowId = 1;
    client.windows = [@{@1:w} mutableCopy];
    [g_clients addObject:client];
    w.window = [[ShaderWindow alloc] initWithContentRect:rect styleMask:NSWindowStyleMaskBorderless
                                               backing:NSBackingStoreBuffered defer:NO];
    w.window.releasedWhenClosed = NO;
    w.window.ignoresMouseEvents = YES;
    w.window.backgroundColor = NSColor.darkGrayColor;
    w.window.hasShadow = NO;
    w.window.delegate = w;
    w.view = [[WsdView alloc] initWithFrame:w.window.contentView.bounds];
    w.view.owner = w;
    w.view.wantsLayer = YES;
    w.layer = (FWMacMetalLayer *)w.view.layer;
    [w.window.contentView addSubview:w.view];
    [w.window orderFrontRegardless];
    return w;
}

static int window_test(FWShaderCounters *writer, int token)
{
    [NSApplication sharedApplication];
    /* AppKit may activate an accessory app during the first orderFrontRegardless,
     * before any shader activity. Isolate root setup from the behavior under test. */
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    CHECK(NSApp.activationPolicy == NSApplicationActivationPolicyProhibited);
    [NSApp finishLaunching];
    g_clients = [NSMutableSet set];
    g_dev = MTLCreateSystemDefaultDevice();
    NSRect screen = primary_screen().visibleFrame;
    WsdClient *client = [WsdClient new], *other = [WsdClient new];
    WsdWindow *w = test_root(client, NSMakeRect(NSMinX(screen) + 20, NSMinY(screen) + 20, 520, 210));
    NSWindow *root = w.window;
    WAIT(root.occlusionState & NSWindowOcclusionStateVisible, 1);
    NSSize need = NSMakeSize(212, 68);
    CHECK(overlay_choose_target(root, need) == root && !overlay_choose_target(nil, need));
    WsdWindow *plane = [w overlayAt:NSMakeRect(0, 0, 520, 210)];
    plane.client = other; /* a cross-client child, still on this host root */
    plane.childId = 12345;
    CHECK(overlay_choose_target(nil, need) == root);
    plane.layer.hidden = YES;
    CHECK(!overlay_choose_target(root, need));
    plane.layer.hidden = NO;
    w.ownerTarget = (struct fw_surface){123, 99, 1}; /* OWNER before EXPORT */
    CHECK(!overlay_choose_target(root, need));
    w.ownerTarget = (struct fw_surface){0};
    w.pendingHide = 1;
    CHECK(!overlay_choose_target(root, need));
    w.pendingHide = 0;
    ((WsdNSWindow *)root).noActivate = YES;
    CHECK(!overlay_choose_target(root, need));
    ((WsdNSWindow *)root).noActivate = NO;

    /* Two clients may use the same slot. A dialog's Cocoa parent also
     * matters between its show and focus events, not just the key flag. */
    WsdWindow *peer = test_root(other, NSMakeRect(NSMinX(screen) + 40, NSMinY(screen) + 40, 330, 200));
    WAIT(peer.window.occlusionState & NSWindowOcclusionStateVisible, 1);
    CHECK(!overlay_choose_target(peer.window, need));
    [peer overlayAt:NSMakeRect(0, 0, 330, 200)];
    CHECK(!overlay_choose_target(nil, need));
    CHECK(overlay_choose_target(root, need) == root && overlay_choose_target(peer.window, need) == peer.window);
    peer.popupOwner = w;
    [peer syncParent];
    CHECK(peer.window.parentWindow == root && !overlay_choose_target(peer.window, need));
    CHECK(!overlay_choose_target(root, need));
    [peer destroy];
    [other.windows removeAllObjects];
    CHECK(overlay_choose_target(root, need) == root);

    /* Allow activation again before showing any overlay. Catch even transient
     * focus theft instead of checking just at the end of the animation. */
    CHECK([NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory]);
    CHECK(NSApp.activationPolicy == NSApplicationActivationPolicyAccessory);
    CHECK(!NSApp.active && !NSApp.keyWindow);
    __block BOOL activated = NO;
    id observer = [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidBecomeActiveNotification
                           object:NSApp queue:nil usingBlock:^(NSNotification *note) { activated = YES; }];
    FWShaderOverlayStart();
    ADD(pipelines_started, 6);
    ADD(pipelines_finished, 6);
    ADD(pipelines_cached, 6);
    WAIT(seen_p_finished == 6 && !tick_timer, 1);
    CHECK(!panel);
    ADD(started, 4);
    WAIT(panel.visible && panel.alphaValue > 0.9, 2);
    CHECK(panel.parentWindow == root && panel.level == root.level && panel.ignoresMouseEvents);
    CHECK(!panel.canBecomeKeyWindow && !panel.canBecomeMainWindow && panel.excludedFromWindowsMenu);
    CHECK(!NSApp.keyWindow && !NSApp.active && !panel.keyWindow && !root.keyWindow);
    BOOL wantGlass = NO;
    if (@available(macOS 26, *)) wantGlass = !getenv("FINEWINE_TEST_OVERLAY_FALLBACK_MATERIAL");
    CHECK([panel.contentView isKindOfClass:wantGlass ? NSClassFromString(@"NSGlassEffectView") : NSVisualEffectView.class]);
    CHECK(fabs(NSMaxX(panel.frame) - NSMaxX(root.frame) + 16) <= 1);
    CHECK(fabs(NSMaxY(panel.frame) - NSMaxY(root.frame) + 16) <= 1);
    g_metal_hud = YES;
    ADD(finished, 2);
    WAIT(fabs(NSMinX(panel.frame) - NSMinX(root.frame) - 16) <= 1 && bar.doubleValue == 0.5, 1);
    CHECK([label.stringValue isEqual:@"Compiling shaders… 2 (2 waiting)"] && !bar.isIndeterminate);
    w.spaceEntering = YES;
    WAIT(!panel.visible && !panel.parentWindow, 1);
    w.spaceEntering = NO;
    WAIT(panel.parentWindow == root, 1);
    CHECK(notify_set_state(token, mode_off) == NOTIFY_STATUS_OK);
    WAIT(!panel.visible && !panel.parentWindow, 1);
    CHECK(notify_set_state(token, mode_detailed) == NOTIFY_STATUS_OK);
    WAIT(panel.visible && [label.stringValue hasPrefix:@"Building pipelines… 6"], 1);
    CHECK([label.stringValue containsString:@"6 from cache"]);
    CHECK(notify_set_state(token, mode_compact) == NOTIFY_STATUS_OK);
    WAIT(panel.visible && shown_mode == mode_compact && compact_ready, 1);
    ADD(finished, 2);
    WAIT(bar.isIndeterminate, 1);
    double end = now();
    while (tick_timer && now() - end < 3) {
        ADD(pipelines_started, 1);
        ADD(pipelines_finished, 1);
        ADD(pipelines_cached, 1);
        pump(0.05);
    }
    CHECK(!tick_timer && !panel.visible && !panel.parentWindow && now() - end > 1);
    ADD(started, 1);
    WAIT(panel.visible && panel.parentWindow == root, 1);
    CHECK(!bar.doubleValue && !NSApp.active && !NSApp.keyWindow);
    [w destroy];
    [client.windows removeAllObjects];
    WAIT(!panel.visible && !panel.parentWindow && !attached, 1);
    [NSNotificationCenter.defaultCenter removeObserver:observer];
    CHECK(!activated);
    return 0;
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        CHECK(argc == 3);
        const char *mode = argv[1];
        if (!strcmp(mode, "missing")) {
            FWShaderOverlayStart();
            CHECK(!overlay_activity && !tick_timer && !panel && !registrations);
            puts("shader overlay: missing map OK");
            return 0;
        }
        FWShaderCounters initial = {.version = 1, .size = sizeof(initial)};
        int fd = open(argv[2], O_WRONLY | O_CREAT | O_EXCL, 0600);
        CHECK(fd >= 0 && write(fd, &initial, sizeof(initial)) == sizeof(initial));
        close(fd);
        setenv("FINEWINE_SHADER_ACTIVITY", argv[2], 1);
        FWShaderCounters *writer = FWShaderMap(true);
        CHECK(writer);
        int token = NOTIFY_TOKEN_INVALID;
        BOOL window = !strcmp(mode, "window");
        if (window || !strcmp(mode, "detailed")) {
            CHECK(notify_register_check(testName, &token) == NOTIFY_STATUS_OK);
            setenv("FINEWINE_SHADER_NOTIFY", testName, 1);
        }
        setenv("FINEWINE_SHADER_OVERLAY", window ? "compact" : mode, 1);
        if (window) CHECK(!window_test(writer, token));
        else {
            FWShaderOverlayStart();
            if (!strcmp(mode, "off")) {
                ADD(started, 2);
                pump(0.35);
                CHECK(!tick_timer && !panel && !registrations);
            } else if (!strcmp(mode, "compact")) CHECK(!activity(writer, token));
            else CHECK(!detailed(writer, token));
        }
        CHECK(overlay_activity && overlay_activity != writer && !memcmp(writer, overlay_activity, sizeof(initial)));
        if (token != NOTIFY_TOKEN_INVALID) notify_cancel(token);
        printf("shader overlay: %s OK\n", mode);
        return 0;
    }
}

/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Real NSWindow dispatch and WSD encoding, without showing, activating,
 * capturing the pointer or posting to the system event queue. */
#import <Cocoa/Cocoa.h>
#define CGAssociateMouseAndMouseCursorPosition(value) (abort(), kCGErrorFailure)
#define CGWarpMouseCursorPosition(point) (abort(), kCGErrorFailure)
#define CGBeginDisplayConfiguration(config) (abort(), kCGErrorFailure)
static void pump(double seconds) __attribute__((unused));
#include "fex-test-window.h"

#define CHECK(c) do { if (!(c)) { fprintf(stderr, "responder:%d: %s\n", __LINE__, #c); exit(1); } } while (0)

/* Retain the actual wire bytes instead of writing to a socket. */
@interface MotionClient : WsdClient @end
@implementation MotionClient
- (void)flush {}
@end

@interface NativeView : NSView @end
@implementation NativeView
- (BOOL)acceptsFirstResponder { return YES; }
@end

static void check_hidden(WsdWindow *w)
{
    CHECK(!NSApp.active && !w.window.visible && !w.window.keyWindow);
    CHECK(!g_injecting && !g_cursor_owner && !g_relative_global);
}

static void move(WsdWindow *w, NSPoint offset, BOOL expected)
{
    NSWindow *window = w.window;
    check_hidden(w);
    NSPoint p = [w.view convertPoint:NSMakePoint(offset.x, NSHeight(w.view.bounds) - offset.y) toView:nil];
    CHECK(window.acceptsMouseMovedEvents && [window.contentView hitTest:p] == w.view);
    NSEvent *event = [NSEvent mouseEventWithType:NSEventTypeMouseMoved location:p modifierFlags:0
                                      timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:window.windowNumber
                                        context:nil eventNumber:1 clickCount:0 pressure:0];
    NSMutableData *wire = w.client.outbuf;
    wire.length = 0;
    [window sendEvent:event];
    check_hidden(w);
    if (!expected) {
        CHECK(!wire.length);
        return;
    }
    struct wsd_hdr header;
    struct wsd_ev_motion motion;
    CHECK(wire.length == sizeof(header) + sizeof(motion));
    [wire getBytes:&header length:sizeof(header)];
    [wire getBytes:&motion range:NSMakeRange(sizeof(header), sizeof(motion))];
    CHECK(header.type == WSD_EV_MOTION && header.len == sizeof(motion));
    CHECK(motion.window_id == w.windowId && !motion.flags && motion.time_ns == (uint64_t)(event.timestamp * 1e9));
    CGFloat scale = backing_scale(window);
    CHECK(motion.x == (float)(offset.x * scale) && motion.y == (float)(offset.y * scale));
    CHECK(window.firstResponder == w.view);
}

static void exercise(MotionClient *client, uint32_t slot)
{
    struct wsd_window_create c = {slot, 640, 480, WSD_STYLE_BORDERLESS | FW_WSD_APPWINDOW};
    [client createWindow:&c title:@"Offscreen motion"];
    WsdWindow *w = client.windows[@(slot)];
    NSWindow *window = w.window;
    CHECK(w && window.firstResponder == w.view);
    NSWindowStyleMask titled = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable;
    NSPoint offset = NSMakePoint(80, 60);
    move(w, offset, YES);
    /* Unlike WSD's setStyle:, AppKit can rebuild the frame on its own. */
    window.styleMask = titled;
    move(w, offset, YES);
    window.styleMask = NSWindowStyleMaskBorderless;
    move(w, offset, YES);

    /* Losing a different responder must not silently redirect its moves. */
    NativeView *control = [NativeView new];
    [window.contentView addSubview:control];
    CHECK([window makeFirstResponder:control]);
    window.styleMask = titled;
    CHECK(window.firstResponder != w.view);
    move(w, offset, NO);
    [control removeFromSuperview];
    CHECK([window makeFirstResponder:nil]);
    window.styleMask = NSWindowStyleMaskBorderless;
    CHECK(window.firstResponder == window);
    move(w, offset, NO);

    CHECK([window makeFirstResponder:w.view]);
    [w setStyle:WSD_STYLE_TITLED | WSD_STYLE_CLOSABLE];
    move(w, offset, YES);
    [w setStyle:WSD_STYLE_BORDERLESS];
    move(w, offset, YES);
    fprintf(stderr, "responder: scale %.3f, standalone moves delivered once; control and window left alone\n",
            backing_scale(window));
    [w destroy];
    [client.windows removeObjectForKey:@(slot)];
}

int main(void)
{
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
        CHECK(NSApp.activationPolicy == NSApplicationActivationPolicyProhibited);
        g_clients = [NSMutableSet set];
        g_dev = MTLCreateSystemDefaultDevice();
        CHECK(g_dev);
        MotionClient *client = [MotionClient new];
        client.windows = [NSMutableDictionary dictionary];
        client.outbuf = [NSMutableData data];
        [g_clients addObject:client];
        for (unsigned i = 0; i < 3; ++i) {
            g_retina = i != 0;
            g_render_percent = i == 2 ? 75 : 100;
            g_display = display_info();
            exercise(client, 1);
        }
    }
    return 0;
}

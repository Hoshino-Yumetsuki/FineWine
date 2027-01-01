/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Offscreen AppKit objects + actual WSD dispatch. No windows, Dock writes,
 * Notification Center permissions, notifications, or user input. */
#import <Cocoa/Cocoa.h>
#include <assert.h>

static NSString *posted;
static void post(NSString *identifier, NSString *title, NSString *subtitle, NSString *body, BOOL sound)
{
    assert(identifier.length && !sound && [title isEqualToString:@"例"] && [body isEqualToString:@"文"]);
    posted = identifier;
}
#define FW_TEST_POST_BALLOON post
#define main wsd_entry
#import "wsd.m"
#undef main
#if FW_NOTIFICATION_CENTER
#error Tests must never post real notifications
#endif

@interface FixtureClient : WsdClient
@property uint64_t accepted, reply, clicked, shown;
@end
@implementation FixtureClient
- (void)send:(uint32_t)type payload:(const void *)p len:(uint32_t)n extra:(NSData *)extra
{
    if (type == FW_WSD_LIVE_RECEIPT) {
        const struct fw_live_receipt *receipt = p;
        assert(n == sizeof(*receipt));
        self.reply = receipt->serial;
        self.accepted = receipt->accepted;
    } else if (type == FW_WSD_BALLOON_EVENT) {
        const struct fw_balloon_event *event = p;
        assert(n == sizeof(*event));
        if (event->action == FW_BALLOON_CLICK) self.clicked = event->token;
        if (event->action == FW_BALLOON_SHOWN) self.shown = event->token;
    } else assert(0);
}
@end

@interface FixtureWindow : WsdWindow
@property double density;
@end
@implementation FixtureWindow
- (WsdScale)clientScale { return (WsdScale){self.density, self.density}; }
- (void)destroy { self.view = nil; }
@end

static void live(FixtureClient *client, struct fw_live msg, BOOL success)
{
    char bytes[sizeof(msg)+1];
    memcpy(bytes+1, &msg, sizeof(msg));
    client.reply = 0;
    [client handle:FW_WSD_LIVE data:(void *)(bytes+1) len:sizeof(msg)];
    assert(client.reply == msg.serial && (!msg.serial || client.accepted == success));
}

static void views(FixtureClient *client)
{
    FixtureWindow *root = [FixtureWindow new];
    root.windowId = 2;
    root.surface = (struct fw_surface){0x109b, 0x2000f, 2};
    root.client = client;
    root.density = 2;
    root.view = [[WsdView alloc] initWithFrame:NSMakeRect(0, 0, 300, 200)];
    client.windows = [@{@2:root} mutableCopy];
    struct fw_live msg = {1, 0x109b, 0x2000f, 2, 18, 50, 180, 48,
        {.hwnd=0x40008, .kind=MACDRV_LIVE_PUSH_BUTTON, .title={'&','T','e','s','t','&','&',0x4e2d}}};
    live(client, msg, NO); /* opt-in, not implied by static drawing */
    setenv("FINEWINE_LIVE_CONTROLS", "1", 1);
    setenv("FINEWINE_MAC_CONTROLS", "0", 1);
    live(client, msg, NO);
    unsetenv("FINEWINE_MAC_CONTROLS");
    msg.cookie++;
    live(client, msg, NO);
    msg.cookie--;
    live(client, msg, YES);
    FWLiveView *view = (FWLiveView *)client.liveControls[@(msg.control.hwnd)];
    assert(view && view.superview == root.view && ![view hitTest:NSMakePoint(1, 1)]);
    assert(NSEqualRects(view.frame, NSMakeRect(9, root.view.flipped ? 25 : 151, 90, 24)));
    NSButton *button = (NSButton *)view.subviews.firstObject;
    assert([button isKindOfClass:NSButton.class] && [button.title isEqualToString:@"Test&中"]);
    root.density = 1;
    fw_live_layout(root);
    assert(NSWidth(view.frame) == 180 && NSMinX(view.frame) == 18);
    msg.serial = 0;
    msg.x = 36;
    live(client, msg, YES);
    assert(NSMinX(view.frame) == 36);
    msg.serial = 2;
    msg.control.kind = MACDRV_LIVE_CHECKBOX;
    msg.control.state = MACDRV_CONTROL_CHECKED | MACDRV_CONTROL_DISABLED;
    live(client, msg, YES);
    button = (NSButton *)view.subviews.firstObject;
    assert(!button.enabled && button.state == NSControlStateValueOn);
    msg.control.kind = MACDRV_LIVE_RADIO;
    msg.control.state = MACDRV_CONTROL_CHECKED;
    live(client, msg, YES);
    button = (NSButton *)view.subviews.firstObject;
    assert(button.enabled && button.state == NSControlStateValueOn);
    msg.control.kind = MACDRV_LIVE_PROGRESS;
    msg.control.state = 0;
    msg.control.value = 25;
    msg.control.high = 100;
    live(client, msg, YES);
    NSProgressIndicator *progress = (NSProgressIndicator *)view.subviews.firstObject;
    assert([progress isKindOfClass:NSProgressIndicator.class] && progress.doubleValue == 25 && !progress.indeterminate);
    msg.control.kind = MACDRV_LIVE_SLIDER;
    msg.control.ticks = 5;
    live(client, msg, YES);
    NSSlider *slider = (NSSlider *)view.subviews.firstObject;
    assert([slider isKindOfClass:NSSlider.class] && slider.numberOfTickMarks == 5 && slider.doubleValue == 25);
    msg.control.kind = MACDRV_LIVE_REMOVE;
    msg.cookie++;
    live(client, msg, NO);
    assert(view.superview == root.view);
    msg.cookie--;
    live(client, msg, YES);
    assert(!view.superview && !client.liveControls.count);
    msg.control.kind = MACDRV_LIVE_CHECKBOX;
    live(client, msg, YES);
    struct wsd_window gone = {root.windowId};
    [client handle:WSD_WINDOW_DESTROY data:(void *)&gone len:sizeof(gone)];
    assert(!client.liveControls.count && !client.windows.count);
    live(client, msg, NO);
}

static void balloons(FixtureClient *client)
{
    FWTrayItem *entry = [FWTrayItem new];
    entry.client = client;
    entry.token = 19;
    client.trayItems = [@{@19:entry} mutableCopy];
    struct fw_balloon msg = {.token=19, .title={0x4f8b}, .body={0x6587}};
    setenv("FINEWINE_MAC_SHELL", "0", 1);
    [client handle:FW_WSD_BALLOON data:(void *)&msg len:sizeof(msg)];
    assert(!posted && client.trayItems.count == 1);
    unsetenv("FINEWINE_MAC_SHELL");
    [client handle:FW_WSD_BALLOON data:(void *)&msg len:sizeof(msg)-1];
    assert(!posted);
    [client handle:FW_WSD_BALLOON data:(void *)&msg len:sizeof(msg)];
    assert(posted && [entry.balloonID isEqualToString:posted]);
    NSString *old = posted;
    [client handle:FW_WSD_BALLOON data:(void *)&msg len:sizeof(msg)];
    assert(![posted isEqualToString:old]);
    fw_balloon_event(old, FW_BALLOON_CLICK);
    assert(!client.clicked);
    fw_balloon_event(posted, FW_BALLOON_SHOWN);
    fw_balloon_event(posted, FW_BALLOON_CLICK);
    assert(client.shown == 19 && client.clicked == 19 && !entry.balloonID);
    client.clicked = 0;
    [client handle:FW_WSD_BALLOON data:(void *)&msg len:sizeof(msg)];
    msg.body[0] = 0;
    [client handle:FW_WSD_BALLOON data:(void *)&msg len:sizeof(msg)];
    fw_balloon_event(posted, FW_BALLOON_CLICK);
    assert(!client.clicked && !entry.balloonID);
    msg.body[0] = 0x6587;
    [client handle:FW_WSD_BALLOON data:(void *)&msg len:sizeof(msg)];
    [client handle:FW_WSD_TRAY_REMOVE data:(void *)&msg.token len:sizeof(msg.token)];
    fw_balloon_event(posted, FW_BALLOON_CLICK);
    assert(!client.clicked && !entry.balloonID && !client.trayItems.count);
}

int main(void)
{
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
        FixtureClient *client = [FixtureClient new];
        client.fd = -1;
        views(client);
        balloons(client);
        puts("PASS native shell: five AppKit controls, input passthrough, labels, scaling, opt-out, ownership and mocked notifications");
    }
    return 0;
}

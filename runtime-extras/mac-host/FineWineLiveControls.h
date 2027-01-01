/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Overlay only: Wine remains the only input and keyboard-focus endpoint.
 * The 0110 renderer is shared with winemac; WSD owns coordinates and lifetime. */
#pragma once
#include "finewine-shell.h"
#include "FineWineLiveViews.inc"

static const char fw_live_wsd_marker[] __attribute__((used)) = "FineWine.LiveControls.WSD.v1";

static BOOL fw_live_enabled(void)
{
    const char *value = getenv("FINEWINE_LIVE_CONTROLS");
    return value && !strcmp(value, "1") && fw_controls_enabled();
}

@interface FWLiveView : WineLiveControlView
@property(weak) WsdWindow *root;
@property struct fw_surface target;
@property NSRect pixels;
@end
@implementation FWLiveView
@end

static void fw_live_place(FWLiveView *view)
{
    WsdWindow *root = view.root;
    WsdScale s = [root clientScale];
    NSRect px = view.pixels;
    if (s.x <= 0 || s.y <= 0) { view.hidden = YES; return; }
    NSView *parent = root.view;
    CGFloat y = parent.flipped ? NSMinY(px) / s.y : NSHeight(parent.bounds) - NSMaxY(px) / s.y;
    NSRect frame = NSMakeRect(NSMinX(px) / s.x, y, NSWidth(px) / s.x, NSHeight(px) / s.y);
    if (!NSEqualRects(view.frame, frame)) view.frame = frame;
    view.hidden = NO;
}

static void fw_live_layout(WsdWindow *root)
{
    for (FWLiveView *view in root.client.liveControls.objectEnumerator)
        if (view.root == root) fw_live_place(view);
}

static void fw_live_forget(WsdClient *client, WsdWindow *root)
{
    for (NSNumber *key in client.liveControls.allKeys) {
        FWLiveView *view = (FWLiveView *)client.liveControls[key];
        if (!root || view.root == root) {
            [view removeFromSuperview];
            [client.liveControls removeObjectForKey:key];
        }
    }
}

static BOOL fw_live_update(WsdClient *client, const struct fw_live *msg)
{
    const struct fw_live_data *control = &msg->control;
    if (!fw_live_enabled() || client.dead || !control->hwnd || !msg->cookie || !msg->slot ||
        msg->slot > WSD_MAX_WINDOWS || msg->reserved || !msg->owner) return NO;
    WsdWindow *root = client.windows[@(msg->slot)];
    if (!root.view || root.client != client || root.isOverlay || root.windowId != msg->slot ||
        root.surface.cookie != msg->cookie || root.surface.root != msg->owner || root.surface.slot != msg->slot) return NO;
    NSNumber *key = @(control->hwnd);
    FWLiveView *view = (FWLiveView *)client.liveControls[key];
    if (view && (view.root != root || view.target.cookie != msg->cookie)) return NO;
    if (control->kind == MACDRV_LIVE_REMOVE) {
        [view removeFromSuperview];
        [client.liveControls removeObjectForKey:key];
        return YES;
    }
    if (control->kind > MACDRV_LIVE_SLIDER || (control->state & ~(0x1ffu | MACDRV_LIVE_INDETERMINATE)) ||
        msg->width <= 0 || msg->width > 16384 || msg->height <= 0 || msg->height > 16384 ||
        msg->x < -16384 || msg->x > 16384 || msg->y < -16384 || msg->y > 16384) return NO;
    if (!view && (!msg->serial || client.liveControls.count >= FW_LIVE_LIMIT)) return NO;
    unsigned length = 0;
    while (length < 128 && control->title[length]) ++length;
    if (length == 128) return NO;
    NSString *title = [[NSString alloc] initWithBytes:control->title length:length * 2 encoding:NSUTF16LittleEndianStringEncoding];
    if (!title) return NO;
    @try {
        if (!view) {
            view = [[FWLiveView alloc] initWithFrame:NSZeroRect];
            view.root = root;
            view.target = root.surface;
            view.wantsLayer = YES;
            view.accessibilityElement = NO;
        }
        view.pixels = NSMakeRect(msg->x, msg->y, msg->width, msg->height);
        fw_live_place(view);
        if (view.hidden) return NO;
        [view updateKind:control->kind state:control->state value:control->value min:control->low max:control->high
                   ticks:control->ticks title:title];
        if (!view.superview) {
            [root.view addSubview:view];
            if (!client.liveControls) client.liveControls = [NSMutableDictionary dictionary];
            client.liveControls[key] = view;
            LOG("client %d: live Mac control kind %u", client.pid, control->kind);
        }
        return view.superview == root.view;
    } @catch (NSException *exception) {
        [view removeFromSuperview];
        [client.liveControls removeObjectForKey:key];
        return NO;
    }
}

static void fw_live_handle(WsdClient *client, const void *data, uint32_t len)
{
    struct fw_live msg;
    if (!data || len != sizeof(msg)) return;
    memcpy(&msg, data, len);
    struct fw_live_receipt reply = {msg.serial, fw_live_update(client, &msg)};
    if (msg.serial) [client send:FW_WSD_LIVE_RECEIPT payload:&reply len:sizeof(reply) extra:nil];
}

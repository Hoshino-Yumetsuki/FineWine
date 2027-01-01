/* SPDX-License-Identifier: LGPL-2.1-or-later
 * 0109 RGB picker for the WSD main queue. The PE caller owns its modal loop.
 * NSColorPanel is process-wide, even when two clients use identical tokens.
 */
#pragma once
#import <Cocoa/Cocoa.h>
#include <math.h>
#include "finewine-picker.h"

static const char fw_color_wsd_marker[] __attribute__((used)) = "FineWine.Color.WSD.v1";
static __weak FWNativeColor *fw_active_color;

static NSDictionary<NSString *, NSString *> *fw_color_labels(void)
{
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    for (NSString *key in @[@"FW_PICKER_OK", @"FW_PICKER_CANCEL"]) {
        NSString *value = [NSBundle.mainBundle localizedStringForKey:key value:nil table:nil];
        if (![value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length ||
            [value isEqualToString:key] || [value rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound ||
            [result.allValues containsObject:value]) {
            LOG("native color capability unavailable: labels");
            return nil;
        }
        result[key] = value;
    }
    return [result copy];
}

/* COLORREF is BGR in hex, not the byte order of an HTML color. */
static NSColor *fw_color_from_rgb(uint32_t rgb)
{
    return [NSColor colorWithSRGBRed:(rgb & 0xff) / 255.0 green:((rgb >> 8) & 0xff) / 255.0
                                blue:((rgb >> 16) & 0xff) / 255.0 alpha:1];
}

static BOOL fw_color_to_rgb(NSColor *choice, uint32_t *result)
{
    NSColor *rgb = [choice colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    if (!rgb) return NO;
    CGFloat channels[] = {rgb.redComponent, rgb.greenComponent, rgb.blueComponent};
    uint32_t value = 0;
    for (unsigned i = 0; i < 3; ++i) {
        if (!isfinite(channels[i])) return NO;
        value |= (uint32_t)lround(fmin(1, fmax(0, channels[i])) * 255) << (8 * i);
    }
    *result = value;
    return YES;
}

@interface WsdClient (FineWinePickers)
- (void)handleColor:(uint32_t)type data:(const uint8_t *)bytes len:(uint32_t)length;
- (void)sendColor:(uint32_t)status token:(uint64_t)token color:(uint32_t)color;
@end

@interface FWNativeColor : NSObject {
    __weak WsdClient *client;
    __weak WsdWindow *owner;
    __weak NSWindow *parent;
    uint64_t token, cookie, deadline, shownThrough;
    uint32_t root, initialColor;
    BOOL shown;
    const char *stage; /* fixed diagnostic tags only; never log a color or a label */
    NSDictionary<NSString *, NSString *> *labels;
    NSColorPanel *panel;
    NSButton *okButton;
    NSColor *oldColor;
    BOOL oldAlpha, oldContinuous, oldKeyOnly, oldHides;
    NSWindowLevel oldLevel;
}
- (instancetype)initWithRequest:(const struct fw_color_request *)request client:(WsdClient *)connection;
- (void)start;
- (void)end;
@end

@implementation FWNativeColor
#include "FineWinePickerButtons.inc"

- (instancetype)initWithRequest:(const struct fw_color_request *)r client:(WsdClient *)connection
{
    if (!(self = [super init])) return nil;
    if (!(labels = fw_color_labels())) return nil;
    client = connection;
    token = r->token;
    root = r->owner;
    initialColor = r->color;
    stage = "queued";
    if (root) {
        for (WsdWindow *w in connection.windows.allValues) {
            if (w.surface.root != root) continue;
            if (owner || !w.surface.cookie || w.surface.slot != w.windowId || w.client != connection) return nil;
            owner = w;
            parent = w.window;
            cookie = w.surface.cookie;
        }
        if (!parent) return nil;
    }
    return self;
}

- (BOOL)validOwner
{
    WsdWindow *w = owner;
    return !root || (w && parent && w.window == parent && w.client == client && w.surface.cookie == cookie &&
                     w.surface.root == root && w.surface.slot == w.windowId && client.windows[@(w.windowId)] == w &&
                     w.shown && !w.minimizedOut && !parent.miniaturized);
}

- (void)end
{
    WsdClient *c = client;
    if (!c) return;
    if (!shown && !c.dead) LOG("client %d: native color ended before SHOWN stage=%s", c.pid, stage);
    client = nil; /* callbacks from endSheet/orderOut must not finish a second time */
    [NSNotificationCenter.defaultCenter removeObserver:self];
    if (panel && fw_active_color == self) {
        @try {
            okButton.target = nil;
            if (panel.sheetParent) [panel.sheetParent endSheet:panel returnCode:NSModalResponseAbort];
            [panel orderOut:nil];
            panel.accessoryView = nil;
            panel.color = oldColor;
            panel.showsAlpha = oldAlpha;
            panel.continuous = oldContinuous;
            panel.becomesKeyOnlyIfNeeded = oldKeyOnly;
            panel.hidesOnDeactivate = oldHides;
            panel.level = oldLevel;
        } @catch (NSException *exception) {
            LOG("native color panel was already invalid");
        }
        panel = nil;
    }
    if (fw_active_color == self) fw_active_color = nil;
    if (c.nativeColors[@(token)] == self) [c.nativeColors removeObjectForKey:@(token)];
}

- (BOOL)visible
{
    return panel.visible && (root ? panel.sheetParent == parent : !panel.sheetParent);
}

- (void)finish:(BOOL)confirmed
{
    WsdClient *c = client;
    if (!c) return;
    uint32_t rgb = 0, status = shown ? FW_COLOR_CANCELLED : FW_COLOR_FAILED;
    @try {
        if (confirmed && shown && c.progressBytesWritten >= shownThrough && fw_active_color == self &&
            [self validOwner] && [self visible] && fw_color_to_rgb(panel.color, &rgb)) status = FW_COLOR_CHOSEN;
    } @catch (NSException *exception) {
        /* Nonconvertible colors are not an implicit choice of black. */
    }
    uint64_t identifier = token;
    [self end];
    if (!c.dead) [c sendColor:status token:identifier color:rgb];
}

- (void)ok:(id)sender { if (sender && sender == okButton) [self finish:YES]; }
- (void)cancel:(id)sender { [self finish:NO]; }

- (NSColorPanel *)sharedPanel { return NSColorPanel.sharedColorPanel; }

- (BOOL)present
{
    stage = "modal";
    if (NSApp.modalWindow || g_cursor_menu_depth) return NO;
    stage = "owner";
    if (![self validOwner] || parent.attachedSheet) return NO;
    stage = "key";
    NSWindow *key = NSApp.keyWindow;
    if (key) {
        BOOL local = NO;
        for (WsdWindow *w in client.windows.allValues) if (w.window == key && w.shown) local = YES;
        if (!local || key.attachedSheet) return NO;
    }
    stage = "singleton";
    NSColorPanel *candidate = [self sharedPanel];
    if (!candidate || candidate.visible || candidate.sheetParent || candidate.attachedSheet || candidate.accessoryView)
        return NO;
    stage = "accessory";
    oldColor = candidate.color;
    oldAlpha = candidate.showsAlpha;
    oldContinuous = candidate.continuous;
    oldKeyOnly = candidate.becomesKeyOnlyIfNeeded;
    oldHides = candidate.hidesOnDeactivate;
    oldLevel = candidate.level;
    panel = candidate;
    panel.continuous = NO;
    panel.showsAlpha = NO;
    panel.becomesKeyOnlyIfNeeded = NO;
    panel.hidesOnDeactivate = NO;
    panel.color = fw_color_from_rgb(initialColor);
    panel.accessoryView = [self buttonsView];
    if (!okButton || !panel.accessoryView) return NO;
    stage = "presentation";
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(cancel:) name:NSWindowWillCloseNotification object:panel];
    if (root) {
        [center addObserver:self selector:@selector(cancel:) name:NSWindowWillCloseNotification object:parent];
        __weak FWNativeColor *weak = self;
        [parent beginSheet:panel completionHandler:^(NSModalResponse response) { [weak finish:NO]; }];
    } else {
        if (key && key.level > panel.level) panel.level = key.level;
        [panel center];
        if (!g_ever_active && !NSApp.active) [NSApp activate];
        [panel makeKeyAndOrderFront:nil];
    }
    return YES;
}

- (void)step
{
    if (!client) return;
    @try {
        if (!panel && !NSApp.running && now_ns() < deadline) {
            /* WSD can accept HELLO while Cocoa is finishing launch. Wait
             * asynchronously; never initialize the singleton before AppKit. */
            stage = "startup";
        } else if (![self validOwner] || (!shown && now_ns() >= deadline) || (!panel && ![self present]) ||
                   (shown && ![self visible])) {
            [self finish:NO];
            return;
        }
        if (!shown && client && panel && [self visible]) {
            if (![self validOwner] || now_ns() >= deadline) { [self finish:NO]; return; }
            WsdClient *c = client;
            stage = "delivery";
            [c sendColor:FW_COLOR_SHOWN token:token color:0];
            if (!client) return; /* send can synchronously close the client */
            shownThrough = c.progressBytesWritten + c.outbuf.length;
            shown = YES;
            LOG("client %d: native color panel shown owned=%u", c.pid, (unsigned)!!root);
        }
    } @catch (NSException *exception) {
        [self finish:NO];
        return;
    }
    /* Also retire a vanished root or an externally ordered-out panel. */
    if (client) {
        __weak FWNativeColor *weak = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (shown ? 200 : 20) * NSEC_PER_MSEC),
                       dispatch_get_main_queue(), ^{ [weak step]; });
    }
}

- (void)checkDelivery
{
    if (client && (!shown || client.progressBytesWritten < shownThrough)) [self finish:NO];
}

- (void)start
{
    uint64_t budget = FW_COLOR_TIMEOUT_MS * NSEC_PER_MSEC;
    deadline = now_ns() + budget;
    __weak FWNativeColor *weak = self;
    dispatch_async(dispatch_get_main_queue(), ^{ [weak step]; });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, budget), dispatch_get_main_queue(), ^{ [weak checkDelivery]; });
}
@end

@implementation WsdClient (FineWinePickers)
- (FWNativeColor *)newColorRequest:(const struct fw_color_request *)request
{
    return [[FWNativeColor alloc] initWithRequest:request client:self];
}

- (void)sendColor:(uint32_t)status token:(uint64_t)token color:(uint32_t)color
{
    struct fw_color_event event = {token, status, color};
    [self send:FW_WSD_COLOR_EVENT payload:&event len:sizeof(event) extra:nil];
}

- (void)handleColor:(uint32_t)type data:(const uint8_t *)bytes len:(uint32_t)length
{
    struct fw_color_key key;
    if (self.dead || !bytes || length < sizeof(key)) return;
    memcpy(&key, bytes, sizeof(key));
    NSNumber *slot = @(key.token);
    FWNativeColor *old = self.nativeColors[slot];
    if (type == FW_WSD_COLOR_END) {
        if (length == sizeof(key)) [old end];
        return;
    }
    if (type != FW_WSD_COLOR_BEGIN) return;
    if (old) { [old finish:NO]; return; }
    struct fw_color_request request;
    FWNativeColor *item = nil;
    if (!fw_active_color && key.token && length == sizeof(request)) {
        memcpy(&request, bytes, sizeof(request));
        if (request.color <= 0xffffff) item = [self newColorRequest:&request];
    }
    if (!item) {
        LOG("client %d: native color refused stage=%s", self.pid, fw_active_color ? "busy" : "request");
        [self sendColor:FW_COLOR_FAILED token:key.token color:0];
        return;
    }
    LOG("client %d: native color begin owned=%u", self.pid, (unsigned)!!request.owner);
    if (!self.nativeColors) self.nativeColors = [NSMutableDictionary dictionary];
    self.nativeColors[slot] = item;
    fw_active_color = item;
    [item start];
}
@end

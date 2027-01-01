/* SPDX-License-Identifier: LGPL-2.1-or-later
 * WSD main queue. The socket owns the token; a Wine HWND only selects a
 * published window on that socket. The Wine side owns the Win32 modal loop.
 */
#pragma once
#import <Cocoa/Cocoa.h>
#include "finewine-alert.h"

@interface WsdClient (FineWineAlerts)
- (void)handleAlert:(uint32_t)type data:(const uint8_t *)data len:(uint32_t)length;
- (void)sendAlert:(uint32_t)status token:(uint64_t)token;
@end

/* 0103's mac_alert_put emits title, text and labels in order with no holes.
 * Consume exactly that layout. Never let a label alias the body or another
 * label, and don't let the NSString decoder repair a broken surrogate pair. */
static NSString *fw_alert_string(const struct macdrv_alert_request *r, uint32_t offset, uint32_t *next)
{
    if (offset != *next || offset >= r->size) return nil;
    const uint8_t *bytes = (const uint8_t *)r;
    BOOL high = NO;
    for (uint32_t i = offset; i < r->size; i += 2) {
        unichar c = bytes[i] | ((uint16_t)bytes[i + 1] << 8);
        if (high != CFStringIsSurrogateLowCharacter(c)) return nil;
        high = CFStringIsSurrogateHighCharacter(c);
        if (!c) {
            *next = i + 2;
            return [[NSString alloc] initWithBytes:bytes + offset length:i - offset
                                          encoding:NSUTF16LittleEndianStringEncoding];
        }
    }
    return nil;
}

@interface FWNativeAlert : NSObject {
    /* The staged 0103 createAlert method consumes only these fields. */
    NSString *title, *text;
    NSArray<NSString *> *buttons;
    unsigned int icon;
    NSUInteger cancelButton;
    NSAlert *alert;

    __weak WsdClient *client;
    __weak WsdWindow *owner;
    __weak NSWindow *parent;
    uint64_t token, cookie, deadline, shownThrough;
    NSModalSession session;
    BOOL shown, inAppKit, sheetEnded;
}
- (instancetype)initWithRequest:(const struct macdrv_alert_request *)request
                         client:(WsdClient *)connection token:(uint64_t)identifier;
- (void)start;
- (void)end;
@end

@implementation FWNativeAlert
#include "FineWineAlertRenderer.inc"

- (instancetype)initWithRequest:(const struct macdrv_alert_request *)r
                         client:(WsdClient *)connection token:(uint64_t)identifier
{
    if (!(self = [super init])) return nil;
    if (!r->button_count || r->button_count > MACDRV_ALERT_MAX_BUTTONS || r->icon > MACDRV_ALERT_ICON_QUESTION ||
        (r->cancel_button != UINT32_MAX && r->cancel_button >= r->button_count)) return nil;
    uint32_t next = sizeof(*r);
    if (r->title && !(title = fw_alert_string(r, r->title, &next))) return nil;
    if (r->text && !(text = fw_alert_string(r, r->text, &next))) return nil;
    NSMutableArray<NSString *> *labels = [NSMutableArray array];
    for (unsigned i = 0; i < MACDRV_ALERT_MAX_BUTTONS; ++i) {
        if (i >= r->button_count) {
            if (r->buttons[i]) return nil;
            continue;
        }
        NSString *label = fw_alert_string(r, r->buttons[i], &next);
        if (!label || [label rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound)
            return nil;
        label = mac_label(label); /* shared with the staged progress renderer */
        if (![label stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length ||
            [labels containsObject:label]) return nil;
        [labels addObject:label];
    }
    if (next != r->size) return nil;
    buttons = [labels copy];
    icon = r->icon;
    cancelButton = r->cancel_button == UINT32_MAX ? NSNotFound : r->cancel_button;
    client = connection;
    token = identifier;
    if (r->owner) {
        for (WsdWindow *w in connection.windows.allValues) {
            if (w.surface.root != r->owner) continue;
            if (owner || !w.surface.cookie || w.surface.slot != w.windowId || w.client != connection) return nil;
            owner = w;
            cookie = w.surface.cookie;
            parent = w.window; /* a popup is its own owner, not its Cocoa parent */
        }
        if (!parent) return nil;
    }
    return self;
}

- (BOOL)validOwner
{
    WsdWindow *w = owner;
    return !cookie || (w && parent && w.window == parent && w.client == client &&
                       w.surface.cookie == cookie && client.windows[@(w.windowId)] == w);
}

- (void)dismiss
{
    NSAlert *panel = alert;
    alert = nil;
    NSModalSession active = session;
    session = NULL;
    @try {
        if (active) [NSApp endModalSession:active];
        if (!sheetEnded && panel.window.sheetParent)
            [panel.window.sheetParent endSheet:panel.window returnCode:NSModalResponseAbort];
    } @catch (NSException *exception) {
        LOG("native alert session was already invalid");
    }
    [panel.window orderOut:nil];
}

- (void)end
{
    WsdClient *c = client;
    if (!c) return;
    client = nil; /* disarm callbacks before calling back into AppKit */
    [NSNotificationCenter.defaultCenter removeObserver:self];
    if (c.nativeAlerts[@(token)] == self) [c.nativeAlerts removeObjectForKey:@(token)];
    if (!inAppKit) [self dismiss];
}

- (void)finish:(NSModalResponse)response
{
    WsdClient *c = client;
    if (!c) return;
    uint32_t status = FW_ALERT_FAILED;
    if (shown && c.progressBytesWritten >= shownThrough && [self validOwner] &&
        response >= NSAlertFirstButtonReturn && response < NSAlertFirstButtonReturn + (NSInteger)buttons.count)
        status = FW_ALERT_ANSWERED + (uint32_t)(response - NSAlertFirstButtonReturn);
    uint64_t identifier = token;
    [self end];
    if (!c.dead) [c sendAlert:status token:identifier];
}

- (void)lostWindow:(NSNotification *)note
{
    [self finish:NSModalResponseAbort];
}

- (BOOL)present
{
    if (![self validOwner] || NSApp.modalWindow) return NO;
    NSWindow *key = NSApp.keyWindow;
    if (cookie) {
        if (!owner.shown || owner.minimizedOut || parent.miniaturized || parent.attachedSheet) return NO;
    } else if (key) {
        /* An ownerless request cannot commandeer a different client's key
         * window, an open sheet or a native panel. */
        BOOL local = NO;
        for (WsdWindow *w in client.windows.allValues) if (w.window == key && w.shown) local = YES;
        if (!local || key.attachedSheet) return NO;
    }

    [self createAlert];
    if (!alert || alert.buttons.count != buttons.count) return NO;
    /* Only explicit NSAlert button responses are valid. Leave AppKit's
     * targets, actions, default button and key handling intact. */
    for (NSUInteger i = 0; i < buttons.count; i++) alert.buttons[i].tag = NSAlertFirstButtonReturn + i;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(lostWindow:) name:NSWindowWillCloseNotification object:alert.window];
    if (cookie) {
        [center addObserver:self selector:@selector(lostWindow:) name:NSWindowWillCloseNotification object:parent];
        __weak FWNativeAlert *weak = self;
        [alert beginSheetModalForWindow:parent completionHandler:^(NSModalResponse response) {
            FWNativeAlert *item = weak;
            if (!item) return;
            item->sheetEnded = YES;
            [item finish:response];
        }];
    } else {
        /* A message box can be the first window. A modal session, unlike
         * runModal, lets the WSD socket deliver END and disconnects. */
        [alert layout];
        if (key && key.level > alert.window.level) alert.window.level = key.level;
        if (!g_ever_active && !NSApp.active) [NSApp activate];
        session = [NSApp beginModalSessionForWindow:alert.window];
        if (!session) return NO;
    }
    return YES;
}

- (void)step
{
    if (!client) return;
    BOOL visible = NO;
    inAppKit = YES;
    @try {
        if ((!shown && now_ns() >= deadline) || (!alert && (g_cursor_menu_depth || ![self present]))) {
            [self finish:NSModalResponseAbort];
            return;
        }
        if (client && session) {
            NSModalResponse response = [NSApp runModalSession:session];
            if (response != NSModalResponseContinue) {
                [self finish:response];
                return;
            }
        }
        visible = !shown && alert.window.visible && (!cookie || alert.window.sheetParent == parent);
    } @catch (NSException *exception) {
        [self finish:NSModalResponseAbort];
    } @finally {
        inAppKit = NO;
        if (!client) [self dismiss];
    }
    if (client && visible) {
        if (![self validOwner] || now_ns() >= deadline) {
            [self finish:NSModalResponseAbort];
            return;
        }
        /* Do not defer dismissal around a write: WSD can close this socket
         * and destroy its owner synchronously on an error. */
        WsdClient *c = client;
        [c sendAlert:FW_ALERT_SHOWN token:token];
        if (!client) return;
        LOG("client %d: native alert shown owned=%u buttons=%u", c.pid, (unsigned)!!cookie, (unsigned)buttons.count);
        shownThrough = c.progressBytesWritten + c.outbuf.length;
        shown = YES;
    }
    if (client && (session || !shown)) {
        __weak FWNativeAlert *weak = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [weak step]; });
    }
}

- (void)checkDelivery
{
    if (client && (!shown || client.progressBytesWritten < shownThrough)) [self finish:NSModalResponseAbort];
}

- (void)start
{
    /* Do not enter AppKit from recvmsg parsing or menu tracking. END in
     * the same batch cancels this work without ever showing a window. */
    __weak FWNativeAlert *weak = self;
    uint64_t budget = FW_PROGRESS_TIMEOUT_MS * NSEC_PER_MSEC;
    deadline = now_ns() + budget;
    dispatch_async(dispatch_get_main_queue(), ^{ [weak step]; });
    /* Bound presentation and delivery, never the user's decision time. */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, budget), dispatch_get_main_queue(), ^{ [weak checkDelivery]; });
}
@end

@implementation WsdClient (FineWineAlerts)
- (void)sendAlert:(uint32_t)status token:(uint64_t)token
{
    struct fw_progress_event event = {token, status, 0};
    [self send:FW_WSD_ALERT_EVENT payload:&event len:sizeof(event) extra:nil];
}

- (void)handleAlert:(uint32_t)type data:(const uint8_t *)data len:(uint32_t)length
{
    struct fw_progress key;
    if (self.dead || !data || length < sizeof(key)) return;
    memcpy(&key, data, sizeof(key));
    NSNumber *slot = @(key.token);
    FWNativeAlert *existing = self.nativeAlerts[slot];
    if (type == FW_WSD_ALERT_END) {
        if (length == sizeof(key)) [existing end];
        return;
    }
    if (type != FW_WSD_ALERT_BEGIN) return;
    union {
        struct macdrv_alert_request request;
        uint8_t bytes[WSD_MAX_PAYLOAD - sizeof(key)];
    } payload;
    length -= sizeof(key);
    FWNativeAlert *item = nil;
    if (key.token && !existing && self.nativeAlerts.count < WSD_MAX_WINDOWS &&
        length >= sizeof(payload.request) && length <= sizeof(payload.bytes) && !(length & 1)) {
        memcpy(payload.bytes, data + sizeof(key), length); /* the incoming frame may be unaligned */
        if (payload.request.size == length)
            item = [[FWNativeAlert alloc] initWithRequest:&payload.request client:self token:key.token];
    }
    if (!item) {
        [existing end];
        [self sendAlert:FW_ALERT_FAILED token:key.token];
        return;
    }
    if (!self.nativeAlerts) self.nativeAlerts = [NSMutableDictionary dictionary];
    self.nativeAlerts[slot] = item;
    [item start];
}
@end

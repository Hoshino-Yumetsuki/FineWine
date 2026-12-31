/* SPDX-License-Identifier: LGPL-2.1-or-later
 * WSD main queue only. Window ownership is the socket and token, never a
 * guest HWND, a process name or a caption. Nothing borrows the input frame
 * after handleProgress: returns. See stage-progress.sh for the AppKit code.
 */
#pragma once
#import <Cocoa/Cocoa.h>
#include "finewine-progress.h"

/* Offsets are relative to the 0130 request, not the WSD frame. nil is absent
 * or invalid; an explicitly empty string clears the old value on UPDATE. */
static NSString *progress_string(const struct macdrv_progress_request *request, uint32_t offset)
{
    if (offset < sizeof(*request) || (offset & 1) || offset >= request->size) return nil;
    const uint8_t *bytes = (const uint8_t *)request;
    for (uint32_t i = offset; i + 1 < request->size; i += 2)
        if (!bytes[i] && !bytes[i + 1])
            return [[NSString alloc] initWithBytes:bytes + offset length:i - offset
                                         encoding:NSUTF16LittleEndianStringEncoding];
    return nil;
}

static NSImage *finewine_icon(void);

@interface WineProgress : NSObject <NSWindowDelegate> {
    NSPanel *panel;
    NSImageView *iconView;
    NSTextField *titleField, *textField, *detailField;
    NSProgressIndicator *bar;
    NSButton *cancelButton;
    NSImage *customIcon;
    unsigned int flags;
    BOOL hidden, cancelled;
}
@property(weak) WsdClient *client;
@property uint64_t token;
- (void)end;
- (void)fail;
@end

@interface WsdClient (FineWineProgress)
- (WineProgress *)newProgressPanel;
- (void)sendProgress:(uint32_t)status token:(uint64_t)token;
- (void)handleProgress:(uint32_t)type data:(const uint8_t *)data len:(uint32_t)length;
@end

@implementation WineProgress
- (void)raiseAboveClientWindows
{
    NSWindowLevel level = panel.level;
    for (WsdWindow *w in self.client.windows.allValues)
        if (w.window.visible && w.window.level >= level) level = w.window.level + 1;
    panel.level = level;
}

#include "FineWineProgressPanel.inc"

- (BOOL)present:(const struct macdrv_progress_request *)request begin:(BOOL)begin
{
    if (begin) {
        flags = request->flags;
        if (!(flags & MACDRV_PROGRESS_FINEWINE_ICON)) customIcon = self.client.programIcon ?: finewine_icon();
        [self createPanel];
    }
    if (!panel) return NO;
    [self apply:request];
    return hidden || panel.visible;
}

- (void)cancel:(id)sender
{
    if (cancelled || !cancelButton || !self.client) return;
    cancelled = YES;
    cancelButton.enabled = NO;
    [self.client sendProgress:FW_PROGRESS_CANCELLED token:self.token];
}

- (void)end
{
    WsdClient *client = self.client;
    self.client = nil;
    [bar stopAnimation:nil];
    panel.delegate = nil;
    [panel orderOut:nil];
    [panel close];
    panel = nil;
    [client.progressPanels removeObjectForKey:@(self.token)];
    if (client) LOG("client %d: native progress ended", client.pid);
}

- (void)fail
{
    WsdClient *client = self.client;
    uint64_t token = self.token;
    [self end];
    [client sendProgress:FW_PROGRESS_FAILED token:token];
}

- (void)windowWillClose:(NSNotification *)notification
{
    /* An unsolicited close must neither close recursively nor permit a later
     * UPDATE to recreate the native panel. END detaches the delegate first. */
    panel.delegate = nil;
    panel = nil;
    [self fail];
}
@end

static NSImage *finewine_icon(void)
{
    NSData *data = [[NSData alloc] initWithBase64EncodedString:@(fw_progress_icon) options:0];
    return [[NSImage alloc] initWithData:data];
}

static BOOL fw_progress_valid(const struct macdrv_progress_request *request, uint32_t length, BOOL begin)
{
    const uint32_t allowed = MACDRV_PROGRESS_INDETERMINATE | MACDRV_PROGRESS_CANCEL |
                             MACDRV_PROGRESS_FINEWINE_ICON | MACDRV_PROGRESS_HIDDEN;
    if (length < sizeof(*request) || request->size != length || (length & 1) || (request->flags & ~allowed) ||
        request->icon_bits || request->icon_width || request->icon_height) return NO;
    if (begin && (request->flags & MACDRV_PROGRESS_HIDDEN)) return NO;
    const uint32_t offsets[] = {request->title, request->text, request->detail, request->cancel};
    for (size_t i = 0; i < sizeof(offsets) / sizeof(offsets[0]); ++i)
        if (offsets[i] && !progress_string(request, offsets[i])) return NO;
    if (begin && (request->flags & MACDRV_PROGRESS_CANCEL) && !mac_label(progress_string(request, request->cancel)).length)
        return NO;
    return YES;
}

@implementation WsdClient (FineWineProgress)
- (WineProgress *)newProgressPanel
{
    return [WineProgress new];
}

- (void)sendProgress:(uint32_t)status token:(uint64_t)token
{
    struct fw_progress_event event = {token, status, 0};
    [self send:FW_WSD_PROGRESS_EVENT payload:&event len:sizeof(event) extra:nil];
    /* A fatal write calls -close synchronously. For EAGAIN, bound the life of
     * a panel whose event never left the queue. Later traffic does not count. */
    if (self.dead || status == FW_PROGRESS_FAILED || !self.outbuf.length) return;
    uint64_t end = self.progressBytesWritten + self.outbuf.length;
    __weak WineProgress *pending = self.progressPanels[@(token)];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, FW_PROGRESS_TIMEOUT_MS * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        WineProgress *progress = pending;
        WsdClient *client = progress.client;
        if (client && client.progressBytesWritten < end) [progress fail];
    });
}

- (void)handleProgress:(uint32_t)type data:(const uint8_t *)data len:(uint32_t)length
{
    struct fw_progress key;
    if (self.dead || length < sizeof(key)) return;
    memcpy(&key, data, sizeof(key));
    NSNumber *slot = @(key.token);
    WineProgress *progress = self.progressPanels[slot];
    if (type == FW_WSD_PROGRESS_END) {
        if (length == sizeof(key)) [progress end];
        return;
    }
    BOOL begin = type == FW_WSD_PROGRESS_BEGIN;
    if (!begin && (type != FW_WSD_PROGRESS_UPDATE || !progress)) return;
    /* recvmsg frames need not be naturally aligned. Keep one bounded, aligned
     * copy for the legacy request and all its variable-length strings. */
    union {
        struct macdrv_progress_request request;
        uint8_t bytes[WSD_MAX_PAYLOAD - sizeof(key)];
    } payload;
    length -= sizeof(key);
    if (length <= sizeof(payload.bytes)) memcpy(payload.bytes, data + sizeof(key), length);
    if (!key.token || length > sizeof(payload.bytes) || !fw_progress_valid(&payload.request, length, begin) ||
        (begin && (progress || self.progressPanels.count >= WSD_MAX_WINDOWS))) {
        if (begin) {
            [progress end];
            [self sendProgress:FW_PROGRESS_FAILED token:key.token];
        }
        return;
    }
    if (begin) {
        if (!self.progressPanels) self.progressPanels = [NSMutableDictionary dictionary];
        progress = [self newProgressPanel];
        progress.client = self;
        progress.token = key.token;
        self.progressPanels[slot] = progress;
    }
    BOOL presented;
    @try { presented = [progress present:&payload.request begin:begin]; }
    @catch (NSException *exception) { presented = NO; }
    if (self.progressPanels[slot] != progress) return; /* closed during presentation */
    if (!presented) [progress fail];
    else if (begin) {
        LOG("client %d: native progress shown flags=%u", self.pid, payload.request.flags);
        [self sendProgress:FW_PROGRESS_SHOWN token:key.token];
    }
}
@end

/* SPDX-License-Identifier: LGPL-2.1-or-later
 * WSD main queue. A Win32 tray item belongs to the Explorer connection, not
 * the focused game, a window slot or the application Dock icon. */
#pragma once
#import <Cocoa/Cocoa.h>
#include "finewine-tray.h"

static const char fw_tray_wsd_marker[] __attribute__((used)) = "FineWine.Tray.WSD.v1";

@class FWTrayItem;
static void fw_cancel_balloon(FWTrayItem *entry);

@interface FWTrayItem : NSObject
@property(nonatomic, weak) WsdClient *client;
@property(nonatomic) uint64_t token;
@property(nonatomic, copy) NSString *balloonID;
@property(nonatomic, strong) NSStatusItem *status;
- (void)postMouseButtonEvent:(NSEvent *)event;
@end

@implementation FWTrayItem
#include "FineWineTrayButton.inc"

- (void)postMouseButtonEvent:(NSEvent *)event
{
    WsdClient *client = self.client;
    if (!client || client.dead || client.trayItems[@(self.token)] != self || !self.status.visible ||
        event.buttonNumber < 0 || event.buttonNumber > 2) return;
    NSPoint pt = event.window ? [event.window convertPointToScreen:event.locationInWindow] : NSEvent.mouseLocation;
    NSRect frame = display_frame(primary_screen());
    WsdScale scale = backing_scale_xy(nil);
    BOOL down = event.type == NSEventTypeLeftMouseDown || event.type == NSEventTypeRightMouseDown ||
                event.type == NSEventTypeOtherMouseDown;
    struct fw_tray_button button = {self.token, (int32_t)lround((pt.x - NSMinX(frame)) * scale.x),
        (int32_t)lround((NSMaxY(frame) - pt.y) * scale.y), (uint32_t)event.buttonNumber, down,
        (uint32_t)MAX(1, event.clickCount), 0};
    [client send:FW_WSD_TRAY_BUTTON payload:&button len:sizeof(button) extra:nil];
}

- (void)remove
{
    fw_cancel_balloon(self);
    if (!self.status) return;
    self.status.button.target = nil;
    [NSStatusBar.systemStatusBar removeStatusItem:self.status];
    self.status = nil;
    LOG("client %d: native tray removed", self.client.pid);
}
@end

static NSImage *fw_tray_image(int fd, uint32_t width, uint32_t height)
{
    if (fd < 0 || !width || !height || width > 256 || height > 256) return nil;
    size_t size = (size_t)width * height * 4;
    struct stat st;
    if (fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_size != (off_t)size) return nil;
    NSMutableData *pixels = [NSMutableData dataWithLength:size];
    if (pread(fd, pixels.mutableBytes, size, 0) != (ssize_t)size) return nil;
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)pixels);
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGImageRef cg = CGImageCreate(width, height, 8, 32, width * 4, srgb,
                                  kCGBitmapByteOrder32Little | kCGImageAlphaFirst, provider, NULL,
                                  false, kCGRenderingIntentDefault);
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(srgb);
    if (!cg) return nil;
    CGFloat scale = MIN(1.0, [FWTrayItem imageLimit] / MAX(width, height));
    NSImage *image = [[NSImage alloc] initWithCGImage:cg size:NSMakeSize(width * scale, height * scale)];
    CGImageRelease(cg);
    return image;
}

static BOOL fw_tray_update(WsdClient *client, const struct fw_tray_update *u, BOOL withImage, int fd)
{
    if (!u->token || (u->flags & ~(FW_TRAY_ADD | FW_TRAY_HIDDEN | FW_TRAY_TIP | FW_TRAY_CLEAR)) ||
        u->tip_len > 128 || (u->tip_len && !(u->flags & FW_TRAY_TIP)) ||
        (withImage ? (u->flags & FW_TRAY_CLEAR) != 0 : (u->width || u->height))) return NO;
    FWTrayItem *entry = client.trayItems[@(u->token)];
    if (u->flags & FW_TRAY_ADD) {
        if (entry || client.trayItems.count >= FW_TRAY_LIMIT) return NO;
    } else if (!entry) return NO;
    NSImage *image = withImage ? fw_tray_image(fd, u->width, u->height) : nil;
    if (withImage && !image) return NO;
    if (!entry) {
        entry = [FWTrayItem new];
        entry.token = u->token;
        entry.client = client;
        entry.status = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
        if (!entry.status.button) { [entry remove]; return NO; }
        [entry bindButton:entry.status];
        if (!client.trayItems) client.trayItems = [NSMutableDictionary dictionary];
        client.trayItems[@(u->token)] = entry;
    }
    NSStatusBarButton *button = entry.status.button;
    BOOL wasShown = !(u->flags & FW_TRAY_ADD) && entry.status.visible && button.image;
    if (withImage || (u->flags & FW_TRAY_CLEAR)) button.image = image;
    if (u->flags & FW_TRAY_TIP)
        button.toolTip = u->tip_len ? [NSString stringWithCharacters:u->tip length:u->tip_len] : nil;
    /* ADD may precede the first image. Don't leave an empty menu bar gap. */
    entry.status.visible = !(u->flags & FW_TRAY_HIDDEN) && button.image != nil;
    if (entry.status.visible && button.image && !wasShown) LOG("client %d: native tray shown", client.pid);
    return YES;
}

static void fw_tray_handle(WsdClient *client, uint32_t type, const void *data, uint32_t len)
{
    if (type == FW_WSD_TRAY_REMOVE) {
        uint64_t token;
        if (len != sizeof(token)) return;
        memcpy(&token, data, sizeof(token));
        [client.trayItems[@(token)] remove];
        [client.trayItems removeObjectForKey:@(token)];
        return;
    }
    /* Always consume the descriptor, including for a malformed or stale update. */
    int fd = -1;
    if (type == FW_WSD_TRAY_IMAGE && client.fdQueue.count) {
        fd = client.fdQueue.firstObject.intValue;
        [client.fdQueue removeObjectAtIndex:0];
    }
    struct fw_tray_update update;
    if (len == sizeof(update)) {
        memcpy(&update, data, sizeof(update));
        BOOL accepted = fw_tray_update(client, &update, type == FW_WSD_TRAY_IMAGE, fd);
        if (update.flags & FW_TRAY_ADD) {
            struct fw_tray_receipt reply = {update.token, accepted};
            [client send:FW_WSD_TRAY_RECEIPT payload:&reply len:sizeof(reply) extra:nil];
        }
    }
    if (fd >= 0) close(fd);
}

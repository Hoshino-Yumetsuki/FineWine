/* SPDX-License-Identifier: LGPL-2.1-or-later
 * 0108 shell integration. This process is already the signed display app.
 * Never start a helper selected by the guest or publish guest text over IPC
 * outside this private connection and Apple's notification API. */
#pragma once
#include "finewine-shell.h"
#if FW_NOTIFICATION_CENTER
#import <UserNotifications/UserNotifications.h>
#endif

static const char fw_shell_wsd_marker[] __attribute__((used)) = "FineWine.Shell.WSD.v1";

static BOOL fw_shell_enabled(void)
{
    const char *value = getenv("FINEWINE_MAC_SHELL");
    return !value || strcmp(value, "0");
}

static void fw_badge_handle(WsdClient *client, uint32_t type, const void *data, uint32_t len)
{
    /* Consume and close an attached descriptor even when the request is rejected. */
    int fd = -1;
    if (type == FW_WSD_BADGE && client.fdQueue.count) {
        fd = client.fdQueue.firstObject.intValue;
        [client.fdQueue removeObjectAtIndex:0];
    }
    @try {
        struct fw_badge msg;
        if (!fw_shell_enabled() || !data || len != sizeof(msg)) return;
        memcpy(&msg, data, len);
        WsdWindow *owner = fw_dock_owner(client, msg.owner);
        if (!owner || owner.surface.cookie != msg.cookie || owner.surface.slot != msg.slot) return;
        if (type == FW_WSD_BADGE_CLEAR) {
            if (!msg.width && !msg.height && fw_dock_drop(fw_badges, client, owner)) fw_dock_refresh(NO);
            return;
        }
        NSImage *image = fw_tray_image(fd, msg.width, msg.height);
        if (!image) return;
        FWDockEntry *entry = [FWDockEntry new];
        entry.client = client;
        entry.window = owner;
        entry.target = owner.surface;
        entry.badge = image;
        if (!fw_badges) fw_badges = [NSMutableArray array];
        fw_dock_drop(fw_badges, client, owner);
        [fw_badges addObject:entry];
        fw_dock_refresh(NO);
    } @finally {
        if (fd >= 0) close(fd);
    }
}

/* One notification per live tray item. A fresh identifier for a replacement
 * prevents a delayed click, permission response or completion from retargeting it. */
static NSMapTable<NSString *, FWTrayItem *> *fw_balloon_items;

static void fw_balloon_event(NSString *identifier, uint32_t action)
{
    FWTrayItem *entry = [fw_balloon_items objectForKey:identifier];
    WsdClient *client = entry.client;
    if (!client || client.dead || !fw_shell_enabled() || client.trayItems[@(entry.token)] != entry ||
        ![entry.balloonID isEqualToString:identifier]) return;
    struct fw_balloon_event event = {entry.token, action, 0};
    if (action == FW_BALLOON_CLICK) {
        [fw_balloon_items removeObjectForKey:identifier];
        entry.balloonID = nil;
    }
    [client send:FW_WSD_BALLOON_EVENT payload:&event len:sizeof(event) extra:nil];
}

static void fw_cancel_balloon(FWTrayItem *entry)
{
    NSString *identifier = entry.balloonID;
    if (!identifier) return;
    entry.balloonID = nil;
    [fw_balloon_items removeObjectForKey:identifier];
#if FW_NOTIFICATION_CENTER
    UNUserNotificationCenter *center = UNUserNotificationCenter.currentNotificationCenter;
    [center removePendingNotificationRequestsWithIdentifiers:@[identifier]];
    [center removeDeliveredNotificationsWithIdentifiers:@[identifier]];
#endif
}

#if FW_NOTIFICATION_CENTER
@interface FWBalloonDelegate : NSObject <UNUserNotificationCenterDelegate>
@end
@implementation FWBalloonDelegate
- (void)userNotificationCenter:(UNUserNotificationCenter *)center willPresentNotification:(UNNotification *)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))completion
{
    completion(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionList |
               UNNotificationPresentationOptionSound);
}
- (void)userNotificationCenter:(UNUserNotificationCenter *)center didReceiveNotificationResponse:(UNNotificationResponse *)response
         withCompletionHandler:(void (^)(void))completion
{
    if ([response.actionIdentifier isEqualToString:UNNotificationDefaultActionIdentifier]) {
        NSString *identifier = response.notification.request.identifier;
        dispatch_async(dispatch_get_main_queue(), ^{ fw_balloon_event(identifier, FW_BALLOON_CLICK); });
    }
    completion();
}
@end
#endif

static void fw_post_balloon(NSString *identifier, NSString *title, NSString *subtitle, NSString *body, BOOL sound)
{
#if FW_NOTIFICATION_CENTER
    static FWBalloonDelegate *delegate;
    UNUserNotificationCenter *center = UNUserNotificationCenter.currentNotificationCenter;
    if (!delegate) {
        delegate = [FWBalloonDelegate new];
        center.delegate = delegate;
    }
    UNMutableNotificationContent *content = [UNMutableNotificationContent new];
    content.title = title.length ? title : (subtitle ?: @"");
    if (title.length && subtitle.length) content.subtitle = subtitle;
    content.body = body;
    if (sound) content.sound = UNNotificationSound.defaultSound;
    [center requestAuthorizationWithOptions:UNAuthorizationOptionAlert | UNAuthorizationOptionSound
                         completionHandler:^(BOOL granted, NSError *error) {
        if (!granted || error) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![fw_balloon_items objectForKey:identifier]) return;
            UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:identifier content:content trigger:nil];
            [center addNotificationRequest:request withCompletionHandler:^(NSError *failure) {
                if (failure) return;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if ([fw_balloon_items objectForKey:identifier]) fw_balloon_event(identifier, FW_BALLOON_SHOWN);
                    else [UNUserNotificationCenter.currentNotificationCenter removeDeliveredNotificationsWithIdentifiers:@[identifier]];
                });
            }];
        });
    }];
#elif defined(FW_TEST_POST_BALLOON)
    FW_TEST_POST_BALLOON(identifier, title, subtitle, body, sound);
#else
    (void)fw_balloon_event;  /* offline fixture with no notification framework */
#endif
}

static void fw_balloon_handle(WsdClient *client, const void *data, uint32_t len)
{
    struct fw_balloon msg;
    if (!fw_shell_enabled() || client.dead || !data || len != sizeof(msg)) return;
    memcpy(&msg, data, len);
    if (!msg.token || msg.reserved || msg.sound > 1) return;
    FWTrayItem *entry = client.trayItems[@(msg.token)];
    if (!entry || entry.client != client || entry.token != msg.token) return;
    unsigned t = 0, b = 0;
    while (t < 64 && msg.title[t]) ++t;
    while (b < 256 && msg.body[b]) ++b;
    if (t == 64 || b == 256) return;
    NSString *title = [[NSString alloc] initWithBytes:msg.title length:2*t encoding:NSUTF16LittleEndianStringEncoding];
    NSString *body = [[NSString alloc] initWithBytes:msg.body length:2*b encoding:NSUTF16LittleEndianStringEncoding];
    if (!title || !body) return;
    fw_cancel_balloon(entry);
    if (!b) return; /* NIF_INFO with an empty body dismisses the prior message. */
    if (!fw_balloon_items) fw_balloon_items = NSMapTable.strongToWeakObjectsMapTable;
    entry.balloonID = NSUUID.UUID.UUIDString;
    [fw_balloon_items setObject:entry forKey:entry.balloonID];
    fw_post_balloon(entry.balloonID, title, entry.status.button.toolTip, body, msg.sound);
}

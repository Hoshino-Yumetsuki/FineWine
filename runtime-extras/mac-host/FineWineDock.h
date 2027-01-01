/* SPDX-License-Identifier: LGPL-2.1-or-later
 * WSD main queue. Each message describes ONE exported root on its sending
 * connection. The existing focus policy alone owns the application icon.
 */
#pragma once
#import <Cocoa/Cocoa.h>
#include "finewine-dock.h"

static const char fw_dock_wsd_marker[] __attribute__((used)) = "FineWine.Dock.WSD.v1";
_Static_assert(sizeof(struct fw_dock_progress) == 12, "Dock progress ABI");

@interface FWDockTileView : NSView {
    uint32_t state;
    double value, phase;
    NSTimer *timer;
    NSImage *overlay;
}
- (BOOL)update:(uint32_t)flag amount:(uint32_t)amount;
- (BOOL)showBadge:(NSImage *)image;
@end

@implementation FWDockTileView
/* Runtime 0108 draws the current application icon first, then its capsule. */
#include "FineWineDockDrawing.inc"

- (BOOL)showBadge:(NSImage *)image
{
    if (overlay == image) return NO;
    overlay = image;
    return YES;
}

- (BOOL)update:(uint32_t)flag amount:(uint32_t)amount
{
    double fraction = amount / 10000.0;
    if (state == flag && value == fraction) return NO;
    state = flag;
    value = fraction;
    if (state == MACDRV_DOCK_INDETERMINATE && !timer) {
        __weak FWDockTileView *weakView = self;
        timer = [NSTimer timerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *t) {
            FWDockTileView *view = weakView;
            if (!view || NSApp.dockTile.contentView != view) { [t invalidate]; return; }
            [view tick:t];
        }];
        [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
    } else if (state != MACDRV_DOCK_INDETERMINATE) {
        [timer invalidate];
        timer = nil;
        phase = 0;
    }
    return YES;
}

- (void)dealloc { [timer invalidate]; }
@end

/* The wire carries an HWND, not a cookie. Resolve it only on this socket,
 * then pin the entire export for fallback. A reused slot is not its owner. */
static WsdWindow *fw_dock_owner(WsdClient *client, uint32_t owner)
{
    if (!owner || !client || client.dead) return nil;
    WsdWindow *found = nil;
    for (WsdWindow *w in client.windows.objectEnumerator) {
        struct fw_surface s = w.surface;
        if (s.root != owner) continue;
        if (found || !w.window || w.isOverlay || w.client != client || !s.cookie || !s.slot ||
            s.slot > WSD_MAX_WINDOWS || s.slot != w.windowId || client.windows[@(s.slot)] != w) return nil;
        found = w;
    }
    return found;
}

@interface FWDockEntry : NSObject
@property(weak) WsdClient *client;
@property(weak) WsdWindow *window;
@property struct fw_surface target;
@property uint32_t state, value;
@property(strong) NSImage *badge;
@end
@implementation FWDockEntry
@end

/* At most one entry per live window, newest last. Entries retain no client,
 * Cocoa window or image. An identical update still changes recency. */
static NSMutableArray<FWDockEntry *> *fw_dock_entries;
/* Badge and progress ordering are independent: changing one must not resurrect
 * the other from an unrelated window or another client's numeric HWND. */
static NSMutableArray<FWDockEntry *> *fw_badges;

static void fw_dock_present(FWDockEntry *entry, BOOL iconChanged)
{
    NSDockTile *tile = NSApp.dockTile;
    NSView *content = tile.contentView;
    if (content && ![content isKindOfClass:FWDockTileView.class]) return;
    FWDockTileView *view = (FWDockTileView *)content;
    NSImage *badge = fw_badges.lastObject.badge;
    if (!entry && !badge) {
        if (!view) return;
        [view update:MACDRV_DOCK_NOPROGRESS amount:0];
        tile.contentView = nil;
    } else {
        if (!view) {
            view = [[FWDockTileView alloc] initWithFrame:(NSRect){NSZeroPoint, tile.size}];
            tile.contentView = view;
        }
        BOOL badgeChanged = [view showBadge:badge];
        if (![view update:entry.state amount:entry.value] && !iconChanged && !badgeChanged) return;
    }
    [tile display];
}

/* Revalidate a cached target before revealing it again. Never look up a new
 * window by an old slot, even if the new export happens to use the same HWND. */
static FWDockEntry *fw_dock_latest(NSMutableArray<FWDockEntry *> *items)
{
    FWDockEntry *entry;
    while ((entry = items.lastObject)) {
        WsdWindow *w = entry.window;
        struct fw_surface s = entry.target;
        if (w && w.surface.cookie == s.cookie && w.surface.slot == s.slot &&
            fw_dock_owner(entry.client, s.root) == w) break;
        [items removeLastObject];
    }
    return entry;
}

static void fw_dock_refresh(BOOL iconChanged)
{
    fw_dock_latest(fw_badges);
    fw_dock_present(fw_dock_latest(fw_dock_entries), iconChanged);
}

/* A nil window means the entire connection is going away. Remove all its
 * records before redrawing so disconnect never flashes another dying root. */
static BOOL fw_dock_drop(NSMutableArray<FWDockEntry *> *items, WsdClient *client, WsdWindow *window)
{
    FWDockEntry *current = items.lastObject;
    for (NSUInteger i = items.count; i; --i) {
        FWDockEntry *entry = items[i - 1];
        if (entry.client == client && (!window || entry.window == window))
            [items removeObjectAtIndex:i - 1];
    }
    return current != items.lastObject;
}

static void fw_dock_forget(WsdClient *client, WsdWindow *window)
{
    BOOL changed = fw_dock_drop(fw_dock_entries, client, window);
    if (fw_dock_drop(fw_badges, client, window) || changed) fw_dock_refresh(NO);
}

static void fw_dock_progress(WsdClient *client, const uint8_t *bytes, uint32_t length)
{
    struct fw_dock_progress msg;
    if (!bytes || length != sizeof(msg)) return;
    memcpy(&msg, bytes, sizeof(msg));
    if (msg.value > 10000) return;
    switch (msg.state) {
    case MACDRV_DOCK_NOPROGRESS:
    case MACDRV_DOCK_INDETERMINATE:
    case MACDRV_DOCK_NORMAL:
    case MACDRV_DOCK_ERROR:
    case MACDRV_DOCK_PAUSED: break;
    default: return;
    }
    WsdWindow *window = fw_dock_owner(client, msg.owner);
    if (!window) return;
    if (!msg.state) {
        if (fw_dock_drop(fw_dock_entries, client, window)) fw_dock_refresh(NO);
        return;
    }

    if (!fw_dock_entries) fw_dock_entries = [NSMutableArray array];
    FWDockEntry *entry = nil;
    for (FWDockEntry *item in fw_dock_entries.reverseObjectEnumerator) {
        if (item.window == window && item.client == client) { entry = item; break; }
    }
    if (!entry) {
        entry = [FWDockEntry new];
        entry.client = client;
        entry.window = window;
        entry.target = window.surface;
    } else if (entry.target.cookie != window.surface.cookie || entry.target.slot != window.windowId ||
               entry.target.root != msg.owner) {
        /* EXPORT is immutable until WINDOW_DESTROY. Fail closed on a stale binding. */
        fw_dock_forget(client, window);
        return;
    }
    if (entry != fw_dock_entries.lastObject) {
        [fw_dock_entries removeObjectIdenticalTo:entry];
        [fw_dock_entries addObject:entry];
    } else if (entry.state == msg.state && entry.value == msg.value) return;
    entry.state = msg.state;
    entry.value = msg.value;
    /* Receipt only: neither a clear nor merely advertising the capability
     * proves the driver delivered progress. Never log an owner or title. */
    if (!client.dockProgressLogged) {
        client.dockProgressLogged = YES;
        LOG("native Dock progress accepted");
    }
    fw_dock_present(entry, NO);
}

/* SPDX-License-Identifier: LGPL-2.1-or-later
 * WSD adapter for winemac's native menu renderer. AppKit and WsdClient
 * both run on the main queue. Only opening a dynamic submenu queries the guest. */
#pragma once
#include "FineWineMenuRenderer.inc"
#include <poll.h>

@interface WsdClient (FWMenuIO)
- (void)readable;
- (void)flush;
@end

/* Do not re-enter the socket parser while an earlier frame is being handled. */
static unsigned fw_menu_dispatch_depth;

struct FWMenuReader {
    const uint8_t *data;
    size_t left;
    unsigned items;
    uint32_t serial;
};

/* Only the tree belongs to this adapter. Strings and pixels borrow the
 * complete packet until fill_menu/make_item copy them into AppKit. */
static void fw_free_menu(struct macdrv_menu *menu)
{
    if (!menu) return;
    for (unsigned i = 0; i < menu->count; ++i) fw_free_menu(menu->items[i].submenu);
    free(menu->items);
    free(menu);
}

static struct macdrv_menu *fw_read_menu(struct FWMenuReader *r, uint32_t count, unsigned depth, double scale)
{
    if (depth > FW_MENU_MAX_DEPTH || count > FW_MENU_MAX_ITEMS - r->items ||
        count > r->left / sizeof(struct fw_menu_item)) return NULL;
    struct macdrv_menu *menu = calloc(1, sizeof(*menu));
    if (!menu) return NULL;
    menu->icon_scale = scale;
    if (count && !(menu->items = calloc(count, sizeof(*menu->items)))) goto fail;
    for (unsigned i = 0; i < count; ++i) {
        struct fw_menu_item item;
        if (r->left < sizeof(item) || r->items >= FW_MENU_MAX_ITEMS) goto fail;
        memcpy(&item, r->data, sizeof(item));
        r->data += sizeof(item);
        r->left -= sizeof(item);
        if (item.text > 65535 || item.shortcut > 65535 || item.width > 64 || item.height > 64 ||
            (item.flags & ~0x3fu) || (!item.width != !item.height)) goto fail;
        size_t strings = ((item.text + item.shortcut) * 2 + 3) & ~3u;
        size_t len = strings + item.width * item.height * 4;
        if (len > r->left) goto fail;
        struct macdrv_menu_item *d = &menu->items[menu->count++];
        d->flags = item.flags;
        d->text = (const UniChar *)r->data;
        d->text_length = item.text;
        d->shortcut = d->text + item.text;
        d->shortcut_length = item.shortcut;
        d->icon_width = item.width;
        d->icon_height = item.height;
        if (item.width) d->icon_bits = (const unsigned int *)(r->data + strings);
        /* The renderer's representedObject carries a snapshot and ordinal,
         * never the actual command or handle from a different process. */
        d->menu_handle = r->serial;
        d->pos = ++r->items;
        r->data += len;
        r->left -= len;
        if (item.children && !(d->submenu = fw_read_menu(r, item.children, depth + 1, scale))) goto fail;
    }
    return menu;
fail:
    fw_free_menu(menu);
    return NULL;
}

@interface FWBarMenu : NSMenu
@property uint32_t serial, ordinal, ticket;
@property BOOL dynamic, pending;
@end
@implementation FWBarMenu
/* Display the guest's shortcuts, but let the focused Windows control handle the keys. */
- (BOOL)performKeyEquivalent:(NSEvent *)event
{
    return NO;
}
@end

@interface FWMenuBridge : NSObject <NSMenuDelegate>
@property(weak) WsdWindow *root;
@property(strong) NSArray<NSMenuItem *> *items;
@property(strong) FWBarMenu *open;
@property(strong) NSMenu *popup;
@property uint32_t popupSerial, pendingType, sequence;
@property struct fw_menu_part header;
@property(strong) NSMutableData *packet;
- (void)invalidate;
- (void)receive:(uint32_t)op header:(struct fw_menu_part)h bytes:(const void *)data length:(uint32_t)len;
@end

static __weak FWMenuBridge *fw_active_bar;
static __weak FWMenuBridge *fw_active_popup;
static const NSInteger fw_menu_tag = 0x57696e65;

/* Only the key window or its real GW_OWNER chain supplies application
 * menus. Preserve the app/Window/HUD items, even after a focus change. */
static void fw_update_menu_bar(void)
{
    NSMenu *main = NSApp.mainMenu;
    NSWindow *key = NSApp.keyWindow ?: NSApp.mainWindow;
    WsdWindow *w = [key isKindOfClass:WsdNSWindow.class] ? (WsdWindow *)key.delegate : nil;
    FWMenuBridge *next = nil;
    for (unsigned depth = 0; w && w.shown && !w.window.miniaturized && depth < WSD_MAX_WINDOWS;
         ++depth, w = w.popupOwner) {
        if (w.menus.items.count) { next = w.menus; break; }
    }
    if (!main || fw_active_bar.open) return;
    if (next && next == fw_active_bar && next.items.firstObject.menu == main) return;
    for (NSMenuItem *item in main.itemArray)
        if (item.tag == fw_menu_tag) [main removeItem:item];
    fw_active_bar = next;
    NSInteger i = MIN(1, main.numberOfItems);
    for (NSMenuItem *item in next.items) [main insertItem:item atIndex:i++];
}

static void fw_watch_menus(void)
{
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:NSMenuDidBeginTrackingNotification object:nil queue:nil
                   usingBlock:^(NSNotification *n) { fw_cursor_menu_tracking(YES); }];
    [center addObserverForName:NSMenuDidEndTrackingNotification object:nil queue:nil
                   usingBlock:^(NSNotification *n) { fw_cursor_menu_tracking(NO); }];
    for (NSString *name in @[NSWindowDidBecomeKeyNotification, NSWindowDidResignKeyNotification,
                            NSWindowDidMiniaturizeNotification, NSWindowDidDeminiaturizeNotification,
                            NSApplicationDidBecomeActiveNotification])
        [center addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *n) {
            dispatch_async(dispatch_get_main_queue(), ^{ fw_update_menu_bar(); });
        }];
}

@implementation FWMenuBridge
- (void)send:(uint32_t)op serial:(uint32_t)serial index:(uint32_t)index
{
    WsdWindow *root = self.root;
    if (!root || root.menus != self || !serial) return;
    struct fw_menu_action action = {root.surface, serial, index};
    [root sendEvent:op payload:&action len:sizeof(action) extra:nil];
}
- (void)invalidate
{
    [self.popup cancelTrackingWithoutAnimation];
    [self.open cancelTrackingWithoutAnimation];
    if (self == fw_active_popup) fw_active_popup = nil;
    self.popup = nil;
    self.open = nil;
    self.items = nil;
    self.packet = nil;
    self.root = nil;
    fw_update_menu_bar();
}
- (void)choose:(NSMenuItem *)sender
{
    NSArray<NSNumber *> *value = sender.representedObject;
    if (![value isKindOfClass:NSArray.class] || value.count != 4 || !sender.enabled || sender.submenu) return;
    uint32_t serial = value[0].unsignedIntValue;
    NSMenu *menu = sender.menu;
    while (menu.supermenu && menu.supermenu != NSApp.mainMenu) menu = menu.supermenu;
    if (self.popup && menu == self.popup && serial == self.popupSerial) {
        self.popupSerial = 0;
        [self send:FW_MENU_DONE serial:serial index:value[1].unsignedIntValue];
    } else if (self == fw_active_bar && [menu isKindOfClass:FWBarMenu.class] &&
               (menu.supermenu == NSApp.mainMenu || menu == self.open)) {
        [self send:FW_MENU_COMMAND serial:serial index:value[1].unsignedIntValue];
    }
}
- (void)menu:(NSMenu *)menu willHighlightItem:(NSMenuItem *)item
{
    if (!self.popupSerial) return;
    while (menu.supermenu) menu = menu.supermenu;
    if (menu != self.popup) return;
    NSArray *value = item.representedObject;
    uint32_t index = [value isKindOfClass:NSArray.class] && value.count == 4 ? [value[1] unsignedIntValue] : 0;
    [self send:FW_MENU_HIGHLIGHT serial:self.popupSerial index:index];
}
/* AppKit snapshots the rows before menuWillOpen:. As in winemac 0107,
 * supply the live WM_INITMENUPOPUP result in menuNeedsUpdate:. GCD's main
 * queue may not run in the tracking loop. Service just the owning socket,
 * never a nested AppKit run loop, with a monotonic deadline. */
- (void)menuNeedsUpdate:(NSMenu *)menu
{
    if (![menu isKindOfClass:FWBarMenu.class] || self != fw_active_bar || fw_menu_dispatch_depth) return;
    FWBarMenu *sub = (FWBarMenu *)menu;
    WsdClient *client = self.root.client;
    if (!sub.dynamic || self.open == sub || !client || client.dead) return;
    if (self.open) [self menuDidClose:self.open];
    self.open = sub;
    self.sequence += FW_MENU_ORDINAL_MASK + 1;
    sub.ticket = self.sequence | sub.ordinal;
    sub.pending = YES;
    [sub removeAllItems];
    [sub addItemWithTitle:@"…" action:NULL keyEquivalent:@""].enabled = NO;
    [self send:FW_MENU_OPEN serial:sub.serial index:sub.ticket];
    uint64_t deadline = now_ns() + 250 * NSEC_PER_MSEC;
    while (sub.pending && self.open == sub && !client.dead && client.fd >= 0) {
        uint64_t now = now_ns();
        if (now >= deadline) break;
        struct pollfd p = {client.fd, POLLIN | (client.outbuf.length ? POLLOUT : 0), 0};
        int rc = poll(&p, 1, (int)((deadline - now + NSEC_PER_MSEC - 1) / NSEC_PER_MSEC));
        if (rc < 0 && errno == EINTR) continue;
        if (rc <= 0 || (p.revents & POLLNVAL)) break;
        if (p.revents & POLLOUT) [client flush];
        if (!client.dead && (p.revents & (POLLIN | POLLHUP | POLLERR))) [client readable];
    }
    if (sub.pending && client.fd >= 0) sub.pending = NO; /* ignore late replies during tracking */
}
- (void)menuDidClose:(NSMenu *)menu
{
    if (menu != self.open) return;
    FWBarMenu *sub = self.open;
    self.open = nil;
    sub.pending = NO;
    [self send:FW_MENU_CLOSE serial:sub.serial index:sub.ticket];
    dispatch_async(dispatch_get_main_queue(), ^{ fw_update_menu_bar(); });
}
- (void)install:(const struct macdrv_menu *)desc serial:(uint32_t)serial
{
    NSMutableArray *items = [NSMutableArray array];
    for (unsigned i = 0; i < desc->count; ++i) {
        const struct macdrv_menu_item *d = &desc->items[i];
        if (d->flags & MACDRV_MENU_SEPARATOR) continue;
        NSMenuItem *item = make_item(d, desc->icon_scale);
        item.image = nil;
        item.keyEquivalent = @"";
        item.tag = fw_menu_tag;
        FWBarMenu *sub = [[FWBarMenu alloc] initWithTitle:item.title];
        sub.autoenablesItems = NO;
        sub.delegate = self;
        sub.serial = serial;
        sub.ordinal = d->pos;
        sub.dynamic = !!(d->flags & MACDRV_MENU_HAS_POPUP);
        if (sub.dynamic) {
            NSMenuItem *placeholder = [sub addItemWithTitle:@"…" action:NULL keyEquivalent:@""];
            placeholder.enabled = NO;
        } else {
            NSMenuItem *command = make_item(d, desc->icon_scale);
            command.representedObject = represented(d, YES);
            command.target = self;
            command.action = @selector(choose:);
            [sub addItem:command];
        }
        item.submenu = sub;
        [items addObject:item];
    }
    self.items = items;
    fw_update_menu_bar();
}
- (void)track:(NSMenu *)menu header:(struct fw_menu_part)h
{
    if (menu != self.popup || !self.popupSerial) return;
    if (self.root.shown && !self.root.window.miniaturized && NSApp.active) {
        [self send:FW_MENU_READY serial:h.serial index:0];
        NSRect frame = display_frame(primary_screen());
        WsdScale scale = backing_scale_xy(nil);
        NSPoint at = NSMakePoint(NSMinX(frame) + h.x / scale.x, NSMaxY(frame) - h.y / scale.y);
        NSMenuItem *position = nil;
        if (h.right > h.left && h.bottom > h.top) {
            menu.minimumWidth = ((double)h.right - h.left) / scale.x;
            at = NSMakePoint(NSMinX(frame) + h.left / scale.x, NSMaxY(frame) - h.top / scale.y - 1);
            for (NSMenuItem *item in menu.itemArray)
                if (item.state == NSControlStateValueOn) { position = item; break; }
        } else {
            if (h.flags & 0x0008) at.x -= menu.size.width; /* TPM_RIGHTALIGN */
            else if (h.flags & 0x0004) at.x -= menu.size.width / 2;
            if (h.flags & 0x0020) at.y += menu.size.height; /* TPM_BOTTOMALIGN */
            else if (h.flags & 0x0010) at.y += menu.size.height / 2;
        }
        [menu popUpMenuPositioningItem:position atLocation:at inView:nil];
    }
    if (self.popup == menu) {
        [self send:FW_MENU_DONE serial:self.popupSerial index:0];
        self.popup = nil;
        self.popupSerial = 0;
        if (fw_active_popup == self) fw_active_popup = nil;
    }
}
- (void)receive:(uint32_t)op header:(struct fw_menu_part)h bytes:(const void *)data length:(uint32_t)len
{
    if (!h.serial || h.bytes > FW_MENU_MAX_BYTES || h.count > FW_MENU_MAX_ITEMS ||
        h.offset > h.bytes || len > h.bytes - h.offset || (h.bytes && !len)) return;
    if (!h.offset) {
        self.pendingType = op;
        self.header = h;
        self.packet = [NSMutableData dataWithCapacity:MIN(h.bytes, WSD_MAX_PAYLOAD)];
    }
    struct fw_menu_part first = self.header;
    first.offset = h.offset;
    if (!self.packet || self.pendingType != op || memcmp(&first, &h, sizeof(h)) || self.packet.length != h.offset) return;
    [self.packet appendBytes:data length:len];
    if (self.packet.length != h.bytes) return;
    __attribute__((objc_precise_lifetime)) NSData *packet = self.packet;
    self.packet = nil;
    struct FWMenuReader reader = {packet.bytes, packet.length, 0, h.serial};
    struct macdrv_menu *desc = fw_read_menu(&reader, h.count, 0, (h.dpi ?: 96) / 96.0);
    if (!desc || reader.left) {
        fw_free_menu(desc);
        if (op == FW_MENU_POPUP) [self send:FW_MENU_DONE serial:h.serial index:0];
        return;
    }
    LOG("native menu type=%u items=%u", op - FW_MENU_BAR, reader.items);
    if (op == FW_MENU_BAR) [self install:desc serial:h.serial];
    else if (op == FW_MENU_SUB && self.open.pending && self.open.serial == h.flags && self.open.ticket == (uint32_t)h.x) {
        self.open.pending = NO;
        [self.open removeAllItems];
        fill_menu(self.open, desc, self, @selector(choose:), self, YES);
    } else if (op == FW_MENU_POPUP) {
        if (fw_active_popup || !desc->count) [self send:FW_MENU_DONE serial:h.serial index:0];
        else {
            NSMenu *menu = [NSMenu new];
            fill_menu(menu, desc, self, @selector(choose:), self, YES);
            self.popup = menu;
            self.popupSerial = h.serial;
            fw_active_popup = self;
            /* AppKit tracks outside the socket reader's dispatch callback. */
            [NSRunLoop.mainRunLoop performInModes:@[NSRunLoopCommonModes] block:^{ [self track:menu header:h]; }];
        }
    }
    fw_free_menu(desc);
}
@end

static void fw_receive_menu(WsdClient *client, uint32_t op, const uint8_t *data, uint32_t n)
{
    struct fw_surface target;
    if (n < sizeof(target)) return;
    memcpy(&target, data, sizeof(target));
    WsdWindow *root = client.windows[@(target.slot)];
    if (!root || !target.cookie || root.surface.cookie != target.cookie || root.surface.root != target.root) return;
    if (op == FW_MENU_END) {
        struct fw_menu_action end;
        if (n != sizeof(end)) return;
        memcpy(&end, data, sizeof(end));
        if (root.menus.pendingType == FW_MENU_POPUP && root.menus.header.serial == end.serial)
            root.menus.packet = nil;
        if (root.menus.popupSerial == end.serial) {
            [root.menus.popup cancelTrackingWithoutAnimation];
            root.menus.popup = nil;
            root.menus.popupSerial = 0;
            if (fw_active_popup == root.menus) fw_active_popup = nil;
        }
        return;
    }
    struct fw_menu_part h;
    if (n < sizeof(h)) return;
    memcpy(&h, data, sizeof(h));
    if (!root.menus) {
        root.menus = [FWMenuBridge new];
        root.menus.root = root;
    }
    [root.menus receive:op header:h bytes:data + sizeof(h) length:n - sizeof(h)];
}

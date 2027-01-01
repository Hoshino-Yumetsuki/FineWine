/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Real WSD handlers, AppKit menu objects and wire replies. Never order a
 * window, install a system menu, launch WSD, activate the app or send input. */
#define main wsd_entry_point
#import "wsd.m"
#undef main
#import <Carbon/Carbon.h>
#include <assert.h>

/* Stop at the socket boundary. WsdClient still frames the actual events. */
@interface MenuClient : WsdClient
@end
@implementation MenuClient
- (void)flush {}
- (void)recordKey:(NSMenuItem *)item { item.state = NSControlStateValueOn; }
- (void)expect:(uint32_t)op window:(struct fw_surface)window serial:(uint32_t)serial index:(uint32_t)index
{
    struct { struct wsd_hdr h; struct fw_menu_action a; } reply;
    assert(self.outbuf.length == sizeof(reply));
    memcpy(&reply, self.outbuf.bytes, sizeof(reply));
    assert(reply.h.type == op && reply.h.len == sizeof(reply.a));
    assert(!memcmp(&reply.a.window, &window, sizeof(window)));
    assert(reply.a.serial == serial && reply.a.index == index);
    self.outbuf.length = 0;
}
@end

static MenuClient *connection(void)
{
    MenuClient *c = [MenuClient new];
    c.fd = -1;
    c.outbuf = [NSMutableData data];
    c.windows = [NSMutableDictionary dictionary];
    [g_clients addObject:c];
    return c;
}

static WsdWindow *publish(MenuClient *c, uint64_t cookie)
{
    struct fw_surface surface = {cookie, 0x10042, 3};
    WsdWindow *w = [WsdWindow new];
    w.client = c;
    w.windowId = surface.slot;
    c.windows[@(w.windowId)] = w;
    [c handle:FW_WSD_EXPORT data:(const uint8_t *)&surface len:sizeof(surface)];
    assert(!c.outbuf.length && w.surface.cookie == cookie && !w.window && !w.shown);
    return w;
}

/* Independent encoder: record, UTF-16 code units, 4-byte padding and BGRA. */
static void appendItem(NSMutableData *data, uint32_t flags, uint32_t children,
                       NSString *title, NSString *shortcut, unsigned side)
{
    struct fw_menu_item item = {flags, children, (uint32_t)title.length, (uint32_t)shortcut.length, side, side};
    [data appendBytes:&item length:sizeof(item)];
    [data appendData:[title dataUsingEncoding:NSUTF16LittleEndianStringEncoding]];
    [data appendData:[shortcut dataUsingEncoding:NSUTF16LittleEndianStringEncoding]];
    if (data.length % 4) [data increaseLengthBy:2];
    if (side) {
        uint32_t pixels[32 * 32];
        assert(side == 32);
        for (unsigned i = 0; i < side * side; i++) pixels[i] = 0xff224488;
        [data appendBytes:pixels length:sizeof(pixels)];
    }
}

static void fragment(MenuClient *c, uint32_t op, struct fw_menu_part h, NSData *data,
                     uint32_t offset, uint32_t length)
{
    uint8_t frame[WSD_MAX_PAYLOAD];
    assert(length <= sizeof(frame) - sizeof(h) && offset + length <= data.length);
    h.offset = offset;
    memcpy(frame, &h, sizeof(h));
    if (length) memcpy(frame + sizeof(h), (const uint8_t *)data.bytes + offset, length);
    [c handle:op data:frame len:(uint32_t)sizeof(h) + length];
}

static void snapshot(MenuClient *c, uint32_t op, struct fw_menu_part h, NSData *data)
{
    h.bytes = (uint32_t)data.length;
    uint32_t offset = 0;
    do {
        uint32_t n = MIN(h.bytes - offset, WSD_MAX_PAYLOAD - sizeof(h));
        fragment(c, op, h, data, offset, n);
        offset += n;
    } while (offset < h.bytes);
}

static void dismiss(MenuClient *c, struct fw_surface target, uint32_t serial)
{
    struct fw_menu_action end = {target, serial, 0};
    [c handle:FW_MENU_END data:(const uint8_t *)&end len:sizeof(end)];
}

static void choose(NSMenuItem *item)
{
    assert(item.target && item.action == @selector(choose:));
    assert([NSApp sendAction:item.action to:item.target from:item]);
}

/* Only NSMenu sees these events. Prove that a plain menu dispatches each
 * shortcut to its target before checking that the guest menu leaves it alone. */
static NSEvent *menuControlKeyEvent(MenuClient *c, NSString *characters, NSString *letter, unsigned short code)
{
    NSEvent *event = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
                                 modifierFlags:NSEventModifierFlagControl timestamp:1 windowNumber:0 context:nil
                                    characters:characters charactersIgnoringModifiers:letter isARepeat:NO keyCode:code];
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Edit"];
    menu.autoenablesItems = NO;
    NSMenuItem *item = [menu addItemWithTitle:@"Record" action:@selector(recordKey:) keyEquivalent:letter];
    item.target = c;
    item.keyEquivalentModifierMask = NSEventModifierFlagControl;
    assert([menu performKeyEquivalent:event] && item.state == NSControlStateValueOn);
    return event;
}

static void checkGuestKey(MenuClient *c, NSMenu *menu, NSMenuItem *item, NSEvent *event)
{
    assert(item.enabled && [item.keyEquivalent isEqualToString:event.charactersIgnoringModifiers]);
    assert(item.keyEquivalentModifierMask == NSEventModifierFlagControl);
    assert(![menu performKeyEquivalent:event] && !c.outbuf.length);
    item.enabled = NO;
    assert(![menu performKeyEquivalent:event] && !c.outbuf.length);
    item.enabled = YES;
}

/* Allow the queued -track:header: to run only with a hidden root. No nested
 * event loop or physical menu tracking is needed to exercise dismissal. */
static void drain(void)
{
    assert(!fw_active_popup.root.shown && !NSApp.active);
    __block BOOL ran = NO;
    [NSRunLoop.mainRunLoop performInModes:@[NSRunLoopCommonModes] block:^{ ran = YES; }];
    for (int i = 0; i < 10 && !ran; ++i) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false);
    assert(ran && !NSApp.active);
}

static void checkBar(MenuClient *c, WsdWindow *w)
{
    struct fw_menu_part bar = {.window = w.surface, .serial = 0x80000001, .count = 3};
    NSMutableData *data = [NSMutableData data];
    appendItem(data, MACDRV_MENU_SEPARATOR, 0, @"", @"", 0);
    appendItem(data, MACDRV_MENU_HAS_POPUP, 0, @"&文&&档", @"", 0);
    appendItem(data, 0, 0, @"&Δ", @"Alt+F4", 0);
    snapshot(c, FW_MENU_BAR, bar, data);
    FWMenuBridge *bridge = w.menus;
    assert(bridge.items.count == 2 && [bridge.items[0].title isEqualToString:@"文&档"]);
    FWBarMenu *sub = (FWBarMenu *)bridge.items[0].submenu;
    assert([sub isKindOfClass:FWBarMenu.class] && sub.dynamic && sub.delegate == bridge);
    assert(sub.numberOfItems == 1 && ![sub itemAtIndex:0].enabled);
    NSMenuItem *direct = [bridge.items[1].submenu itemAtIndex:0];
    choose(direct); /* inactive bars must not send commands */
    assert(!c.outbuf.length);
    fw_active_bar = bridge; /* simulate ownership, without making any window key */
    choose(direct);
    [c expect:FW_MENU_COMMAND window:w.surface serial:bar.serial index:3];
    /* No socket to wait on: inject the guest fragments after the delegate returns. */
    assert(c.fd == -1);
    [sub.delegate menuNeedsUpdate:sub];
    uint32_t ticket = sub.ticket;
    assert(ticket && (ticket & FW_MENU_ORDINAL_MASK) == 2);
    [c expect:FW_MENU_OPEN window:w.surface serial:bar.serial index:ticket];

    /* Depth-first ordinals include the parent, separator and disabled leaf. */
    data = [NSMutableData data];
    appendItem(data, MACDRV_MENU_HAS_POPUP, 3, @"&α", @"", 0);
    appendItem(data, MACDRV_MENU_SEPARATOR, 0, @"", @"", 0);
    appendItem(data, MACDRV_MENU_DISABLED, 0, @"β", @"Ctrl+Shift+S", 0);
    appendItem(data, MACDRV_MENU_CHECKED, 0, @"&γ&&δ", @"Ctrl+C", 32);
    appendItem(data, 0, 0, @"ε", @"Ctrl+X", 0);
    struct fw_menu_part h = {.window = w.surface, .serial = 73, .count = 2, .bytes = (uint32_t)data.length,
                             .flags = bar.serial, .x = (int32_t)ticket, .dpi = 192};
    assert(h.bytes > WSD_MAX_PAYLOAD);
    struct fw_menu_part stale = h;
    --stale.flags;
    snapshot(c, FW_MENU_SUB, stale, data);
    stale = h;
    ++stale.x;
    snapshot(c, FW_MENU_SUB, stale, data);
    assert(sub.numberOfItems == 1 && ![sub itemAtIndex:0].enabled);

    /* Stop halfway through a UTF-16 unit, then reject a gap, different opcode
     * and wrong snapshot without publishing a partial or corrupt menu. */
    uint32_t cut = sizeof(struct fw_menu_item) + 1;
    fragment(c, FW_MENU_SUB, h, data, 0, cut);
    fragment(c, FW_MENU_SUB, h, data, cut + 1, 10);
    fragment(c, FW_MENU_BAR, h, data, cut, 10);
    stale = h;
    ++stale.serial;
    fragment(c, FW_MENU_SUB, stale, data, cut, 10);
    assert(bridge.packet.length == cut && sub.numberOfItems == 1);
    fragment(c, FW_MENU_SUB, h, data, cut, 4000);
    assert(sub.numberOfItems == 1 && !c.outbuf.length);
    fragment(c, FW_MENU_SUB, h, data, cut + 4000, h.bytes - cut - 4000);
    [data resetBytesInRange:NSMakeRange(0, data.length)];
    assert(!bridge.packet && sub.numberOfItems == 2);
    NSMenu *nested = [sub itemAtIndex:0].submenu;
    assert(nested.numberOfItems == 3 && [nested itemAtIndex:0].separatorItem);
    NSMenuItem *disabled = [nested itemAtIndex:1], *leaf = [nested itemAtIndex:2];
    assert(!disabled.enabled && [leaf.title isEqualToString:@"γ&δ"]);
    assert([disabled.keyEquivalent isEqualToString:@"s"]);
    assert(disabled.keyEquivalentModifierMask == (NSEventModifierFlagControl | NSEventModifierFlagShift));
    assert(leaf.state == NSControlStateValueOn);
    assert(NSEqualSizes(leaf.image.size, NSMakeSize(16, 16)));
    NSEvent *copyKey = menuControlKeyEvent(c, @"\003", @"c", kVK_ANSI_C);
    NSEvent *cutKey = menuControlKeyEvent(c, @"\030", @"x", kVK_ANSI_X);
    checkGuestKey(c, sub, leaf, copyKey);
    checkGuestKey(c, sub, [sub itemAtIndex:1], cutKey);
    choose(disabled);
    assert(!c.outbuf.length);
    choose(leaf);
    [c expect:FW_MENU_COMMAND window:w.surface serial:h.serial index:4];
    choose([sub itemAtIndex:1]);
    [c expect:FW_MENU_COMMAND window:w.surface serial:h.serial index:5];
    [sub.delegate menuDidClose:sub];
    [c expect:FW_MENU_CLOSE window:w.surface serial:bar.serial index:ticket];
    /* Matching a cached item must not reopen the menu or issue a command. */
    assert(![sub performKeyEquivalent:copyKey] && !c.outbuf.length);
    assert(![sub performKeyEquivalent:cutKey] && !c.outbuf.length);
    snapshot(c, FW_MENU_SUB, (struct fw_menu_part){.window=w.surface, .serial=74, .flags=bar.serial, .x=2}, nil);
    assert(!bridge.open && sub.numberOfItems == 2 && !c.outbuf.length);
    [sub.delegate menuNeedsUpdate:sub];
    assert(sub.ticket != ticket);
    [c expect:FW_MENU_OPEN window:w.surface serial:bar.serial index:sub.ticket];
    struct fw_menu_part oldReply = {.window = w.surface, .serial = 75, .flags = bar.serial, .x = (int32_t)ticket};
    snapshot(c, FW_MENU_SUB, oldReply, nil);
    assert(sub.pending && sub.numberOfItems == 1);
    [sub.delegate menuDidClose:sub];
    [c expect:FW_MENU_CLOSE window:w.surface serial:bar.serial index:sub.ticket];
    fw_active_bar = nil;
}

static void checkRejections(MenuClient *c, WsdWindow *w)
{
    NSArray *bar = w.menus.items;
    struct fw_menu_part h = {.window = w.surface, .serial = 90, .count = 1};
    const struct fw_menu_item bad[] = {
        {.flags = 0x40}, {.text = 1}, {.shortcut = UINT32_MAX}, {.children = 1},
        {.width = 1}, {.width = 65, .height = 1}, {.width = 1, .height = 1}
    };
    for (unsigned i = 0; i < sizeof(bad) / sizeof(bad[0]); ++i) {
        NSData *data = [NSData dataWithBytes:&bad[i] length:sizeof(bad[i])];
        snapshot(c, FW_MENU_BAR, h, data);
        assert(w.menus.items == bar && !c.outbuf.length);
        snapshot(c, FW_MENU_POPUP, h, data);
        [c expect:FW_MENU_DONE window:w.surface serial:h.serial index:0];
        assert(!fw_active_popup && !w.menus.popup);
        ++h.serial;
    }
    NSMutableData *deep = [NSMutableData data];
    for (unsigned i = 0; i <= FW_MENU_MAX_DEPTH + 1; ++i)
        appendItem(deep, 0, i <= FW_MENU_MAX_DEPTH, @"", @"", 0);
    snapshot(c, FW_MENU_POPUP, h, deep);
    [c expect:FW_MENU_DONE window:w.surface serial:h.serial index:0];
    h.count = 0;
    snapshot(c, FW_MENU_POPUP, h, deep); /* trailing bytes */
    [c expect:FW_MENU_DONE window:w.surface serial:h.serial index:0];
    snapshot(c, FW_MENU_POPUP, h, nil); /* no items to track */
    [c expect:FW_MENU_DONE window:w.surface serial:h.serial index:0];
    h.count = FW_MENU_MAX_ITEMS + 1;
    snapshot(c, FW_MENU_BAR, h, nil);
    h.count = 0;
    h.bytes = FW_MENU_MAX_BYTES + 1;
    fragment(c, FW_MENU_BAR, h, deep, 0, 1);
    h.serial = 0;
    snapshot(c, FW_MENU_BAR, h, nil);
    assert(!w.menus.packet && w.menus.items == bar && !c.outbuf.length);
}

static void checkPopup(MenuClient *a, WsdWindow *w)
{
    MenuClient *b = connection();
    WsdWindow *other = publish(b, w.surface.cookie + 1);
    NSMutableData *data = [NSMutableData data];
    appendItem(data, MACDRV_MENU_SEPARATOR, 0, @"", @"", 0);
    appendItem(data, 0, 0, @"&Ω", @"", 0);
    struct fw_menu_part h = {.window = w.surface, .serial = 120, .count = 2};
    snapshot(b, FW_MENU_POPUP, h, data); /* same numeric slot, different client */
    struct fw_menu_part wrong = h;
    ++wrong.window.root;
    snapshot(a, FW_MENU_POPUP, wrong, data);
    assert(!other.menus && !fw_active_popup && !a.outbuf.length && !b.outbuf.length);
    snapshot(a, FW_MENU_POPUP, h, data);
    NSMenu *popup = w.menus.popup;
    assert(popup.numberOfItems == 2 && fw_active_popup == w.menus);
    struct fw_menu_part busy = h;
    busy.window = other.surface;
    snapshot(b, FW_MENU_POPUP, busy, data);
    [b expect:FW_MENU_DONE window:other.surface serial:busy.serial index:0];
    dismiss(a, w.surface, h.serial - 1);
    dismiss(b, other.surface, h.serial);
    assert(w.menus.popup == popup && !a.outbuf.length);
    [popup.delegate menu:popup willHighlightItem:[popup itemAtIndex:1]];
    [a expect:FW_MENU_HIGHLIGHT window:w.surface serial:h.serial index:2];
    [popup.delegate menu:popup willHighlightItem:nil];
    [a expect:FW_MENU_HIGHLIGHT window:w.surface serial:h.serial index:0];
    dismiss(a, w.surface, h.serial);
    dismiss(a, w.surface, h.serial);
    assert(!w.menus.popup && !fw_active_popup);
    ++h.serial;
    snapshot(a, FW_MENU_POPUP, h, data);
    drain(); /* queued callback from the cancelled popup must not finish the new one */
    [a expect:FW_MENU_DONE window:w.surface serial:h.serial index:0];
    assert(!fw_active_popup && !w.menus.popup);

    ++h.serial;
    snapshot(a, FW_MENU_POPUP, h, data);
    NSMenuItem *choice = [w.menus.popup itemAtIndex:1];
    choose(choice);
    [a expect:FW_MENU_DONE window:w.surface serial:h.serial index:2];
    FWMenuBridge *old = w.menus;
    struct wsd_window destroy = {w.windowId};
    [a handle:WSD_WINDOW_DESTROY data:(const uint8_t *)&destroy len:sizeof(destroy)];
    assert(!old.root && !old.popup && !old.items && !fw_active_popup && !a.windows.count);
    WsdWindow *replacement = publish(a, w.surface.cookie + 2);
    snapshot(a, FW_MENU_POPUP, h, data);
    choose(choice); /* an old target/action must never reach the replacement */
    assert(!replacement.menus && !a.outbuf.length);

    snapshot(b, FW_MENU_POPUP, busy, data);
    struct fw_menu_part partial = busy;
    partial.bytes = (uint32_t)data.length;
    fragment(b, FW_MENU_BAR, partial, data, 0, 7);
    FWMenuBridge *pending = other.menus;
    assert(pending.popup && pending.packet.length == 7);
    [b close];
    drain();
    assert(!pending.root && !pending.popup && !pending.packet && !fw_active_popup && !b.outbuf.length);
    [a close];
    assert(!a.outbuf.length && !g_clients.count);
}

/* The paired driver normally holds menu_tx_lock over a whole transmission;
 * AppKit normally calls the current delegate.
 * Inject delays explicitly instead of depending on real input or timing. */
static int checkLateEvents(void)
{
    MenuClient *c = connection();
    WsdWindow *w = publish(c, 0x100000042ull);
    NSMutableData *data = [NSMutableData data];
    appendItem(data, 0, 0, @"α", @"", 0);
    appendItem(data, 0, 0, @"β", @"", 0);
    struct fw_menu_part h = {.window = w.surface, .serial = 91, .bytes = (uint32_t)data.length, .count = 2};
    int failures = 0;
    fragment(c, FW_MENU_POPUP, h, data, 0, 13);
    dismiss(c, w.surface, h.serial);
    fragment(c, FW_MENU_POPUP, h, data, 13, h.bytes - 13);
    if (w.menus.popup) {
        fprintf(stderr, "late fragment published popup %u after matching END\n", w.menus.popupSerial);
        ++failures;
        dismiss(c, w.surface, h.serial);
    }
    ++h.serial;
    snapshot(c, FW_MENU_POPUP, h, data);
    NSMenu *old = w.menus.popup;
    assert(old.numberOfItems == 2);
    dismiss(c, w.surface, h.serial);
    ++h.serial;
    h.count = 1;
    data.length = 0;
    appendItem(data, 0, 0, @"ξ", @"", 0);
    snapshot(c, FW_MENU_POPUP, h, data);
    assert(w.menus.popup.numberOfItems == 1 && !c.outbuf.length);
    [old.delegate menu:old willHighlightItem:[old itemAtIndex:1]];
    if (c.outbuf.length) {
        [c expect:FW_MENU_HIGHLIGHT window:w.surface serial:h.serial index:2];
        fprintf(stderr, "old highlight forwarded as ordinal 2 of one-item popup %u\n", h.serial);
        ++failures;
    }
    dismiss(c, w.surface, h.serial);
    [c close];
    drain();
    return failures;
}

int main(void)
{
    @autoreleasepool {
        /* NSMenu sends its target/action through AppKit. No finishLaunching,
         * activation, main menu installation, NSWindow or physical tracking. */
        [NSApplication sharedApplication];
        if (NSApp.activationPolicy != NSApplicationActivationPolicyProhibited)
            [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
        assert(NSApp.activationPolicy == NSApplicationActivationPolicyProhibited);
        assert(!NSApp.active && !NSApp.keyWindow);
        g_clients = [NSMutableSet set];
        int failures = checkLateEvents();
        if (![FWMenuBridge instancesRespondToSelector:@selector(menuNeedsUpdate:)]) {
            fprintf(stderr, "fex-native-menus: prepared WSD lacks menuNeedsUpdate:\n");
            return 1;
        }
        MenuClient *client = connection();
        WsdWindow *root = publish(client, 0x100000042ull);
        checkBar(client, root);
        checkRejections(client, root);
        checkPopup(client, root);
        assert(!NSApp.active && !NSApp.keyWindow && !g_cursor_menu_depth);
        if (failures) return 1;
        puts("fex-native-menus: fragments, NSMenu actions, stale snapshots, late events, rejection and teardown passed");
    }
    return 0;
}

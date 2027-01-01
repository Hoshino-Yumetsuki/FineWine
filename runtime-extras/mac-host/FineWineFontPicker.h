/* SPDX-License-Identifier: LGPL-2.1-or-later
 * WSD main queue. Share 0109's buttons and the color picker's owner, timeout
 * and process-wide reservation, but never put a font token in nativeColors.
 */
#pragma once
#import "FineWinePickers.h"
#include "FineWineFontWeight.inc"

static const char fw_font_wsd_marker[] __attribute__((used)) = "FineWine.Font.WSD.v1";
_Static_assert(FW_FONT_TIMEOUT_MS == FW_COLOR_TIMEOUT_MS, "shared picker presentation budget");

/* A font-panel accessory may live under just the right-hand list. Give
 * AppKit one row of height, no minimum column width, and no stretchy stack
 * constraints. The trailing margin includes room for the default bezel. */
@interface FWFontButtonRow : NSView {
    NSButton *cancel, *ok;
    NSSize cancelSize, okSize, preferred;
}
- (instancetype)initWithCancel:(NSButton *)cancelButton ok:(NSButton *)okButton;
- (void)retire;
@end

/* Clearing the row can synchronously install a new AppKit placeholder.
 * Recognize only the exact accessor result on that panel, never a view
 * inferred to be empty by its class, size or lack of children. */
static __weak NSFontPanel *fw_idle_font_panel;
static __weak NSView *fw_idle_font_accessory;

@implementation FWFontButtonRow
- (instancetype)initWithCancel:(NSButton *)cancelButton ok:(NSButton *)okButton
{
    if (!(self = [super initWithFrame:NSZeroRect])) return nil;
    cancel = cancelButton;
    ok = okButton;
    for (NSButton *button in @[cancel, ok]) {
        button.controlSize = NSControlSizeSmall;
        [button sizeToFit];
        [self addSubview:button];
    }
    cancelSize = cancel.frame.size;
    okSize = ok.frame.size;
    preferred = NSMakeSize(ceil(cancelSize.width + okSize.width) + 28,
                           ceil(MAX(cancelSize.height, okSize.height)) + 12);
    self.autoresizingMask = NSViewWidthSizable;
    self.autoresizesSubviews = NO;
    [self setFrameSize:preferred];
    [self setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationVertical];
    [self setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationVertical];
    return self;
}

- (NSSize)intrinsicContentSize { return NSMakeSize(NSViewNoIntrinsicMetric, preferred.height); }
- (NSSize)fittingSize { return preferred; }

- (void)retire
{
    cancel.target = ok.target = nil;
    self.hidden = YES;
}

- (void)layout
{
    [super layout];
    NSRect bounds = self.bounds;
    CGFloat width = NSWidth(bounds), edge = MIN(10, floor(width / 12)), gap = MIN(8, floor(width / 14));
    CGFloat space = MAX(0, width - 2 * edge - gap);
    /* Leave the shorter title intact first, then split a very narrow row.
     * Never use the last compressed frame as a new preferred button size. */
    CGFloat a = MIN(cancelSize.width, MAX(floor(space / 2), space - okSize.width));
    CGFloat b = MIN(okSize.width, space - a);
    CGFloat y = NSMinY(bounds) + MIN(preferred.height, NSHeight(bounds)) / 2;
    CGFloat x = NSMaxX(bounds) - edge - b;
    NSRect left = NSMakeRect(x - gap - a, floor(y - cancelSize.height / 2), a, cancelSize.height);
    NSRect right = NSMakeRect(x, floor(y - okSize.height / 2), b, okSize.height);
    if (self.userInterfaceLayoutDirection == NSUserInterfaceLayoutDirectionRightToLeft) {
        left.origin.x = NSMinX(bounds) + edge + b + gap;
        right.origin.x = NSMinX(bounds) + edge;
    }
    cancel.frame = left;
    ok.frame = right;
}
@end

/* Don't let NSString silently repair a split pair or scan past the wire field. */
static NSUInteger fw_font_face_length(const struct fw_font_value *value)
{
    BOOL high = NO;
    for (NSUInteger i = 0; i < sizeof(value->face) / sizeof(value->face[0]); ++i) {
        unichar c = value->face[i];
        if (high != CFStringIsSurrogateLowCharacter(c)) return NSNotFound;
        if (!c) return i;
        high = CFStringIsSurrogateHighCharacter(c);
    }
    return NSNotFound;
}

@interface WsdClient (FineWineFontPicker)
- (void)handleFont:(uint32_t)type data:(const uint8_t *)bytes len:(uint32_t)length;
- (void)sendFont:(uint32_t)status token:(uint64_t)token value:(const struct fw_font_value *)value;
@end

@interface FWNativeFont : FWNativeColor <NSFontChanging> {
    NSString *face;
    uint32_t minSize, maxSize, initialSize, weight;
    BOOL italic;
    NSFontManager *manager;
    NSFontPanel *fontPanel;
    FWFontButtonRow *buttons;
    NSFont *font, *oldFont;
    __weak id oldTarget;
    SEL oldAction;
    BOOL oldMultiple, oldEnabled, oldPanelEnabled, confirming;
}
- (instancetype)initWithFontRequest:(const struct fw_font_request *)request client:(WsdClient *)connection;
@end

@implementation FWNativeFont
- (FWFontButtonRow *)buttonsView
{
#include "FineWineFontButtons.inc"
    return [[FWFontButtonRow alloc] initWithCancel:cancel ok:ok];
}

- (instancetype)initWithFontRequest:(const struct fw_font_request *)r client:(WsdClient *)connection
{
    /* The common initializer resolves a unique exported owner and loads the
     * signed bundle's labels. No AppKit manager or panel until presentation. */
    struct fw_color_request common = {r->token, r->owner, 0};
    if (!(self = [super initWithRequest:&common client:connection])) return nil;
    NSUInteger length = fw_font_face_length(&r->font);
    if (length == NSNotFound || r->font.weight > 1000 || r->font.italic > 1 ||
        !r->font.size || r->font.size > INT32_MAX) return nil;
    /* CHOOSEFONT.iPointSize is signed. Check the bounds before scaling. */
    if ((r->min_size || r->max_size) && (!r->min_size || r->min_size > r->max_size ||
        r->max_size > INT32_MAX / 10 || r->font.size < r->min_size * 10 || r->font.size > r->max_size * 10)) return nil;
    face = [NSString stringWithCharacters:r->font.face length:length];
    if (!face) return nil;
    minSize = r->min_size;
    maxSize = r->max_size;
    initialSize = r->font.size;
    weight = r->font.weight;
    italic = r->font.italic;
    return self;
}

- (uint64_t)identifier { return token; }
- (NSFontManager *)fontManager { return NSFontManager.sharedFontManager; }

- (NSFont *)baseFont:(NSString *)name size:(CGFloat)size
{
    NSFont *base = nil;
    if (name.length) {
        base = [NSFont fontWithName:name size:size];
        if (!base) base = [manager fontWithFamily:name traits:0 weight:5 size:size];
    }
    return base ?: [NSFont systemFontOfSize:size];
}

- (NSFontPanelModeMask)validModesForFontPanel:(NSFontPanel *)sender
{
    return NSFontPanelModeMaskFace | NSFontPanelModeMaskSize | NSFontPanelModeMaskCollection;
}

- (void)changeFont:(NSFontManager *)sender
{
    if (!client || sender != manager || manager.target != self || fw_active_color != self) return;
    @try {
        font = [sender convertFont:font];
        if (!font) [self finish:NO];
    } @catch (NSException *exception) {
        [self finish:NO];
    }
}

- (BOOL)selection:(struct fw_font_value *)value
{
    /* changeFont: is the manager's incremental action. A just-edited size
     * may not have sent one. Read the panel, not the manager's initial font. */
    NSFont *selected = [fontPanel panelConvertFont:font];
    NSString *name = selected.familyName ?: selected.fontName;
    CGFloat size = selected.pointSize;
    if (!name.length || !isfinite(size) || size <= 0) return NO;
    if (maxSize) size = MIN(MAX(size, minSize), maxSize);
    double tenths = size * 10;
    if (tenths < 0.5 || tenths > INT32_MAX) return NO;
    struct fw_font_value choice = {0};
    NSUInteger n = MIN(name.length, sizeof(choice.face) / sizeof(choice.face[0]) - 1);
    /* As in 0109, bound the family to LF_FACESIZE, but never split a pair. */
    if (n < name.length && CFStringIsSurrogateHighCharacter([name characterAtIndex:n - 1])) --n;
    [name getCharacters:choice.face range:NSMakeRange(0, n)];
    if (!n || fw_font_face_length(&choice) != n) return NO;
    choice.size = (uint32_t)lround(tenths);
    choice.weight = fw_font_weight(manager, selected);
    choice.italic = !!([manager traitsOfFont:selected] & NSItalicFontMask);
    *value = choice;
    return YES;
}

- (void)end
{
    WsdClient *c = client;
    if (!c) return;
    if (!shown && !c.dead) LOG("client %d: native font ended before SHOWN owned=%u stage=%s", c.pid, (unsigned)!!root, stage);
    client = nil; /* endSheet, orderOut and restoring the manager can call back */
    [NSNotificationCenter.defaultCenter removeObserver:self];
    if (fontPanel && fw_active_color == self) {
        @try {
            [buttons retire];
            if (fontPanel.sheetParent) [fontPanel.sheetParent endSheet:fontPanel returnCode:NSModalResponseAbort];
            if (buttons && fontPanel.accessoryView == buttons) {
                fontPanel.accessoryView = nil;
                fw_idle_font_accessory = fontPanel.accessoryView;
                fw_idle_font_panel = fontPanel;
            }
            [fontPanel orderOut:nil];
            fontPanel.becomesKeyOnlyIfNeeded = oldKeyOnly;
            fontPanel.hidesOnDeactivate = oldHides;
            fontPanel.level = oldLevel;
        } @catch (NSException *exception) {
            LOG("native font panel was already invalid");
        }
        @try {
            if (oldFont) [manager setSelectedFont:oldFont isMultiple:oldMultiple];
            manager.enabled = oldEnabled;
            fontPanel.enabled = oldPanelEnabled;
        } @catch (NSException *exception) {
            LOG("native font selection was already invalid");
        } @finally {
            manager.action = oldAction;
            manager.target = oldTarget;
        }
        fontPanel = nil;
        manager = nil;
    }
    if (fw_active_color == self) fw_active_color = nil;
    if (c.nativeFont == self) c.nativeFont = nil;
}

- (BOOL)visible
{
    return fontPanel.visible && fontPanel.accessoryView == buttons && manager.target == self &&
           manager.action == @selector(changeFont:) &&
           (root ? fontPanel.sheetParent == parent : !fontPanel.sheetParent);
}

- (void)finish:(BOOL)confirmed
{
    WsdClient *c = client;
    if (!c || (confirmed && confirming)) return;
    struct fw_font_value choice = {0};
    uint32_t status = shown ? FW_FONT_CANCELLED : FW_FONT_FAILED;
    @try {
        if (confirmed && shown && c.progressBytesWritten >= shownThrough && fw_active_color == self &&
            [self validOwner] && [self visible]) {
            confirming = YES;
            /* Commit the field editor before reading the size. A validation
             * veto keeps the picker open; editing may also reenter cancel:. */
            if (![fontPanel makeFirstResponder:nil]) return;
            if (client && [self validOwner] && [self visible] && [self selection:&choice]) status = FW_FONT_CHOSEN;
        }
    } @catch (NSException *exception) {
        /* A failed conversion is never an implicit choice of the initial font. */
    } @finally {
        if (confirmed) confirming = NO;
    }
    if (!client) return;
    uint64_t identifier = token;
    [self end];
    if (!c.dead) [c sendFont:status token:identifier value:&choice];
}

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
    manager = [self fontManager];
    NSFontPanel *candidate = [manager fontPanel:YES];
    if (!candidate || candidate.visible || candidate.sheetParent || candidate.attachedSheet) return NO;
    stage = "foreign-accessory";
    NSView *existing = candidate.accessoryView;
    if (existing && (candidate != fw_idle_font_panel || existing != fw_idle_font_accessory)) return NO;
    stage = "initial-font";
    font = [self baseFont:face size:initialSize / 10.0];
    if (weight >= 600) font = [manager convertFont:font toHaveTrait:NSBoldFontMask];
    if (italic) font = [manager convertFont:font toHaveTrait:NSItalicFontMask];
    if (!font) return NO;
    oldTarget = manager.target;
    oldAction = manager.action;
    oldFont = manager.selectedFont;
    oldMultiple = manager.multiple;
    oldEnabled = manager.enabled;
    oldPanelEnabled = candidate.enabled;
    oldKeyOnly = candidate.becomesKeyOnlyIfNeeded;
    oldHides = candidate.hidesOnDeactivate;
    oldLevel = candidate.level;
    fontPanel = candidate;
    manager.target = self;
    manager.action = @selector(changeFont:);
    manager.enabled = YES;
    fontPanel.enabled = YES;
    /* selectedFont can be nil, but setSelectedFont: requires a font. Don't
     * install a manager selection we couldn't restore on an empty manager. */
    if (oldFont) [manager setSelectedFont:font isMultiple:NO];
    else [fontPanel setPanelFont:font isMultiple:NO];
    fontPanel.becomesKeyOnlyIfNeeded = NO;
    fontPanel.hidesOnDeactivate = NO;
    stage = "accessory";
    buttons = [self buttonsView];
    if (!okButton || !buttons || fontPanel.accessoryView != existing) return NO;
    fontPanel.accessoryView = buttons;
    if (fontPanel.accessoryView != buttons) return NO;
    fw_idle_font_accessory = nil;
    fw_idle_font_panel = nil;
    stage = "presentation";
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(cancel:) name:NSWindowWillCloseNotification object:fontPanel];
    if (root) {
        [center addObserver:self selector:@selector(cancel:) name:NSWindowWillCloseNotification object:parent];
        __weak FWNativeFont *weak = self;
        [parent beginSheet:fontPanel completionHandler:^(NSModalResponse response) { [weak finish:NO]; }];
    } else {
        if (key && key.level > fontPanel.level) fontPanel.level = key.level;
        [fontPanel center];
        if (!g_ever_active && !NSApp.active) [NSApp activate];
        [fontPanel makeKeyAndOrderFront:nil];
    }
    return YES;
}

/* The inherited start/checkDelivery schedule these steps on the main queue.
 * The deadline covers delivery of SHOWN, never the user's time in the panel. */
- (void)step
{
    if (!client) return;
    @try {
        if (![self validOwner] || (!shown && now_ns() >= deadline) ||
            (!fontPanel && NSApp.running && ![self present]) || (shown && ![self visible])) {
            [self finish:NO];
            return;
        }
        if (!shown && client && fontPanel && [self visible]) {
            if (![self validOwner] || now_ns() >= deadline) { [self finish:NO]; return; }
            WsdClient *c = client;
            [c sendFont:FW_FONT_SHOWN token:token value:NULL];
            if (!client) return; /* flush may synchronously close this connection */
            shownThrough = c.progressBytesWritten + c.outbuf.length;
            shown = YES;
            LOG("client %d: native font panel shown owned=%u", c.pid, (unsigned)!!root);
        }
    } @catch (NSException *exception) {
        [self finish:NO];
        return;
    }
    if (client) {
        __weak FWNativeFont *weak = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (shown ? 200 : 20) * NSEC_PER_MSEC),
                       dispatch_get_main_queue(), ^{ [weak step]; });
    }
}
@end

@implementation WsdClient (FineWineFontPicker)
- (FWNativeFont *)newFontRequest:(const struct fw_font_request *)request
{
    return [[FWNativeFont alloc] initWithFontRequest:request client:self];
}

- (void)sendFont:(uint32_t)status token:(uint64_t)token value:(const struct fw_font_value *)value
{
    struct fw_font_event event = {.token = token, .status = status};
    if (status == FW_FONT_CHOSEN) event.font = *value;
    [self send:FW_WSD_FONT_EVENT payload:&event len:sizeof(event) extra:nil];
}

- (void)handleFont:(uint32_t)type data:(const uint8_t *)bytes len:(uint32_t)length
{
    struct fw_color_key key;
    if (self.dead || !bytes || length < sizeof(key)) return;
    memcpy(&key, bytes, sizeof(key));
    FWNativeFont *old = self.nativeFont;
    if (type == FW_WSD_FONT_END) {
        if (length == sizeof(key) && old.identifier == key.token) [old end];
        return;
    }
    if (type != FW_WSD_FONT_BEGIN) return;
    if (old && old.identifier == key.token) { [old finish:NO]; return; }
    struct fw_font_request request;
    FWNativeFont *item = nil;
    if (!fw_active_color && key.token && length == sizeof(request)) {
        memcpy(&request, bytes, sizeof(request));
        item = [self newFontRequest:&request];
    }
    if (!item) {
        LOG("client %d: native font refused stage=%s", self.pid, fw_active_color ? "busy" : "request");
        [self sendFont:FW_FONT_FAILED token:key.token value:NULL];
        return;
    }
    self.nativeFont = item;
    fw_active_color = item;
    [item start];
}
@end

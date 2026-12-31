/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Extracted from FineWine's winemac patches 0012, 0018, 0026 and 0192.
 * No Wine pointers, process-local callbacks or window server protocol here. */
#import "FineWineMacHost.h"

@implementation FWMacMetalLayer
/* DXMT can reassert opaque on resize. Keep the presenter's own preference
 * separate from the transparent window override, including on reset. */
- (void)setOpaque:(BOOL)opaque
{
    @synchronized(self)
    {
        presenterTransparent = !opaque;
        [super setOpaque:opaque && !compositesAlpha];
    }
}

- (void)applyWindowAlpha:(BOOL)composite
{
    @synchronized(self)
    {
        CGColorRef color = CGColorGetConstantColor(composite ? kCGColorClear : kCGColorBlack);
        if (compositesAlpha == composite && self.backgroundColor == color) return;
        compositesAlpha = composite;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        self.backgroundColor = color;
        [super setOpaque:!composite && !presenterTransparent];
        [CATransaction commit];
    }
}
@end

BOOL FWMacWantsRoundedCorners(NSWindow *window, BOOL fullscreen, BOOL customShape)
{
    const char *setting = getenv("FINEWINE_ROUNDED_WINDOWS");
    NSRect frame = window.frame;
    NSScreen *screen = window.screen;

    if (setting && setting[0] == '0') return NO;
    if (window.styleMask & (NSWindowStyleMaskTitled | NSWindowStyleMaskFullScreen)) return NO;
    if (fullscreen || customShape || window.contentView.layer.mask) return NO;
    /* Keep 0018's exclusions for small utility windows and screen-covering
     * windows, including while their native fullscreen state is changing. */
    if (NSWidth(frame) < 280 || NSHeight(frame) < 180) return NO;
    if (screen && NSWidth(frame) >= NSWidth(screen.frame) && NSHeight(frame) >= NSHeight(screen.frame) - 40) return NO;
    return window.level <= NSFloatingWindowLevel;
}

void FWMacSetRoundedCorners(CALayer *layer, BOOL round)
{
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    layer.cornerRadius = round ? 12 : 0;
    layer.cornerCurve = kCACornerCurveContinuous;
    layer.masksToBounds = round;
    [CATransaction commit];
}

void FWMacConfigureMetal(CAMetalLayer *layer, CGFloat scale)
{
    layer.framebufferOnly = YES;
    layer.magnificationFilter = kCAFilterNearest;
    layer.contentsScale = scale;
}

void FWMacSetMetalHUD(CAMetalLayer *layer, BOOL shown)
{
    if (@available(macOS 13.0, *))
        layer.developerHUDProperties = shown ? @{ @"mode": @"default" } : @{ @"mode": @"off" };
}

/* Standard Cocoa menu commands. Targets for system actions follow the
 * responder chain. Avoid stealing game shortcuts such as Command-M. */
void FWMacAddVisibilityCommands(NSMenu *menu, NSString *hide, NSString *hideOthers, NSString *showAll)
{
    [menu addItemWithTitle:hide action:@selector(hide:) keyEquivalent:@""];
    NSMenuItem *item = [menu addItemWithTitle:hideOthers action:@selector(hideOtherApplications:) keyEquivalent:@"h"];
    item.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
    [menu addItemWithTitle:showAll action:@selector(unhideAllApplications:) keyEquivalent:@""];
    [menu addItem:NSMenuItem.separatorItem];
}

void FWMacAddWindowCommands(NSMenu *menu, NSString *minimize, NSString *zoom)
{
    [menu addItemWithTitle:minimize action:@selector(performMiniaturize:) keyEquivalent:@""];
    [menu addItemWithTitle:zoom action:@selector(performZoom:) keyEquivalent:@""];
}

void FWMacAddArrangeCommand(NSMenu *menu, NSString *bringAll)
{
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:bringAll action:@selector(arrangeInFront:) keyEquivalent:@""];
}

void FWMacAddHUDCommand(NSMenu *menu, id target, SEL action, NSString *title)
{
    NSMenuItem *item = [menu addItemWithTitle:title action:action keyEquivalent:@"h"];
    item.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagCommand;
    item.target = target;
}

/* The Space has a system-managed safe area. A window covering the desktop
 * does not: reserve the menu bar in the work area, never in the display mode.
 * Use the same policy for monitor metrics, Metal content and cursor mapping. */
#include "finewine_display.h"

FWMacFullScreenMode FWMacFullScreenModeForName(const char *name)
{
    if (name && !strcmp(name, "space")) return FWMacFullScreenSpace;
    if (name && !strcmp(name, "borderless")) return FWMacFullScreenBorderless;
    return FWMacFullScreenExclusive;
}

int FWMacDisplayInset(NSScreen *screen, FWMacFullScreenMode mode)
{
    return mode == FWMacFullScreenSpace ? finewine_camera_inset(screen) : 0;
}

NSRect FWMacDisplayFrame(NSScreen *screen, FWMacFullScreenMode mode)
{
    return mode == FWMacFullScreenSpace ? finewine_screen_frame(screen) : screen.frame;
}

NSApplicationPresentationOptions FWMacPresentationOptions(FWMacFullScreenMode mode, BOOL covering,
                                                         NSApplicationPresentationOptions current)
{
    /* AppKit owns presentation during the native full-screen animation. */
    if (current & NSApplicationPresentationFullScreen) return current;
    current &= ~(NSApplicationPresentationHideMenuBar | NSApplicationPresentationHideDock |
                 NSApplicationPresentationAutoHideMenuBar | NSApplicationPresentationAutoHideDock);
    if (!covering || mode == FWMacFullScreenSpace) return current;
    if (mode == FWMacFullScreenBorderless)
        return current | NSApplicationPresentationAutoHideMenuBar | NSApplicationPresentationAutoHideDock;
    return current | NSApplicationPresentationHideMenuBar | NSApplicationPresentationHideDock;
}

BOOL FWMacCanEnterSpace(NSWindow *window)
{
    return window.visible && !window.miniaturized && !window.parentWindow &&
           !(window.styleMask & NSWindowStyleMaskFullScreen);
}

NSWindowCollectionBehavior FWMacSpaceBehavior(NSWindowCollectionBehavior behavior, BOOL primary)
{
    behavior &= ~(NSWindowCollectionBehaviorFullScreenNone | NSWindowCollectionBehaviorFullScreenPrimary |
                  NSWindowCollectionBehaviorFullScreenAuxiliary);
    return behavior | (primary ? NSWindowCollectionBehaviorFullScreenPrimary : NSWindowCollectionBehaviorFullScreenAuxiliary);
}

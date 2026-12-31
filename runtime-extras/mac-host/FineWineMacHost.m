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

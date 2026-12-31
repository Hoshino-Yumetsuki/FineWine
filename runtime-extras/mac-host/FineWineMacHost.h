/* SPDX-License-Identifier: LGPL-2.1-or-later
 * AppKit/Metal policy shared by winemac.drv (MRC) and the FEX presenter
 * (ARC). The adapters own HWNDs, IPC identities and rendering callbacks. */
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>

@interface FWMacMetalLayer : CAMetalLayer
{
    BOOL compositesAlpha, presenterTransparent;
}
- (void)applyWindowAlpha:(BOOL)composite;
@end

BOOL FWMacWantsRoundedCorners(NSWindow *window, BOOL fullscreen, BOOL customShape);
void FWMacSetRoundedCorners(CALayer *layer, BOOL round);
void FWMacConfigureMetal(CAMetalLayer *layer, CGFloat scale);
void FWMacSetMetalHUD(CAMetalLayer *layer, BOOL shown);

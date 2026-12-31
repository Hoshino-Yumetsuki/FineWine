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

/* Standard Cocoa menu commands. Wine provides localized resources in its
 * own process, while the detached host reads the same strings from its bundle. */
void FWMacAddVisibilityCommands(NSMenu *menu, NSString *hide, NSString *hideOthers, NSString *showAll);
void FWMacAddWindowCommands(NSMenu *menu, NSString *minimize, NSString *zoom);
void FWMacAddArrangeCommand(NSMenu *menu, NSString *bringAll);
void FWMacAddHUDCommand(NSMenu *menu, id target, SEL action, NSString *title);

/* Use the same mode order as the old macdrv_finewine_fullscreen_mode ABI. */
typedef NS_ENUM(NSInteger, FWMacFullScreenMode) {
    FWMacFullScreenExclusive,
    FWMacFullScreenBorderless,
    FWMacFullScreenSpace,
};
FWMacFullScreenMode FWMacFullScreenModeForName(const char *name);
NSRect FWMacDisplayFrame(NSScreen *screen, FWMacFullScreenMode mode);
int FWMacDisplayInset(NSScreen *screen, FWMacFullScreenMode mode);
NSApplicationPresentationOptions FWMacPresentationOptions(FWMacFullScreenMode mode, BOOL covering,
                                                         NSApplicationPresentationOptions current);
BOOL FWMacCanEnterSpace(NSWindow *window);
NSWindowCollectionBehavior FWMacSpaceBehavior(NSWindowCollectionBehavior behavior, BOOL primary);

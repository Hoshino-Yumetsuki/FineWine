/* Adds a second, virtual display for a few seconds and changes its colour profile, then takes
 * both away. The real displays and their profiles are not touched; macOS
 * keeps a file for the virtual one in /Library/ColorSync/Profiles/Displays. For watching a running
 * program notice the changes: see tests/runtime/dxgi-output-gamut.c ("watch"). Not run by
 * scripts/test-finewine-runtime.sh, because the desktop briefly has another screen.
 *
 *   clang -fobjc-arc -framework Cocoa -framework ColorSync -o display-profile-change \
 *     tests/runtime/display-profile-change.m
 *
 * CGVirtualDisplay is private to CoreGraphics; the parts used are declared here. */
#import <Cocoa/Cocoa.h>
#import <ColorSync/ColorSync.h>

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned)width height:(unsigned)height refreshRate:(double)rate;
@end
@interface CGVirtualDisplaySettings : NSObject
@property(retain) NSArray *modes;
@property unsigned hiDPI;
@end
@interface CGVirtualDisplayDescriptor : NSObject
@property(retain) NSString *name;
@property unsigned maxPixelsWide, maxPixelsHigh, vendorID, productID, serialNum;
@property CGSize sizeInMillimeters;
@property(retain) dispatch_queue_t queue;
@property CGPoint redPrimary, greenPrimary, bluePrimary, whitePoint;
@end
@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property(readonly) unsigned displayID;
@end

static double start;

static void step(const char *what) {
  printf("%7.3f %s\n", CFAbsoluteTimeGetCurrent() - start, what);
  fflush(stdout);
}

static void pause_for(double seconds) {
  CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds, false);
}

static bool set_profile(CFUUIDRef display, CFTypeRef url) {
  NSDictionary *profiles = @{
    (__bridge id)kColorSyncDeviceDefaultProfileID : (__bridge id)url,
    (__bridge id)kColorSyncProfileUserScope : (__bridge id)kCFPreferencesCurrentUser,
  };
  return ColorSyncDeviceSetCustomProfiles(kColorSyncDisplayDeviceClass, display, (__bridge CFDictionaryRef)profiles);
}

int main(void) {
  @autoreleasepool {
    start = CFAbsoluteTimeGetCurrent();
    CGVirtualDisplayDescriptor *descriptor = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
    descriptor.name = @"FineWine test display";
    descriptor.maxPixelsWide = 1280;
    descriptor.maxPixelsHigh = 720;
    descriptor.sizeInMillimeters = CGSizeMake(300, 170);
    descriptor.vendorID = 0xf1e0;
    descriptor.productID = 0x0024;
    descriptor.serialNum = 1;
    descriptor.queue = dispatch_get_main_queue();
    descriptor.redPrimary = CGPointMake(0.64, 0.33);
    descriptor.greenPrimary = CGPointMake(0.30, 0.60);
    descriptor.bluePrimary = CGPointMake(0.15, 0.06);
    descriptor.whitePoint = CGPointMake(0.3127, 0.3290);
    CGVirtualDisplay *display = [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:descriptor];
    CGVirtualDisplaySettings *settings = [NSClassFromString(@"CGVirtualDisplaySettings") new];
    settings.modes = @[ [[NSClassFromString(@"CGVirtualDisplayMode") alloc] initWithWidth:1280 height:720 refreshRate:60] ];
    if (!display || ![display applySettings:settings]) {
      step("no virtual display");
      return 1;
    }
    step("display added");
    pause_for(4);

    CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(display.displayID);
    if (!uuid) {
      step("the virtual display has no UUID");
      return 1;
    }
    NSURL *p3 = [NSURL fileURLWithPath:@"/System/Library/ColorSync/Profiles/Display P3.icc"];
    step(set_profile(uuid, (__bridge CFTypeRef)p3) ? "profile set to Display P3" : "setting the profile failed");
    pause_for(3);
    step(set_profile(uuid, kCFNull) ? "profile set back" : "setting the profile back failed");
    pause_for(3);

    display = nil;
    step("display removed");
    pause_for(2);
    CFRelease(uuid);
  }
  return 0;
}

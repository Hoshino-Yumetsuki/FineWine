/* Adds a HiDPI virtual display of 1280x720 points (2560x1440 pixels) for the number of seconds
 * given (6 by default), then takes it away. For watching Wine programs that are already running
 * meet a new display: see tests/runtime/late-display.c. Not run by
 * scripts/test-finewine-runtime.sh, because the desktop briefly has another screen.
 *
 *   clang -fobjc-arc -framework Cocoa -o late-display tests/runtime/late-display.m
 *
 * CGVirtualDisplay is private to CoreGraphics; the parts used are declared here. */
#import <Cocoa/Cocoa.h>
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
@end
@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property(readonly) unsigned displayID;
@end
int main(int argc, char **argv) {
  @autoreleasepool {
    CGVirtualDisplayDescriptor *d = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
    d.name = @"FineWine test display"; d.maxPixelsWide = 2560; d.maxPixelsHigh = 1440;
    d.sizeInMillimeters = CGSizeMake(300, 170); d.vendorID = 0xf1e0; d.productID = 0x0025; d.serialNum = 1;
    d.queue = dispatch_get_main_queue();
    CGVirtualDisplay *display = [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:d];
    CGVirtualDisplaySettings *s = [NSClassFromString(@"CGVirtualDisplaySettings") new];
    s.hiDPI = 1;
    s.modes = @[ [[NSClassFromString(@"CGVirtualDisplayMode") alloc] initWithWidth:1280 height:720 refreshRate:60] ];
    if (!display || ![display applySettings:s]) { puts("no virtual display"); return 1; }
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1, false);
    CGDisplayModeRef m = CGDisplayCopyDisplayMode(display.displayID);
    printf("virtual display: %zux%zu points, %zux%zu pixels\n", CGDisplayModeGetWidth(m), CGDisplayModeGetHeight(m),
           CGDisplayModeGetPixelWidth(m), CGDisplayModeGetPixelHeight(m));
    fflush(stdout);
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, argc > 1 ? atof(argv[1]) : 6, false);
    display = nil;
  }
  return 0;
}

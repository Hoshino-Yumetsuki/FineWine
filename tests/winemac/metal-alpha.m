/* Use the driver's layer, not an imitation. Present the same pixels in each
 * mode. The window is clear so only the layer can make the corners opaque. */
#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>
#include <notify.h>

#define TRACE(...) ((void)0)
typedef uint32_t CAContextID;
/* Remote HWND lookup is exercised by the two-process DXMT test. */
static __attribute__((unused)) bool macdrv_remote_metal_alpha(void *hwnd) { abort(); }
#import "FineWineMacHost.h"
#include "layer.inc"

@interface WineWindow : NSWindow
@property BOOL sourceAlpha, compositesAlpha, usePerPixelAlpha;
@end
@implementation WineWindow
#include "window.inc"
@end

@interface WineMetalView : NSObject
@property (assign) WineWindow *window;
@property (assign) WineMetalLayer *layer;
@end
@implementation WineMetalView
#include "view.inc"
@end

static void present(WineMetalLayer *layer, id<MTLCommandQueue> queue)
{
    enum { width = 128 };
    uint32_t pixels[width * width];
    for (int y = 0; y < width; ++y)
        for (int x = 0; x < width; ++x)
            pixels[y * width + x] = (y < 24 || y >= 104) && (x < 24 || x >= 104) ? 0 :
                                    x < 32 ? 0x80000080 : 0xff0080ff;
    id<MTLBuffer> buffer = [layer.device newBufferWithBytes:pixels length:sizeof(pixels) options:MTLResourceStorageModeShared];
    id<CAMetalDrawable> drawable = layer.nextDrawable;
    assert(buffer && drawable);
    id<MTLCommandBuffer> cmd = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
    [blit copyFromBuffer:buffer sourceOffset:0 sourceBytesPerRow:width * 4 sourceBytesPerImage:sizeof(pixels)
              sourceSize:MTLSizeMake(width, width, 1) toTexture:drawable.texture destinationSlice:0
        destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit endEncoding];
    [cmd presentDrawable:drawable];
    [cmd commit];
    [cmd waitUntilCompleted];
    assert(!cmd.error);
    [buffer release];
    [CATransaction flush];
}

/* Read this process's test window only. Never fall back to a desktop image. */
static BOOL check_pixels(NSWindow *window, BOOL blend)
{
    typedef CGImageRef (*capture_fn)(CGRect, CFArrayRef, CGWindowImageOption);
    capture_fn capture = (capture_fn)dlsym(RTLD_DEFAULT, "CGWindowListCreateImageFromArray");
    if (!capture || window.windowNumber <= 0) return NO;
    const void *wid = (const void *)(uintptr_t)(CGWindowID)window.windowNumber;
    CFArrayRef windows = CFArrayCreate(NULL, &wid, 1, NULL);
    int samples[6] = {0};
    BOOL ok = NO;
    for (int i = 0; !ok && i < 40; i++) @autoreleasepool
    {
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.025]];
        CGImageRef image = capture(CGRectNull, windows, kCGWindowImageBoundsIgnoreFraming);
        if (!image) continue;
        NSBitmapImageRep *rep = [[[NSBitmapImageRep alloc] initWithCGImage:image] autorelease];
        CGImageRelease(image);
        NSInteger w = rep.pixelsWide, h = rep.pixelsHigh;
        NSColor *center = [[rep colorAtX:w / 2 y:h / 2] colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
        samples[4] = lround([rep colorAtX:w / 8 y:h / 2].alphaComponent * 255);
        samples[5] = lround(center.alphaComponent * 255);
        ok = samples[5] == 255 && center.blueComponent > 0.8 && abs(samples[4] - (blend ? 128 : 255)) <= 2;
        for (int j = 0; j < 4; ++j)
        {
            samples[j] = lround([rep colorAtX:(j & 1) ? 7 * w / 8 : w / 8
                                            y:(j & 2) ? 7 * h / 8 : h / 8].alphaComponent * 255);
            if (samples[j] != (blend ? 0 : 255)) ok = NO;
        }
    }
    CFRelease(windows);
    printf("blend %d: corner alpha %d %d %d %d, side %d, center %d\n", blend,
           samples[0], samples[1], samples[2], samples[3], samples[4], samples[5]);
    return ok;
}

int main(void)
{
    @autoreleasepool
    {
        [NSApplication sharedApplication];
        WineWindow *window = [[WineWindow alloc] initWithContentRect:NSMakeRect(80, 80, 128, 128)
            styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        window.opaque = NO;
        window.ignoresMouseEvents = YES;
        window.hasShadow = NO;
        window.backgroundColor = NSColor.clearColor;
        window.contentView.wantsLayer = YES;
        WineMetalLayer *layer = [WineMetalLayer layer];
        WineMetalView *view = [[[WineMetalView alloc] init] autorelease];
        view.window = window;
        view.layer = layer;
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> queue = [device newCommandQueue];
        layer.device = device;
        layer.framebufferOnly = NO;
        layer.frame = window.contentView.bounds;
        layer.drawableSize = CGSizeMake(128, 128);
        [window.contentView.layer addSublayer:layer];
        [window orderFrontRegardless];
        /* Ordinary, constant-only ULW, AC_SRC_ALPHA, reset, DWM, both, ULW, reset. */
        const int modes[] = {0, 1, 3, 0, 4, 7, 3, 0};
        for (int i = 0; i < sizeof(modes) / sizeof(*modes); ++i) @autoreleasepool
        {
            BOOL blend = (modes[i] & 6) != 0;
            window.usePerPixelAlpha = !!(modes[i] & 1);
            window.sourceAlpha = !!(modes[i] & 2);
            window.compositesAlpha = !!(modes[i] & 4);
            [view updateCompositesAlpha];
            layer.opaque = YES; /* DXMT reasserts this when rebuilding its pipeline. */
            present(layer, queue);
            if (!check_pixels(window, blend)) return 1;
            assert(layer.opaque == !blend && CGColorGetAlpha(layer.backgroundColor) == !blend);
        }
        window.sourceAlpha = YES;
        [view updateCompositesAlpha];
        layer.opaque = NO; /* A presenter can request non-opaque independently. */
        window.sourceAlpha = NO;
        [view updateCompositesAlpha];
        assert(!layer.opaque);
        [window orderOut:nil];
        [window release];
        [queue release];
        [device release];
    }
    puts("Metal alpha checks passed");
    return 0;
}

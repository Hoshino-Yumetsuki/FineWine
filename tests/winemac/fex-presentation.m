/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Exercise WSD's actual first Metal drawable, not just the Wine DC. The
 * capture is limited to a single window created by this test process. */
#include <dlfcn.h>
#define main wsd_entry_point
#import "wsd.m"
#undef main

@interface TestClient : WsdClient
@end
@implementation TestClient
- (void)send:(uint32_t)type payload:(const void *)p len:(uint32_t)n extra:(NSData *)extra {}
@end

static void pump(NSTimeInterval seconds)
{
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (until.timeIntervalSinceNow > 0) {
        NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until
                               inMode:NSDefaultRunLoopMode dequeue:YES];
        if (event) [NSApp sendEvent:event];
        [NSApp updateWindows];
    }
}

static int sample(WsdWindow *w, WsdBuffer *b, BOOL keyed)
{
    typedef CGImageRef (*capture_fn)(CGRect, CFArrayRef, CGWindowImageOption);
    capture_fn capture = (capture_fn)dlsym(RTLD_DEFAULT, "CGWindowListCreateImageFromArray");
    if (!capture || w.window.windowNumber <= 0) return 1;
    const void *wid = (const void *)(uintptr_t)(CGWindowID)w.window.windowNumber;
    CFArrayRef ids = CFArrayCreate(NULL, &wid, 1, NULL);
    CGImageRef image = capture(CGRectNull, ids, kCGWindowImageBoundsIgnoreFraming | kCGWindowImageBestResolution);
    CFRelease(ids);
    if (!image) return 1;
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:image];
    CGImageRelease(image);
    int width = (int)rep.pixelsWide, height = (int)rep.pixelsHigh;
    int edge = 0, grid = 0;
    if (width != b.width || height != b.height) {
        fprintf(stderr, "Unexpected backing: %dx%d vs %ux%u\n", width, height, b.width, b.height);
        return 1;
    }
    for (int y = 0; y < height; ++y) @autoreleasepool {
        for (int x = 0; x < width; ++x) {
            BOOL border = !y || !x || x + 1 == width || y + 1 == height;
            if (!border && (x < 24 || x >= 72 || y < 24 || y >= 72)) continue;
            NSColor *c = [[rep colorAtX:x y:y] colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
            if (border) {
                if (keyed ? c.alphaComponent > 0.005 : c.alphaComponent < 0.995 ||
                    MAX(c.redComponent, MAX(c.greenComponent, c.blueComponent)) > 0.01)
                    ++edge;
            } else if ((x ^ y) & 1 ? c.greenComponent < 0.95 : c.greenComponent > 0.05) ++grid;
        }
    }
    printf("%s: %dx%d scale=%.2f edge-errors=%d checker-errors=%d presented=%u\n",
           keyed ? "keyed" : "opaque", width, height, w.layer.contentsScale, edge, grid, w.nPresented);
    return edge || grid || !w.nPresented;
}

static int check(TestClient *client, BOOL keyed)
{
    const unsigned width = 320, height = 160;
    uint32_t style = WSD_STYLE_BORDERLESS | WSD_STYLE_NOACTIVATE;
    if (keyed) style |= FW_WSD_LAYERED | FW_WSD_COLOR_KEY | FW_WSD_ALPHA_MASK;
    struct wsd_window_create create = {1, width, height, style};
    [client createWindow:&create title:@"FineWine rendering test"];
    WsdWindow *w = client.windows[@1];
    w.window.ignoresMouseEvents = YES;
    [w orderInFront:NO];
    [w sendResize];
    pump(0.1);
    WsdBuffer *b = [WsdBuffer new];
    b.width = width; b.height = height; b.stride = width * 4; b.bufferId = 1;
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                   width:width height:height mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    b.texture = [g_dev newTextureWithDescriptor:desc];
    /* Black and white remain invariant under display-profile conversion.
     * The outermost pixel must be black (or clear), never a light fringe. */
    uint32_t *pixels = calloc(height, b.stride);
    for (int y = 0; y < height; ++y)
        for (int x = 0; x < width; ++x)
            pixels[y * width + x] = !x || !y || x + 1 == width || y + 1 == height ? (keyed ? 0 : 0xff000000) :
                                    (x ^ y) & 1 ? 0xffffffff : 0xff000000;
    [b.texture replaceRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0 withBytes:pixels bytesPerRow:b.stride];
    free(pixels);
    struct wsd_present present = { .window_id = 1, .buffer_id = 1, .serial = 1, .client_time_ns = now_ns() };
    [w enqueue:b present:&present];
    for (int i = 0; i < 50 && !w.nPresented; ++i) pump(0.02);
    int result = sample(w, b, keyed);
    if (!keyed) {
        NSScreen *screen = w.window.screen;
        NSRect original = w.window.frame;
        [w setFullscreenMode:YES];
        pump(0.1);
        if (!NSEqualRects(w.window.frame, screen.frame) ||
            !NSEqualSizes(w.view.bounds.size, finewine_screen_frame(screen).size) || w.window.hasShadow ||
            w.view.frame.origin.y || w.view.frame.origin.x) {
            NSLog(@"fullscreen %@ client %@ screen %@", NSStringFromRect(w.window.frame),
                  NSStringFromRect(w.view.frame), NSStringFromRect(screen.frame));
            ++result;
        }
        [w setFullscreenMode:NO];
        if (!NSEqualRects(w.window.frame, original) || !NSEqualSizes(w.view.frame.size, original.size)) ++result;
    }
    [w destroy];
    [client.windows removeAllObjects];
    return result;
}

int main(void)
{
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];
        g_clients = [NSMutableSet set];
        g_dev = MTLCreateSystemDefaultDevice();
        g_queue = [g_dev newCommandQueue];
        NSError *error = nil;
        id<MTLLibrary> lib = [g_dev newLibraryWithSource:kShader options:nil error:&error];
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:@"vmain"];
        pd.fragmentFunction = [lib newFunctionWithName:@"fmain"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        g_pipe = lib ? [g_dev newRenderPipelineStateWithDescriptor:pd error:&error] : nil;
        if (!g_pipe) { NSLog(@"%@", error); return 1; }
        TestClient *client = [TestClient new];
        client.windows = [NSMutableDictionary dictionary];
        [g_clients addObject:client];
        int errors = check(client, NO);
        return errors + check(client, YES);
    }
}

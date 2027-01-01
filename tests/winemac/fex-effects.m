/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Exercise live WSD MetalFX output and HUD off/on/off transitions. Capture
 * only this process's nonactivating, input-transparent window. */
#include "fex-test-window.h"
#define CHECK(x) do { if (!(x)) { fprintf(stderr,"effects: line %d: %s\n", __LINE__, #x); return 1; } } while (0)

static uint64_t fx_state(int applied)
{
    uint64_t state;
    return notify_get_state(applied, &state) == NOTIFY_STATUS_OK ? state : UINT64_MAX;
}

static BOOL post_fx(NSString *command, uint64_t state)
{
    int token;
    if (notify_register_check(command.UTF8String, &token) != NOTIFY_STATUS_OK) return NO;
    BOOL ok = notify_set_state(token, state) == NOTIFY_STATUS_OK && notify_post(command.UTF8String) == NOTIFY_STATUS_OK;
    notify_cancel(token);
    return ok;
}

static BOOL switch_fx(NSString *command, int applied, uint64_t state)
{
    if (!post_fx(command, state)) return NO;
    uint64_t deadline = now_ns() + 2 * NSEC_PER_SEC;
    while (fx_state(applied) != state && now_ns() < deadline) pump(.01);
    return fx_state(applied) == state && g_metal_fx == (state == 1);
}

static int nonwhite(NSWindow *window)
{
    typedef CGImageRef (*capture_fn)(CGRect, CFArrayRef, CGWindowImageOption);
    capture_fn capture = (capture_fn)dlsym(RTLD_DEFAULT, "CGWindowListCreateImageFromArray");
    if (!capture || window.windowNumber <= 0) return -1;
    const void *wid = (const void *)(uintptr_t)(CGWindowID)window.windowNumber;
    CFArrayRef ids = CFArrayCreate(NULL, &wid, 1, NULL);
    CGImageRef image = capture(CGRectNull, ids, kCGWindowImageBoundsIgnoreFraming | kCGWindowImageBestResolution);
    CFRelease(ids);
    if (!image) return -1;
    const char *path = getenv("FINEWINE_TEST_HUD_IMAGE");
    if (path && g_metal_hud) {
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:image];
        [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}]
            writeToFile:[NSString stringWithUTF8String:path] options:NSDataWritingWithoutOverwriting error:nil];
    }
    size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
    NSMutableData *pixels = [NSMutableData dataWithLength:w * h * 4];
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(pixels.mutableBytes, w, h, 8, w * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!ctx) { CGImageRelease(image); return -1; }
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), image);
    CGContextRelease(ctx);
    CGImageRelease(image);
    const unsigned char *p = pixels.bytes;
    int changed = 0;
    for (size_t i = 0; i < w * h; i++) if (p[4*i+1] < 235) ++changed;
    return changed;
}

static WsdBuffer *white(unsigned width, unsigned height, int format)
{
    WsdBuffer *b = [WsdBuffer new];
    b.width = width; b.height = height; b.stride = (width * 4 + 255) & ~255u; b.bufferId = 1;
    id<MTLBuffer> data = [g_dev newBufferWithLength:(NSUInteger)b.stride * height options:MTLResourceStorageModeShared];
    if (!data) return nil;
    memset(data.contents, 0xff, data.length);
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModeShared;
    b.texture = [data newTextureWithDescriptor:td offset:0 bytesPerRow:b.stride];
    return b;
}

static BOOL present(WsdWindow *plane, WsdBuffer *b, double seconds)
{
    static uint64_t serial;
    unsigned before = plane.nPresented;
    uint64_t end = now_ns() + seconds * NSEC_PER_SEC;
    do @autoreleasepool {
        struct wsd_present p = { .window_id = 1, .buffer_id = 1, .serial = ++serial, .client_time_ns = now_ns() };
        [plane enqueue:b present:&p];
        pump(0.017);
    } while (now_ns() < end);
    return plane.nPresented > before;
}

int main(void)
{
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        WsdAppDelegate *delegate = [WsdAppDelegate new];
        NSApp.delegate = delegate;
        [NSApp finishLaunching];
        g_clients = [NSMutableSet set];
        g_dev = MTLCreateSystemDefaultDevice();
        g_queue = [g_dev newCommandQueue];
        CHECK([MTLFXSpatialScalerDescriptor supportsDevice:g_dev]);
        NSError *error = nil;
        CHECK(create_pipelines(&error));
        NSString *old = NSUUID.UUID.UUIDString.lowercaseString, *launch = NSUUID.UUID.UUIDString.lowercaseString;
        NSString *oldCommand = [@"finewine.metalfx.fex." stringByAppendingString:old];
        NSString *command = [@"finewine.metalfx.fex." stringByAppendingString:launch];
        int oldApplied, applied;
        CHECK(!setenv("FINEWINE_METALFX_AUTO", "1", 1));
        NSString *upper = [@"A" stringByAppendingString:[old substringFromIndex:1]];
        for (NSString *invalid in @[upper, [old stringByAppendingString:@" "],
                                    @"00000000-0000-0000-0000-000000000000", @"12345678-1234-4234-1234-123456789abc"]) {
            CHECK(!setenv("FINEWINE_FEX_LAUNCH_ID", invalid.UTF8String, 1));
            fw_start_live_metal_fx();
            CHECK(g_metal_fx && g_fx_command == NOTIFY_TOKEN_INVALID && g_fx_applied == NOTIFY_TOKEN_INVALID);
        }
        CHECK(!setenv("FINEWINE_FEX_LAUNCH_ID", old.UTF8String, 1));
        fw_start_live_metal_fx();
        CHECK(notify_register_check([oldCommand stringByAppendingString:@".applied"].UTF8String, &oldApplied) == NOTIFY_STATUS_OK);
        CHECK(fx_state(oldApplied) == 1 && switch_fx(oldCommand, oldApplied, 2));

        /* Keep the old reader alive across a restart, with an old command in flight. */
        CHECK(post_fx(oldCommand, 1));
        CHECK(!setenv("FINEWINE_FEX_LAUNCH_ID", launch.UTF8String, 1));
        CHECK(!setenv("FINEWINE_METALFX_AUTO", "0", 1));
        fw_start_live_metal_fx();
        CHECK(notify_register_check([command stringByAppendingString:@".applied"].UTF8String, &applied) == NOTIFY_STATUS_OK);
        CHECK(fx_state(oldApplied) == 0 && fx_state(applied) == 2);
        CHECK(post_fx(oldCommand, 1));
        g_display = display_info();
        TestClient *client = [TestClient new];
        client.windows = [NSMutableDictionary dictionary];
        [g_clients addObject:client];
        const unsigned width = 1280, height = 720;
        struct wsd_window_create create = {1, width, height, WSD_STYLE_BORDERLESS | WSD_STYLE_NOACTIVATE};
        [client createWindow:&create title:@"FineWine Metal effects test"];
        WsdWindow *root = client.windows[@1];
        root.window.ignoresMouseEvents = YES;
        [root orderInFront:NO];
        [root sendResize];
        pump(.15);
        WsdWindow *plane = [root overlayAt:NSMakeRect(0, 0, width, height)];
        CHECK(!g_metal_fx && fx_state(applied) == 2 && fx_state(oldApplied) == 0);
        CHECK(switch_fx(command, applied, 1));
        WsdBuffer *native = white(width, height, MTLPixelFormatBGRA8Unorm);
        CHECK(native.texture && present(plane, native, .4) && !plane.spatial);
        WsdBuffer *small = nil;
        for (NSNumber *format in @[@(MTLPixelFormatBGRA8Unorm), @(MTLPixelFormatRGBA8Unorm), @(MTLPixelFormatRGB10A2Unorm)]) {
            small = white(width*3/4, height*3/4, format.intValue);
            CHECK(small.texture && present(plane, small, .35));
            printf("format=%d spatial=%d drawable=%.0fx%.0f\n",format.intValue,!!plane.spatial,
                   plane.layer.drawableSize.width, plane.layer.drawableSize.height);
            CHECK(plane.spatial && plane.scaled.width == width && plane.scaled.height == height);
            CHECK(nonwhite(root.window) == 0);
            id previous = plane.spatial;
            CHECK(present(plane, small, .2) && previous == plane.spatial);
        }
        CHECK(switch_fx(command, applied, 2));
        CHECK(present(plane, small, .2) && !plane.spatial && !plane.scaled && plane.layer.drawableSize.width == small.width);
        CHECK(switch_fx(command, applied, 1));
        CHECK(present(plane, small, .2) && plane.spatial && plane.scaled.width == width);
        CHECK(post_fx(command, 0) && post_fx(oldCommand, 2));
        WsdWindow *child = [root newPlaneForChild:2 client:client];
        [child placePlane:NSMakeRect(0, 0, width, height)];
        CHECK([child drawableForSource:small.texture].width == small.width && !child.spatial && !child.scaled);
        [root removePlane:child];
        plane.sourceAlpha = YES;
        CHECK(present(plane, small, .2) && !plane.spatial && !plane.scaled);
        plane.sourceAlpha = NO;
        CHECK(g_metal_fx && fx_state(applied) == 1 && fx_state(oldApplied) == 0);
        CHECK(switch_fx(command, applied, 2));
        CHECK(present(plane, small, .2) && !plane.spatial && plane.layer.drawableSize.width == small.width);
        CHECK(present(plane, native, .3));
        int before = nonwhite(root.window);
        NSMenuItem *item = [NSMenuItem new];
        [delegate toggleMetalHUD:item];
        CHECK(item.state == NSControlStateValueOn && [root.layer.developerHUDProperties[@"mode"] isEqual:@"off"]);
        CHECK([plane.layer.developerHUDProperties[@"mode"] isEqual:@"default"] && present(plane, native, 1.6));
        int hud = nonwhite(root.window);
        [delegate toggleMetalHUD:item];
        CHECK(!g_metal_hud && item.state == NSControlStateValueOff && present(plane, native, .6));
        int after = nonwhite(root.window);
        printf("Metal HUD off/on/off non-white pixels: %d/%d/%d\n", before,hud,after);
        [root destroy];
        fw_stop_live_metal_fx();
        CHECK(fx_state(applied) == 0 && fx_state(oldApplied) == 0);
        notify_cancel(applied);
        notify_cancel(oldApplied);
        CHECK(!before && !after && hud > 300);
        return 0;
    }
}

/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Drive real WSD render passes into an offscreen Metal target. Control when
 * the drawable reports presentation, separately from GPU completion. */
#include <dlfcn.h>
#define main wsd_entry_point
#import "wsd.m"
#undef main
#define CHECK(x) do { if (!(x)) { fprintf(stderr, "redisplay:%d: %s\n", __LINE__, #x); exit(1); } } while (0)
#define REQUEST(c,t,m) [c handle:t data:(const uint8_t *)&(m) len:sizeof(m)]

static void callbacks(void)
{
    __block BOOL done = NO;
    dispatch_async(dispatch_get_main_queue(), ^{ done = YES; CFRunLoopStop(CFRunLoopGetMain()); });
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1, false);
    CHECK(done);
}

@interface Producer : WsdClient
@property unsigned releases, reports, shown, resizes;
@end
@implementation Producer
- (void)send:(uint32_t)t payload:(const void *)p len:(uint32_t)n extra:(NSData *)extra
{
    if (t == WSD_EV_RELEASE) {
        const struct wsd_ev_release *r = p;
        CHECK(n == sizeof(*r) && r->shown && r->serial == ++_releases && r->buffer_id == 1);
    } else if (t == WSD_EV_PRESENTED) {
        const struct wsd_ev_presented *r = p;
        CHECK(n == sizeof(*r) && r->serial == ++_reports && r->buffer_id == 1);
        if (r->presented_ns) ++_shown;
    } else if (t == WSD_EV_RESIZE) {
        const struct wsd_ev_resize *r = p;
        CHECK(n == sizeof(*r) && r->width_px == 160 && r->height_px == 120);
        ++_resizes;
    } else CHECK(0);
}
@end

@interface Display : NSObject
@property(getter=isVisible) BOOL visible;
@property NSWindowOcclusionState occlusionState;
@property CGRect frame, bounds;
@property CGFloat contentsScale, backingScaleFactor, alphaValue;
@property BOOL hasShadow, opaque;
@property(strong) NSColor *backgroundColor;
@property CGSize drawableSize;
@property(strong) id<MTLTexture> texture;
@property(strong) id<MTLCommandQueue> queue;
@property(strong) id<MTLCommandBuffer> command;
@property unsigned attempts, commits;
@property CFTimeInterval presentedTime;
@property(copy) MTLDrawablePresentedHandler report;
@end
@implementation Display
- (NSScreen *)screen { return nil; }
- (NSWindowStyleMask)styleMask { return NSWindowStyleMaskTitled; }
- (NSView *)contentView { return (id)self; }
- (NSUInteger)maximumDrawableCount { return 3; }
- (id<CAMetalDrawable>)nextDrawable { ++_attempts; return _texture ? (id)self : nil; }
- (id<MTLCommandBuffer>)commandBuffer { self.command = [_queue commandBuffer]; return (id)self; }
- (id<MTLRenderCommandEncoder>)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)rp
{
    return [_command renderCommandEncoderWithDescriptor:rp];
}
- (void)presentDrawable:(id<MTLDrawable>)d { CHECK(d == (id)self); }
- (void)addCompletedHandler:(MTLCommandBufferHandler)b { [_command addCompletedHandler:b]; }
- (void)addPresentedHandler:(MTLDrawablePresentedHandler)b { CHECK(!_report); self.report = b; }
- (void)commit
{
    ++_commits;
    [_command commit];
    [_command waitUntilCompleted];
    CHECK(_command.status == MTLCommandBufferStatusCompleted);
    self.command = nil;
}
- (void)finish:(CFTimeInterval)time
{
    CHECK(_report);
    _presentedTime = time;
    _report((id)self);
    self.report = nil;
    callbacks();
}
- (uint32_t)pixel
{
    uint32_t value;
    [_texture getBytes:&value bytesPerRow:4 fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0];
    return value;
}
@end

static id<MTLTexture> image(unsigned width, MTLTextureUsage usage)
{
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                        width:width height:64 mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = usage;
    id<MTLTexture> texture = [g_dev newTextureWithDescriptor:td];
    CHECK(texture);
    return texture;
}

static void submit(Producer *c, uint32_t pixel)
{
    [c.buffers[@1].texture replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&pixel bytesPerRow:4];
    struct wsd_present p = {1, 1, c.releases + 1, now_ns()};
    REQUEST(c, WSD_PRESENT, p);
}

#ifndef FW_REDISPLAY_FIXTURE_ONLY
int main(void)
{
    @autoreleasepool {
        g_dev = MTLCreateSystemDefaultDevice();
        NSError *error = nil;
        if (!create_pipelines(&error)) { NSLog(@"%@", error); return 1; }
        Display *d = [Display new];
        d.queue = [g_dev newCommandQueue];
        g_queue = (id)d;
        d.alphaValue = d.backingScaleFactor = 1;
        Producer *c = [Producer new];
        c.fd = -1;
        g_clients = [NSMutableSet setWithObject:c];
        WsdBuffer *b = [WsdBuffer new];
        b.bufferId = 1; b.width = b.height = 64; b.texture = image(64, MTLTextureUsageShaderRead);
        c.buffers = [@{@1:b} mutableCopy];
        WsdWindow *w = [WsdWindow new];
        w.client = c; w.windowId = 1; w.window = (id)d; w.layer = (id)d; w.view = (id)d;
        c.windows = [@{@1:w} mutableCopy];

        submit(c, 0xff112233);
        [w tick:nil]; d.visible = YES; [w tick:nil];
        CHECK(!d.attempts && w.pendingBuffer && !c.releases);
        d.occlusionState = NSWindowOcclusionStateVisible;
        [w tick:nil]; /* no drawable */
        d.texture = image(32, MTLTextureUsageRenderTarget);
        [w tick:nil]; /* wrong size */
        CHECK(d.attempts == 2 && !d.commits && w.pendingBuffer && !c.releases);
        d.texture = image(64, MTLTextureUsageRenderTarget);
        [w tick:nil]; [d finish:0];
        CHECK(c.releases == 1 && c.reports == 1 && !w.nPresented && w.nZero == 1);
        uint32_t black = 0xff000000;
        [b.texture replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&black bytesPerRow:4];
        d.occlusionState = 0; d.bounds = CGRectMake(0, 0, 160, 120);
        [w sendResize]; [w tick:nil];
        CHECK(c.resizes == 1 && d.attempts == 3);
        d.occlusionState = NSWindowOcclusionStateVisible;
        d.texture = image(64, MTLTextureUsageRenderTarget);
        [w tick:nil]; [d finish:1];
        CHECK(d.pixel == 0xff112233 && w.nPresented == 1 && c.releases == 1 && c.reports == 1);

        /* The sole visible frame was a retry. It must start the input stall
         * clock without an extra producer event or a physical mouse grab. */
        CHECK(!NSApp && w.shownNs);
        w.relative = YES;
        [w checkStalled:w.shownNs + STALL_NS];
        CHECK(w.stalled);
        w.relative = NO;

        /* A newer success cancels an already scheduled retry. */
        submit(c, 0xffabcdef); [w tick:nil]; [d finish:0];
        submit(c, 0xff445566); [w tick:nil]; [d finish:2];
        [w tick:nil];
        CHECK(!w.stalled);
        CHECK(!d.report && d.pixel == 0xff445566 && c.releases == 3 && c.reports == 3);

        /* Same buffer, but the first drawable reports failure only after
         * the producer has reused it and WSD has encoded the next frame. */
        submit(c, 0xff123456); [w tick:nil]; callbacks();
        CHECK(c.releases == 4 && c.reports == 3);
        MTLDrawablePresentedHandler late = d.report; d.report = nil;
        submit(c, 0xffabcdef); [w tick:nil];
        d.presentedTime = 0; late((id)d); [d finish:3];
        [w tick:nil];
        CHECK(!d.report && d.pixel == 0xffabcdef && c.releases == 5 && c.reports == 5 && c.shown == 2);

        submit(c, 0xff778899); [w tick:nil]; [d finish:0];
        WsdScale before = [w pointerScale];
        CHECK(w.redisplayTexture && w.lastBuffer == b && w.redisplay);
        struct wsd_buffer detach = {1}; REQUEST(c, WSD_BUFFER_DETACH, detach);
        WsdScale after = [w pointerScale];
        CHECK(!w.lastBuffer && !w.redisplayTexture && !w.redisplay);
        CHECK(before.x == after.x && before.y == after.y);
        [w tick:nil];
        CHECK(!d.report && c.releases == 6 && c.reports == 6);

        /* No private storage available for a new size: draw once, never
         * fall back to a stale image or to the released client texture. */
        b = [WsdBuffer new]; b.bufferId = 1; b.width = 32; b.height = 64;
        b.texture = image(32, MTLTextureUsageShaderRead); c.buffers[@1] = b;
        d.texture = image(32, MTLTextureUsageRenderTarget);
        submit(c, 0xff667788);
        id<MTLDevice> device = g_dev; g_dev = nil;
        [w tick:nil]; g_dev = device; [d finish:0];
        [w tick:nil];
        CHECK(!d.report && d.pixel == 0xff667788 && c.releases == 7 && c.reports == 7);
        CHECK(!w.pendingCommands && !w.pendingDrawables);
        printf("redisplay: %u submissions, %u draws, %u releases, %u reports, static pixel preserved\n",
               c.releases, d.commits, c.releases, c.reports);
        return 0;
    }
}
#endif

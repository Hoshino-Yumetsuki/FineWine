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
@property(getter=isHidden) BOOL hidden;
@property(weak) CALayer *superlayer;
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

static void paint(id<MTLTexture> texture, uint32_t pixel)
{
    [texture replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&pixel bytesPerRow:4];
}

static void submit(Producer *c, uint32_t pixel)
{
    paint(c.buffers[@1].texture, pixel);
    struct wsd_present p = {1, 1, c.releases + 1, now_ns()};
    REQUEST(c, WSD_PRESENT, p);
}

#ifndef FW_REDISPLAY_FIXTURE_ONLY
static Producer *producer(void)
{
    Producer *c = [Producer new];
    c.fd = -1;
    WsdBuffer *b = [WsdBuffer new];
    b.bufferId = 1; b.width = b.height = 64; b.texture = image(64, MTLTextureUsageShaderRead);
    c.buffers = [@{@1:b} mutableCopy];
    [g_clients addObject:c];
    return c;
}

static WsdWindow *fixture(Display *d)
{
    d.queue = [g_dev newCommandQueue];
    g_queue = (id)d;
    d.alphaValue = d.backingScaleFactor = 1;
    g_clients = [NSMutableSet set];
    Producer *c = producer();
    WsdWindow *w = [WsdWindow new];
    w.client = c; w.windowId = 1; w.window = (id)d; w.layer = (id)d; w.view = (id)d;
    c.windows = [@{@1:w} mutableCopy];
    return w;
}

static void occlusion(WsdWindow *w, NSWindowOcclusionState state)
{
    ((Display *)w.window).occlusionState = state;
    [w windowDidChangeOcclusionState:[NSNotification notificationWithName:NSWindowDidChangeOcclusionStateNotification
                                                                  object:w.window]];
}

static void reveal(WsdWindow *w, Display *d)
{
    unsigned attempts = d.attempts;
    occlusion(w, 0);
    [w tick:nil];
    occlusion(w, NSWindowOcclusionStateVisible);
    CHECK(d.attempts == attempts); /* Do not acquire a drawable from the notification. */
    [w tick:nil];
}

/* After the ordinary retries, even a failed acquisition spends the reveal.
 * Exercise both orders of the last presentation callback and the notification. */
static void miss_reveal(WsdWindow *w, Display *d, BOOL late, id<MTLTexture> unavailable)
{
    if (late) reveal(w, d);
    CHECK(!!d.report == late);
    unsigned attempts = d.attempts, commits = d.commits;
    id<MTLTexture> saved = d.texture;
    d.texture = unavailable;
    reveal(w, d);
    if (late) {
        CHECK(d.attempts == attempts);
        [d finish:0];
    }
    for (int i = 0; i < 512; ++i) [w tick:nil];
    d.texture = saved;
    occlusion(w, NSWindowOcclusionStateVisible); /* duplicate, not another reveal */
    [w tick:nil];
    CHECK(d.attempts == attempts + 1 && d.commits == commits && !d.report);
}

static void check_reveal(uint32_t type)
{
    Display *d = [Display new];
    WsdWindow *w = fixture(d), *plane = w;
    Producer *owner = (id)w.client, *c = owner;
    d.visible = YES;
    d.occlusionState = NSWindowOcclusionStateVisible;
    d.texture = image(64, MTLTextureUsageRenderTarget);
    uint32_t pixel = 0xff234567;
    struct fw_child child = {
        .target = {1, 0x10040, 1}, .op = FW_CHILD_PRESENT, .visible = 1,
        .region = {.present = {1, 1, 1, now_ns()}, .width = 64, .height = 64}
    };
    if (type == WSD_PRESENT) submit(c, pixel);
    else {
        /* Pre-position the plane without attaching a real view to a screen. */
        plane = [WsdWindow new];
        plane.base = w; plane.isOverlay = YES; plane.window = w.window; plane.layer = (id)d;
        plane.overlayPx = CGRectMake(0, 0, 64, 64); d.superlayer = (id)d;
        if (type == FW_WSD_CHILD) {
            REQUEST(owner, FW_WSD_EXPORT, child.target);
            c = producer();
            plane.childId = child.region.present.window_id = 0x10042;
            w.childPlanes = [NSMutableArray arrayWithObject:plane];
        } else w.overlay = plane;
        plane.windowId = child.region.present.window_id;
        plane.client = c;
        paint(c.buffers[@1].texture, pixel);
        if (type == FW_WSD_CHILD) REQUEST(c, FW_WSD_CHILD, child);
        else REQUEST(c, WSD_PRESENT_REGION, child.region);
    }

    [w tick:nil];
    while (d.report) @autoreleasepool {
        CHECK(d.commits < 1024); /* Ordinary retries must stop. */
        [d finish:0];
        CHECK(c.releases == 1 && c.reports == 1 && !c.shown);
        if (d.commits == 1) paint(c.buffers[@1].texture, 0xff000000);
        [w tick:nil];
    }
    unsigned failures = d.commits;
    CHECK(failures > 1 && failures == plane.nZero && !plane.nPresented && !w.shownNs);
    CHECK(!plane.pendingCommands && !plane.pendingDrawables);
    paint(d.texture, 0xff000000);
    struct wsd_buffer detach = {1};
    if (c != owner) REQUEST(owner, WSD_BUFFER_DETACH, detach); /* same id, other socket */
    occlusion(w, NSWindowOcclusionStateVisible); /* still visible */
    [w tick:nil];
    CHECK(d.attempts == failures);
    reveal(w, d);
    printf("%s: %u zero presentations, reveal draws %u, pixel %#x\n",
           plane.childId ? "child" : plane.isOverlay ? "region" : "root", failures, d.commits - failures, d.pixel);
    CHECK(d.report && d.pixel == pixel && d.commits == failures + 1);
    [d finish:0]; /* A failed reveal must not restart the retry loop. */
    [w tick:nil];
    CHECK(d.attempts == failures + 1);
    id<MTLTexture> small = image(32, MTLTextureUsageRenderTarget);
    miss_reveal(w, d, NO, nil);
    miss_reveal(w, d, NO, small);
    miss_reveal(w, d, YES, nil);
    miss_reveal(w, d, YES, small);
    unsigned attempts = d.attempts, commits = d.commits;
    if (type == WSD_PRESENT_REGION) {
        REQUEST(c, WSD_BUFFER_DETACH, detach);
        reveal(w, d);
        CHECK(d.attempts == attempts);
    } else {
        if (type == FW_WSD_CHILD) {
            child.op = FW_CHILD_LAYOUT; child.visible = 0;
            REQUEST(c, FW_WSD_CHILD, child); [w tick:nil];
            CHECK(d.attempts == attempts);
            child.visible = 1;
            REQUEST(c, FW_WSD_CHILD, child); [w tick:nil];
        } else reveal(w, d);
        CHECK(d.report && d.commits == commits + 1);
        reveal(w, d); /* This attempt's zero result arrives after a second reveal. */
        CHECK(d.commits == commits + 1);
        [d finish:0]; [w tick:nil];
        CHECK(d.report && d.pixel == pixel);
        [d finish:1];
        reveal(w, d);
        CHECK(w.shownNs && plane.nPresented == 1 && d.attempts == attempts + 2);

        /* The second gamma refresh succeeds before the first reports a zero. */
        fw_refresh_gamma(c); [w tick:nil];
        MTLDrawablePresentedHandler stale = d.report; d.report = nil;
        CHECK(stale);
        fw_refresh_gamma(c); [w tick:nil]; [d finish:2];
        d.presentedTime = 0; stale((id)d); callbacks();
        reveal(w, d);
        CHECK(d.attempts == attempts + 4);
    }
    CHECK(!d.report && !plane.pendingCommands && !plane.pendingDrawables);
    CHECK(c.releases == 1 && c.reports == 1 && !c.shown);
    CHECK(c == owner || (!owner.releases && !owner.reports));
}

int main(void)
{
    @autoreleasepool {
        g_dev = MTLCreateSystemDefaultDevice();
        NSError *error = nil;
        if (!create_pipelines(&error)) { NSLog(@"%@", error); return 1; }
        Display *d = [Display new];
        WsdWindow *w = fixture(d);
        Producer *c = (id)w.client;
        WsdBuffer *b = c.buffers[@1];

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
        paint(b.texture, 0xff000000);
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
        reveal(w, d);
        CHECK(!w.stalled);
        CHECK(!d.report && d.pixel == 0xff445566 && c.releases == 3 && c.reports == 3);

        /* Same buffer, but the first drawable reports failure only after
         * the producer has reused it and WSD has encoded the next frame. */
        submit(c, 0xff123456); [w tick:nil]; callbacks();
        CHECK(c.releases == 4 && c.reports == 3);
        MTLDrawablePresentedHandler late = d.report; d.report = nil;
        submit(c, 0xffabcdef); [w tick:nil];
        d.presentedTime = 0; late((id)d); [d finish:3];
        reveal(w, d);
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
        check_reveal(WSD_PRESENT);
        check_reveal(WSD_PRESENT_REGION);
        check_reveal(FW_WSD_CHILD);
        CHECK(!NSApp);
        return 0;
    }
}
#endif

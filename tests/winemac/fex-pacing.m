/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Real display-link and Metal timings. A nonactivating test window, no game,
 * no input injection. The producer starts work when WSD releases its image. */
#include "fex-test-window.h"

enum { warmup = 12, count = 120, total = count + warmup };
static uint64_t started[total + 1], latched[total + 1], shown[total + 1];
static unsigned submitted, released, completed, dropped, invalid;
static uint64_t delay;

@interface PacingClient : TestClient
@property(strong) WsdBuffer *buffer;
@property(strong) WsdWindow *plane;
@end
@implementation PacingClient
- (void)produce
{
    if (submitted == total) return;
    uint64_t serial = ++submitted;
    started[serial] = now_ns();
    struct wsd_present p = { .window_id = 1, .buffer_id = 1, .serial = serial, .client_time_ns = started[serial] };
    [self.plane enqueue:self.buffer present:&p];
}
- (void)send:(uint32_t)type payload:(const void *)p len:(uint32_t)n extra:(NSData *)extra
{
    if (type == WSD_EV_RELEASE) {
        const struct wsd_ev_release *ev = p;
        if (ev->serial != released + 1 || ev->serial > submitted || ev->buffer_id != 1) { ++invalid; return; }
        latched[++released] = now_ns();
        if (!ev->shown) ++dropped;
        if (released < total) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay), dispatch_get_main_queue(), ^{
            [self produce];
        });
    } else if (type == WSD_EV_PRESENTED) {
        const struct wsd_ev_presented *ev = p;
        if (!ev->serial || ev->serial > submitted || shown[ev->serial] || ev->buffer_id != 1 ||
            ev->encoded_ns < ev->received_ns || ev->received_ns < ev->client_time_ns) { ++invalid; return; }
        shown[ev->serial] = ev->presented_ns;
        ++completed;
    }
}
@end

/* Display one image, then stall submissions on our own Metal queue.
 * Another client's ping must not wait for our GPU work to finish. */
@interface PressureClient : PacingClient
@property uint64_t pong;
@property unsigned returned, discarded, presented;
@end
@implementation PressureClient
- (void)send:(uint32_t)type payload:(const void *)p len:(uint32_t)n extra:(NSData *)extra
{
    if (type == WSD_EV_PONG) {
        const struct wsd_ping *ev = p;
        if (ev->token == 42) self.pong = ev->time_ns;
    } else if (type == WSD_EV_RELEASE) {
        const struct wsd_ev_release *ev = p;
        if (!ev->serial || ev->serial > 4 || ev->serial != ev->buffer_id) { ++invalid; return; }
        unsigned bit = 1u << (ev->serial - 1);
        if (self.returned & bit) ++invalid;
        self.returned |= bit;
        if (!ev->shown) self.discarded |= bit;
    } else if (type == WSD_EV_PRESENTED) {
        const struct wsd_ev_presented *ev = p;
        if (!ev->serial || ev->serial > 4 || ev->serial != ev->buffer_id) { ++invalid; return; }
        unsigned bit = 1u << (ev->serial - 1);
        if ((self.presented & bit) || ev->replaced != (ev->serial == 4)) ++invalid;
        self.presented |= bit;
        shown[ev->serial] = ev->presented_ns;
    }
}
- (void)submit:(uint32_t)serial
{
    WsdBuffer *b = [WsdBuffer new];
    b.bufferId = serial;
    b.width = self.buffer.width; b.height = self.buffer.height; b.stride = self.buffer.stride;
    b.texture = self.buffer.texture; /* shared read-only source */
    struct wsd_present p = { .window_id = 1, .buffer_id = serial, .serial = serial, .client_time_ns = now_ns() };
    [self.plane enqueue:b present:&p];
}
@end

static int pressure_test(PressureClient *client, WsdWindow *root)
{
    WsdWindow *plane = client.plane;
    root.link.paused = YES;
    plane.layer.drawableSize = [plane drawableForSource:client.buffer.texture];
    id<CAMetalDrawable> front = [plane.layer nextDrawable];
    id<MTLSharedEvent> gate = [g_dev newSharedEvent];
    if (!front || !gate) return 1;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = front.texture;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> prime = [g_queue commandBuffer];
    [[prime renderCommandEncoderWithDescriptor:pass] endEncoding];
    [prime presentDrawable:front];
    [prime commit];
    for (int i = 0; i < 100 && !front.presentedTime; ++i) pump(0.005);
    if (!front.presentedTime) return 1;
    id<MTLCommandBuffer> wait = [g_queue commandBuffer];
    [wait encodeWaitForEvent:gate value:1];
    [wait commit];
    /* Always release the queue, even when testing a blocking server. */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ gate.signaledValue = 1; });
    [client submit:1];
    [root tick:nil];
    [client submit:2];
    [root tick:nil];
    BOOL filled = plane.pendingDrawables == 2 && !plane.pendingBuffer;
    [client submit:3];
    PressureClient *other = [PressureClient new];
    uint64_t start = now_ns();
    dispatch_async(dispatch_get_main_queue(), ^{
        struct wsd_ping ping = { .token = 42 };
        [other handle:WSD_PING data:(const uint8_t *)&ping len:sizeof(ping)];
    });
    [root tick:nil];
    BOOL deferred = plane.pendingBuffer.bufferId == 3 && !client.returned;
    /* A newer image arrives before the queue drains. */
    [client submit:4];
    enum { third = 1u << 2, all = (1u << 4) - 1 };
    BOOL replaced = client.returned == third && client.discarded == third && plane.pendingBuffer.bufferId == 4;
    [root tick:nil];
    for (int i = 0; !other.pong && i < 50; ++i) pump(0.002);
    BOOL responsive = other.pong && !gate.signaledValue;
    root.link.paused = NO;
    for (int i = 0; i < 100 && (plane.pendingBuffer || plane.pendingDrawables || plane.redisplay ||
                                 client.returned != all); ++i) pump(0.02);
    /* A zero-time present of 4 can be retried silently. Only the newest
     * buffer can be redisplayed: it was pending when 1 and 2 completed. */
    BOOL latestShown = plane.lastBuffer.bufferId == 4 && plane.nPresented > (unsigned)(!!shown[1] + !!shown[2]);
    BOOL recovered = !plane.pendingBuffer && !plane.pendingDrawables && client.returned == all &&
                     client.discarded == third && client.presented == (all ^ third) && latestShown && !invalid;
    printf("pressure filled=%d deferred=%d ping-ms=%.3f responsive=%d replaced=%d recovered=%d invalid=%u\n",
           filled, deferred, other.pong ? (other.pong - start) / 1e6 : -1., responsive, replaced, recovered, invalid);
    return !(filled && deferred && responsive && replaced && recovered);
}

static int compare_ns(const void *a, const void *b)
{
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return (x > y) - (x < y);
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        BOOL pressure = argc > 1 && !strcmp(argv[1], "--pressure");
        delay = (argc > 1 ? atoi(argv[1]) : 23) * NSEC_PER_MSEC;
        if (delay > 50 * NSEC_PER_MSEC) return 2;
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
        g_display = display_info();
        PacingClient *client = pressure ? [PressureClient new] : [PacingClient new];
        client.windows = [NSMutableDictionary dictionary];
        [g_clients addObject:client];
        unsigned width = 960, height = 540;
        struct wsd_window_create create = {1, width, height, WSD_STYLE_BORDERLESS | WSD_STYLE_NOACTIVATE};
        [client createWindow:&create title:@"FineWine frame pacing"];
        WsdWindow *root = client.windows[@1];
        root.window.ignoresMouseEvents = YES;
        [root orderInFront:NO];
        [root sendResize];
        client.plane = [root overlayAt:NSMakeRect(0, 0, width, height)];
        WsdBuffer *b = client.buffer = [WsdBuffer new];
        b.width = width; b.height = height; b.stride = width * 4; b.bufferId = 1;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                            width:width height:height mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        b.texture = [g_dev newTextureWithDescriptor:td];
        if (!b.texture) return 1;
        NSMutableData *pixels = [NSMutableData dataWithLength:b.stride * height];
        memset(pixels.mutableBytes, 0x40, pixels.length);
        [b.texture replaceRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0 withBytes:pixels.bytes bytesPerRow:b.stride];
        pump(0.15);
        if (pressure) {
            int result = pressure_test((PressureClient *)client, root);
            [root destroy];
            [client.windows removeAllObjects];
            return result;
        }
        [client produce];
        for (unsigned i = 0; i < 750 && completed < total; ++i) pump(0.02);
        if (released != total || completed != total) {
            fprintf(stderr, "incomplete sample: released=%u presented=%u invalid=%u visible=%d\n",
                    released, completed, invalid, !!(root.window.occlusionState & NSWindowOcclusionStateVisible));
            [root destroy];
            return 1;
        }
        unsigned visible = 0;
        uint64_t waits[count];
        double avg = 0;
        for (int i = warmup + 1; i <= total; ++i) {
            if (shown[i]) ++visible;
            if (latched[i] < started[i]) ++invalid;
            waits[i-warmup-1] = latched[i] - started[i];
            avg += waits[i-warmup-1] / 1e6 / count;
        }
        qsort(waits, count, sizeof(*waits), compare_ns);
        printf("producer=%llu ms hz=%u released=%u displayed=%u/%d dropped=%u invalid=%u "
               "release-ms mean=%.3f p50=%.3f p95=%.3f submit-interval=%.3f\n",
               (unsigned long long)(delay / NSEC_PER_MSEC), g_display.max_refresh_hz, released, visible, count, dropped,
               invalid, avg, waits[count/2] / 1e6, waits[count*95/100] / 1e6,
               (started[total] - started[warmup]) / (1e6 * count));
        [root destroy];
        [client.windows removeAllObjects];
        return invalid || dropped || released != total || completed != total || visible < count * 9 / 10;
    }
}

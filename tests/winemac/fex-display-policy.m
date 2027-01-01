/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Synthetic CoreGraphics modes and a real offscreen Metal target. No
 * display capture, mode changes, gamma writes, NSApplication or UI. */
#import <Cocoa/Cocoa.h>
#import <IOKit/graphics/IOGraphicsTypes.h>

@interface Mode : NSObject
@property unsigned ident, width, height, pixels, lines, flags, hz;
@property BOOL usable;
@end
@implementation Mode
@end
static Mode *make_mode(unsigned ident, unsigned pixels, unsigned lines, unsigned hz, unsigned flags)
{
    Mode *mode = [Mode new];
    mode.ident = ident; mode.width = 1920; mode.height = 1080;
    mode.pixels = pixels; mode.lines = lines; mode.flags = flags; mode.hz = hz;
    mode.usable = YES;
    return mode;
}
static NSArray<Mode *> *catalogue;
static Mode *fixtureMode, *pending;
static unsigned writes, cancels;
static BOOL fail;
static CGError begin_config(CGDisplayConfigRef *config)
{
    *config = (CGDisplayConfigRef)&writes;
    return kCGErrorSuccess;
}
static CGError configure(CGDisplayConfigRef config, CGDirectDisplayID screen, CGDisplayModeRef mode)
{
    if (config != (CGDisplayConfigRef)&writes || screen != 123) abort();
    if (fail) return kCGErrorFailure;
    pending = (__bridge Mode *)mode;
    return kCGErrorSuccess;
}
static CGError complete_config(CGDisplayConfigRef config, CGConfigureOption option)
{
    if (config != (CGDisplayConfigRef)&writes || !pending || option != kCGConfigureForAppOnly) abort();
    fixtureMode = pending; pending = nil;
    writes++;
    return kCGErrorSuccess;
}
static CFArrayRef copy_catalogue(CGDirectDisplayID screen, CFDictionaryRef options)
{
    if (screen != 123 || !CFDictionaryContainsKey(options, kCGDisplayShowDuplicateLowResolutionModes)) abort();
    return (__bridge_retained CFArrayRef)catalogue;
}
#define CGBeginDisplayConfiguration begin_config
#define CGConfigureDisplayWithDisplayMode(c,s,m,o) configure(c,s,m)
#define CGCancelDisplayConfiguration(c) ((void)++cancels)
#define CGCompleteDisplayConfiguration complete_config
#define CGDisplayCopyAllDisplayModes copy_catalogue
#define CGDisplayCopyDisplayMode(s) ((__bridge CGDisplayModeRef)fixtureMode)
#define CGDisplayModeGetWidth(m) ((__bridge Mode *)(m)).width
#define CGDisplayModeGetHeight(m) ((__bridge Mode *)(m)).height
#define CGDisplayModeGetPixelWidth(m) ((__bridge Mode *)(m)).pixels
#define CGDisplayModeGetPixelHeight(m) ((__bridge Mode *)(m)).lines
#define CGDisplayModeGetRefreshRate(m) ((__bridge Mode *)(m)).hz
#define CGDisplayModeGetIOFlags(m) ((__bridge Mode *)(m)).flags
#define CGDisplayModeGetIODisplayModeID(m) ((__bridge Mode *)(m)).ident
#define CGDisplayModeIsUsableForDesktopGUI(m) ((__bridge Mode *)(m)).usable
#define CGDisplayModeRetain(m) (m)
#define CGDisplayModeRelease(m) ((void)(m))
#define FW_REDISPLAY_FIXTURE_ONLY
#import "fex-redisplay.m"

@interface PolicyDisplay : Display
@property(getter=isMiniaturized) BOOL miniaturized;
@property(getter=isOnActiveSpace) BOOL onActiveSpace;
@end
@implementation PolicyDisplay
- (NSScreen *)screen { return (id)self; }
- (NSDictionary *)deviceDescription { return @{@"NSScreenNumber": @123}; }
@end

static void check_modes(WsdWindow *w, PolicyDisplay *d, BOOL enabled)
{
    Mode *scaled = make_mode(1,3840,2160,120,0);
    Mode *native = make_mode(2,3008,1692,120,kDisplayModeNativeFlag);
    Mode *fast = make_mode(3,1920,1080,144,0);
    Mode *unsafe = make_mode(4,1920,1080,120,kDisplayModeInterlacedFlag);
    Mode *match = make_mode(5,1920,1080,120,0);
    Mode *other = make_mode(6,1920,1080,120,0);
    Mode *secondary = make_mode(7,1920,1080,120,0); secondary.usable = NO;
    fixtureMode = scaled; catalogue = @[scaled,native,fast,unsafe,secondary,match];
    d.onActiveSpace = YES;
    w.fullscreen = YES;
    fw_set_display_active(YES);
    fw_update_native_modes();
    CHECK(writes == 0); /* Retina */
    g_retina = NO;
    fw_schedule_native_modes(); callbacks();
    if (!enabled) { CHECK(writes == 0 && !finewine_native_hold_count); return; }
    CHECK(writes == 1 && fixtureMode == match);
    fw_update_native_modes(); CHECK(writes == 1);
    fw_set_display_active(NO); callbacks(); CHECK(writes == 2 && fixtureMode == scaled);
    fw_set_display_active(YES); callbacks(); CHECK(writes == 3 && fixtureMode == match);
    d.miniaturized = YES; fw_update_native_modes(); CHECK(writes == 4 && fixtureMode == scaled);
    d.miniaturized = NO; d.onActiveSpace = NO; fw_update_native_modes(); CHECK(writes == 4);
    d.onActiveSpace = YES; w.spaceEntering = YES; fw_update_native_modes(); CHECK(writes == 4);
    w.spaceEntering = NO; w.pendingHide = 1; fw_update_native_modes(); CHECK(writes == 4);
    w.pendingHide = 0; fw_update_native_modes(); CHECK(writes == 5 && fixtureMode == match);
    fixtureMode = other; w.fullscreen = NO; fw_update_native_modes();
    CHECK(writes == 5 && fixtureMode == other && !finewine_native_hold_count); /* user changed mode */
    fixtureMode = native; w.fullscreen = YES; fw_update_native_modes(); CHECK(writes == 5);
    w.fullscreen = NO; fw_update_native_modes();
    fixtureMode = scaled; catalogue = @[scaled,native,unsafe,fast]; w.fullscreen = YES;
    fw_update_native_modes(); CHECK(writes == 5 && fixtureMode == scaled); /* no equivalent */
    w.fullscreen = NO; fw_update_native_modes();
    catalogue = @[scaled,native,match]; w.fullscreen = YES; fail = YES;
    fw_update_native_modes(); CHECK(writes == 5 && cancels == 1 && fixtureMode == scaled);
    fw_update_native_modes(); CHECK(cancels == 1); /* no retry loop */
    w.fullscreen = NO; fw_update_native_modes(); fail = NO;
    w.fullscreen = YES; fw_update_native_modes(); CHECK(writes == 6 && fixtureMode == match);
    w.client.dead = YES; fw_update_native_modes(); CHECK(writes == 7 && fixtureMode == scaled);
    w.client.dead = NO;
}

static void check_gamma(Producer *c, WsdWindow *w, PolicyDisplay *d)
{
    struct fw_gamma ramp, identity;
    for (unsigned rgb = 0; rgb < 3; ++rgb)
        for (unsigned i = 0; i < 256; ++i) {
            identity.channel[rgb][i] = i * 257;
            ramp.channel[rgb][i] = (i / (rgb + 1)) * 257;
        }
    const uint32_t plain = 0xff604830, adjusted = 0xff602410;
    w.fullscreen = NO; g_retina = YES;
    d.occlusionState = NSWindowOcclusionStateVisible;
    d.texture = image(64, MTLTextureUsageRenderTarget);
    CHECK(!fw_receive_gamma(c, (const uint8_t *)&ramp, sizeof(ramp))); /* no capability */
    c.gammaNegotiated = YES;
    CHECK(!fw_receive_gamma(c, (const uint8_t *)&ramp, sizeof(ramp) - 1));
    CHECK(!c.gammaTable);
    REQUEST(c, FW_WSD_GAMMA, ramp);
    submit(c, plain); [w tick:nil]; [d finish:1];
    CHECK(c.gammaTable && d.pixel == adjusted && c.releases == 1);
    fw_set_display_active(NO); [w tick:nil]; [d finish:2]; CHECK(d.pixel == plain);
    fw_set_display_active(YES); [w tick:nil]; [d finish:3]; CHECK(d.pixel == adjusted);
    CHECK(c.releases == 1 && c.reports == 1); /* no re-use of guest buffers */
    w.sourceAlpha = YES; submit(c, plain); [w tick:nil]; [d finish:4]; CHECK(d.pixel == plain);
    w.sourceAlpha = NO; w.keyed = YES; submit(c, plain); [w tick:nil]; [d finish:5]; CHECK(d.pixel == plain);
    w.keyed = NO; submit(c, plain); [w tick:nil]; [d finish:6]; CHECK(d.pixel == adjusted);
    Producer *foreign = [Producer new]; foreign.gammaNegotiated = YES;
    REQUEST(foreign, FW_WSD_GAMMA, identity); CHECK(!w.redisplay && c.gammaTable && !foreign.gammaTable);
    REQUEST(c, FW_WSD_GAMMA, identity); [w tick:nil]; [d finish:7]; CHECK(!c.gammaTable && d.pixel == plain);
    setenv("FINEWINE_RESTORE_GAMMA", "0", 1);
    REQUEST(c, FW_WSD_GAMMA, ramp); [w tick:nil]; [d finish:8]; CHECK(d.pixel == adjusted);
    fw_set_display_active(NO); [w tick:nil]; [d finish:9]; CHECK(!c.gammaTable && d.pixel == plain);
    fw_set_display_active(YES); [w tick:nil]; CHECK(!d.report && d.pixel == plain);
    CHECK(c.releases == 4 && c.reports == 4);
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        g_dev = MTLCreateSystemDefaultDevice();
        NSError *error = nil;
        if (!create_pipelines(&error)) { NSLog(@"%@", error); return 1; }
        PolicyDisplay *d = [PolicyDisplay new];
        d.queue = [g_dev newCommandQueue]; g_queue = (id)d;
        d.alphaValue = d.backingScaleFactor = 1; d.visible = YES;
        Producer *c = [Producer new]; c.fd = -1;
        g_clients = [NSMutableSet setWithObject:c];
        WsdBuffer *b = [WsdBuffer new];
        b.bufferId = 1; b.width = b.height = 64; b.texture = image(64, MTLTextureUsageShaderRead);
        c.buffers = [@{@1:b} mutableCopy];
        WsdWindow *w = [WsdWindow new];
        w.client = c; w.windowId = 1; w.window = (id)d; w.layer = (id)d; w.view = (id)d;
        c.windows = [@{@1:w} mutableCopy];
        check_modes(w, d, argc == 2);
        check_gamma(c, w, d);
        printf("display-policy: PASS (%u simulated mode writes, per-client offscreen Metal gamma)\n", writes);
    }
    return 0;
}

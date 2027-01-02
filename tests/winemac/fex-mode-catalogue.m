/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Compare real Quartz lists, not hardcoded sizes. Suppress enumeration only
 * in the no-directory case. Never order a window or enter the WSD main. */
#import <Cocoa/Cocoa.h>
static unsigned reads;
static BOOL unavailable;
static CFArrayRef read_catalogue(CGDirectDisplayID d, CFDictionaryRef options)
{
    reads++;
    return unavailable ? NULL : CGDisplayCopyAllDisplayModes(d, options);
}
#define CGDisplayCopyAllDisplayModes(d,o) read_catalogue((d),(o))
#define CGAssociateMouseAndMouseCursorPosition(v) (abort(), kCGErrorFailure)
#define CGWarpMouseCursorPosition(p) (abort(), kCGErrorFailure)
#define CGBeginDisplayConfiguration(c) (abort(), kCGErrorFailure)
static void pump(double) __attribute__((unused));
#include "fex-test-window.h"
#undef CGDisplayCopyAllDisplayModes

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "catalogue:%d: %s\n", __LINE__, #x); exit(1); } } while (0)
#define ARRAY_SIZE(a) (sizeof(a)/sizeof((a)[0]))
typedef uint32_t UINT, DWORD;
static BOOL retina_enabled;
typedef struct {
    DWORD dmFields, dmSize, dmDisplayOrientation, dmDisplayFixedOutput, dmBitsPerPel;
    DWORD dmPelsWidth, dmPelsHeight, dmDisplayFlags, dmDisplayFrequency;
} DEVMODEW;
enum { DM_DISPLAYORIENTATION=1, DM_DISPLAYFIXEDOUTPUT=2, DM_BITSPERPEL=4, DM_PELSWIDTH=8,
       DM_PELSHEIGHT=16, DM_DISPLAYFLAGS=32, DM_DISPLAYFREQUENCY=64, DMDFO_STRETCH=1,
       DMDFO_CENTER=2, DM_INTERLACED=2, WINE_DM_UNSUPPORTED=0x80000000 };
static struct display_mode_descriptor *create_original_display_mode_descriptor(CGDirectDisplayID);
static int get_default_bpp(void);
static int macdrv_finewine_display_top_inset(CGDirectDisplayID display)
{
    CHECK(display == screen_number(primary_screen()));
    return FWMacDisplayInset(primary_screen(), g_fullscreen_mode);
}
#define display_mode_is_supported mac_supported
#include "mac.inc"
#undef display_mode_is_supported

static int get_default_bpp(void)
{
    CGDisplayModeRef m = CGDisplayCopyDisplayMode(screen_number(primary_screen()));
    CHECK(m);
    int bpp = display_mode_bits_per_pixel(m);
    CFRelease(m);
    return bpp ?: 32;
}

/* The live CG snapshot stands in for the native Wine registry, not the
 * winemac mode selector or its pixel/flag/refresh conversion. */
static struct display_mode_descriptor *create_original_display_mode_descriptor(CGDirectDisplayID display)
{
    struct display_mode_descriptor *d = calloc(1, sizeof(*d));
    CGDisplayModeRef m = CGDisplayCopyDisplayMode(display);
    CHECK(d && m);
    d->width = CGDisplayModeGetWidth(m);
    d->height = CGDisplayModeGetHeight(m);
    d->pixel_width = CGDisplayModeGetPixelWidth(m);
    d->pixel_height = CGDisplayModeGetPixelHeight(m);
    d->io_flags = CGDisplayModeGetIOFlags(m);
    d->refresh = (DWORD)(CGDisplayModeGetRefreshRate(m)*100)/100.0 ?: 60;
    d->pixel_encoding = CGDisplayModeCopyPixelEncoding(m);
    CFRelease(m);
    return d;
}

/* Use the exact decoder and desktop refresh branch from wineobelisk. */
static struct wsd_hello_reply hello;
static UINT fw_wsd_caps, updates;
static uint64_t display_serial;
static pthread_mutex_t display_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t display_cond = PTHREAD_COND_INITIALIZER;
#define min(a,b) MIN(a,b)
#define TRACE(...) ((void)0)
#define NtUserGetWindowThread(hwnd,pid) (*(pid) = 42)
#define GetCurrentProcessId() 42
#define NtUserCallNoParam(code) (++updates)
#include "decode.inc"
static void receive(const struct wsd_hdr *hdr, const void *payload)
{
    switch (hdr->type) {
#include "event.inc"
    default: abort();
    }
}

@interface CatalogueClient : WsdClient @end
@implementation CatalogueClient
- (void)flush {}
@end
static WsdClient *connect_client(void)
{
    CatalogueClient *c = [CatalogueClient new];
    c.outbuf = [NSMutableData data];
    [g_clients addObject:c];
    return c;
}
static void message(WsdClient *c, BOOL extended)
{
    const uint32_t request[] = {WSD_PROTOCOL_VERSION, 1, FW_WSD_CAP_QUERY, FW_WSD_MODES_V1};
    [c handle:WSD_HELLO data:(const void *)request len:extended ? 16 : 12];
}
static void take(WsdClient *c, BOOL initial, BOOL extended)
{
    struct wsd_hdr hdr;
    NSData *wire = c.outbuf;
    CHECK(wire.length >= sizeof(hdr));
    [wire getBytes:&hdr length:sizeof(hdr)];
    CHECK(wire.length == sizeof(hdr) + hdr.len && hdr.len <= WSD_MAX_PAYLOAD);
    const uint8_t *bytes = (const uint8_t *)wire.bytes + sizeof(hdr);
    unsigned offset = sizeof(hello) + (initial ? sizeof(fw_wsd_caps) : 0);
    CHECK(extended ? hdr.len > offset : hdr.len == offset);
    if (initial) {
        CHECK(hdr.type == WSD_EV_HELLO);
        if (c.modeCatalogue) store_mode_hello((const char *)bytes, hdr.len);
        else {
            memcpy(&hello, bytes, sizeof(hello));
            memcpy(&fw_wsd_caps, bytes + sizeof(hello), sizeof(fw_wsd_caps));
            display_mode_count = 0;
        }
        CHECK((fw_wsd_caps & FW_WSD_CAP_MODES) && (fw_wsd_caps & FW_WSD_CAP_FRAME_ORDER));
    } else {
        uint64_t serial = display_serial;
        receive(&hdr, bytes);
        CHECK(display_serial == serial + 1 && updates == display_serial);
    }
    CHECK(!memcmp(&hello, &g_display, sizeof(hello)));
    CHECK(extended == (display_mode_count != 0));
    c.outbuf.length = 0;
}

static void compare(void)
{
    int count = 0, supported = 0;
    CGDirectDisplayID display = screen_number(primary_screen());
    retina_enabled = g_retina && macdrv_any_display_has_retina_pixels();
    DEVMODEW *mac = display_get_modes(display, &count);
    CHECK(mac && count > 0);
    NSMutableSet *expected = [NSMutableSet set];
    for (int i = 0; i < count; ++i) {
        DEVMODEW m = mac[i];
        if (m.dmBitsPerPel != 32 || m.dmDisplayFlags & WINE_DM_UNSUPPORTED) continue;
        supported++;
        if (m.dmPelsWidth < 640 || m.dmPelsHeight < 480 || m.dmPelsWidth > hello.native_width_px ||
            m.dmPelsHeight > hello.native_height_px) continue;
        [expected addObject:@[@(m.dmPelsWidth), @(m.dmPelsHeight), @(m.dmDisplayFrequency),
                              @((m.dmDisplayFlags & DM_INTERLACED) ? FW_MODE_INTERLACED : 0)]];
    }
    free(mac);
    printf("retina=%d render=%d inset=%d desktop=%ux%u winemac32=%d reachable=%zu WSD=%u\n",
           g_retina, g_render_percent, macdrv_finewine_display_top_inset(display),
           hello.display_width_px, hello.display_height_px, supported, expected.count, display_mode_count);
    CHECK(expected.count == display_mode_count && display_mode_count);
    for (unsigned i = 0; i < display_mode_count; ++i) {
        struct fw_mode m = display_modes[i];
        NSArray *key = @[@(m.width), @(m.height), @(m.hz), @(m.flags)];
        CHECK([expected containsObject:key]);
        [expected removeObject:key];
    }
    CHECK(!expected.count);
}

static void reject_bad_hello(void)
{
    const uint32_t expected = fw_wsd_caps;
    struct { struct wsd_hello_reply base; uint32_t caps; } reply;
    for (int i = 0; i < 4; ++i) {
        unsigned size = sizeof(reply);
        reply.base = hello;
        reply.base.display_width_px++;
        reply.caps = expected;
        switch (i) {
        case 0: --size; break;
        case 1: reply.base.version++; break;
        case 2: reply.base.server_pid++; break;
        case 3: reply.caps ^= FW_WSD_CAP_FRAME_ORDER; break;
        }
        store_mode_hello((const char *)&reply, size);
        CHECK(!memcmp(&hello, &g_display, sizeof(hello)) && !display_mode_count);
        CHECK(fw_wsd_caps == (expected & ~FW_WSD_CAP_MODES));
        fw_wsd_caps = expected;
    }
}

static void reject_bad_tail(void)
{
    struct { struct fw_mode_list h; struct fw_mode m; } test = {{FW_WSD_MODES_V1, 1}, display_modes[0]};
    for (int i = 0; i < 9; ++i) {
        store_display_modes(&test, sizeof(test), 0);
        CHECK(display_mode_count == 1);
        unsigned size = sizeof(test);
        __typeof__(test) bad = test;
        switch (i) {
        case 0: --size; break;
        case 1: bad.h.tag++; break;
        case 2: bad.h.count = UINT32_MAX; break;
        case 3: bad.h.count = 0; break;
        case 4: bad.m.width = 0; break;
        case 5: bad.m.height = UINT16_MAX; break;
        case 6: bad.m.hz = 0; break;
        case 7: bad.m.flags = 0xffff; break;
        case 8: fw_wsd_caps &= ~FW_WSD_CAP_MODES; break;
        }
        store_display_modes(&bad, size, 0);
        CHECK(!display_mode_count);
        fw_wsd_caps |= FW_WSD_CAP_MODES;
    }
}

int main(void)
{
    @autoreleasepool {
        g_clients = [NSMutableSet set];
        WsdClient *legacy = connect_client(), *modern = connect_client();
        struct wsd_hello req = {WSD_PROTOCOL_VERSION, 1};
        [legacy handle:WSD_HELLO data:(const void *)&req len:sizeof(req)];
        CHECK(!legacy.modeCatalogue && legacy.outbuf.length == sizeof(struct wsd_hdr) + sizeof(hello));
        legacy.outbuf.length = 0;
        message(legacy, NO); take(legacy, YES, NO);
        message(modern, NO); take(modern, YES, NO);
        CHECK(!reads);
        message(modern, YES); take(modern, YES, YES); compare();
        CHECK(reads == 1 && !legacy.outbuf.length);
        message(modern, YES); take(modern, YES, YES);
        CHECK(reads == 1);
        reject_bad_tail();
        message(modern, YES); take(modern, YES, YES);
        reject_bad_hello();
        message(modern, YES); take(modern, YES, YES);
        CHECK(reads == 1);

        /* Same geometry, but CG enumeration becomes unavailable and returns.
         * Legacy clients must get no extra events. No display mode is set. */
        unavailable = YES; fw_catalogue_dirty = YES;
        update_display(nil, YES); take(modern, NO, NO);
        CHECK(!legacy.outbuf.length && reads == 2);
        update_display(nil, YES);
        CHECK(reads == 2 && !modern.outbuf.length);
        unavailable = NO; fw_catalogue_dirty = YES;
        update_display(nil, YES); take(modern, NO, YES); compare();
        CHECK(!legacy.outbuf.length);
        fw_catalogue_dirty = YES;
        update_display(nil, YES);
        CHECK(!legacy.outbuf.length && !modern.outbuf.length);

        /* No subscribers while a legacy client reads geometry. The next
         * subscription cannot reuse a stale catalogue from earlier. */
        unsigned saved = reads;
        message(modern, NO); take(modern, YES, NO);
        message(legacy, NO); take(legacy, YES, NO);
        CHECK(reads == saved);
        message(modern, YES); take(modern, YES, YES);
        CHECK(reads == saved + 1);

        /* Change only WSD's startup policy in this stand-alone test. */
        for (unsigned i = 0; i < 3; ++i) {
            g_retina = i != 0;
            g_render_percent = i == 1 ? 75 : 100;
            g_fullscreen_mode = i == 2 ? FWMacFullScreenBorderless : FWMacFullScreenSpace;
            fw_catalogue_dirty = YES;
            if (update_display(nil, NO)) {
                take(legacy, NO, NO);
                take(modern, NO, YES);
            } else {
                if (modern.outbuf.length) take(modern, NO, YES);
                else { message(modern, YES); take(modern, YES, YES); }
            }
            compare();
        }
        CHECK(!g_cursor_owner && !g_relative_global && !g_mode_owner && !g_space_window && !finewine_native_hold_count);
        puts("PASS: reachable winemac modes, negotiated HELLO, cache, EV_DISPLAY, unsubscribe, loss/recovery, malformed replies and tails");
    }
    return 0;
}

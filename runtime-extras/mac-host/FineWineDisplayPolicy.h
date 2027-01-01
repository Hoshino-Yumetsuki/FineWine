/* SPDX-License-Identifier: LGPL-2.1-or-later
 * WSD display hooks. Window/client state and all mode changes are main-queue only.
 * The Wine convention for FINEWINE_RESTORE_GAMMA is to opt out with 0. Unlike
 * winemac, WSD never captures displays or changes desktop color calibration:
 * only the client's Metal fragment pass sees the submitted ramp. */
#ifndef FINEWINE_DISPLAY_POLICY_H
#define FINEWINE_DISPLAY_POLICY_H

#import <IOKit/graphics/IOGraphicsTypes.h>
#include <pthread.h>
#include "FineWineDisplayModes.inc"
#include "finewine-gamma.h"

static const char fw_mode_abi[] __attribute__((used)) = "FineWine.NativeDisplayMode.WSD.v1";
static const char fw_gamma_abi[] __attribute__((used)) = "FineWine.RestoreGamma.WSD.v1";
static BOOL fw_display_active, fw_display_pending;

static void fw_update_native_modes(void)
{
    CGDirectDisplayID wanted[16];
    unsigned int count = 0, i, j;

    if (!finewine_native_display_mode()) return;
    if (fw_display_active && !g_retina)
    {
        for (WsdClient *client in g_clients)
        {
            if (client.dead) continue;
            for (WsdWindow *w in client.windows.allValues)
            {
                NSWindow *window = w.window;
                if (!w.fullscreen || !w.shown || w.minimizedOut || w.miniaturizing || window.miniaturized ||
                    w.spaceEntering || w.spaceExiting || w.spaceSuppressed || w.transitioning ||
                    !window.onActiveSpace || window.alphaValue <= 0) continue;
                CGDirectDisplayID display = screen_number(window.screen);
                if (display == kCGNullDirectDisplay) continue;
                for (j = 0; j < count && wanted[j] != display; ++j) ;
                if (j == count && count < sizeof(wanted) / sizeof(wanted[0])) wanted[count++] = display;
            }
        }
    }
    for (i = finewine_native_hold_count; i-- > 0;)
    {
        for (j = 0; j < count && wanted[j] != finewine_native_holds[i].display; ++j) ;
        if (j == count) finewine_release_native_mode(i);
    }
    for (j = 0; j < count; ++j)
        if (finewine_find_native_hold(wanted[j]) < 0) finewine_hold_native_mode(wanted[j]);
}

/* AppKit may synchronously notify us from CGCompleteDisplayConfiguration.
 * Always re-evaluate current owners after the event, not an earlier array. */
static void fw_schedule_native_modes(void)
{
    if (g_retina || fw_display_pending || !finewine_native_display_mode()) return;
    fw_display_pending = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        fw_display_pending = NO;
        fw_update_native_modes();
    });
}

static void fw_refresh_plane(WsdWindow *plane, WsdClient *producer)
{
    if (plane.client != producer || plane.pendingBuffer || !plane.lastBuffer || plane.lastBuffer.detached ||
        !plane.redisplayTexture) return;
    plane.redisplayTries = 0;
    plane.redisplay = YES;
}

/* Child swapchains can belong to another client than the NSWindow. Never
 * re-read the producer's buffer after RELEASE: redisplayTexture is private. */
static void fw_refresh_gamma(WsdClient *producer)
{
    for (WsdClient *host in g_clients)
        for (WsdWindow *w in host.windows.allValues)
        {
            fw_refresh_plane(w, producer);
            fw_refresh_plane(w.overlay, producer);
            for (WsdWindow *plane in w.childPlanes) fw_refresh_plane(plane, producer);
        }
}

static BOOL fw_receive_gamma(WsdClient *client, const uint8_t *data, uint32_t len)
{
    struct fw_gamma ramp;
    if (!client.gammaNegotiated || client.dead || len != sizeof(ramp)) return NO;
    memcpy(&ramp, data, sizeof(ramp));
    BOOL identity = YES;
    for (unsigned c = 0; c < 3; ++c)
        for (unsigned i = 0; i < 256; ++i)
            if (ramp.channel[c][i] != i * 257) identity = NO;
    if (identity) client.gammaTable = nil;
    else
    {
        id<MTLBuffer> table = [g_dev newBufferWithBytes:&ramp length:sizeof(ramp) options:MTLResourceStorageModeShared];
        if (!table) return NO;
        client.gammaTable = table;
    }
    if (fw_display_active) fw_refresh_gamma(client);
    return YES;
}

static void fw_set_display_active(BOOL active)
{
    if (fw_display_active == active) return;
    fw_display_active = active;
    fw_schedule_native_modes();
    const char *restore = getenv("FINEWINE_RESTORE_GAMMA");
    for (WsdClient *client in g_clients)
    {
        if (!client.gammaTable) continue;
        if (!active && restore && !strcmp(restore, "0")) client.gammaTable = nil;
        fw_refresh_gamma(client);
    }
}

#endif

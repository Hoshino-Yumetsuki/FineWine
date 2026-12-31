/* SPDX-License-Identifier: LGPL-2.1-or-later
 * WSD adapter for winemac's cocoa_shaderoverlay.m (stage-overlay.sh).
 * Included once in wsd.m, after the private WsdWindow and WsdClient types. */
#pragma once
#include "FineWineShaderIPC.h"
#include <strings.h>

typedef WsdNSWindow FWOverlayWindow;
static const FWShaderCounters *overlay_activity;

static const char *overlay_notification(void)
{
    /* No process-wide default: another installation may own that name. */
    return getenv("FINEWINE_SHADER_NOTIFY");
}

static BOOL overlay_hud_shown(void) { return g_metal_hud; }

static BOOL overlay_transitioning(FWOverlayWindow *window)
{
    WsdWindow *w = (WsdWindow *)window.delegate;
    return !w || w.transitioning || w.spaceEntering || w.spaceExiting;
}

static BOOL overlay_visible_root(WsdWindow *w)
{
    WsdNSWindow *window = (WsdNSWindow *)w.window;
    if (!window || w.isOverlay || w.popupOwner || w.ownerTarget.cookie || w.sourceAlpha || w.keyed ||
        window.noActivate || window.clientRestore || window.parentWindow || window.attachedSheet ||
        !w.shown || w.minimizedOut || window.miniaturized || !window.onActiveSpace || !window.screen ||
        !window.alphaValue || !(window.occlusionState & NSWindowOcclusionStateVisible)) return NO;
    /* An interactive owned dialog can appear before its WINDOW_FOCUS. */
    for (NSWindow *child in window.childWindows)
        if ([child isKindOfClass:WsdNSWindow.class] && !((WsdNSWindow *)child).noActivate && child.visible) return NO;
    return YES;
}

static BOOL overlay_fits(WsdWindow *w, NSSize need)
{
    NSSize size = [w.window contentRectForFrameRect:w.window.frame].size;
    return size.width >= need.width && size.height >= need.height;
}

static BOOL overlay_visible_plane(WsdWindow *w, NSSize need)
{
    WsdWindow *plane = w.overlay;
    return plane && plane.base == w && plane.client && !plane.client.dead &&
           plane.layer.superlayer == w.layer && !plane.layer.hidden && overlay_visible_root(w) &&
           (overlay_fits(w, need) || overlay_fits(w, NSMakeSize(320, 200)));
}

/* Activity belongs to the renderer session, not a PID or a socket-local
 * slot. PRESENT_REGION and FW_WSD_CHILD identify a D3D plane on its real
 * root. Every GDI window has a Metal layer too, so the layer type alone
 * cannot select a game. Before the first plane, accept only a large key
 * root. Never transfer a burst to a dialog or guess between two roots. */
static FWOverlayWindow *overlay_choose_target(NSWindow *key, NSSize need)
{
    if (g_under_overlay || (g_ever_active && !NSApp.active) || NSApp.modalWindow) return nil;
    if (key && ![key isKindOfClass:WsdNSWindow.class]) return nil;
    WsdWindow *focused = (WsdWindow *)key.delegate;
    /* The normal case never scans the other clients, even with many windows. */
    if (key) {
        if (!focused || focused.window != key || focused.client.dead ||
            focused.client.windows[@(focused.windowId)] != focused) return nil;
        if (focused.overlay) return overlay_visible_plane(focused, need) ? (WsdNSWindow *)key : nil;
        if (focused.overlayGone || !overlay_visible_root(focused) || !overlay_fits(focused, NSMakeSize(320, 200))) return nil;
    }
    WsdWindow *candidate = focused;
    for (WsdClient *client in g_clients) {
        if (client.dead) continue;
        for (NSNumber *slot in client.windows) {
            WsdWindow *w = client.windows[slot];
            if (key) {
                if (w.overlay || (w != focused && overlay_visible_root(w) && overlay_fits(w, NSMakeSize(320, 200)))) return nil;
            } else if (overlay_visible_plane(w, need)) {
                if (candidate) return nil;
                candidate = w;
            }
        }
    }
    return (WsdNSWindow *)candidate.window;
}

static BOOL go_to_sleep(uint64_t basis);

#define FW_SHADER_OVERLAY_WSD 1
#define TRACE_ON(channel) g_probe_enabled
#define TRACE(...) do { if (g_probe_enabled) fprintf(stderr, "wsd: shader: " __VA_ARGS__); } while (0)
#define WARN(...) fprintf(stderr, "wsd: shader: " __VA_ARGS__)
#include "FineWineShaderOverlay.inc"
#undef WARN
#undef TRACE
#undef TRACE_ON
#undef FW_SHADER_OVERLAY_WSD

/* There is no cross-process wake callback. Replace the burst timer with
 * just two loads per sample, independent of display refresh and Present.
 * Leave the last tick's basis intact across the fade/idle handoff. */
static BOOL go_to_sleep(uint64_t basis)
{
    NSTimer *idle = [NSTimer timerWithTimeInterval:tick_interval repeats:YES block:^(NSTimer *timer) {
        if (__atomic_load_n(&overlay_activity->started, __ATOMIC_RELAXED) +
            __atomic_load_n(&overlay_activity->pipelines_started, __ATOMIC_RELAXED) == basis) return;
        [timer invalidate];
        [FWShaderOverlay burstBegan];
    }];
    idle.tolerance = tick_interval / 10;
    [NSRunLoop.mainRunLoop addTimer:idle forMode:NSRunLoopCommonModes];
    return NO;
}

static void FWShaderOverlayStart(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        overlay_activity = FWShaderMap(false);
        if (!overlay_activity) return;
        const char *name = overlay_notification();
        if (overlay_mode() == mode_off && (!name || !*name)) return;
        overlay_start_sampling();
    });
}

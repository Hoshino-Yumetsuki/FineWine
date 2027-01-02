/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Dispatch only real HELLO requests. Never enter the application, create a
 * window, post input or forward a display write. stdout is the WSD wire. */
#import <Cocoa/Cocoa.h>
static BOOL no_modes;
static CFArrayRef read_modes(CGDirectDisplayID display, CFDictionaryRef options)
{
    return no_modes ? NULL : CGDisplayCopyAllDisplayModes(display, options);
}
#define CGDisplayCopyAllDisplayModes(d,o) read_modes((d),(o))
#define CGAssociateMouseAndMouseCursorPosition(v) (abort(), kCGErrorFailure)
#define CGWarpMouseCursorPosition(p) (abort(), kCGErrorFailure)
#define CGBeginDisplayConfiguration(c) (abort(), kCGErrorFailure)
static void pump(double) __attribute__((unused));
#include "fex-test-window.h"

int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc != 5) return 2;
        g_fullscreen_mode = FWMacFullScreenModeForName(argv[1]);
        g_retina = atoi(argv[2]) != 0;
        g_render_percent = atoi(argv[3]);
        no_modes = atoi(argv[4]) != 0;
        g_clients = [NSMutableSet set];
        NSMutableDictionary *clients = [NSMutableDictionary dictionary];
        struct wsd_hdr h;
        while (fread(&h, sizeof(h), 1, stdin)) @autoreleasepool {
            uint32_t msg[4];
            if (h.type != WSD_HELLO || h.len < sizeof(struct wsd_hello) || h.len > sizeof(msg) ||
                !fread(msg, h.len, 1, stdin)) return 3;
            NSNumber *pid = @(msg[1]);
            WsdClient *client = clients[pid];
            if (!client) {
                client = [WsdClient new];
                client.fd = STDOUT_FILENO;
                client.pid = msg[1];
                client.outbuf = [NSMutableData data];
                clients[pid] = client;
                [g_clients addObject:client];
            }
            [client handle:h.type data:(const void *)msg len:h.len];
            if (client.dead || client.outbuf.length || client.windows.count || g_relative_global ||
                g_cursor_owner || g_space_window || g_mode_owner || finewine_native_hold_count) return 4;
        }
        return ferror(stdin) ? 5 : 0;
    }
}

/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Main queue only. These are pictures, not extra windows or input targets. */
#pragma once
#import <Cocoa/Cocoa.h>
#include "finewine-control.h"
#include "FineWineControlDrawing.inc"

static const char fw_control_wsd_marker[] __attribute__((used)) = "FineWine.Controls.WSD.v1";

static BOOL fw_controls_enabled(void)
{
    const char *value = getenv("FINEWINE_MAC_CONTROLS");
    return !value || strcmp(value, "0");
}

static void fw_control_draw(WsdClient *client, const void *data, uint32_t len)
{
    struct fw_control_request request = {0};
    if (len < sizeof(request.token) || client.dead) return;
    memcpy(&request, data, len == sizeof(request) ? sizeof(request) : sizeof(request.token));
    if (!request.token) return;
    struct fw_control_part part = {request.token, 0, 0};
    uint32_t bytes = fw_control_size(&request);
    if (bytes && fw_controls_enabled() && client.outbuf.length <= FW_CONTROL_MAX_BYTES) {
        @autoreleasepool {
            NSMutableData *pixels = [NSMutableData dataWithLength:bytes];
            @try {
                if (pixels && draw_control_part(request.kind, request.state, request.width, request.height,
                                                request.scale / 100.0, pixels.mutableBytes)) part.total = bytes;
            } @catch (NSException *exception) {
                part.total = 0;
            }
            if (part.total) {
                /* Same reliable connection as the other UI replies. Never map an
                 * untrusted writable descriptor or ask the client for an ACK. */
                while (!client.dead && part.offset < bytes) {
                    uint32_t size = MIN(WSD_MAX_PAYLOAD - sizeof(part), bytes - part.offset);
                    NSData *chunk = [NSData dataWithBytesNoCopy:(uint8_t *)pixels.mutableBytes + part.offset
                                                         length:size freeWhenDone:NO];
                    [client send:FW_WSD_CONTROL_PIXELS payload:&part len:sizeof(part) extra:chunk];
                    part.offset += size;
                }
                return;
            }
        }
    }
    [client send:FW_WSD_CONTROL_PIXELS payload:&part len:sizeof(part) extra:nil];
}

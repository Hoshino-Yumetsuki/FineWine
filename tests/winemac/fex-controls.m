/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Loop back the actual WSD drawing handler and Wine's fragment assembler.
 * No Wine process, on-screen windows, injected events or theme assumptions. */
#include <pthread.h>
#define main wsd_entry_point
#import "wsd.m"
#undef main

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "controls:%d: %s\n", __LINE__, #x); exit(1); } } while (0)
typedef uint32_t UINT;
typedef int NTSTATUS;
#define STATUS_SUCCESS 0
#define STATUS_NOT_SUPPORTED 1
#define STATUS_INVALID_PARAMETER 2
#define STATUS_UNSUCCESSFUL 3
#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))
static uint32_t fw_wsd_caps;
static BOOL wsd_send(UINT, const void *, UINT, const void *, UINT, int);
#include "obelisk-control.h"

enum fault { NORMAL, BAD_OFFSET, BAD_TOTAL, TRUNCATE, DROP, REFUSE, DISCONNECT };
static enum fault fault;
static uint32_t chunks;
static uint64_t lastToken;

@interface FWPartClient : WsdClient
@end
@implementation FWPartClient
- (void)send:(uint32_t)type payload:(const void *)data len:(uint32_t)n extra:(NSData *)extra
{
    CHECK(type == FW_WSD_CONTROL_PIXELS && n == sizeof(struct fw_control_part) && n + extra.length <= WSD_MAX_PAYLOAD);
    struct fw_control_part part;
    memcpy(&part, data, n);
    CHECK(part.token == lastToken);
    ++chunks;
    if (fault == DISCONNECT) { control_disconnect(); return; }
    if (fault == DROP) return;
    if (part.offset && fault == BAD_OFFSET) --part.offset;
    if (part.offset && fault == BAD_TOTAL) --part.total;
    uint8_t frame[WSD_MAX_PAYLOAD];
    memcpy(frame, &part, n);
    if (extra.length) memcpy(frame + n, extra.bytes, extra.length);
    control_event(frame, part.offset && fault == TRUNCATE ? 8 : n + (UINT)extra.length);
}
@end
static FWPartClient *client;

static BOOL wsd_send(UINT type, const void *msg, UINT len, const void *extra, UINT size, int fd)
{
    CHECK(type == FW_WSD_DRAW_CONTROL && len == sizeof(struct fw_control_request) && !extra && !size && fd == -1);
    const struct fw_control_request *request = msg;
    CHECK(request->token && request->token > lastToken);
    if (lastToken) {
        struct fw_control_part stale = {lastToken, 0, 0};
        control_event(&stale, sizeof(stale));
    }
    lastToken = request->token;
    if (fault == REFUSE) return NO;
    [client handle:type data:msg len:len];
    return YES;
}

int main(void)
{
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
        unsetenv("FINEWINE_MAC_CONTROLS");
        client = [FWPartClient new];
        client.fd = -1;
        CHECK(obeliskdrv_control(NULL) == STATUS_NOT_SUPPORTED);
        fw_wsd_caps = FW_WSD_CAP_CONTROL;
        CHECK(obeliskdrv_control(NULL) == STATUS_SUCCESS);
        uint32_t pixels[240 * 60], previous[240 * 60];
        struct obelisk_control_call req = {(uintptr_t)pixels, 240, 60, 1, 0, 200, 0};
        for (int dark = 0; dark <= 1; ++dark) {
            for (unsigned kind = 1; kind <= MACDRV_CONTROL_TAB_BODY; ++kind) {
                @autoreleasepool {
                    req.kind = kind;
                    req.state = MACDRV_CONTROL_CHECKED | MACDRV_CONTROL_FIRST | (dark ? MACDRV_CONTROL_DARK : 0);
                    memset(pixels, 0x5a, sizeof(pixels));
                    chunks = 0;
                    CHECK(!obeliskdrv_control(&req) && chunks > 1);
                    unsigned painted = 0;
                    for (size_t i = 0; i < ARRAY_SIZE(pixels); ++i) {
                        uint32_t pixel = pixels[i], a = pixel >> 24;
                        CHECK((pixel & 255) <= a && ((pixel >> 8) & 255) <= a && ((pixel >> 16) & 255) <= a);
                        painted += a != 0;
                    }
                    CHECK((painted != 0) == (kind != MACDRV_CONTROL_TAB_BODY));
                    if (kind == MACDRV_CONTROL_PROGRESS_TRACK) {
                        if (!dark) memcpy(previous, pixels, sizeof(pixels));
                        else CHECK(memcmp(previous, pixels, sizeof(pixels)));
                    }
                }
            }
        }
        req.kind = MACDRV_CONTROL_PUSH_BUTTON;
        CHECK(!obeliskdrv_control(&req));
        memcpy(previous, pixels, sizeof(pixels));
        setenv("FINEWINE_MAC_CONTROLS", "0", 1);
        CHECK(!fw_controls_enabled() && obeliskdrv_control(&req) && !memcmp(previous, pixels, sizeof(pixels)));
        unsetenv("FINEWINE_MAC_CONTROLS");
        struct obelisk_control_call bad = req;
        bad.width = UINT32_MAX;
        CHECK(obeliskdrv_control(&bad) == STATUS_INVALID_PARAMETER);
        bad = req; bad.width = bad.height = 4096;
        CHECK(obeliskdrv_control(&bad) == STATUS_INVALID_PARAMETER);
        bad = req; bad.scale = 0;
        CHECK(obeliskdrv_control(&bad) == STATUS_INVALID_PARAMETER);
        bad = req; bad.kind = 21;
        CHECK(obeliskdrv_control(&bad) == STATUS_INVALID_PARAMETER);
        bad = req; bad.state = UINT32_MAX;
        CHECK(obeliskdrv_control(&bad) == STATUS_INVALID_PARAMETER);
        for (fault = BAD_OFFSET; fault <= DISCONNECT; ++fault) {
            memset(pixels, 0x99, sizeof(pixels));
            memcpy(previous, pixels, sizeof(pixels));
            CHECK(obeliskdrv_control(&req) && !memcmp(previous, pixels, sizeof(pixels)));
        }
        CHECK(obeliskdrv_control(&req));
        for (unsigned i = 0; i < ARRAY_SIZE(control_slots); ++i)
            CHECK(!control_slots[i].token && !control_slots[i].pixels);
        puts("fex-controls: PASS 20 light + 20 dark, BGRA, rejection, fragments, timeout, disconnect");
    }
}

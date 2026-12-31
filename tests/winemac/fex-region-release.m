/* SPDX-License-Identifier: LGPL-2.1-or-later
 * A rejected region still owes its producer a reusable swapchain image.
 * Keep the window off screen and the display link stopped: all replies here
 * come synchronously from request handling, not from drawable completion. */
#import <Cocoa/Cocoa.h>
static void pump(NSTimeInterval seconds) __attribute__((unused));
#include "fex-test-window.h"

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "region-release: line %d: %s\n", __LINE__, #x); exit(1); } } while (0)
#define REQUEST(client, type, msg) [client handle:type data:(const uint8_t *)&(msg) len:sizeof(msg)]

@interface RegionClient : TestClient {
    unsigned errors, releases;
    struct wsd_ev_error error;
    struct wsd_ev_release releaseEvent;
}
@end
@implementation RegionClient
- (void)send:(uint32_t)type payload:(const void *)p len:(uint32_t)n extra:(NSData *)extra
{
    CHECK(type != WSD_EV_PRESENTED);
    if (type == WSD_EV_RELEASE) {
        CHECK(n == sizeof(releaseEvent) && !extra.length);
        memcpy(&releaseEvent, p, n);
        ++releases;
    } else if (type == WSD_EV_ERROR) {
        CHECK(n == sizeof(error) && !extra.length);
        memcpy(&error, p, n);
        ++errors;
    }
}
- (void)expectError:(int)code dropped:(const struct wsd_present *)image
{
    CHECK(errors == (code != 0));
    if (code) CHECK(error.request_type == WSD_PRESENT_REGION && error.code == code);
    CHECK(releases == (image != NULL));
    if (image) {
        CHECK(!releaseEvent.shown && releaseEvent.buffer_id == image->buffer_id);
        CHECK(releaseEvent.serial == image->serial);
    }
    errors = releases = 0;
}
@end

static RegionClient *producer(uint32_t bufferId)
{
    RegionClient *client = [RegionClient new];
    client.windows = [NSMutableDictionary dictionary];
    client.buffers = [NSMutableDictionary dictionary];
    [g_clients addObject:client];

    /* Give the real attachment path a page of shared memory, not a file. */
    char name[32];
    snprintf(name, sizeof(name), "/fw-region-%d", getpid());
    int fd = shm_open(name, O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(fd >= 0 && !shm_unlink(name));
    struct wsd_buffer_attach attach = { .buffer_id = bufferId, .width = 64, .height = 64,
        .stride = 256, .format = WSD_FMT_BGRA8, .size = 256 * 64 };
    CHECK(!ftruncate(fd, attach.size));
    client.fdQueue = [NSMutableArray arrayWithObject:@(fd)];
    REQUEST(client, WSD_BUFFER_ATTACH, attach);
    CHECK(client.buffers[@(bufferId)].texture);
    [client expectError:0 dropped:NULL];
    return client;
}

static void check_child(WsdWindow *root, WsdWindow *plane, RegionClient *client, const struct fw_child *child)
{
    const struct wsd_present_region *r = &child->region;
    [client expectError:0 dropped:NULL];
    CHECK(root.overlay == plane && plane.client == client && plane.childId == r->present.window_id);
    CHECK(plane.pendingBuffer == client.buffers[@(r->present.buffer_id)] && plane.pendingSerial == r->present.serial);
    CHECK(NSEqualRects(root.overlayPx, NSMakeRect(r->x, r->y, r->width, r->height)));
    CHECK(!plane.layer.hidden && plane.layer.superlayer == root.view.layer);
}

int main(void)
{
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];
        g_clients = [NSMutableSet set];
        g_dev = MTLCreateSystemDefaultDevice();
        CHECK(g_dev);
        RegionClient *owner = producer(7), *presenter = producer(9);
        struct wsd_window_create create = {1, 160, 120, WSD_STYLE_BORDERLESS | WSD_STYLE_NOACTIVATE};
        REQUEST(owner, WSD_WINDOW_CREATE, create);
        WsdWindow *root = owner.windows[@1];
        CHECK(root.window && !root.window.visible);
        [root.link invalidate];
        struct fw_child child = {
            .target = { .cookie = 0x100000001, .root = 0x10040, .slot = 1 },
            .region = { .present = { .window_id = 0x10042, .buffer_id = 9, .serial = 41 },
                        .x = 3, .y = 5, .width = 64, .height = 64 },
            .op = FW_CHILD_PRESENT, .visible = 1
        };
        REQUEST(owner, FW_WSD_EXPORT, child.target);
        [owner expectError:0 dropped:NULL];
        REQUEST(presenter, FW_WSD_CHILD, child);
        WsdWindow *plane = root.overlay;
        check_child(root, plane, presenter, &child);

        struct wsd_present_region region = {
            .present = { .window_id = 1, .buffer_id = 7, .serial = 0x10000002a },
            .x = 10, .y = 20, .width = 96, .height = 80
        };
        REQUEST(owner, WSD_PRESENT_REGION, region);
        [owner expectError:-EBUSY dropped:&region.present];
        check_child(root, plane, presenter, &child);

        struct wsd_present_region invalid = region;
        invalid.present.buffer_id = 9; /* attached only on the other connection */
        REQUEST(owner, WSD_PRESENT_REGION, invalid);
        [owner expectError:-EBUSY dropped:NULL];
        check_child(root, plane, presenter, &child);
        struct wsd_present_region remove = region;
        remove.width = remove.height = 0; /* even a valid buffer ID must be ignored */
        REQUEST(owner, WSD_PRESENT_REGION, remove);
        [owner expectError:-EBUSY dropped:NULL];
        check_child(root, plane, presenter, &child);

        child.op = FW_CHILD_DETACH;
        REQUEST(presenter, FW_WSD_CHILD, child);
        [presenter expectError:0 dropped:&child.region.present];
        CHECK(!root.overlay);
        [owner expectError:0 dropped:NULL];
        REQUEST(owner, WSD_PRESENT_REGION, invalid);
        [owner expectError:-ENOENT dropped:NULL];
        CHECK(!root.overlay);

        ++region.present.serial;
        REQUEST(owner, WSD_PRESENT_REGION, region);
        [owner expectError:0 dropped:NULL];
        CHECK(root.overlay.client == owner && !root.overlay.childId);
        CHECK(root.overlay.pendingBuffer == owner.buffers[@7] && root.overlay.pendingSerial == region.present.serial);
        REQUEST(owner, WSD_PRESENT_REGION, remove);
        [owner expectError:0 dropped:&region.present];
        CHECK(!root.overlay);

        struct wsd_window destroy = {1};
        REQUEST(owner, WSD_WINDOW_DESTROY, destroy);
        [owner expectError:0 dropped:NULL];
        CHECK(!owner.windows[@1] && owner.buffers[@7].texture);
        ++region.present.serial;
        REQUEST(owner, WSD_PRESENT_REGION, region);
        [owner expectError:-ENOENT dropped:&region.present];
        [presenter expectError:0 dropped:NULL];
        puts("region-release: contested and stale images returned, child preserved, plane reclaimed");
        return 0;
    }
}

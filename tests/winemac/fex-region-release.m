/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Each presenter owns an independent mailbox and buffer namespace.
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
- (void)expectRequest:(uint32_t)type error:(int)code dropped:(const struct wsd_present *)image
{
    CHECK(errors == (code != 0));
    if (code) CHECK(error.request_type == type && error.code == code);
    CHECK(releases == (image != NULL));
    if (image) {
        CHECK(!releaseEvent.shown && releaseEvent.buffer_id == image->buffer_id);
        CHECK(releaseEvent.serial == image->serial);
    }
    errors = releases = 0;
}
- (void)expectDrop:(const struct wsd_present *)image
{
    [self expectRequest:0 error:0 dropped:image];
}
@end

static void attach_image(RegionClient *client, uint32_t bufferId)
{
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
    [client expectDrop:NULL];
}

static RegionClient *producer(uint32_t bufferId)
{
    RegionClient *client = [RegionClient new];
    client.fd = -1;
    client.windows = [NSMutableDictionary dictionary];
    client.buffers = [NSMutableDictionary dictionary];
    [g_clients addObject:client];
    attach_image(client, bufferId);
    return client;
}

static void check_child(WsdWindow *root, WsdWindow *plane, RegionClient *client, const struct fw_child *child)
{
    const struct wsd_present_region *r = &child->region;
    [client expectDrop:NULL];
    CHECK(plane && [root childPlane:r->present.window_id] == plane && plane.client == client);
    CHECK(plane.pendingBuffer == client.buffers[@(r->present.buffer_id)] && plane.pendingSerial == r->present.serial);
    CHECK(NSEqualRects(plane.overlayPx, NSMakeRect(r->x, r->y, r->width, r->height)));
    CHECK(plane.layer.hidden == !child->visible && plane.layer.superlayer == root.view.layer);
    WsdScale s = [root clientScale];
    CGRect frame = plane.layer.frame;
    CHECK(CGRectGetMinX(frame) * s.x == r->x);
    CHECK((root.view.bounds.size.height - CGRectGetMaxY(frame)) * s.y == r->y);
    CHECK(frame.size.width * s.x == r->width && frame.size.height * s.y == r->height);
}

static void check_limit(WsdWindow *root, RegionClient *owner, struct fw_child child)
{
    RegionClient *clients[WSD_MAX_WINDOWS + 1];
    const uint32_t first = child.region.present.window_id;
    child.op = FW_CHILD_PRESENT;
    for (unsigned i = 0; i <= WSD_MAX_WINDOWS; ++i) {
        clients[i] = producer(child.region.present.buffer_id);
        child.region.present.window_id = first + i;
        REQUEST(clients[i], FW_WSD_CHILD, child);
        if (i < WSD_MAX_WINDOWS) check_child(root, [root childPlane:first + i], clients[i], &child);
    }
    RegionClient *last = clients[WSD_MAX_WINDOWS];
    [last expectRequest:FW_WSD_CHILD error:-ENOSPC dropped:&child.region.present];
    CHECK(![root childPlane:child.region.present.window_id]);
    struct fw_child detach = child;
    detach.op = FW_CHILD_DETACH;
    detach.region.present.window_id = first;
    REQUEST(clients[0], FW_WSD_CHILD, detach);
    [clients[0] expectDrop:&detach.region.present];
    REQUEST(last, FW_WSD_CHILD, child);
    check_child(root, [root childPlane:child.region.present.window_id], last, &child);

    struct wsd_window destroy = {root.windowId};
    REQUEST(owner, WSD_WINDOW_DESTROY, destroy);
    CHECK(!root.childPlanes.count && !root.window);
    [clients[0] expectDrop:NULL];
    for (unsigned i = 1; i <= WSD_MAX_WINDOWS; ++i) [clients[i] expectDrop:&child.region.present];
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
        [owner expectDrop:NULL];
        REQUEST(presenter, FW_WSD_CHILD, child);
        WsdWindow *plane = [root childPlane:child.region.present.window_id];
        check_child(root, plane, presenter, &child);

        /* A different socket cannot move, detach or take over this HWND, even
         * with an identically numbered image. The root slot alone is not a key. */
        RegionClient *other = producer(9);
        struct fw_child sibling = child;
        sibling.region.x = 80;
        sibling.region.present.serial = 61;
        REQUEST(other, FW_WSD_CHILD, sibling);
        [other expectRequest:FW_WSD_CHILD error:-EBUSY dropped:&sibling.region.present];
        sibling.op = FW_CHILD_LAYOUT;
        REQUEST(other, FW_WSD_CHILD, sibling);
        sibling.op = FW_CHILD_DETACH;
        REQUEST(other, FW_WSD_CHILD, sibling);
        [other expectDrop:NULL];
        check_child(root, plane, presenter, &child);
        sibling.op = FW_CHILD_PRESENT;
        ++sibling.region.present.window_id;
        ++sibling.target.cookie;
        REQUEST(other, FW_WSD_CHILD, sibling);
        [other expectRequest:FW_WSD_CHILD error:-ENOENT dropped:&sibling.region.present];
        --sibling.target.cookie;
        REQUEST(other, FW_WSD_CHILD, sibling);
        WsdWindow *second = [root childPlane:sibling.region.present.window_id];
        check_child(root, second, other, &sibling);
        CHECK(second != plane && second.pendingBuffer != plane.pendingBuffer);

        child.op = FW_CHILD_LAYOUT;
        child.visible = 0;
        REQUEST(presenter, FW_WSD_CHILD, child);
        check_child(root, plane, presenter, &child);
        check_child(root, second, other, &sibling);
        child.visible = 1;
        child.region.y += 8;
        child.region.width -= 16;
        REQUEST(presenter, FW_WSD_CHILD, child);
        [root.window setContentSize:NSMakeSize(200, 140)];
        [root sendResize];
        check_child(root, plane, presenter, &child);
        check_child(root, second, other, &sibling);

        attach_image(presenter, 10);
        struct wsd_present replaced = child.region.present;
        child.op = FW_CHILD_PRESENT;
        child.region.present.buffer_id = 10;
        ++child.region.present.serial;
        REQUEST(presenter, FW_WSD_CHILD, child);
        [presenter expectDrop:&replaced];
        check_child(root, plane, presenter, &child);
        check_child(root, second, other, &sibling);

        struct wsd_present_region region = {
            .present = { .window_id = 1, .buffer_id = 7, .serial = 0x10000002a },
            .x = 10, .y = 20, .width = 96, .height = 80
        };
        REQUEST(owner, WSD_PRESENT_REGION, region);
        [owner expectDrop:NULL];
        CHECK(root.overlay.client == owner && !root.overlay.childId);
        CHECK(root.overlay.pendingBuffer == owner.buffers[@7] && root.overlay.pendingSerial == region.present.serial);
        NSArray *layers = root.view.layer.sublayers;
        CHECK([layers indexOfObjectIdenticalTo:root.overlay.layer] < [layers indexOfObjectIdenticalTo:plane.layer]);
        CHECK([layers indexOfObjectIdenticalTo:plane.layer] < [layers indexOfObjectIdenticalTo:second.layer]);
        check_child(root, plane, presenter, &child);

        struct wsd_present_region invalid = region;
        invalid.present.buffer_id = 9; /* attached only on the other connection */
        REQUEST(owner, WSD_PRESENT_REGION, invalid);
        [owner expectRequest:WSD_PRESENT_REGION error:-ENOENT dropped:NULL];
        CHECK(root.overlay.pendingSerial == region.present.serial);
        check_child(root, plane, presenter, &child);
        struct wsd_present_region remove = region;
        remove.width = remove.height = 0; /* even a valid buffer ID must be ignored */
        REQUEST(owner, WSD_PRESENT_REGION, remove);
        [owner expectDrop:&region.present];
        CHECK(!root.overlay);
        check_child(root, second, other, &sibling);
        [other close];
        [other expectDrop:&sibling.region.present];
        CHECK(!second.layer.superlayer && ![root childPlane:sibling.region.present.window_id]);
        check_child(root, plane, presenter, &child);

        child.op = FW_CHILD_DETACH;
        REQUEST(presenter, FW_WSD_CHILD, child);
        [presenter expectDrop:&child.region.present];
        CHECK(!root.childPlanes.count && !plane.layer.superlayer);
        [owner expectDrop:NULL];
        REQUEST(owner, WSD_PRESENT_REGION, invalid);
        [owner expectRequest:WSD_PRESENT_REGION error:-ENOENT dropped:NULL];
        CHECK(!root.overlay);

        ++region.present.serial;
        REQUEST(owner, WSD_PRESENT_REGION, region);
        [owner expectDrop:NULL];
        CHECK(root.overlay.client == owner && !root.overlay.childId);
        CHECK(root.overlay.pendingBuffer == owner.buffers[@7] && root.overlay.pendingSerial == region.present.serial);
        REQUEST(owner, WSD_PRESENT_REGION, remove);
        [owner expectDrop:&region.present];
        CHECK(!root.overlay);

        check_limit(root, owner, child);
        [owner expectDrop:NULL];
        CHECK(!owner.windows[@1] && owner.buffers[@7].texture);
        ++region.present.serial;
        REQUEST(owner, WSD_PRESENT_REGION, region);
        [owner expectRequest:WSD_PRESENT_REGION error:-ENOENT dropped:&region.present];
        [presenter expectDrop:NULL];
        puts("region-release: independent children, stable layout, ownership, limits and releases passed");
        return 0;
    }
}

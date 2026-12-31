/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Exercise the actual WSD handler, 0130 apply: and event delivery. Only
 * createPanel is replaced: these Foundation objects never open a window. */
#define main wsd_entry_point
#import "wsd.m"
#undef main
#include <assert.h>

@interface ProgressWidget : NSObject
@property BOOL hidden, enabled, animating, closed, refuse;
@property(getter=isVisible) BOOL visible;
@property(getter=isIndeterminate) BOOL indeterminate;
@property double minValue, maxValue, doubleValue;
@property NSWindowLevel level;
@property(weak) id delegate;
@property(copy) NSString *title, *stringValue;
@end
@implementation ProgressWidget
- (id)contentView { return self; }
- (void)layoutSubtreeIfNeeded {}
- (NSSize)fittingSize { return NSZeroSize; }
- (void)setContentSize:(NSSize)size {}
- (void)center {}
- (void)startAnimation:(id)sender { self.animating = YES; }
- (void)stopAnimation:(id)sender { self.animating = NO; }
- (void)orderFrontRegardless { self.visible = !self.refuse; }
- (void)orderOut:(id)sender { self.visible = NO; }
- (void)close { assert(!self.delegate && !self.closed); self.closed = YES; }
@end

@interface ProgressProbe : WineProgress
@property(strong) ProgressWidget *window, *label, *indicator, *button;
@end
@implementation ProgressProbe
- (void)createPanel
{
    panel = (id)self.window;
    panel.delegate = self;
    titleField = (id)(self.label = [ProgressWidget new]);
    textField = (id)[ProgressWidget new];
    detailField = (id)[ProgressWidget new];
    bar = (id)(self.indicator = [ProgressWidget new]);
    if (flags & MACDRV_PROGRESS_CANCEL) cancelButton = (id)(self.button = [ProgressWidget new]);
}
@end

@interface ProgressClient : WsdClient
@property BOOL refuse, blocked;
@property int reader;
@property(strong) ProgressProbe *last;
@end
@implementation ProgressClient
- (instancetype)init
{
    if ((self = [super init])) {
        int fds[2];
        assert(!pipe(fds));
        self.reader = fds[0];
        self.fd = fds[1];
        assert(fcntl(self.reader, F_SETFL, O_NONBLOCK) == 0);
        self.outbuf = [NSMutableData data];
    }
    return self;
}
- (void)flush { if (!self.blocked) [super flush]; }
- (WineProgress *)newProgressPanel
{
    self.last = [ProgressProbe new];
    self.last.window = [ProgressWidget new];
    self.last.window.refuse = self.refuse;
    return self.last;
}
- (void)expect:(uint32_t)status token:(uint64_t)token
{
    struct { struct wsd_hdr header; struct fw_progress_event event; } reply;
    assert(read(self.reader, &reply, sizeof(reply)) == sizeof(reply));
    assert(reply.header.type == FW_WSD_PROGRESS_EVENT && reply.header.len == sizeof(reply.event));
    assert(reply.event.status == status && reply.event.token == token && !reply.event.reserved);
    if (status == FW_PROGRESS_SHOWN) assert(self.last.window.visible);
}
- (void)expectSilence
{
    char b;
    assert(read(self.reader, &b, 1) < 0 && errno == EAGAIN);
}
@end

struct message {
    struct fw_progress key;
    struct macdrv_progress_request request;
    UniChar title[8], cancel[8];
};
#define OFFSET(field) (offsetof(struct message, field) - sizeof(struct fw_progress))
static const struct message begin = {
    .key.token = 0x123400000005ull,
    .request = {.size = sizeof(struct message) - sizeof(struct fw_progress), .title = OFFSET(title),
                .flags = MACDRV_PROGRESS_FINEWINE_ICON | MACDRV_PROGRESS_INDETERMINATE},
    .title = {0x66f4, 0x65b0, '&', 0x03b2, 0xd83d, 0xdef0}, .cancel = {'&', 0x0394, '&', '&'}
};
static void sendRequest(ProgressClient *client, uint32_t op, struct message msg)
{
    uint8_t frame[sizeof(msg) + 1];
    memcpy(frame + 1, &msg, sizeof(msg)); /* not necessarily aligned */
    [client handle:op data:frame + 1 len:op == FW_WSD_PROGRESS_END ? sizeof(msg.key) : sizeof(msg)];
}

static void checkLifetime(void)
{
    ProgressClient *a = [ProgressClient new], *b = [ProgressClient new];
    const uint64_t token = begin.key.token;
    struct message m = begin;
    sendRequest(a, FW_WSD_PROGRESS_BEGIN, begin);
    [a expect:FW_PROGRESS_SHOWN token:token];
    assert([a.last.label.stringValue isEqualToString:@"\u66f4\u65b0&\u03b2\U0001f6f0"]);
    assert(a.last.indicator.animating && !a.last.button);
    /* IProgressDialog can supply all three lines only after Start. */
    m.request.flags |= MACDRV_PROGRESS_CANCEL;
    m.request.cancel = OFFSET(cancel);
    m.request.title = m.request.text = m.request.detail = OFFSET(title) + 6 * sizeof(UniChar);
    sendRequest(b, FW_WSD_PROGRESS_BEGIN, m);
    [b expect:FW_PROGRESS_SHOWN token:token];
    assert(b.last.label.hidden && !b.last.label.stringValue.length);
    assert([b.last.button.title isEqualToString:@"\u0394&"]);
    m.request.title = OFFSET(title);
    m.request.text = m.request.detail = m.request.cancel = 0;
    sendRequest(b, FW_WSD_PROGRESS_UPDATE, m);
    assert(!b.last.label.hidden && [b.last.label.stringValue isEqualToString:a.last.label.stringValue]);
    assert([b.last.button.title isEqualToString:@"\u0394&"]);
    [b.last cancel:nil];
    [b.last cancel:nil];
    [b expect:FW_PROGRESS_CANCELLED token:token];
    [b expectSilence];
    assert(b.last.window.visible && b.progressPanels.count == 1);

    m.request.title = m.request.cancel = 0;
    m.request.flags = MACDRV_PROGRESS_HIDDEN;
    m.request.value = 20;
    m.request.max = 11;
    sendRequest(a, FW_WSD_PROGRESS_UPDATE, m);
    assert(!a.last.window.visible && !a.last.indicator.animating && a.last.indicator.doubleValue == 11);
    assert(a.last.label.stringValue.length == 6);
    m.request.flags = 0;
    sendRequest(a, FW_WSD_PROGRESS_UPDATE, m);
    assert(a.last.window.visible);
    sendRequest(a, FW_WSD_PROGRESS_END, m);
    sendRequest(a, FW_WSD_PROGRESS_END, m);
    sendRequest(a, FW_WSD_PROGRESS_UPDATE, m);
    assert(!a.progressPanels.count && a.last.window.closed && b.last.window.visible);
    [a expectSilence];
    [b.last windowWillClose:[NSNotification notificationWithName:NSWindowWillCloseNotification object:b.last.window]];
    [b expect:FW_PROGRESS_FAILED token:token];
    sendRequest(b, FW_WSD_PROGRESS_UPDATE, m);
    assert(!b.progressPanels.count && !b.last.indicator.animating);
    [b expectSilence];
    sendRequest(a, FW_WSD_PROGRESS_BEGIN, begin);
    m.key.token++;
    sendRequest(a, FW_WSD_PROGRESS_BEGIN, m);
    assert(a.progressPanels.count == 2);
    NSArray *open = a.progressPanels.allValues;
    [a close];
    [b close];
    assert(!a.progressPanels.count);
    for (ProgressProbe *p in open) assert(p.window.closed && !p.indicator.animating);
    close(a.reader);
    close(b.reader);
}

static void checkRefusals(void)
{
    ProgressClient *c = [ProgressClient new];
    for (unsigned i = 0; i < 10; ++i) {
        struct message m = begin;
        switch (i) {
        case 0: m.key.token = 0; break;
        case 1: m.request.size--; break;
        case 2: m.request.title = 2; break;
        case 3: m.request.text = OFFSET(title) + 1; break;
        case 4: m.request.detail = UINT32_MAX - 1; break;
        case 5: m.request.cancel = m.request.size - 2; m.cancel[7] = 'x'; break;
        case 6: m.request.flags |= MACDRV_PROGRESS_HIDDEN; break;
        case 7: m.request.flags |= MACDRV_PROGRESS_CANCEL; break;
        case 8: m.request.icon_bits = 1; break;
        case 9: m.request.flags |= 0x8000; break;
        }
        sendRequest(c, FW_WSD_PROGRESS_BEGIN, m);
        [c expect:FW_PROGRESS_FAILED token:m.key.token];
        assert(!c.last && !c.progressPanels.count);
    }
    c.refuse = YES;
    sendRequest(c, FW_WSD_PROGRESS_BEGIN, begin);
    [c expect:FW_PROGRESS_FAILED token:begin.key.token];
    assert(c.last.window.closed && !c.progressPanels.count);
    c.refuse = NO;
    close(c.fd);
    c.fd = -1; /* actual failed write during SHOWN */
    sendRequest(c, FW_WSD_PROGRESS_BEGIN, begin);
    assert(c.dead && !c.progressPanels.count && c.last.window.closed);
    close(c.reader);
}

int main(void)
{
    @autoreleasepool {
        checkLifetime();
        checkRefusals();
        ProgressClient *stuck = [ProgressClient new], *drained = [ProgressClient new];
        stuck.blocked = drained.blocked = YES;
        sendRequest(stuck, FW_WSD_PROGRESS_BEGIN, begin);
        sendRequest(drained, FW_WSD_PROGRESS_BEGIN, begin);
        drained.blocked = NO;
        [drained flush];
        [drained expect:FW_PROGRESS_SHOWN token:begin.key.token];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (FW_PROGRESS_TIMEOUT_MS + 100) * NSEC_PER_MSEC),
                       dispatch_get_main_queue(), ^{
            assert(stuck.last.window.closed && !stuck.progressPanels.count);
            assert(drained.last.window.visible && drained.progressPanels.count == 1);
            [stuck close]; [drained close];
            close(stuck.reader); close(drained.reader);
            assert(!NSApp);
            puts("fex-progress: translated fields, lifecycle, validation and delivery passed");
            exit(0);
        });
    }
    dispatch_main();
}

/* Check geometry only. A Metal layer can take hits even where its alpha is zero.
 * No clicks or screen capture. */
#import <AppKit/AppKit.h>

static int hit(NSInteger number, NSInteger above, CGRect rect, int x, int y)
{
    NSPoint pt = NSMakePoint(rect.origin.x + x * rect.size.width / 640,
                             NSMaxY(NSScreen.screens.firstObject.frame) - rect.origin.y - y * rect.size.height / 480);
    return [NSWindow windowNumberAtPoint:pt belowWindowWithWindowNumber:above] == number;
}

int main(int argc, char **argv)
{
    if (argc != 2) return 2;
    [NSApplication sharedApplication];
    pid_t pid = atoi(argv[1]);
    /* Initial, shown on the left, moved and resized, hidden, shown again, destroyed.
     * The far right point falls outside the old size even after the move. */
    const int expected[] = {0, 1, 6, 0, 6, 0};
    int step = 0, last = -1;
    NSInteger host = 0;
    for (int i = 0; i < 400; i++) @autoreleasepool
    {
        NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, 0));
        /* The list is front to back. Start just above the host so an overlapping
         * window doesn't look like a transparent region in the host. */
        NSInteger previous = 0;
        for (NSDictionary *w in windows)
        {
            NSInteger above = previous;
            NSInteger number = [w[(__bridge id)kCGWindowNumber] integerValue];
            previous = number;
            if ([w[(__bridge id)kCGWindowOwnerPID] intValue] != pid) continue;
            CGRect rect;
            if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(__bridge id)kCGWindowBounds], &rect) ||
                rect.size.width < 300 || (host && host != number) || !hit(number, above, rect, 80, 12)) continue;
            host = number;
            int mask = hit(number, above, rect, 80, 90) | hit(number, above, rect, 340, 310) << 1 |
                       hit(number, above, rect, 580, 420) << 2 | hit(number, above, rect, 40, 440) << 3;
            if (last != mask) fprintf(stderr, "host hit regions: %d\n", mask);
            last = mask;
            if (mask == expected[step] && ++step == sizeof(expected) / sizeof(expected[0])) return 0;
            break;
        }
        [NSThread sleepForTimeInterval:0.05];
    }
    fprintf(stderr, "host: missing step %d (wanted %d, last %d)\n", step, expected[step], last);
    return 1;
}

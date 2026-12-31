/* SPDX-License-Identifier: LGPL-2.1-or-later
 * In-process WSD tests. Compile against a prepared WSD source tree. */
#pragma once
#include <dlfcn.h>
#define main wsd_entry_point
#import "wsd.m"
#undef main

@interface TestClient : WsdClient
@end
@implementation TestClient
- (void)send:(uint32_t)type payload:(const void *)p len:(uint32_t)n extra:(NSData *)extra {}
@end

static void pump(NSTimeInterval seconds)
{
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (until.timeIntervalSinceNow > 0) {
        NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until
                               inMode:NSDefaultRunLoopMode dequeue:YES];
        if (event) [NSApp sendEvent:event];
        [NSApp updateWindows];
    }
}

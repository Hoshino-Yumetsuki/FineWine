/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Offscreen only. WSD_SRC is a staged, patched wsd directory.
 * work=$(mktemp -d)
 * clang -fno-objc-arc -I runtime-extras/mac-host tests/winemac/application-identity.m -framework Cocoa -o "$work/mrc"
 * clang -fobjc-arc -I "$WSD_SRC" tests/winemac/application-identity.m "$WSD_SRC/FineWineMacHost.m" \
 *   -framework Cocoa -framework Metal -framework MetalFX -framework QuartzCore -framework Carbon -framework AudioToolbox \
 *   -framework CoreAudio -framework IOKit -Wno-deprecated-declarations -o "$work/arc"
 * "$work/mrc" && "$work/arc"
 */
#import <Cocoa/Cocoa.h>
#include <dlfcn.h>
#include <stdio.h>

/* Exercise the public fallback without registering or renaming a Dock app. */
#define dlsym(handle, symbol) NULL
#import "FineWineMacIdentity.h"
#undef dlsym

#define CHECK(test) do { if (!(test)) { fprintf(stderr, "identity:%d failed: %s\n", __LINE__, #test); return 1; } } while (0)

static CGImageRef picture(int side, BOOL tile)
{
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(NULL, side, side, 8, 0, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    CGContextSetRGBFillColor(ctx, 1, 0, 0, 1);
    CGContextFillRect(ctx, tile ? CGRectMake(0, 0, side, side) : CGRectMake(0, 0, side / 2, side / 4));
    CGImageRef image = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return image;
}

static BOOL red(NSBitmapImageRep *rep, int x, int y)
{
    NSColor *c = [[rep colorAtX:x y:y] colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    /* The calibrated RGB plate is colour-matched on conversion back to sRGB. */
    return c.alphaComponent > 0.95 && c.redComponent > 0.9 && c.greenComponent < 0.2 && c.blueComponent < 0.2;
}

static int check_icons(void)
{
    CHECK(!FWMacApplicationIcon(@[]));
    CGImageRef small = picture(16, NO), large = picture(128, YES);
    NSArray *group = @[(__bridge id)small, (__bridge id)large];
    CGImageRelease(small);
    CGImageRelease(large);
    setenv("FINEWINE_MAC_ICONS", "0", 1);
    NSImage *raw = FWMacApplicationIcon(group);
    CHECK(raw.representations.count == 2 && raw.size.width == 128 && raw.size.height == 128);
    unsetenv("FINEWINE_MAC_ICONS");
    NSImage *styled = FWMacApplicationIcon(group);
    int sides[] = {1024, 512, 256, 128, 64, 32, 16};
    CHECK(styled.representations.count == sizeof(sides) / sizeof(*sides));
    for (NSUInteger i = 0; i < styled.representations.count; ++i)
    {
        NSImageRep *rep = styled.representations[i];
        CHECK(rep.pixelsWide == sides[i] && rep.pixelsHigh == sides[i]);
    }
    NSBitmapImageRep *tile = (NSBitmapImageRep *)styled.representations.firstObject;
    CHECK([tile colorAtX:0 y:0].alphaComponent < 0.01);
    CHECK(red(tile, 512, 512) && red(tile, 144, 512));
    NSImage *padded = FWMacApplicationIcon(@[group[0]]);
    NSBitmapImageRep *plate = (NSBitmapImageRep *)padded.representations.firstObject;
    CHECK(red(plate, 512, 512)); /* non-square artwork recentered from the corner */
    CHECK([plate colorAtX:144 y:512].alphaComponent > 0.95 && !red(plate, 144, 512));
    return 0;
}

#if __has_feature(objc_arc)
/* Drive the real APP_ICON decoder and focus policy, with only the application
 * and the window's visibility/key getters replaced. No socket or window server. */
@interface IdentityApp : NSObject
@property(nonatomic, strong) NSImage *applicationIconImage;
@property(nonatomic, readonly) NSUInteger iconWrites;
@property(strong) NSWindow *keyWindow;
@property(strong) NSMenu *mainMenu, *windowsMenu;
@end
@implementation IdentityApp
- (void)setApplicationIconImage:(NSImage *)image
{
    _applicationIconImage = image;
    ++_iconWrites;
}
@end
@interface IdentityWindow : NSObject
@property(getter=isVisible) BOOL visible;
@property(getter=isKeyWindow) BOOL keyWindow;
@property BOOL canBecomeKeyWindow;
@end
@implementation IdentityWindow
@end
static IdentityApp *testApp;
#undef NSApp
#define NSApp ((NSApplication *)testApp)
#define main wsd_entry_point
#import "wsd.m"
#undef main

static int send_icon(WsdClient *client, uint32_t bgra)
{
    struct wsd_app_icon msg = {.width = 16, .height = 16, .stride = 64, .offset = 8, .size = 1024};
    uint32_t pixels[256];
    for (int i = 0; i < 256; ++i) pixels[i] = bgra;
    FILE *f = tmpfile();
    CHECK(f && pwrite(fileno(f), pixels, sizeof(pixels), msg.offset) == sizeof(pixels));
    int fd = dup(fileno(f));
    fclose(f);
    CHECK(fd >= 0);
    [client.fdQueue addObject:@(fd)];
    [client handle:WSD_APP_ICON data:(const uint8_t *)&msg len:sizeof(msg)];
    CHECK(!client.fdQueue.count);
    return 0;
}

static int check_wsd(void)
{
    testApp = [IdentityApp new];
    make_menu();
    CHECK([NSProcessInfo.processInfo.processName isEqual:@"Example 文档"]);
    CHECK([testApp.mainMenu.itemArray.firstObject.submenu.title isEqual:@"Example 文档"]);
    WsdClient *client = [WsdClient new];
    client.fdQueue = [NSMutableArray array];
    client.windows = [NSMutableDictionary dictionary];
    @autoreleasepool { CHECK(!send_icon(client, 0xffff0000)); }
    CHECK(!testApp.applicationIconImage);
    WsdWindow *window = [WsdWindow new];
    IdentityWindow *native = [IdentityWindow new];
    window.window = (NSWindow *)native;
    client.windows[@1] = window;
    native.visible = YES;
    [client updateAppIcon];
    CHECK(!testApp.applicationIconImage); /* no-activate helper */
    native.canBecomeKeyWindow = YES;
    [client updateAppIcon];
    NSImage *first = testApp.applicationIconImage;
    CHECK(first.representations.count == 7);
    CHECK(red((NSBitmapImageRep *)first.representations.firstObject, 512, 512));
    [client updateAppIcon];
    CHECK(testApp.applicationIconImage == first && testApp.iconWrites == 1);
    testApp.keyWindow = (NSWindow *)[IdentityWindow new];
    CHECK(!send_icon(client, 0xff0000ff));
    CHECK(testApp.applicationIconImage == first); /* another client has focus */
    native.keyWindow = YES;
    testApp.keyWindow = window.window;
    [client updateAppIcon];
    NSBitmapImageRep *next = (NSBitmapImageRep *)testApp.applicationIconImage.representations.firstObject;
    CHECK(next.pixelsWide == 1024 && [next colorAtX:512 y:512].blueComponent > 0.9);
    CHECK(!send_icon(client, 0xffff0000)); /* late update on the key window */
    CHECK(red((NSBitmapImageRep *)testApp.applicationIconImage.representations.firstObject, 512, 512));

    /* The Dock follows clients, not individual windows. Restoring an older
     * client's cached icon must still write it after a switch. */
    NSImage *latest = testApp.applicationIconImage;
    NSUInteger writes = testApp.iconWrites;
    [client updateAppIcon];
    CHECK(testApp.iconWrites == writes);
    WsdClient *other = [WsdClient new];
    other.programIcon = first;
    WsdWindow *second = [WsdWindow new];
    IdentityWindow *otherNative = [IdentityWindow new];
    second.window = (NSWindow *)otherNative;
    other.windows = [@{@1: second} mutableCopy];
    native.keyWindow = NO;
    otherNative.keyWindow = YES;
    testApp.keyWindow = second.window;
    [other updateAppIcon];
    CHECK(testApp.applicationIconImage == first && testApp.iconWrites == writes + 1);
    otherNative.keyWindow = NO;
    native.keyWindow = YES;
    testApp.keyWindow = window.window;
    [client updateAppIcon];
    CHECK(testApp.applicationIconImage == latest && testApp.iconWrites == writes + 2);
    return 0;
}
#endif

int main(void)
{
    @autoreleasepool {
        setenv("FINEWINE_PROGRAM_NAME", "Example 文档", 1);
        unsetenv("MTL_HUD_ENABLED");
        NSString *original = NSProcessInfo.processInfo.processName;
        FWMacSetProgramName(nil);
        FWMacSetProgramName(@"");
        CHECK([NSProcessInfo.processInfo.processName isEqual:original]);
        FWMacSetProgramName(@"Sample 123 测试");
        CHECK([NSProcessInfo.processInfo.processName isEqual:@"Sample 123 测试"]);
        NSProcessInfo.processInfo.processName = @"Before registration";
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2];
        while ([NSProcessInfo.processInfo.processName isEqual:@"Before registration"] && deadline.timeIntervalSinceNow > 0)
            [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        CHECK([NSProcessInfo.processInfo.processName isEqual:@"Sample 123 测试"]);
        CHECK(!check_icons());
#if __has_feature(objc_arc)
        CHECK(!check_wsd());
        puts("application-identity: ARC + WSD APP_ICON ok");
#else
        puts("application-identity: MRC ok");
#endif
    }
    return 0;
}

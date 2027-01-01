#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Test prepared WSD and Wine sources without AppKit, devices, Wine or a display.

python3 -IB tests/runtime/fex-x64-input.py /prepared/wsd /prepared/wine
For window ownership, also run tests/winemac/run-fex-cursor.sh with those paths.
"""

import argparse
import os
from pathlib import Path
import subprocess
import tempfile


HOST = r'''
#import <Foundation/Foundation.h>
#include <assert.h>
#include <string.h>
#include <stdlib.h>
#define LOG(...) ((void)0)
typedef int CGError;
typedef unsigned NSEventModifierFlags;
enum { kCGErrorSuccess, kCGEventSourceStateHIDSystemState };
enum { kVK_Shift, kVK_RightShift, kVK_Control, kVK_RightControl, kVK_Option, kVK_RightOption,
       kVK_Command, kVK_RightCommand, kVK_CapsLock, kVK_Function };
enum { NX_DEVICELALTKEYMASK = 1, NX_DEVICERALTKEYMASK = 2, NSEventModifierFlagOption = 4,
       NX_DEVICELSHIFTKEYMASK = 8, NX_DEVICERSHIFTKEYMASK = 16, NSEventModifierFlagShift = 32,
       NX_DEVICELCTLKEYMASK = 64, NX_DEVICERCTLKEYMASK = 128, NSEventModifierFlagControl = 256,
       NX_DEVICELCMDKEYMASK = 512, NX_DEVICERCMDKEYMASK = 1024, FWMacCommandSides = 1536,
       NSEventModifierFlagCommand = 2048, NSEventModifierFlagCapsLock = 4096, NSEventModifierFlagFunction = 8192 };
#define FWMacCommandFlags(keys, mods) (mods)
static BOOL g_relative_global, reject, coalescing;
static unsigned associations, changes, downs, ups;
static int CGAssociateMouseAndMouseCursorPosition(BOOL associate) {
    assert(associate == g_relative_global);
    ++associations;
    return reject;
}
static BOOL CGEventSourceKeyState(int source, uint16_t code) {
    return code == kVK_Option || code == kVK_RightOption || code == kVK_Control;
}
@interface NSEvent : NSObject
@property uint16_t keyCode;
@property NSEventModifierFlags modifierFlags;
@end
@implementation NSEvent
+ (BOOL)isMouseCoalescingEnabled { return coalescing; }
+ (void)setMouseCoalescingEnabled:(BOOL)on { coalescing = on; ++changes; }
@end
#include "sampling.inc"
static void configure(const char *rawValue, const char *l, const char *r) {
    g_relative_sampling = NULL;
    if (rawValue) setenv("FINEWINE_RAW_MOUSE", rawValue, 1); else unsetenv("FINEWINE_RAW_MOUSE");
    if (l) setenv("FINEWINE_LEFT_OPTION_IS_ALT", l, 1); else unsetenv("FINEWINE_LEFT_OPTION_IS_ALT");
    if (r) setenv("FINEWINE_RIGHT_OPTION_IS_ALT", r, 1); else unsetenv("FINEWINE_RIGHT_OPTION_IS_ALT");
#include "settings.inc"
}
@interface View : NSObject {
    NSEventModifierFlags commandSides;
}
@property(strong) NSMutableIndexSet *heldKeys;
@end
@implementation View
- (View *)ww { return self; }
- (void)syncCapsLock:(BOOL)on { abort(); }
- (void)syncCommand:(unsigned)mods event:(NSEvent *)e { abort(); }
- (void)sendKey:(uint16_t)key down:(BOOL)down {
    if (down) { [self.heldKeys addIndex:key]; ++downs; }
    else { [self.heldKeys removeIndex:key]; ++ups; }
}
- (void)postKey:(uint16_t)code down:(BOOL)down modifiers:(unsigned)mods event:(NSEvent *)e
          flags:(uint32_t)flags text:(NSData *)text {
    assert(!text && !flags);
    [self sendKey:code down:down];
}
#include "modifiers.inc"
@end
static void change(View *view, unsigned key, unsigned mods) {
    NSEvent *e = [NSEvent new];
    e.keyCode = key;
    e.modifierFlags = mods;
    [view flagsChanged:e];
}
int main(void) {
    @autoreleasepool {
        configure(NULL, NULL, NULL);
        assert(guest_modifier(kVK_Option) && guest_modifier(kVK_RightOption) && !g_relative_sampling);
        configure("01", "00", "false");
        assert(guest_modifier(kVK_Option) && guest_modifier(kVK_RightOption) && !g_relative_sampling);
        coalescing = YES;
        cursor_capture(YES); cursor_capture(NO);
        assert(!changes && associations == 2);
        configure("1", NULL, NULL);
        reject = YES;
        assert(cursor_capture(YES) && coalescing && !changes);
        reject = NO;
        assert(!cursor_capture(YES) && !cursor_capture(YES) && !coalescing && changes == 1 && associations == 4);
        reject = YES;
        assert(cursor_capture(NO) && coalescing && changes == 2);
        reject = NO;
        assert(!cursor_capture(NO) && !g_relative_global && changes == 2);
        coalescing = NO;
        cursor_capture(YES); cursor_capture(NO);
        assert(!coalescing && changes == 2);
        for (unsigned mask = 0; mask < 4; ++mask) {
            BOOL left = (mask & 1) != 0, right = (mask & 2) != 0;
            configure(NULL, left ? "1" : "0", right ? "1" : "0");
            View *view = [View new];
            view.heldKeys = [NSMutableIndexSet indexSet];
            for (int generic = 0; generic < 2; ++generic) {
                downs = ups = 0;
                unsigned l = generic ? 0 : NX_DEVICELALTKEYMASK, r = generic ? 0 : NX_DEVICERALTKEYMASK;
                change(view, kVK_Option, NSEventModifierFlagOption | l);
                change(view, kVK_RightOption, NSEventModifierFlagOption | l | r);
                assert([view.heldKeys containsIndex:kVK_Option] == left);
                assert([view.heldKeys containsIndex:kVK_RightOption] == right);
                change(view, kVK_Option, NSEventModifierFlagOption | r);
                assert(![view.heldKeys containsIndex:kVK_Option]);
                change(view, kVK_RightOption, 0);
                assert(!view.heldKeys.count && downs == left + right && ups == downs);
            }
            [view pressHeldModifiers];
            [view pressHeldModifiers];
            assert([view.heldKeys containsIndex:kVK_Control] && view.heldKeys.count == 1u + left + right);
            assert([view.heldKeys containsIndex:kVK_Option] == left);
            assert([view.heldKeys containsIndex:kVK_RightOption] == right);
        }
        puts("PASS: Option sides, simultaneous press/release, refocus, capture failure, retry and sampling restoration");
    }
}
'''

AUDIO = r'''
#include <assert.h>
#include <stdlib.h>
#include <stdio.h>
#include <stdint.h>
#define TRACE(...) do { if (0) printf(__VA_ARGS__); } while (0)
typedef int64_t LONGLONG, REFERENCE_TIME;
enum { eRender, eCapture };
enum { AUDCLNT_SHAREMODE_SHARED, AUDCLNT_SHAREMODE_EXCLUSIVE };
struct format { unsigned nSamplesPerSec; };
struct obelisk_stream {
    struct format *fmt;
    int flow, share;
    REFERENCE_TIME period;
    unsigned period_frames, bufsize_frames;
};
#include "period.inc"
static struct obelisk_stream test(const char *value, int rate, int flow, int share, int period, unsigned buffer) {
    struct format fmt = {rate};
    struct obelisk_stream stream = {&fmt, flow, share, period, muldiv(rate, period, 10000000), buffer};
    if (value) setenv("FINEWINE_FEX_RENDER_PERIOD_100NS", value, 1);
    else unsetenv("FINEWINE_FEX_RENDER_PERIOD_100NS");
    match_render_period(&stream);
    stream.fmt = NULL;
    return stream;
}
int main(void) {
    const char *invalid[] = {NULL, "", "0", "100000", "99999", "1000001", "0100001", "123456 ",
                             "+123456", "-123456", "12.345", "99999999999999999999999"};
    for (unsigned i = 0; i < sizeof(invalid)/sizeof(*invalid); ++i) {
        struct obelisk_stream s = test(invalid[i], 48000, eRender, AUDCLNT_SHAREMODE_SHARED, def_period, 1440);
        assert(s.period == 100000 && s.period_frames == 480 && s.bufsize_frames == 1440);
    }
    struct obelisk_stream s = test("116100", 44100, eRender, AUDCLNT_SHAREMODE_SHARED, def_period, 1323);
    assert(s.period_frames == 512 && s.bufsize_frames == 1536 && s.period == 116100);
    s = test("116100", 48000, eRender, AUDCLNT_SHAREMODE_SHARED, def_period, 1440);
    assert(s.period_frames == 558 && s.bufsize_frames == 1674 && s.period == 116250);
    s = test("106667", 48000, eRender, AUDCLNT_SHAREMODE_SHARED, def_period, 4096);
    assert(s.period_frames == 512 && s.bufsize_frames == 4096 && s.period == 106667);
    s = test("1000000", 384000, eRender, AUDCLNT_SHAREMODE_SHARED, def_period, 11520);
    assert(s.period_frames == 38400 && s.bufsize_frames == 115200 && s.period == 1000000);
    s = test("100001", 48000, eRender, AUDCLNT_SHAREMODE_SHARED, def_period, 1440);
    assert(s.period_frames == 481 && s.bufsize_frames == 1443);
    assert(test("116100", 48000, eCapture, AUDCLNT_SHAREMODE_SHARED, def_period, 1440).period == def_period);
    assert(test("116100", 48000, eRender, AUDCLNT_SHAREMODE_EXCLUSIVE, def_period, 1440).period == def_period);
    assert(test("116100", 48000, eRender, AUDCLNT_SHAREMODE_SHARED, 50000, 720).period == 50000);
    assert(test("116100", 48000, eRender, AUDCLNT_SHAREMODE_SHARED, 200000, 2880).period == 200000);
    puts("PASS: render clocks, stream-rate conversion, bounds, invalid input, capture, exclusive and explicit periods");
}
'''


def section(src, start, end):
    pos = src.index(start)
    return src[pos:src.index(end, pos)]


def verify(work, host, audio):
    def write(name, text):
        (work / name).write_text(text, encoding='utf-8')

    write('sampling.inc', section(host, 'static BOOL g_left_option_alt', '/* Only the applied state') +
          section(host, 'static void (*g_relative_sampling)', '\n') + '\n' +
          section(host, 'static CGError cursor_capture(', 'static void restore_input_state('))
    write('settings.inc', section(host, '    const char *raw = getenv("FINEWINE_RAW_MOUSE")', '\n\n'))
    write('modifiers.inc', section(host, '- (void)flagsChanged:', '\n}') + '\n}\n' +
          section(host, '- (void)pressHeldModifiers {', '\n}') + '\n}\n')
    write('period.inc', section(audio, 'static const REFERENCE_TIME def_period =', '\n') + '\n' +
          section(audio, 'static int muldiv(', 'static const char *socket_path('))
    create = section(audio, 'static NTSTATUS obelisk_create_stream(', 'static NTSTATUS obelisk_release_stream(')
    if not (create.index('stream->share =') < create.index('match_render_period(stream);') <
            create.index('NtAllocateVirtualMemory') < create.index('open_ring(stream)')):
        raise ValueError('period must be applied before allocating either buffer')
    env = dict(PATH='/usr/bin:/bin', TMPDIR=str(work), HOME=str(work), CLANG_MODULE_CACHE_PATH=str(work / 'cache'))
    for name, source, flags in [('input.m', HOST, ['-fobjc-arc', '-framework', 'Foundation']), ('audio.c', AUDIO, [])]:
        write(name, source)
        subprocess.run(['/usr/bin/clang', '-std=gnu17', '-Wall', '-Werror', *flags, name, '-o', 'check'],
                       cwd=work, env=env, timeout=40, check=True)
        subprocess.run(['./check'], cwd=work, env=env, timeout=10, check=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('wsd', type=Path)
    parser.add_argument('wine', type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix='fex-input-') as folder:
        verify(Path(folder), (args.wsd / 'wsd.m').read_text(),
               (args.wine / 'dlls/wineobeliskaudio.drv/obeliskaudio.c').read_text())

/* SPDX-License-Identifier: LGPL-2.1-or-later
 * WSD supplies the window/plane lifetime. Runtime 0142 owns input-source
 * selection, manual switches and recovery. Never inspect a game's title. */
#pragma once

static const char fw_input_abi[] __attribute__((used)) = "FineWine.GameInputSource.WSD.v1";
static NSString *fw_input_record;
static BOOL fw_input_pending;

/* Both the keyboard layout and the focus handoff require an actual
 * presentation. A GDI view also has a Metal layer. Reject slot reuse. */
static BOOL fw_game_has_plane(WsdWindow *w)
{
    NSWindow *window = w.window;
    return [window isKindOfClass:WsdNSWindow.class] && window.delegate == w &&
           !NSApp.hidden && !NSApp.modalWindow && !g_under_overlay &&
           !w.client.dead && w.client.windows[@(w.windowId)] == w &&
           w.overlay.nPresented && overlay_visible_plane(w, NSMakeSize(320, 200));
}

static BOOL fw_game_has_key_plane(void)
{
    NSWindow *key = NSApp.keyWindow;
    if (![key isKindOfClass:WsdNSWindow.class]) return NO;
    WsdWindow *w = (WsdWindow *)key.delegate;
    return w.window == key && fw_game_has_plane(w);
}

#define TRACE(...) do {} while (0)
#define WARN(...) LOG("could not select game keyboard layout")
#include "FineWineGameInput.inc"
#undef TRACE
#undef WARN

static void fw_schedule_game_input(void)
{
    if (!fw_input_record || fw_input_pending) return;
    fw_input_pending = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        fw_input_pending = NO;
        if (fw_input_record) fw_update_game_input(NSApp.active && fw_game_has_key_plane(), NSApp.active);
    });
}

static void fw_stop_game_input(void)
{
    if (fw_input_record && NSThread.isMainThread) {
        fw_update_game_input(NO, NO);
        fw_input_record = nil;
    }
}

static void fw_start_game_input(void)
{
    const char *path = getenv("FINEWINE_FEX_INPUT_RECORD");
    if (!path || !finewine_game_input_enabled()) return;
    fw_input_record = [NSString stringWithUTF8String:path];
    if (!fw_input_record.isAbsolutePath) { fw_input_record = nil; return; }
    atexit(fw_stop_game_input);
    for (NSNotificationName event in @[NSWindowDidBecomeKeyNotification, NSWindowDidResignKeyNotification,
            NSWindowDidChangeOcclusionStateNotification, NSWindowDidEndSheetNotification,
            NSApplicationDidBecomeActiveNotification, NSApplicationDidResignActiveNotification,
            NSApplicationDidHideNotification, NSApplicationDidUnhideNotification]) {
        [NSNotificationCenter.defaultCenter addObserverForName:event object:nil queue:NSOperationQueue.mainQueue
            usingBlock:^(NSNotification *note) { fw_schedule_game_input(); }];
    }
}

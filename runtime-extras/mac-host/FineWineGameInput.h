/* SPDX-License-Identifier: LGPL-2.1-or-later
 * WSD supplies the window/plane lifetime. Runtime 0142 owns input-source
 * selection, manual switches and recovery. Never inspect a game's title. */
#pragma once

static const char fw_input_abi[] __attribute__((used)) = "FineWine.GameInputSource.WSD.v1";
static NSString *fw_input_record;
static BOOL fw_input_pending;

/* A GDI window also has a Metal layer. Require a presented, attached top-level
 * D3D plane on the actual key root, not the overlay's pre-frame heuristic. */
static BOOL fw_game_has_key_plane(void)
{
    NSWindow *key = NSApp.keyWindow;
    if (![key isKindOfClass:WsdNSWindow.class] || NSApp.hidden || NSApp.modalWindow || g_under_overlay) return NO;
    WsdWindow *w = (WsdWindow *)key.delegate;
    return w && w.window == key && !w.client.dead && w.client.windows[@(w.windowId)] == w &&
           w.overlay.nPresented && overlay_visible_plane(w, NSMakeSize(320, 200));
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

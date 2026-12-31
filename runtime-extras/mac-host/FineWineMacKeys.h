/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Native editing chords from winemac 0022 and its held-key fix in 0061.
 * Both hosts already import Carbon's Events.h before the Windows headers. */
#ifndef FINEWINE_MAC_KEYS_H
#define FINEWINE_MAC_KEYS_H

#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#include <stdlib.h>

/* One per key window, cleared on focus loss. Never share a pending key-up
 * between views, even if their clients happen to have the same window ID. */
typedef struct {
    uint16_t converted;
    NSEventModifierFlags lifted;
} FWMacCommandKeys;

enum { FWMacCommandSides = NX_DEVICELCMDKEYMASK | NX_DEVICERCMDKEYMASK };

static inline BOOL FWMacIsEditingChord(NSEvent *event, BOOL commandIsControl)
{
    NSEventModifierFlags flags = event.modifierFlags;
    const char *setting;

    if (commandIsControl || !(flags & NSEventModifierFlagCommand) ||
        (flags & (NSEventModifierFlagControl | NSEventModifierFlagOption | NX_DEVICELCTLKEYMASK |
                  NX_DEVICERCTLKEYMASK | NX_DEVICELALTKEYMASK | NX_DEVICERALTKEYMASK))) return NO;
    switch (event.keyCode)
    {
        case kVK_ANSI_C: case kVK_ANSI_V: case kVK_ANSI_X: case kVK_ANSI_A: case kVK_ANSI_Z:
            setting = getenv("FINEWINE_COMMAND_SHORTCUTS");
            return !setting || setting[0] != '0';
        default: return NO;
    }
}

/* Command was released for Ctrl. Do not tap the Windows/Alt key again just
 * because Shift changed. A subsequent ordinary key press can use it again. */
static inline NSEventModifierFlags FWMacCommandFlags(FWMacCommandKeys *keys, NSEventModifierFlags flags)
{
    if (!(flags & NSEventModifierFlagCommand)) keys->lifted = 0;
    if (!keys->lifted) return flags;
    if (flags & FWMacCommandSides) keys->lifted &= flags;
    flags &= ~keys->lifted;
    if (!(flags & FWMacCommandSides)) flags &= ~NSEventModifierFlagCommand;
    return flags;
}

/* Call for key-down/up, not flagsChanged. The host synchronizes the real
 * modifiers (including releasing only Command sides it actually sent).
 * Deliver a complete chord now: AppKit need not send a matching key-up. */
static inline BOOL FWMacHandleCommandKey(FWMacCommandKeys *keys, NSEvent *event, BOOL commandIsControl,
                                         void (^sync)(NSEventModifierFlags),
                                         void (^post)(uint16_t, BOOL, NSEventModifierFlags))
{
    uint16_t code = event.keyCode;
    uint16_t bit = code < 16 ? 1u << code : 0;
    NSEventModifierFlags flags = event.modifierFlags, control;

    if (event.type == NSEventTypeKeyUp || event.isARepeat)
    {
        BOOL consumed = (keys->converted & bit) != 0;
        if (event.type == NSEventTypeKeyUp) keys->converted &= ~bit;
        return consumed;
    }
    /* A new physical press supersedes an undelivered release. Never eat a
     * normal A-up just because Command was pressed while walking. */
    keys->converted &= ~bit;
    if (!FWMacIsEditingChord(event, commandIsControl))
    {
        if (keys->lifted)
        {
            keys->lifted = 0;
            sync(flags);
        }
        return NO;
    }

    keys->converted |= bit;
    keys->lifted = flags & FWMacCommandSides;
    if (!keys->lifted) keys->lifted = FWMacCommandSides; /* generic flags only */
    flags &= ~(NSEventModifierFlagCommand | FWMacCommandSides);
    sync(flags);
    control = flags | NSEventModifierFlagControl | NX_DEVICELCTLKEYMASK;
    post(kVK_Control, YES, control);
    post(code, YES, control);
    post(code, NO, control);
    post(kVK_Control, NO, flags);
    return YES;
}

#endif

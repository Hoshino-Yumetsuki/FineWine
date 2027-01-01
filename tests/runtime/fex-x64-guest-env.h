/* SPDX-License-Identifier: LGPL-2.1-or-later */
#ifndef FEX_X64_GUEST_ENV_H
#define FEX_X64_GUEST_ENV_H

#if !defined(__x86_64__) || defined(__ILP32__) || defined(__arm64ec__)
#error Build both sides of this test for x86-64
#endif

#define GUEST_ENV_CANARY "FW_RELAY_WINDOWS_ONLY_7B72A"

enum { GUEST_CHECK_ENV };

struct guest_env
{
    /* NULL requires absence, not an empty value. */
    const char *app, *game;
    int app_ok, game_ok, canary_ok;
};

#endif

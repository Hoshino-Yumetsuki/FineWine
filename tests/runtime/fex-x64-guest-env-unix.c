/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Linux x86-64 companion for fex-x64-guest-env.c.
 */
#include <stdlib.h>
#include <string.h>
#include <ntstatus.h>
#include <wine/unixlib.h>
#include "fex-x64-guest-env.h"

static int matches(const char *name, const char *expected)
{
    const char *actual = getenv(name);

    return expected ? actual && !strcmp(actual, expected) : !actual;
}

static NTSTATUS check_environment(void *args)
{
    struct guest_env *env = args;

    /* A mixed-case Windows key must not also leak under its original spelling. */
    env->app_ok = matches("SteamAppId", env->app) && !getenv("sTeAmApPiD");
    env->game_ok = matches("SteamGameId", env->game) && !getenv("StEaMgAmEiD");
    env->canary_ok = !getenv(GUEST_ENV_CANARY);
    return STATUS_SUCCESS;
}

const unixlib_entry_t __wine_unix_call_funcs[] = {
    [GUEST_CHECK_ENV] = check_environment,
};

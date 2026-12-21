/* apicheck.exe: starts Steam in Windows the way a game does, through the game's own
 * steam_api64.dll (put beside it), over the Steam bridge across a VM.
 *
 *   fwsteam.exe --port app.seemless.chan.steam --appid <game> -- apicheck.exe
 *
 * Writes each step to apicheck.txt in its working folder; exits 0 when SteamAPI_Init worked
 * and the user interface the DLL asks for (SteamUser020 for a 2019-era steam_api) answers.
 *
 * Copyright 2026 FineWine contributors. GPL-3.0-or-later.
 */
#include <windows.h>
#include <stdint.h>
#include <stdio.h>

typedef BOOL (__cdecl *bool_fn)(void);
typedef void (__cdecl *void_fn)(void);
typedef int32_t (__cdecl *handle_fn)(void);
typedef void *(__cdecl *find_user_fn)(int32_t user, const char *version);
typedef uint64_t (__cdecl *steam_id_fn)(void *self);
typedef BOOL (__cdecl *logged_on_fn)(void *self);

int main(int argc, char **argv)
{
    const char *version = argc > 1 ? argv[1] : "SteamUser020";
    freopen("apicheck.txt", "w", stdout);
    char v[64] = "";
    GetEnvironmentVariableA("SteamAppId", v, sizeof(v));
    printf("SteamAppId=%s\n", v);
    HMODULE api = LoadLibraryA("steam_api64.dll");
    printf("steam_api64.dll: %p (error %lu)\n", (void *)api, api ? 0 : GetLastError());
    if (!api) return 2;
    bool_fn running = (bool_fn)GetProcAddress(api, "SteamAPI_IsSteamRunning");
    bool_fn init = (bool_fn)GetProcAddress(api, "SteamAPI_Init");
    handle_fn get_user = (handle_fn)GetProcAddress(api, "SteamAPI_GetHSteamUser");
    handle_fn get_pipe = (handle_fn)GetProcAddress(api, "SteamAPI_GetHSteamPipe");
    find_user_fn find_user = (find_user_fn)GetProcAddress(api, "SteamInternal_FindOrCreateUserInterface");
    steam_id_fn steam_id = (steam_id_fn)GetProcAddress(api, "SteamAPI_ISteamUser_GetSteamID");
    logged_on_fn logged_on = (logged_on_fn)GetProcAddress(api, "SteamAPI_ISteamUser_BLoggedOn");
    void_fn shutdown = (void_fn)GetProcAddress(api, "SteamAPI_Shutdown");
    printf("SteamAPI_IsSteamRunning: %d\n", running ? running() : -1);
    fflush(stdout);
    BOOL ok = init ? init() : FALSE;
    printf("SteamAPI_Init: %d\n", ok);
    fflush(stdout);
    if (!ok) return 1;
    int32_t user = get_user(), pipe = get_pipe();
    printf("pipe %d, user %d\n", pipe, user);
    void *u = find_user(user, version);
    printf("%s: %p\n", version, u);
    int rc = 1;
    if (u)
    {
        printf("SteamID %llu, logged on %d\n", (unsigned long long)steam_id(u), logged_on(u));
        rc = 0;
    }
    fflush(stdout);
    shutdown();
    printf("SteamAPI_Shutdown done\n");
    return rc;
}

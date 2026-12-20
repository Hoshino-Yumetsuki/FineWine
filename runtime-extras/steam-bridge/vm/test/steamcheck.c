/* steamcheck.exe: tests the Steam bridge across a VM from inside Windows, as a game would use
 * it: loads the client library Steam's registry names (ActiveProcess\SteamClientDll64, or
 * SteamClientDll in a 32-bit build), asks for SteamClient020 and makes a few calls.
 *
 *   fwsteam.exe --port app.seemless.chan.steam --appid 480 -- steamcheck.exe
 *
 * Writes each step to steamcheck-<bits>.txt in its working folder (and stdout), exits 0 when all answered sanely (1 otherwise). Built for x64
 * (steamcheck64.exe) and 32-bit x86 (steamcheck32.exe) by test/build-steamcheck.sh.
 *
 * Copyright 2026 FineWine contributors. GPL-3.0-or-later.
 */
#include <windows.h>
#include <stdint.h>
#include <stdio.h>

typedef void *(__cdecl *create_interface_fn)(const char *name, int *rc);
typedef int32_t (__thiscall *create_pipe_fn)(void *self);
typedef int32_t (__thiscall *connect_user_fn)(void *self, int32_t pipe);
typedef void *(__thiscall *get_user_fn)(void *self, int32_t user, int32_t pipe, const char *version);
typedef void *(__thiscall *get_utils_fn)(void *self, int32_t pipe, const char *version);
typedef BOOL (__thiscall *release_pipe_fn)(void *self, int32_t pipe);
typedef uint8_t (__thiscall *logged_on_fn)(void *self);
typedef uint64_t *(__thiscall *steam_id_fn)(void *self, uint64_t *ret);
typedef const char *(__thiscall *country_fn)(void *self);
typedef uint32_t (__thiscall *app_id_fn)(void *self);

static void *slot(void *iface, int n) { return (*(void ***)iface)[n]; }
static int failures;
static void check(int ok, const char *what)
{
    printf("%s %s\n", ok ? "ok  " : "FAIL", what);
    fflush(stdout);
    if (!ok) failures++;
}

int main(void)
{
    char path[MAX_PATH];
    DWORD size = sizeof(path);
    const char *value = sizeof(void *) == 8 ? "SteamClientDll64" : "SteamClientDll";
    freopen(sizeof(void *) == 8 ? "steamcheck-64.txt" : "steamcheck-32.txt", "w", stdout);
    printf("steamcheck, %d-bit\n", (int)sizeof(void *) * 8);
    if (RegGetValueA(HKEY_CURRENT_USER, "Software\\Valve\\Steam\\ActiveProcess", value, RRF_RT_REG_SZ, NULL, path, &size))
    {
        check(0, "ActiveProcess names the client library");
        return 1;
    }
    printf("     %s = %s\n", value, path);
    HMODULE lib = LoadLibraryExA(path, NULL, LOAD_WITH_ALTERED_SEARCH_PATH);
    check(lib != NULL, "the client library loads");
    if (!lib) { printf("     error %lu\n", GetLastError()); return 1; }
    create_interface_fn create = (create_interface_fn)GetProcAddress(lib, "CreateInterface");
    check(create != NULL, "CreateInterface is exported");
    if (!create) return 1;

    int rc = 0;
    void *client = create("SteamClient020", &rc);
    check(client != NULL, "CreateInterface(SteamClient020)");
    if (!client) return 1;
    int32_t pipe = ((create_pipe_fn)slot(client, 0))(client);
    printf("     pipe %d\n", pipe);
    check(pipe != 0, "CreateSteamPipe");
    int32_t user = ((connect_user_fn)slot(client, 2))(client, pipe);
    printf("     user %d\n", user);
    check(user != 0, "ConnectToGlobalUser");

    void *suser = ((get_user_fn)slot(client, 5))(client, user, pipe, "SteamUser023");
    check(suser != NULL, "GetISteamUser(SteamUser023)");
    if (suser)
    {
        printf("     logged on: %s\n", ((logged_on_fn)slot(suser, 1))(suser) ? "yes" : "no");
        uint64_t id = 0;
        ((steam_id_fn)slot(suser, 2))(suser, &id);
        printf("     SteamID %llu\n", (unsigned long long)id);
        check(id >> 56 == 1 && ((id >> 52) & 0xf) == 1, "GetSteamID is an individual on the public universe");
    }
    void *utils = ((get_utils_fn)slot(client, 9))(client, pipe, "SteamUtils010");
    check(utils != NULL, "GetISteamUtils(SteamUtils010)");
    if (utils)
    {
        uint32_t app = ((app_id_fn)slot(utils, 9))(utils);
        printf("     app id %u\n", app);
        check(app == 480, "GetAppID is 480");
        const char *country = ((country_fn)slot(utils, 4))(utils);
        printf("     country %s\n", country ? country : "(null)");
        check(country && strlen(country) == 2, "GetIPCountry");
    }
    check(((release_pipe_fn)slot(client, 1))(client, pipe), "BReleaseSteamPipe");
    printf("%s: %d failure(s)\n", failures ? "FAILED" : "PASSED", failures);
    return failures ? 1 : 0;
}

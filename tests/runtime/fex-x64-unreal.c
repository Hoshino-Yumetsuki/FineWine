/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Read-only observer for fex-x64-unreal.py. Run as an installed AMD64 program,
 * not via cmd or run-file: the runner must see the original game path.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <string.h>

#define ROOT "C:\\FineWine UE Smoke\\"
#define REQUIRE(test) do { if (!(test)) { fprintf(stderr, "unreal: failed at line %d\n", __LINE__); return 1; } } while (0)

static int inspect(const char *project, const char *platform)
{
    static const char *const keys[] = {"r.pso.PrecompileThreadPoolSize", "r.ShaderPipelineCache.Enabled",
                                       "r.pso.evictiontime", "r.FixtureKeep"};
    char path[MAX_PATH], value[32];
    const char *base = !strcmp(project, "Portable") ? ROOT : "C:\\users\\user\\AppData\\Local\\";
    int n = snprintf(path, sizeof(path), "%s%s\\Saved\\Config\\%s\\Engine.ini", base, project, platform);
    REQUIRE(n > 0 && (size_t)n < sizeof(path));
    DWORD attributes = GetFileAttributesA(path);
    if (attributes == INVALID_FILE_ATTRIBUTES)
    {
        DWORD err = GetLastError();
        REQUIRE(err == ERROR_FILE_NOT_FOUND || err == ERROR_PATH_NOT_FOUND);
        printf("unreal: %s absent\n", platform);
        return 0;
    }
    REQUIRE(!(attributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)));
    printf("unreal: %s", platform);
    for (size_t i = 0; i < ARRAYSIZE(keys); ++i)
    {
        DWORD size = GetPrivateProfileStringA("SystemSettings", keys[i], "-", value, sizeof(value), path);
        REQUIRE(size && size < sizeof(value) - 1);
        printf(" %s", value);
    }
    putchar('\n');
    return 0;
}

int main(int argc, char **argv)
{
    char image[MAX_PATH], video[8];
    DWORD length = GetModuleFileNameA(NULL, image, sizeof(image));
    REQUIRE(length && length < sizeof(image) && argc == 2 && !_stricmp(image, argv[0]));
    REQUIRE(!_stricmp(image, ROOT "Ordinary.exe") || !_stricmp(image, ROOT "FEXUnreal.exe") ||
            !_stricmp(image, ROOT "Portable.exe") ||
            !_stricmp(image, ROOT "Portable\\Binaries\\Win64\\Portable-Win64-Shipping.exe") ||
            !_stricmp(image, ROOT "FEXUnreal\\Binaries\\Win64\\FEXUnreal-Win64-Shipping.exe"));
    REQUIRE(!strcmp(argv[1], "Ordinary") || !strcmp(argv[1], "FEXUnreal") || !strcmp(argv[1], "MGSDelta") ||
            !strcmp(argv[1], "Portable"));

    /* 0274 checks getenv() for presence. A string containing '0' is not off. */
    SetLastError(ERROR_SUCCESS);
    length = GetEnvironmentVariableA("FINEWINE_UNREAL_ENGINE_VIDEOS", video, sizeof(video));
    if (length) REQUIRE(length == 1 && !strcmp(video, "1"));
    else REQUIRE(GetLastError() == ERROR_ENVVAR_NOT_FOUND);
    printf("unreal: videos=%lu\n", length);
    REQUIRE(!inspect(argv[1], "Windows"));
    REQUIRE(!inspect(argv[1], "WindowsNoEditor"));
    puts("unreal: PASS");
    return 0;
}

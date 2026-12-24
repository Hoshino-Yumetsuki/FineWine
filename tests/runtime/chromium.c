/* An Electron-style main module with a .pak beside it. Exercise both Windows command
 * line APIs, including browser restarts, renderer children and user overrides. */
#include <windows.h>
#include <stdio.h>
#include <string.h>

__declspec(dllexport) int napi_module_register(const char *line)
{
    const char *gpu = strstr(line, "--in-process-gpu");
    const char *direct = strstr(line, "--disable-direct-composition");
    const char *custom = strstr(line, "--use-angle=gl");

    if (strstr(line, "--disable-gpu") || strstr(line, "swiftshader")) return 0;
    if (strstr(line, "--type=") || strstr(line, " none")) return !gpu && !direct && !custom;
    if (strstr(line, " override")) return !gpu && !direct && custom;
    return gpu && direct && !custom && !strstr(gpu + 1, "--in-process-gpu") &&
           !strstr(direct + 1, "--disable-direct-composition");
}

int main(void)
{
    char line[4096];
    if (!WideCharToMultiByte(CP_ACP, 0, GetCommandLineW(), -1, line, sizeof(line), NULL, NULL) ||
        strcmp(line, GetCommandLineA()) || !napi_module_register(line))
    {
        fprintf(stderr, "unexpected Chromium command line: %s\n", GetCommandLineA());
        return 1;
    }
    return 0;
}

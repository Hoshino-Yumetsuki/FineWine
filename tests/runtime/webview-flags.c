/* An imported engine stub and its browser executable. Check what the browser sees,
 * not the command line its parent passed to CreateProcess. */
#include <windows.h>
#include <stdio.h>
#include <string.h>

#ifdef ENGINE_STUB
__declspec(dllexport) int engine(void) { return 1; }
#else
__declspec(dllimport) int engine(void);

int main(int argc, char **argv)
{
    char line[4096];
    int gpu = 0, custom = 0, lists = 0;
    const char *features = "";

    if (!engine() || argc < 2 || !WideCharToMultiByte(CP_ACP, 0, GetCommandLineW(), -1, line, sizeof(line), NULL, NULL) ||
        strcmp(line, GetCommandLineA())) return 1;
    for (int i = 2; i < argc; i++)
    {
        if (!strcmp(argv[i], "--in-process-gpu")) gpu++;
        if (!strcmp(argv[i], "--use-angle=gl")) custom++;
        if (!strncmp(argv[i], "--disable-features=", 19)) { lists++; features = argv[i] + 19; }
        if (!strncmp(argv[i], "--disable-gpu", 13) || !strcmp(argv[i], "--disable-direct-composition")) return 1;
    }
    if (!strcmp(argv[1], "plain")) return gpu || custom || lists;
    if (!strcmp(argv[1], "override")) return gpu || custom != 1 || lists;
    if (gpu != 1 || custom || lists != 1 || strcmp(features, argv[1]))
    {
        fprintf(stderr, "unexpected browser flags: %s\n", line);
        return 1;
    }
    return 0;
}
#endif

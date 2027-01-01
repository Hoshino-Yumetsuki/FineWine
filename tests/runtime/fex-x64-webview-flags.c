/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Built by fex-x64-webview-flags.py as a stub DLL, an importing console
 * program and a controller. No WebView2 runtime, browser, or V8 is involved.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>

#if !defined(__x86_64__) || defined(__arm64ec__) || defined(_M_ARM64EC)
#error Build this probe for AMD64
#endif

#ifdef ENGINE_STUB
__declspec(dllexport) int finewine_mock_engine(void) { return 191; }
#else

#define DIR "C:\\FineWineFlagsTest\\"
#define ENGINE "msedge_elf.dll"
#define EMBED " --embedded-browser-webview=1"
#define GPU " --in-process-gpu"
#define JS " --js-flags=--disable-optimizing-compilers"
#define FEATURES " --disable-features="
#define FALLBACK "ForceSWDCompWhenDCompFallbackRequired"
#define CUSTOM " --use-angle=gl"
#define LABEL " --label=\"a b\" --enable-features=Gamma"

#ifdef IMPORT_ENGINE
__declspec(dllimport) int finewine_mock_engine(void);
#endif

enum engine { IMPORT, LATE, ABSENT };
enum additions { ADD_GPU = 1, ADD_JS = 2, ADD_FEATURES = 4, ADD_CUSTOM = 8, DEFAULTS = ADD_JS | ADD_FEATURES };
struct test {
    const char *name;
    enum engine engine;
    const char *args;
    unsigned additions;
    const char *merged; /* original tail, except for 0191's in-place feature-list merge */
    const char *override;
};

static const struct test cases[] = {
    {"browser", IMPORT, EMBED LABEL, DEFAULTS, NULL, NULL},
    {"late-load", LATE, EMBED, DEFAULTS, NULL, NULL},
    {"no-engine", ABSENT, EMBED LABEL, 0, NULL, NULL},
    {"no-embed", IMPORT, LABEL, 0, NULL, NULL},
    {"wrong-value", IMPORT, EMBED "0", 0, NULL, NULL},
    {"quoted-label", IMPORT, " --label=\"not a switch" EMBED "\"", 0, NULL, NULL},
    {"after-terminator", IMPORT, " --" EMBED, 0, NULL, NULL},
    {"renderer", IMPORT, EMBED " --type=renderer", 0, NULL, NULL},
    {"gpu-child", IMPORT, EMBED " --type=gpu-process", 0, NULL, NULL},
    {"explicit-in-process", IMPORT, EMBED GPU LABEL, DEFAULTS, NULL, NULL},
    {"custom-in-process", IMPORT, EMBED LABEL, ADD_GPU, NULL, GPU + 1},
    {"renderer-existing", IMPORT, " --type=renderer" EMBED JS LABEL, 0, NULL, NULL},
    {"utility", IMPORT, EMBED " --type=utility", 0, NULL, NULL},
    {"quoted-switches", IMPORT, EMBED " --label=\"text --type=renderer --js-flags=abc\"", DEFAULTS, NULL, NULL},
    {"similar-name", IMPORT, EMBED " --js-flags-extra=1", DEFAULTS, NULL, NULL},
    {"js-default-present", IMPORT, EMBED JS, ADD_FEATURES, NULL, NULL},
    {"js-explicit", IMPORT, " --js-flags=--jitless" EMBED LABEL, ADD_FEATURES, NULL, NULL},
    {"js-empty", IMPORT, EMBED " --js-flags=", ADD_FEATURES, NULL, NULL},
    {"js-bare", IMPORT, EMBED " --js-flags", ADD_FEATURES, NULL, NULL},
    {"js-quoted", IMPORT, EMBED " \"--js-flags=--no-opt --no-maglev\"" LABEL, ADD_FEATURES, NULL, NULL},
    {"js-with-list", IMPORT, EMBED " --js-flags=\"--no-opt --no-maglev\"" FEATURES "Alpha,Beta" LABEL, 0,
     EMBED " --js-flags=\"--no-opt --no-maglev\"" FEATURES FALLBACK ",Alpha,Beta" LABEL, NULL},
    {"empty-list", IMPORT, EMBED FEATURES, ADD_JS, EMBED FEATURES FALLBACK, NULL},
    {"merge-list", IMPORT, EMBED FEATURES "Alpha,Beta" GPU LABEL, ADD_JS,
     EMBED FEATURES FALLBACK ",Alpha,Beta" GPU LABEL, NULL},
    {"quoted-list", IMPORT, EMBED FEATURES "\"Alpha,Beta\"", ADD_JS,
     EMBED FEATURES "\"" FALLBACK ",Alpha,Beta\"", NULL},
    {"last-list", IMPORT, EMBED FEATURES "Alpha" FEATURES "Beta", ADD_JS,
     EMBED FEATURES "Alpha" FEATURES FALLBACK ",Beta", NULL},
    {"fallback-present", IMPORT, EMBED FEATURES "Alpha," FALLBACK GPU, ADD_JS, NULL, NULL},
    {"all-present", IMPORT, EMBED GPU FEATURES FALLBACK ",Alpha" JS LABEL, 0, NULL, NULL},
    {"opt-out", IMPORT, EMBED LABEL, 0, NULL, "none"},
    {"override", IMPORT, EMBED LABEL, ADD_CUSTOM, NULL, CUSTOM + 1},
};

static const char *program(const struct test *test)
{
    return test->engine == IMPORT ? DIR "mock-browser.exe" : DIR "controller.exe";
}

static int check_child(unsigned index)
{
    const struct test *test = &cases[index];
    char line[2048], expected[2048];
    unsigned missing = test->additions;
    HMODULE engine = GetModuleHandleA(ENGINE);
#ifdef IMPORT_ENGINE
    if (test->engine != IMPORT || !engine || finewine_mock_engine() != 191) return 10;
#else
    if (engine || test->engine == IMPORT) return 11;
    if (test->engine == LATE)
    {
        engine = LoadLibraryA(DIR ENGINE);
        if (!engine || !GetProcAddress(engine, "finewine_mock_engine")) return 12;
    }
#endif
    /* Check both GetCommandLine views after the DLL load. The CRT's argv is
     * already frozen for a late load. All fixture arguments are ASCII. */
    if (!WideCharToMultiByte(CP_ACP, 0, GetCommandLineW(), -1, line, sizeof(line), NULL, NULL) ||
        strcmp(line, GetCommandLineA())) return 13;
    int n = snprintf(expected, sizeof(expected), "\"%s\" %u%s", program(test), index,
                     test->merged ? test->merged : test->args);
    if (n < 0 || (size_t)n >= sizeof(expected) || strncmp(line, expected, n)) return 14;

    /* The original switches, values, spaces and quotes must be byte-identical.
     * Only the order of the newly appended switches is immaterial. */
    const char *p = line + n;
    while (*p)
    {
        static const struct { const char *text; unsigned bit; } flags[] = {
            {GPU, ADD_GPU}, {JS, ADD_JS}, {FEATURES FALLBACK, ADD_FEATURES}, {CUSTOM, ADD_CUSTOM}
        };
        unsigned i;
        for (i = 0; i < ARRAYSIZE(flags); ++i)
        {
            size_t len = strlen(flags[i].text);
            if (strncmp(p, flags[i].text, len) || (p[len] && p[len] != ' ')) continue;
            if (!(missing & flags[i].bit)) return 15; /* duplicate or unexpected */
            missing &= ~flags[i].bit;
            p += len;
            break;
        }
        if (i == ARRAYSIZE(flags)) return 16;
    }
    return missing ? 32 + (int)missing : 0;
}

#ifndef IMPORT_ENGINE
static DWORD launch(unsigned index)
{
    const struct test *test = &cases[index];
    STARTUPINFOA si = {0};
    PROCESS_INFORMATION pi;
    DWORD code = 1;
    char line[2048];
    si.cb = sizeof(si);
    int n = snprintf(line, sizeof(line), "\"%s\" %u%s", program(test), index, test->args);
    if (n < 0 || (size_t)n >= sizeof(line)) return 2;
    if (!SetEnvironmentVariableA("FINEWINE_CHROMIUM_FLAGS", test->override ? test->override : "")) return 3;
    if (!CreateProcessA(program(test), line, NULL, NULL, FALSE, CREATE_NO_WINDOW, NULL, DIR, &si, &pi))
    {
        fprintf(stderr, "%s: CreateProcess failed: %lu\n", test->name, GetLastError());
        return 4;
    }
    CloseHandle(pi.hThread);
    if (WaitForSingleObject(pi.hProcess, 30000) != WAIT_OBJECT_0)
    {
        TerminateProcess(pi.hProcess, 5);
        code = 5;
    }
    else if (!GetExitCodeProcess(pi.hProcess, &code)) code = 6;
    CloseHandle(pi.hProcess);
    return code;
}
#endif

int main(int argc, char **argv)
{
    if (argc > 1)
    {
        char *end;
        unsigned long index = strtoul(argv[1], &end, 10);
        if (!*argv[1] || *end || index >= ARRAYSIZE(cases)) return 7;
        return check_child(index);
    }
#ifdef IMPORT_ENGINE
    return 8;
#else
    unsigned failed = 0;
    for (unsigned i = 0; i < ARRAYSIZE(cases); ++i)
    {
        DWORD code = launch(i);
        printf("%s: %s (%lu)\n", cases[i].name, code ? "FAIL" : "ok", code);
        fflush(stdout);
        if (code) ++failed;
    }
    printf("fex-x64-webview-flags: %s (%u/%u)\n", failed ? "FAIL" : "PASS",
           (unsigned)ARRAYSIZE(cases) - failed, (unsigned)ARRAYSIZE(cases));
    return failed != 0;
#endif
}
#endif

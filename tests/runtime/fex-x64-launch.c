/* SPDX-License-Identifier: LGPL-2.1-or-later
 * Guest-side launcher for self-built AMD64 tests. The argv file contains
 * UTF-8 records separated by NUL. One final NUL terminates the last record;
 * use two final NULs for a trailing empty argument. Empty cwd means inherit.
 * An optional file contains NUL-terminated UTF-8 NAME=VALUE records. Only the
 * trusted session may append --steam-app-id ID, never the target argv file.
 * Launcher success means the unsigned child exit code was published.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#if !defined(__x86_64__) || defined(__arm64ec__) || defined(_M_ARM64EC)
#error Build this launcher for AMD64
#endif

enum { LIMIT = 32767 }; /* CreateProcessW includes the terminating NUL. */

static const char steam_marker[] __attribute__((used)) = "FineWine.SteamAppID.PE.v1";

static BOOL error(const char *step, DWORD code)
{
    fprintf(stderr, "fex-x64-launch: %s (Win32 %lu)\n", step, code);
    return FALSE;
}

static BOOL read_input(const WCHAR *path, char *bytes, DWORD capacity, DWORD *count)
{
    LARGE_INTEGER size;
    DWORD err = 0;
    HANDLE file = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, 0, NULL);
    if (file == INVALID_HANDLE_VALUE) return error("open input", GetLastError());
    if (!GetFileSizeEx(file, &size)) err = GetLastError();
    else if ((ULONGLONG)size.QuadPart > capacity) err = ERROR_FILE_TOO_LARGE;
    else if (!ReadFile(file, bytes, (DWORD)size.QuadPart, count, NULL)) err = GetLastError();
    else if (*count != size.QuadPart) err = ERROR_HANDLE_EOF;
    if (!CloseHandle(file) && !err) err = GetLastError();
    return !err || error("read input", err);
}

static BOOL read_utf8(const WCHAR *path, WCHAR *text, int *length)
{
    static char bytes[3 * LIMIT + 3];
    DWORD count, offset = 0;
    if (!read_input(path, bytes, sizeof(bytes), &count)) return FALSE;
    if (count >= 3 && !memcmp(bytes, "\xef\xbb\xbf", 3)) offset = 3;
    *length = 0;
    if (count != offset)
    {
        *length = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, bytes + offset,
                                      (int)(count - offset), text, LIMIT - 1);
        if (!*length) return error("decode UTF-8 input", GetLastError());
    }
    text[*length] = 0;
    return TRUE;
}

/* Mirror DarwinFEXLaunchPolicy's child-only namespace. Use ASCII folding rather
 * than a locale-dependent comparison; the Windows environment ignores case. */
static BOOL environment_key(const char *name, size_t length, char *key)
{
    static const char *const reserved[] = {
        "PATH", "PATHEXT", "COMSPEC", "SYSTEMROOT", "SYSTEMDRIVE", "WINDIR", "OS", "NUMBER_OF_PROCESSORS",
        "ARCH", "ARCHITECTURE", "PROCESSOR", "COMPUTERNAME", "PROGRAMDATA", "PROGRAMFILES", "PROGRAMW6432",
        "COMMONPROGRAMFILES", "COMMONPROGRAMW6432", "ALLUSERSPROFILE", "USERPROFILE", "LOCALAPPDATA", "APPDATA",
        "PUBLIC", "HOME", "HOMEDRIVE", "HOMEPATH", "USER", "USERNAME", "USERDOMAIN", "LOGNAME", "LOGONSERVER",
        "TEMP", "TMP", "TMPDIR", "SHELL", "PWD", "OLDPWD", "ENV", "IFS", "CDPATH", "SHELLOPTS", "PSMODULEPATH",
        "LANG", "LANGUAGE", "LOCPATH", "TZ", "TZDIR", "DISPLAY", "WAYLAND_DISPLAY", "XAUTHORITY", "LIBPATH",
        "SHLIB_PATH", "LIBRARY_PATH", "CLASSPATH", "SSLKEYLOGFILE", "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY",
        "ALL_PROXY", "STEAMAPPID", "STEAMGAMEID", "STEAMOVERLAYGAMEID", "COMPAT_LAYER"
    };
    static const char *const prefixes[] = {
        "__", "WINE", "FINEWINE", "FEX", "LKD_", "PROTON", "STEAM_", "PROCESSOR_", "LC_", "XDG_", "LD_", "DYLD_",
        "NPT_", "VTEST_", "VIRGL_", "RENDER_SERVER_", "NEPTUNE_", "OBELISK_", "DXMT", "FW_DXMT", "DXGI_", "DXVK",
        "D3D", "VK_", "VKD3D", "VULKAN_", "MVK_", "MTL_", "METAL_", "MESA_", "KK_", "GLIBC_", "GCONV_", "MALLOC_",
        "BASH_", "PYTHON", "PERL", "RUBY", "JAVA_", "_JAVA_", "JDK_", "NODE_", "DOTNET_", "COMPLUS_", "CORECLR_",
        "COR_", "QT_", "WEBVIEW2_", "CHROMIUM_", "CHROME_", "ELECTRON_", "OPENSSL", "SSL_", "CURL_", "GNUTLS_",
        "SSH_", "GIT_", "SUDO_", "SECURITY_", "ACE_", "EAC_", "EASYANTICHEAT", "BATTLEYE"
    };
    size_t i;
    if (!length || length > 64) return FALSE;
    for (i = 0; i < length; ++i)
    {
        char ch = name[i];
        if (ch >= 'a' && ch <= 'z') ch -= 'a' - 'A';
        if (ch != '_' && !(ch >= 'A' && ch <= 'Z') && !(i && ch >= '0' && ch <= '9')) return FALSE;
        key[i] = ch;
    }
    key[length] = 0;
    for (i = 0; i < ARRAYSIZE(reserved); ++i) if (!strcmp(key, reserved[i])) return FALSE;
    for (i = 0; i < ARRAYSIZE(prefixes); ++i) if (!strncmp(key, prefixes[i], strlen(prefixes[i]))) return FALSE;
    return TRUE;
}

/* Keep the two trusted entries outside the user's 64-record budget. */
enum { MAX_USER_ROWS = 64 };
struct overrides
{
    const WCHAR *rows[MAX_USER_ROWS + 2];
    size_t count;
};

static BOOL parse_environment(const char *bytes, size_t length, struct overrides *env)
{
    static WCHAR text[LIMIT];
    char keys[MAX_USER_ROWS][65];
    WCHAR *out = text;
    const char *p = bytes;
    size_t count = 0, i;

    if (!length || length >= LIMIT || bytes[length - 1]) goto invalid;
    while (p < bytes + length)
    {
        const char *eq = strchr(p, '=');
        size_t size = strlen(p) + 1;
        int n;
        if (!eq || count == ARRAYSIZE(keys) || !environment_key(p, eq - p, keys[count])) goto invalid;
        for (i = 0; i < count; ++i) if (!strcmp(keys[i], keys[count])) goto invalid;
        if (strlen(eq + 1) > 4096) goto invalid;
        n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, p, (int)size, out, (int)(text + LIMIT - out));
        if (!n) goto invalid;
        env->rows[count] = out;
        /* ASCII name: byte offset equals UTF-16 offset. Keep the '=' in the block. */
        for (const WCHAR *v = out + (eq - p) + 1; *v; ++v)
            if (*v < 0x20 || (*v >= 0x7f && *v <= 0x9f) || *v == 0x2028 || *v == 0x2029) goto invalid;
        out += n;
        p += size;
        ++count;
    }
    env->count = count;
    return TRUE;
invalid:
    return error("invalid child environment", ERROR_INVALID_DATA);
}

static BOOL launch_options(int argc, WCHAR **argv, const WCHAR **file, const WCHAR **app_id)
{
    *file = *app_id = NULL;
    if (argc == 6 || argc == 7)
    {
        const WCHAR *id = argv[argc - 1];
        unsigned long long value = 0;
        if (wcscmp(argv[argc - 2], L"--steam-app-id") || *id < L'1' || *id > L'9') return FALSE;
        for (const WCHAR *p = id; *p; ++p)
        {
            if (*p < L'0' || *p > L'9') return FALSE;
            value = value * 10 + (*p - L'0');
            if (value > MAXDWORD) return FALSE;
        }
        if (value == 228980) return FALSE;
        *app_id = id;
        argc -= 2;
    }
    if (argc != 4 && argc != 5) return FALSE;
    for (int i = 1; i < argc; ++i)
        if (!*argv[i] || !wcsncmp(argv[i], L"--", 2)) return FALSE;
    if (argc == 5) *file = argv[4];
    return TRUE;
}

/* Installation and identity are checked upstream. Reject misrouted session
 * arguments for system tools, staged files, probes and Steam helpers here too. */
static BOOL steam_target(const WCHAR *exe)
{
    static const WCHAR *const helpers[] = {
        L"steam.exe", L"fwsteam.exe", L"steamservice.exe", L"steamwebhelper.exe", L"iscriptevaluator.exe",
        L"cmd.exe", L"reg.exe", L"regedit.exe", L"wineboot.exe", L"wineconsole.exe", L"services.exe",
        L"winedevice.exe", L"explorer.exe", L"winecfg.exe", L"control.exe", L"taskmgr.exe", L"winefile.exe",
        L"notepad.exe", L"msiexec.exe", L"setup.exe", L"install.exe"
    };
    const WCHAR *name = exe + 3, *end;
    if (wcspbrk(name, L"/:*?<>|") || !_wcsnicmp(name, L"windows\\", 8) ||
        !_wcsnicmp(name, L"FineWineInput\\", 14)) return FALSE;
    while ((end = wcschr(name, L'\\')))
    {
        if (end == name || end[-1] == L'.' || end[-1] == L' ') return FALSE;
        name = end + 1;
    }
    size_t length = wcslen(name);
    if (length <= 4 || _wcsicmp(name + length - 4, L".exe") || !_wcsnicmp(name, L"fex-x64-", 8)) return FALSE;
    for (size_t i = 0; i < ARRAYSIZE(helpers); ++i) if (!_wcsicmp(name, helpers[i])) return FALSE;
    for (; *name; ++name) if (!_wcsnicmp(name, L"uninst", 6) || !_wcsnicmp(name, L"unins0", 6)) return FALSE;
    return TRUE;
}

/* Compare names, not values. An inherited drive entry starts with '=' (e.g. =C:=C:\). */
static int environment_order(const WCHAR *a, const WCHAR *b)
{
    const WCHAR *left = wcschr(a + 1, L'='), *right = wcschr(b + 1, L'=');
    return CompareStringOrdinal(a, left ? (int)(left - a) : -1, b, right ? (int)(right - b) : -1, TRUE);
}

/* Build a private Unicode block. Never set variables on the launcher, even
 * temporarily. Replace all inherited case variants and retain drive entries. */
static BOOL child_environment(struct overrides env, const WCHAR *app_id, WCHAR **result)
{
    WCHAR app[32], game[32], *inherited, *block, *out;
    const WCHAR *p;
    size_t capacity, i;
    *result = NULL;
    if (app_id)
    {
        if (swprintf(app, ARRAYSIZE(app), L"SteamAppId=%ls", app_id) < 0 ||
            swprintf(game, ARRAYSIZE(game), L"SteamGameId=%ls", app_id) < 0)
            return error("format child environment", ERROR_INVALID_DATA);
        env.rows[env.count++] = app;
        env.rows[env.count++] = game;
    }
    if (!env.count) return TRUE;
    inherited = GetEnvironmentStringsW();
    if (!inherited) return error("read child environment", GetLastError());
    for (p = inherited; *p; p += wcslen(p) + 1) {}
    capacity = p - inherited + 1;
    for (i = 0; i < env.count; ++i) capacity += wcslen(env.rows[i]) + 1;
    block = malloc(capacity * sizeof(*block));
    if (!block)
    {
        FreeEnvironmentStringsW(inherited);
        return error("allocate child environment", ERROR_OUTOFMEMORY);
    }
    out = block;
    for (p = inherited; *p; p += wcslen(p) + 1)
    {
        for (i = 0; i < env.count; ++i)
            if (environment_order(p, env.rows[i]) == CSTR_EQUAL) break;
        if (i == env.count)
        {
            size_t n = wcslen(p) + 1;
            wmemcpy(out, p, n);
            out += n;
        }
    }
    FreeEnvironmentStringsW(inherited);
    for (i = 0; i < env.count; ++i)
    {
        WCHAR *pos = block;
        size_t n = wcslen(env.rows[i]) + 1;
        while (pos < out && environment_order(pos, env.rows[i]) == CSTR_LESS_THAN) pos += wcslen(pos) + 1;
        wmemmove(pos + n, pos, out - pos);
        wmemcpy(pos, env.rows[i], n);
        out += n;
    }
    *out = 0;
    *result = block;
    return TRUE;
}

static BOOL command_line(const WCHAR *args, int length, WCHAR *line)
{
    WCHAR *out = line, *end = line + LIMIT - 1;
    const WCHAR *p = args;
    while (p < args + length)
    {
        BOOL quote = !*p || wcspbrk(p, L" \t\r\n\v\f\"") != NULL;
        if (out != line)
        {
            if (out == end) return FALSE;
            *out++ = L' ';
        }
        if (quote)
        {
            if (out == end) return FALSE;
            *out++ = L'"';
        }
        for (;;)
        {
            size_t n = wcsspn(p, L"\\");
            p += n;
            /* A literal quote takes 2n+1 slashes; a closing quote takes 2n. */
            if (*p == L'"') n = 2 * n + 1;
            else if (!*p && quote) n *= 2;
            if (n > (size_t)(end - out)) return FALSE;
            wmemset(out, L'\\', n);
            out += n;
            if (!*p) break;
            if (out == end) return FALSE;
            *out++ = *p++;
        }
        if (quote)
        {
            if (out == end) return FALSE;
            *out++ = L'"';
        }
        ++p;
    }
    *out = 0;
    return TRUE;
}

static BOOL run(const WCHAR *exe, WCHAR *line, const WCHAR *cwd, WCHAR *environment, DWORD *code)
{
    static const DWORD ids[] = {STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, STD_ERROR_HANDLE};
    HANDLE handles[3] = {0}, self = GetCurrentProcess();
    STARTUPINFOEXW si = {0};
    PROCESS_INFORMATION pi = {0};
    SIZE_T bytes = 0;
    BOOL initialized = FALSE, ok = FALSE;
    unsigned int i;

    /* Redirected handles need not be inheritable. Pass only our three copies. */
    for (i = 0; i < 3; ++i)
    {
        HANDLE source = GetStdHandle(ids[i]);
        if (!source || source == INVALID_HANDLE_VALUE)
        {
            SECURITY_ATTRIBUTES sa = {sizeof(sa), NULL, TRUE};
            if (i) { error("missing stdout/stderr", ERROR_INVALID_HANDLE); goto done; }
            handles[i] = CreateFileW(L"NUL", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
                                     &sa, OPEN_EXISTING, 0, NULL);
            if (handles[i] == INVALID_HANDLE_VALUE) { error("open NUL", GetLastError()); goto done; }
        }
        else if (!DuplicateHandle(self, source, self, &handles[i], 0, TRUE, DUPLICATE_SAME_ACCESS))
        {
            error("duplicate standard handle", GetLastError());
            goto done;
        }
    }
    si.StartupInfo.cb = sizeof(si);
    si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
    si.StartupInfo.hStdInput = handles[0];
    si.StartupInfo.hStdOutput = handles[1];
    si.StartupInfo.hStdError = handles[2];
    InitializeProcThreadAttributeList(NULL, 1, 0, &bytes);
    if (!bytes) { error("size handle list", GetLastError()); goto done; }
    si.lpAttributeList = malloc(bytes);
    if (!si.lpAttributeList) { error("allocate handle list", ERROR_OUTOFMEMORY); goto done; }
    initialized = InitializeProcThreadAttributeList(si.lpAttributeList, 1, 0, &bytes);
    if (!initialized || !UpdateProcThreadAttribute(si.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                                                   handles, sizeof(handles), NULL, NULL))
    {
        error("prepare handle list", GetLastError());
        goto done;
    }
    if (!CreateProcessW(exe, line, NULL, NULL, TRUE,
                        EXTENDED_STARTUPINFO_PRESENT | (environment ? CREATE_UNICODE_ENVIRONMENT : 0),
                        environment, *cwd ? cwd : NULL, &si.StartupInfo, &pi))
    {
        error("CreateProcessW", GetLastError());
        goto done;
    }
    CloseHandle(pi.hThread);
    if (WaitForSingleObject(pi.hProcess, INFINITE) != WAIT_OBJECT_0) error("wait for child", GetLastError());
    /* The process is signalled: 259 is also a possible final DWORD. */
    else if (!GetExitCodeProcess(pi.hProcess, code)) error("GetExitCodeProcess", GetLastError());
    else ok = TRUE;
    CloseHandle(pi.hProcess);
done:
    if (initialized) DeleteProcThreadAttributeList(si.lpAttributeList);
    free(si.lpAttributeList);
    for (i = 0; i < 3; ++i) if (handles[i] && handles[i] != INVALID_HANDLE_VALUE) CloseHandle(handles[i]);
    return ok;
}

static BOOL publish(const WCHAR *path, DWORD code)
{
    /* Stage beside the destination so a short write cannot publish a result. */
    static WCHAR temp[LIMIT + 32];
    char line[12];
    DWORD written, err = 0;
    int n = snprintf(line, sizeof(line), "%lu\n", code);
    HANDLE file;

    if (n <= 0 || (size_t)n >= sizeof(line) ||
        swprintf(temp, ARRAYSIZE(temp), L"%ls.%08lx.tmp", path, GetCurrentProcessId()) < 0)
        return error("format result", ERROR_INVALID_DATA);
    file = CreateFileW(temp, GENERIC_WRITE, 0, NULL, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, NULL);
    if (file == INVALID_HANDLE_VALUE) return error("stage result", GetLastError());
    if (!WriteFile(file, line, (DWORD)n, &written, NULL)) err = GetLastError();
    else if (written != (DWORD)n) err = ERROR_WRITE_FAULT;
    else if (!FlushFileBuffers(file)) err = GetLastError();
    if (!CloseHandle(file) && !err) err = GetLastError();
    if (!err && !MoveFileExW(temp, path, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) err = GetLastError();
    if (!err) return TRUE;
    DeleteFileW(temp);
    return error("publish result", err);
}

int wmain(int argc, WCHAR **argv)
{
    static WCHAR args[LIMIT], cwd[LIMIT], line[LIMIT];
    struct overrides env = {0};
    const WCHAR *env_file, *app_id;
    WCHAR *environment;
    BOOL ok;
    int length, cwd_length;
    DWORD code, type;
    if (!launch_options(argc, argv, &env_file, &app_id))
    {
        fputs("usage: fex-x64-launch.exe ARGV_FILE CWD_FILE RESULT_FILE [ENV_FILE] [--steam-app-id ID]\n", stderr);
        return 2;
    }
    if (!read_utf8(argv[1], args, &length) || !read_utf8(argv[2], cwd, &cwd_length)) return 1;
    if ((args[0] != L'C' && args[0] != L'c') || args[1] != L':' ||
        (args[2] != L'\\' && args[2] != L'/') || !args[3] || wcschr(args, L'"'))
    {
        fputs("fex-x64-launch: expected an absolute C: executable path\n", stderr);
        return 2;
    }
    if (wmemchr(cwd, 0, cwd_length))
    {
        fputs("fex-x64-launch: embedded NUL in cwd\n", stderr);
        return 2;
    }
    if (app_id && !steam_target(args)) return 2;
    if (!command_line(args, length, line))
    {
        fputs("fex-x64-launch: command line too long\n", stderr);
        return 2;
    }
    /* Reject scripts before CreateProcessW can delegate a batch file to cmd. */
    if (!GetBinaryTypeW(args, &type)) { error("GetBinaryTypeW", GetLastError()); return 1; }
    if (type != SCS_64BIT_BINARY)
    {
        fputs("fex-x64-launch: expected a 64-bit Windows executable\n", stderr);
        return 2;
    }
    if (env_file)
    {
        static char bytes[LIMIT - 1];
        DWORD count;
        if (!read_input(env_file, bytes, sizeof(bytes), &count) || !parse_environment(bytes, count, &env)) return 1;
    }
    if (!child_environment(env, app_id, &environment)) return 1;
    ok = run(args, line, cwd, environment, &code);
    free(environment);
    return ok && publish(argv[3], code) ? 0 : 1;
}

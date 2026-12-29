/* Explicit UTF-8 applies to literal bytes in RTF, not to the document's hex escapes. */
#include <windows.h>
#include <richedit.h>
#include <stdio.h>

static int expect(HWND edit, const char *name, const WCHAR *want)
{
    WCHAR text[128];
    int len = GetWindowTextW(edit, text, ARRAYSIZE(text));
    if (len && !wcscmp(text, want)) return 0;
    printf("%s: got %d characters, first U+%04x\n", name, len, len ? text[0] : 0);
    return 1;
}

static DWORD CALLBACK stream_read(DWORD_PTR cookie, BYTE *buf, LONG size, LONG *read)
{
    const char **pos = (const char **)cookie;
    *read = min(size, strlen(*pos));
    memcpy(buf, *pos, *read);
    *pos += *read;
    return 0;
}

int main(void)
{
    static const char agreement[] = "{\\rtf1 {\\colortbl;\\red108\\green102\\blue94;}\\cf1 在开始游戏前，请您仔细阅读"
        "{\\field{\\*\\fldinst HYPERLINK \"https://example.org/\"}{\\fldrslt {\\cf1 用户协议}}}。}";
    static const char mixed[] = "{\\rtf1\\ansi\\ansicpg1252 协议\\'e9保护\\u25919?策}";
    static const char western[] = "{\\rtf1\\ansi\\ansicpg1252 caf\xe9}";
    const char *pos = mixed;
    EDITSTREAM stream = { (DWORD_PTR)&pos, 0, stream_read };
    SETTEXTEX set = { ST_SELECTION, CP_UTF8 };
    HWND edit;
    int failed;

    if (!LoadLibraryW(L"msftedit.dll") ||
        !(edit = CreateWindowW(L"RICHEDIT50W", L"<>", WS_POPUP | ES_MULTILINE,
                               0, 0, 500, 200, NULL, NULL, NULL, NULL)))
    {
        printf("could not create RichEdit control: %lu\n", GetLastError());
        return 1;
    }
    SendMessageW(edit, EM_SETSEL, 1, 1);
    SendMessageW(edit, EM_SETTEXTEX, (WPARAM)&set, (LPARAM)agreement);
    failed = expect(edit, "UTF-8 selection", L"<在开始游戏前，请您仔细阅读用户协议。>");
    SendMessageW(edit, EM_STREAMIN, MAKELONG(SF_RTF | SF_USECODEPAGE, CP_UTF8), (LPARAM)&stream);
    failed |= expect(edit, "mixed stream", L"协议é保护政策");
    if (stream.dwError) { printf("stream error %lu\n", stream.dwError); failed = 1; }
    set.flags = ST_DEFAULT;
    set.codepage = CP_ACP;
    SendMessageW(edit, EM_SETTEXTEX, (WPARAM)&set, (LPARAM)western);
    failed |= expect(edit, "document code page", L"café");
    /* SendMessageA would transcode the RTF header before this Unicode control sees it. */
    SendMessageW(edit, WM_SETTEXT, 0, (LPARAM)"{\\rtf1\\ansi\\ansicpg1252 \\'e9}");
    failed |= expect(edit, "WM_SETTEXT", L"é");
    DestroyWindow(edit);
    if (!failed) puts("richedit-utf8: ok");
    return failed;
}

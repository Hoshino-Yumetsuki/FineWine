/* Run with wine start /wait under zh_CN.UTF-8. Exit codes identify the failed check
 * since the program's stdout belongs to its own console, not the test script. */
#include <windows.h>

int main(void)
{
    HANDLE out = GetStdHandle(STD_OUTPUT_HANDLE);
    CONSOLE_FONT_INFOEX font = { .cbSize = sizeof(font) };
    CONSOLE_SCREEN_BUFFER_INFO info;
    CHAR_INFO cells[6];
    SMALL_RECT row = {0, 0, 5, 0};
    COORD zero = {0, 0}, size = {6, 1};
    DWORD written;

    if (GetConsoleOutputCP() != 936 || !GetCurrentConsoleFontEx(out, FALSE, &font)) return 1;
    if (font.dwFontSize.X <= 0 || font.dwFontSize.X >= font.dwFontSize.Y) return 2;
    if (!SetConsoleCursorPosition(out, zero) || !WriteConsoleW(out, L"A中文B", 4, &written, NULL) ||
        written != 4 || !GetConsoleScreenBufferInfo(out, &info) || info.dwCursorPosition.X != 6) return 3;
    if (!ReadConsoleOutputW(out, cells, size, zero, &row) || cells[0].Char.UnicodeChar != 'A' ||
        cells[1].Char.UnicodeChar != L'中' || !(cells[1].Attributes & COMMON_LVB_LEADING_BYTE) ||
        !(cells[2].Attributes & COMMON_LVB_TRAILING_BYTE) || cells[3].Char.UnicodeChar != L'文' ||
        cells[5].Char.UnicodeChar != 'B') return 4;

    if (!SetConsoleCursorPosition(out, (COORD){2, 0}) || !WriteConsoleW(out, L"x", 1, &written, NULL) ||
        !ReadConsoleOutputW(out, cells, size, zero, &row) || cells[1].Char.UnicodeChar != ' ' ||
        cells[2].Char.UnicodeChar != 'x' || cells[3].Char.UnicodeChar != L'文') return 5;

    /* PowerShell switches to UTF-8. A two-cell character can't straddle the right edge. */
    if (!SetConsoleOutputCP(CP_UTF8) || !SetConsoleCursorPosition(out, (COORD){info.dwSize.X - 1, 0}) ||
        !WriteConsoleW(out, L"宽!", 2, &written, NULL) || !GetConsoleScreenBufferInfo(out, &info) ||
        info.dwCursorPosition.Y != 1 || info.dwCursorPosition.X != 3) return 6;
    row.Top = row.Bottom = 1;
    if (!ReadConsoleOutputW(out, cells, size, zero, &row) || cells[0].Char.UnicodeChar != L'宽' ||
        cells[2].Char.UnicodeChar != '!') return 7;
    return 0;
}

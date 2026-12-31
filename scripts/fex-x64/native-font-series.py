# SPDX-License-Identifier: LGPL-2.1-or-later
"""Use 0137's Wine UI fonts with Obelisk and the guest's file-backed FreeType."""

from pathlib import Path
import re


FILES = {'0137': ('dlls/user32/dialog.c', 'dlls/win32u/font.c')}
SERIES = tuple(FILES)


def required(path):
    return path.parent.name == 'runtime' and path.name[:4] in FILES


def _once(diff, old, new):
    if diff.count(old) != 1:
        raise ValueError(f'0137: expected one {old!r}')
    return diff.replace(old, new)


def _dialog(diff):
    # DIALOG_CreateIndirect already has a display DC. Do not load a driver or
    # cache a transient failure. EnumFontFamiliesExW can return zero on error
    # as well as when the callback stops enumeration: require a real match.
    diff = _once(diff, '+    return 0;   /* found */', '''+    if (lstrcmpiW( lf->lfFaceName, L"System Font" )) return 1;
+    *(BOOL *)lp = TRUE;
+    return 0;''')
    diff = _once(diff, '''+static BOOL mac_font_available(void)
+{
+    static int available = -1;''', '''+static BOOL mac_font_available( HDC dc )
+{
+    BOOL available = FALSE;''')
    diff = _once(diff, '''+    HDC dc;
+
+    if (available != -1) return available;
+    available = 0;''', '''+
+    if (!dc || !GetModuleHandleW( L"wineobelisk.drv" )) return FALSE;''')
    diff = _once(diff, '''+    /* the Mac's system font is only there on a Mac */
+    if (!GetModuleHandleW( L"winemac.drv" ) && (GetDesktopWindow(), !GetModuleHandleW( L"winemac.drv" )))
+        return FALSE;
+    lstrcpyW( lf.lfFaceName, L"System Font" );''', '+    lstrcpyW( lf.lfFaceName, L"System Font" );')
    diff = _once(diff, '''+    if ((dc = NtUserGetDC( 0 )))
+    {
+        available = !EnumFontFamiliesExW( dc, &lf, (FONTENUMPROCW)mac_font_enum_proc, 0, 0 );
+        NtUserReleaseDC( 0, dc );
+    }''', '+    EnumFontFamiliesExW( dc, &lf, mac_font_enum_proc, (LPARAM)&available, 0 );')

    # comdlg32 can pass its own hInst with an application's custom template.
    # faceName still points into the original DS_SETFONT template after parsing.
    diff = _once(diff, 'is_wine_module( HINSTANCE instance )',
                 'is_wine_template( HINSTANCE instance, const WCHAR *face )')
    diff = _once(diff, '!VirtualQuery( dos, &info, sizeof(info) ) || info.Type != MEM_IMAGE || info.AllocationBase != dos',
                 '!VirtualQuery( face, &info, sizeof(info) ) || info.Type != MEM_IMAGE || info.AllocationBase != dos')
    return _once(diff, 'template.pointSize > 0 && is_wine_module( hInst ) && mac_font_available()',
                 'template.pointSize > 0 && is_wine_template( hInst, template.faceName ) && mac_font_available( dc )')


def _font(diff):
    # SFNS.ttf's Windows en-US name ID 1 is "System Font". It may be the
    # *second* name; populate_system_links ignores aliases. Link the actual
    # family, not an alias, and never follow a registry-only replacement.
    diff = _once(diff, '''+    const char *env;
+
+    if (result != -1) return result;
+    result = 0;
+    if ((env = getenv( "FINEWINE_MAC_FONT" )) && !strcmp( env, "0" )) return FALSE;''', '''+
+    if (result != -1) return result;
+    result = 0;''')
    diff = _once(diff, '+static void finewine_wine_ui_font_subst(void)', '''+static const WCHAR *finewine_system_font(void)
+{
+    struct gdi_font_family *family;
+    const char *env = getenv( "FINEWINE_MAC_FONT" );
+
+    if (env && !strcmp( env, "0" )) return NULL;
+    family = find_family_from_any_name( L"System Font" );
+    return family && !family->replacement ? family->family_name : NULL;
+}
+
+static void finewine_wine_ui_font_subst(void)''')
    diff = _once(diff, '''+    unsigned int i;
+
+    if (!finewine_is_wine_ui_process() || !find_family_from_any_name( L"System Font" )) return;
+    for (i = 0; i < ARRAY_SIZE(dialog_fonts); i++) add_gdi_font_subst( dialog_fonts[i], -1, L"System Font", -1 );''', '''+    const WCHAR *name;
+    unsigned int i;
+
+    if (!finewine_is_wine_ui_process() || !(name = finewine_system_font())) return;
+    for (i = 0; i < ARRAY_SIZE(dialog_fonts); i++) add_gdi_font_subst( dialog_fonts[i], -1, name, -1 );''')
    diff = _once(diff, '''+    if (!find_gdi_font_link( L"System Font" ) && find_family_from_any_name( L"System Font" ))
+    {''', '''+    {
+        const WCHAR *name = finewine_system_font();
+        if (!name || find_gdi_font_link( name )) return;''')
    diff = _once(diff, 'populate_system_links( L"System Font",', 'populate_system_links( name,')
    # Linux wchar_t is 32-bit. Only change literals in added Unix code;
    # Wine WCHAR and the PE program names are UTF-16 on both architectures.
    return ''.join(re.sub(r'\bL"', 'u"', line) if line.startswith('+') else line
                   for line in diff.splitlines(keepends=True))


def adapt(path: Path):
    """Return only the reviewed file diffs for git apply --recount."""
    if not required(path):
        raise ValueError(f'not a native font patch: {path.name}')
    parts = re.split(r'(?m)(?=^diff --git )', path.read_text())
    selected = []
    for file in FILES[path.name[:4]]:
        matches = [d for d in parts if d.startswith(f'diff --git a/{file} b/{file}\n')]
        if len(matches) != 1 or matches[0].count(f'--- a/{file}\n+++ b/{file}\n') != 1:
            raise ValueError(f'{path.name}: expected one diff for {file}')
        diff = (_dialog if file.endswith('/dialog.c') else _font)(matches[0])
        for marker in ('"Wine builtin DLL"', '"FINEWINE_MAC_FONT"'):
            if diff.count(marker) != 1:
                raise ValueError(f'{path.name}: expected one {marker} in {file}')
        if 'winemac.drv' in diff or 'CoreText' in diff:
            raise ValueError(f'unexpected Mac dependency in {file}')
        selected.append(diff)
    return ''.join(selected)

# Chinese, Japanese and Korean text

FineWine uses the Mac's fonts for Chinese, Japanese and Korean text. Programs can ask Windows
for a font by name or read the font files themselves. The two paths need different fixes.

> [!NOTE]
> **Status (2026-12-24):** Runtime patch 0029 and `CJKFonts.swift` handle Windows font names
> and fallback. The patch was widened for Wine 12 ([54-wine-12-rebase.md](54-wine-12-rebase.md)).
> Runtime patch 0193 handles programs that scan the fonts folder, checked in a Chinese-language
> game. For input methods see [35-keys-with-a-chinese-input-method.md](35-keys-with-a-chinese-input-method.md).

## What was wrong

Measured on 2026-11-17 with `tests/runtime/cjk.c` in a new prefix, before the change:

- **The code pages were fine.** Shift-JIS (932), GBK (936), Korean (949) and Big5 (950) convert
  both ways, and the ANSI code page follows the locale Wine is started with.
- **The fonts were not.** Every one of 27 fonts that programs ask for drew all seven sample
  characters (kana, kanji, simplified and traditional Han, Hangul) as empty boxes. That covers
  Wine's dialog fonts, Arial, and the Windows East Asian fonts themselves: "MS Gothic",
  "Microsoft YaHei", "PMingLiU", "Malgun Gothic" and the rest.

The Mac has the fonts, and Wine loads all 887 families. Nothing points at them:

- Programs ask for Windows' East Asian fonts by name. A Mac does not have them, so Wine
  substitutes Arial.
- Wine's GDI font links name those same Windows fonts. Its links are what lets a font with no
  glyph for a character borrow one from another font.
- DirectWrite's fallback, which Chromium-based launchers draw text with, names Linux's Noto CJK
  fonts.

## What the runtime does

**Windows names for the Mac's fonts.** `wine.inf` writes `HKCU\Software\Wine\Fonts\Replacements`.
GDI and DirectWrite both read this key, and each entry makes a Windows font name an alias of a
Mac font. Each entry is a list, and the first font in it that is installed is used. A real font
of the Windows name, installed in the prefix, always wins.

| Windows fonts | Mac font used |
|---|---|
| MS UI Gothic, MS Gothic, MS PGothic, Meiryo (UI), Yu Gothic (UI) | Hiragino Sans W3 (Hiragino Kaku Gothic ProN) |
| MS Mincho, MS PMincho, Yu Mincho | Hiragino Mincho ProN W3 |
| Microsoft YaHei (UI), SimHei, DengXian | PingFang SC if downloaded, else Hiragino Sans GB W3, Heiti SC |
| SimSun, NSimSun | Songti SC (STSong), then the above |
| KaiTi, FangSong | Kaiti SC or STFangsong if downloaded, else Songti SC |
| Microsoft JhengHei (UI) | PingFang TC if downloaded, else Heiti TC |
| PMingLiU, MingLiU (and the HKSCS and ExtB variants) | Songti TC, then Heiti TC |
| DFKai-SB | Kaiti TC or BiauKai if downloaded, else Songti TC |
| Malgun Gothic, Gulim, Dotum (and -Che) | Apple SD Gothic Neo, then AppleGothic |
| Batang, Gungsuh (and -Che) | AppleMyungjo if present, else Apple SD Gothic Neo |

**Localized names.** Programs written for these languages often ask for a font by its own name:
宋体 (SimSun), 微软雅黑 (Microsoft YaHei), ＭＳ ゴシック (MS Gothic), 新細明體 (PMingLiU), 맑은
고딕 (Malgun Gothic) and so on. Wine reads `wine.inf` in the system code page, so those names
can't go there. The FineWine app writes them into each prefix's registry instead, with the same
Mac fonts as the English names (`CJKFonts.swift`), when a prefix's settings are applied.
Checked in a prefix: without them all six names tried fell back to Arial in GDI and were
missing from DirectWrite; with them both resolve every one.

This is FineWine's only. The patcher's CrossOver bottles keep CrossOver's own font list (the
user's decision, 2026-11-17).

Arial Unicode MS comes last in every list. Every other font in the table except PingFang and
the Kaiti fonts lives in `/System/Library/Fonts` and ships with macOS. PingFang and Kaiti are
downloadable fonts.

**Font links for every font.** Once the Windows names exist, Wine's own font links resolve, so
any font falls back to the East Asian fonts for characters it lacks. On Windows the link order
follows the system locale, and so it does here. The order decides which language's forms shared
Han characters take.

Wine picks its link lists by whichever font "MS Shell Dlg" is substituted to. With "Mac
appearance" on, FineWine sets that substitute to Helvetica Neue, which no list is keyed on.
When nothing matches, the runtime now picks the list by the ANSI code page. Before, it picked
nothing.

**DirectWrite.** After each Noto font, the system fallback now lists the font Windows itself
falls back to:

- Yu Gothic UI for Japanese
- Microsoft YaHei for Simplified Chinese
- Microsoft JhengHei for Traditional Chinese
- Malgun Gothic for Korean

The replacements above make each of these a Mac font. The fallback also matches a region locale
such as "zh-CN" or "ko-KR" to the mappings made for its script or language ("zh-Hans", "ko").
Before, only exact names matched, so Chinese and Korean text got Japanese forms.

After the change, the same test passes in full:

- GDI draws every font, with Wine's default dialog font and with FineWine's.
- The DirectWrite fallback finds a font for each script in each locale, and follows the locale:
  Simplified forms for zh-CN, Traditional for zh-TW, Hangul first for ko-KR.

## Programs that read the font files

A Unity game drew its embedded Chinese text but left four buttons blank. The icons still
appeared. A file trace showed the game enumerating `C:\windows\Fonts\*` for the other labels.
The folder was empty even though Wine already listed the Mac's fonts in the registry. The
loader reads family names from the files themselves. Registry aliases cannot change those
names. In separate test prefixes, Winetricks `unifont`, `cjkfonts`, `corefonts` and a combination
of the last two did not restore the missing text.

[Runtime patch 0193](../../patches/runtime/0193-win32u-expose-mac-system-fonts-to-file-based-loaders.patch)
uses win32u's existing CoreText scan to link public `.ttf`, `.otf`, `.ttc` and `.otc` files from
`/System/Library/Fonts` into the prefix's Windows Fonts folder. It links each collection once,
not once per face. No font data is copied. It leaves installed files and links in place, skips
redirected directories and does not link fonts from user-writable locations. Existing prefixes
pick up the links when the updated runtime initializes fonts. There is no need to recreate them.

Wine scans Windows Fonts **before** loading external fonts. Treating these links as local
installations made some external faces disappear from DirectWrite's registry list after a
restart. The directory scan now skips links to the system font tree; CoreText continues to
register the originals. Programs can still open the links directly.

With the patched runtime, all four labels returned in the same saved scene. On the test Mac,
`tests/runtime/cjk.c` opened 90 individual fonts and 112 collections through Win32. The code
page, GDI and DirectWrite results matched the unmodified runtime across the default, Japanese,
Simplified Chinese, Traditional Chinese and Korean starts, including restarts of the same prefix.

## Language for non-Unicode programs

Unicode programs, most games among them, show every language whatever this is set to.
Programs that are not Unicode, older installers among them, read and write text in the ANSI
code page. Windows sets that code page through "Language for non-Unicode programs", and a
FineWine prefix has the same setting under **Configuration → Windows**:

| Choice | Code page | What FineWine sets |
|---|---|---|
| Automatic | what Wine derives from the Mac's language and region | nothing |
| English | 1252 | `LC_CTYPE=en_US.UTF-8` |
| 日本語 | 932 | `LC_CTYPE=ja_JP.UTF-8` |
| 简体中文 | 936 | `LC_CTYPE=zh_CN.UTF-8` |
| 繁體中文 | 950 | `LC_CTYPE=zh_TW.UTF-8` |
| 한국어 | 949 | `LC_CTYPE=ko_KR.UTF-8` |

Wine takes the ANSI code page from `LC_CTYPE`. An inherited `LC_ALL` would override that, so
FineWine drops it when a language is chosen.

Wine's interface language follows `LC_MESSAGES` or `LANG`, or the Mac's language when neither is
set, so it stays the Mac's. The region formats (dates, numbers) follow the chosen language, as
they did in the test.

A Mac set to English with the region Japan gets code page 1252 on Automatic, because Wine needs
both the language and the region. Choose 日本語 for 932.

## Not yet checked

- **Typing.** The Mac driver passes macOS input methods through to Windows programs. Nothing
  here has tested typing Chinese, Japanese or Korean, because the tests don't drive the
  keyboard.
- **Console windows** (`cmd`, a program's console) draw with GDI fonts and should get the same
  fallback. Nothing has looked at one.
- **Installers and launchers.** The in-game check above does not cover Chinese, Japanese or
  Korean installers or launchers.

The checks run as part of `scripts/test-finewine-runtime.sh` (step 6a).

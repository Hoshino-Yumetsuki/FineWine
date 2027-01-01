#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Stage the WSD Cocoa menu from an exported Wine tree, before bundle signing.

python3 -IB scripts/fex-x64/menu-resources.py --source WINE_EXPORT --output NEW/Contents/Resources
"""

import argparse
import json
import os
from pathlib import Path
import re
import sys


KEYS = (
    'STRING_MENU_ITEM_HIDE_APPNAME', 'STRING_MENU_ITEM_HIDE_OTHERS', 'STRING_MENU_ITEM_SHOW_ALL',
    'STRING_MENU_ITEM_QUIT_APPNAME', 'STRING_MENU_WINDOW', 'STRING_MENU_ITEM_MINIMIZE',
    'STRING_MENU_ITEM_ZOOM', 'STRING_MENU_ITEM_BRING_ALL_TO_FRONT',
)


# Existing context-free Wine PO message identifiers, not application labels.
# The signed WSD is shared by all programs. A private display bundle copies
# this same table; the host never guesses the language from a window title.
FILE_MESSAGES = {
    'FW_FILE_OPEN': 'Open', 'FW_FILE_OPEN_TITLE': 'Open File',
    'FW_FILE_SAVE': 'Save', 'FW_FILE_SAVE_AS': 'Save As',
    'FW_FILE_SELECT_FOLDER': 'Select Folder', 'FW_FILE_CANCEL': 'Cancel',
    'FW_FILE_BACK': 'Back', 'FW_FILE_UP': 'Up One Level', 'FW_FILE_DOWNLOADS': 'Downloads',
    'FW_FILE_NAME': 'File name:', 'FW_FILE_TYPES': 'Files of type:',
    'FW_FILE_REPLACE': 'Replace', 'FW_FILE_OVERWRITE': 'Confirm file overwrite',
}


PICKER_MESSAGES = {'FW_PICKER_OK': 'OK', 'FW_PICKER_CANCEL': 'Cancel'}


def localization(stem):
    # Wine uses POSIX names; use script-level Chinese resources so that e.g.
    # Hong Kong and Singapore aren't restricted to a particular territory.
    if stem in ('zh_CN', 'zh_TW'):
        return {'zh_CN': 'zh-Hans', 'zh_TW': 'zh-Hant'}[stem]
    match = re.fullmatch(r'([a-z]{2,3})(?:_([A-Z]{2}))?(?:@(latin|cyrillic))?', stem)
    if not match:
        raise ValueError(f'unsupported Wine catalog name: {stem}')
    language, region, modifier = match.groups()
    script = {'latin': 'Latn', 'cyrillic': 'Cyrl'}.get(modifier)
    return '-'.join(part for part in (language, script, region) if part)


def valid_title(key, title):
    # The two format strings take exactly one object. Even an extra literal
    # percent or a positional argument is outside the MacHost contract.
    count = int(key.endswith('_APPNAME'))
    return (bool(title.strip()) and title.isprintable() and
            title.count('%') == title.count('%@') == count)


def menu_source(path):
    text = re.sub(r'/\*.*?\*/', '', path.read_text(encoding='utf-8-sig'), flags=re.S)
    titles = {}
    for line in text.splitlines():
        entry = re.fullmatch(r'\s*(STRING_MENU_\w+)\s+L?"((?:[^"\\]|\\.|"")*)"\s*(?://.*)?', line)
        if not entry or entry[1] not in KEYS:
            continue
        key = entry[1]
        title = json.loads('"' + entry[2].replace('""', r'\"') + '"')
        if key in titles or not valid_title(key, title):
            raise ValueError(f'{path}: duplicate or invalid {key}')
        titles[key] = title
    missing = sorted(set(KEYS) - titles.keys())
    if missing:
        raise ValueError(f'{path}: missing {", ".join(missing)}')
    return titles


# Only singular, context-free messages are used by this STRINGTABLE. Match
# by msgid, not by source line numbers or the order of the messages in a PO.
FIELD = re.compile(r'^(msgid|msgstr)[ \t]+(".*"(?:\n[ \t]*".*")*)[ \t]*$', re.M)
SKIP = re.compile(r'^(?:#,.*\bfuzzy\b|msgctxt\b|msgid_plural\b|#~)', re.M)


def translations(path, wanted):
    result = {}
    for block in re.split(r'\n[ \t]*\n', path.read_text(encoding='utf-8-sig')):
        if SKIP.search(block):
            continue
        fields = dict(FIELD.findall(block))
        if 'msgid' not in fields or 'msgstr' not in fields:
            continue
        # Wine's UTF-8 catalogs use the JSON-compatible subset of PO escapes.
        msgid = ''.join(json.loads(s) for s in fields['msgid'].splitlines())
        if msgid not in wanted:
            continue
        if msgid in result:
            raise ValueError(f'{path}: duplicate menu message {msgid!r}')
        result[msgid] = ''.join(json.loads(s) for s in fields['msgstr'].splitlines())
    return result


def generate(source, output):
    """Create a fresh Resources directory and return its Cocoa language tags."""
    source = Path(source).resolve(strict=True)
    output = Path(output)
    if os.path.lexists(output) or output.resolve().is_relative_to(source):
        raise ValueError('choose a new Resources directory outside the Wine export')
    if os.path.lexists(output.parent / '_CodeSignature'):
        raise ValueError('refusing to add resources to a signed bundle')
    original = menu_source(source / 'dlls/winemac.drv/winemac.rc')
    if (source / 'dlls/wineobelisk.drv/finewine-file.h').is_file():
        original.update(FILE_MESSAGES)
    if (source / 'dlls/wineobelisk.drv/finewine-picker.h').is_file():
        original.update(PICKER_MESSAGES)
    catalogs = sorted((source / 'po').glob('*.po'))
    if not catalogs:
        raise ValueError(f'{source}: no Wine PO catalogs')
    tables = {'en': original}
    for path in catalogs:
        tag = localization(path.stem)
        po = translations(path, set(original.values()))
        local = {key: po[msg] for key, msg in original.items() if msg in po and valid_title(key, po[msg])}
        # An English-only placeholder would preempt the user's next preferred
        # language. Fill individual holes, but omit entirely untranslated POs.
        if local:
            if tag in tables and tag != 'en':
                raise ValueError(f'duplicate Cocoa localization: {tag}')
            tables[tag] = {**original, **local}

    output.mkdir(parents=True)
    for tag, table in sorted(tables.items()):
        folder = output / (tag + '.lproj')
        folder.mkdir()
        with (folder / 'Localizable.strings').open('x', encoding='utf-8', newline='\n') as strings:
            for key in original:
                strings.write(f'"{key}" = {json.dumps(table[key], ensure_ascii=False)};\n')
    return sorted(tables)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--source', required=True, type=Path, help='the exported Wine source used for the build')
    parser.add_argument('--output', required=True, type=Path, help='new Resources directory, before codesign')
    args = parser.parse_args()
    try:
        tags = generate(args.source, args.output)
    except (OSError, ValueError) as error:
        sys.exit(f'menu-resources: {error}')
    print(f'{len(KEYS)} menu keys, {len(tags)} localizations in {args.output}: {", ".join(tags)}')


if __name__ == '__main__':
    main()

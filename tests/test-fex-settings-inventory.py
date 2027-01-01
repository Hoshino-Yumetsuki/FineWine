# SPDX-License-Identifier: LGPL-2.1-or-later
"""Static inventory, not a runtime test. Read the documented Git tree or --worktree."""
import argparse
import ast
from collections import Counter, defaultdict
import os
from pathlib import Path
import re
import subprocess
import sys
import unittest


ROOT = Path(__file__).resolve().parents[1]
DOCUMENT = ROOT / 'docs/fex-settings-parity.md'
SWIFT = 'finewine-app/Sources'
RUNNER = 'scripts/fex-x64'
HELPERS = ('runner.py', 'run-fex', 'wine-session.sh', 'shared-wine.py', 'graphics.py', 'heap-series.py')
STATES = {'supported', 'builtin', 'unrelated', 'missing'}
# Scope -> (source, type). Include backing metadata and nested records, not only controls.
MODELS = {
    'prefix': ('PrefixSettings', 'PrefixSettings'), 'metadata': ('Prefix', 'PrefixMetadata'),
    'program': ('Prefix', 'Program'), 'draft': ('FEXProgramDraft', 'FEXProgramDraft'),
    'command': ('RunCommand', 'CommandLog'), 'profile': ('SettingsProfile', 'SettingsProfile'),
    'share': ('SettingsProfile', 'SharedFile'), 'fix': ('GameFixChanges', 'GameFixChanges'),
    'desktop': ('PrefixSettings', 'VirtualDesktop'), 'dll': ('PrefixSettings', 'DLLOverride'),
    'variable': ('PrefixSettings', 'EnvironmentVariable'), 'budget': ('ShaderCaches', 'ShaderCacheLimit'),
    'limits': ('ShaderCaches', 'ShaderCacheLimits'), 'tag': ('PrefixTags', 'PrefixTag'),
    'drives': ('PrefixDrives', 'Saved'), 'bottle': ('CrossOverTools', 'CrossOverBottleSettings'),
}
ENUMS = {'panel': ('MainWindow', 'SettingsCategory'), 'category': ('ConfigurationTab', 'ConfigCategory'),
         'kind': ('GameFixChanges', 'GameFixKind'), 'tool': ('LaunchPlan', 'WineTool')}
# Controls without a dedicated persisted Swift field (system preferences, actions and session switches).
# The witness is a symbol in the ARM or shared UI path, not proof that the runner implements it.
ACTIONS = {
    'login': 'SMAppService', 'associations': 'setOpensWindowsExecutables', 'runtimeInstall': 'addRuntime',
    'runtimeMove': 'MoveRuntimeSheet', 'runtimeRegenerate': 'RegenerateRuntimeSheet',
    'runtimeRemove': 'remove(runtime)', 'snapshots': 'SnapshotsSettingsCard', 'movePrefix': 'movePrefix',
    'duplicate': 'duplicatePrefix', 'importBottle': 'ImportBottleSheet', 'steamTool': 'installSteamTool',
    'steamPage': 'SteamSettingsPageRow', 'steamChoice': 'SteamPlayWithMenu', 'liveUpscale': 'toggleUpscaling',
    'clearCache': 'clearShaderCaches', 'health': 'PrefixHealth', 'hang': 'captureHangSnapshot',
    'report': 'PerformanceReportingCard', 'gameFiles': 'ConfigEditorSheet', 'winetricks': 'WinetricksSheet',
    'discoverPrograms': 'findInstalledPrograms', 'command': 'RunCommandSheet', 'installer': 'runInstaller',
    'newWithProfile': 'NewPrefixSheet', 'profileSave': 'saveProfile', 'profileUpdate': 'updateProfile',
    'profileChoose': 'ProfilePreviewSheet', 'profileImportTarget': 'profile.preview_for',
    'profilePreview': 'SettingsChanges.summary', 'profileDetach': 'profile.detach',
    'profileKeep': 'profiles.keep', 'profileManage': 'ProfileManagerSheet', 'profileShare': 'readShared',
}


def git(*args, data=None):
    env = dict(os.environ, GIT_NO_LAZY_FETCH='1', GIT_ALLOW_PROTOCOL='', GIT_OPTIONAL_LOCKS='0',
               GIT_NO_REPLACE_OBJECTS='1')
    return subprocess.check_output(['git', *args], cwd=ROOT, env=env, input=data)


def sources(rev):
    """No checkout, generated runtime, prefix, app preferences, SDK or network required."""
    helpers = [f'{RUNNER}/{name}' for name in HELPERS]
    if rev == 'worktree':
        paths = [p for p in (ROOT / SWIFT).rglob('*.swift') if not p.is_symlink()]
        items = [(p, p.read_text(encoding='utf-8')) for p in paths + [ROOT / f for f in helpers if (ROOT / f).is_file()]]
    else:
        oid = git('rev-parse', '--verify', '--end-of-options', rev + '^{commit}').decode().strip()
        tree = git('ls-tree', '-r', '--name-only', oid, '--', SWIFT, *helpers).decode().splitlines()
        names = [name for name in tree if name.endswith('.swift') or name in helpers]
        data = git('cat-file', '--batch', data=''.join(f'{oid}:{f}\n' for f in names).encode())
        items = []
        offset = 0
        for name in names:
            start = data.index(b'\n', offset) + 1
            size = int(data[offset:start].split()[-1])
            items.append((Path(name), data[start:start + size].decode()))
            offset = start + size + 1
    result = {}
    for name, text in items:
        stem = name.parent.name + '.main' if name.name == 'main.swift' else name.name.removesuffix('.swift')
        if stem in result:
            raise ValueError(f'Ambiguous source name: {name}')
        result[stem] = text
    return result


def members(text, name):
    """Direct members under this project's Swift formatting, including nested model declarations."""
    match = re.search(rf'(?m)^( *)(?:\w+ )*(?:struct|enum) {name}\b[^\n]*\{{\s*$', text)
    if not match:
        raise ValueError(f'Cannot find declaration of {name}')
    indent = match[1]
    body = text[match.end():].split('\n' + indent + '}', 1)[0]
    return re.findall(rf'(?m)^{indent}    (\S[^\n]*)', body)


def fields(text, name):
    result = set()
    for line in members(text, name):
        decl = re.match(r'(?:(?:public|internal|private(?:\(set\))?|fileprivate) )*(?:var|let) (\w+)\b(.*)', line)
        if decl and ('{' not in decl[2] or '=' in decl[2].split('{')[0]):
            result.add(decl[1])  # include stored properties with didSet; exclude computed properties
    return result


def cases(text, name):
    return {item.split('=')[0].strip() for line in members(text, name) if line.startswith('case ')
            for item in re.sub(r'"[^"]*"', '', line[5:].split('//')[0]).split(',')}


def preference_keys(files):
    keys = set()
    for name, text in files.items():
        if name in HELPERS:
            continue
        keys.update(re.findall(r'@(?:App|Scene)Storage\("([^"\n]+)"', text))
        # A few shared preferences are read through an injected defaults suite, not @AppStorage.
        if not re.search(r'\bUserDefaults\b|@(?:App|Scene)Storage\(', text):
            continue
        keys.update(re.findall(r'\blet \w+Key\s*(?::\s*String\s*)?=\s*"([\w.]+)"', text))
        keys.update(re.findall(r'(?:UserDefaults\.standard|defaults)\.\w+\([^\n]*?forKey:\s*"([\w.]+)"', text))
    return keys


def rows(text):
    for i, line in enumerate(text.splitlines(), 1):
        if not line.startswith('|'):
            continue
        cells = [c.strip() for c in line.strip('|').split('|')]
        if cells[0] in ('Scope', 'Enum') or cells[0].startswith('-'):
            continue
        yield i, cells


def tokens(cell):
    if not re.fullmatch(r'`[\w.]+`(?: +`[\w.]+`)*', cell):
        raise ValueError(f'Expected space-separated `keys`, found {cell!r}')
    return re.findall(r'`([\w.]+)`', cell)


REVISION = None


class Inventory(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        doc = DOCUMENT.read_text(encoding='utf-8')
        cls.rev = REVISION or re.search(r'(?m)^Baseline: `([0-9a-f]{40})`', doc)[1]
        cls.code = sources(cls.rev)
        cls.inventory = defaultdict(dict)
        cls.choices = {}
        base, _, delta = doc.partition('## Integration delta')
        cls.candidate = 'enum FEXSettingsFeature:' in cls.code['DarwinFEXPlan']
        cls.read_inventory(base)
        if cls.candidate:
            cls.read_inventory(delta, overlay=True)
        print('Inventory source:', cls.rev, '(integration)' if cls.candidate else '(baseline)')
        for scope, items in sorted(cls.inventory.items()):
            print(f'{scope}: {len(items)}', dict(sorted(Counter(row[0] for row in items.values()).items())))

    @classmethod
    def read_inventory(cls, doc, overlay=False):
        seen = set()
        for number, cells in rows(doc):
            if len(cells) == 2:
                name, values = cells
                if name in cls.choices:
                    raise ValueError(f'Duplicate enum: {name}')
                cls.choices[name] = tokens(values)
                continue
            if len(cells) != 6:
                raise ValueError(f'{DOCUMENT.name}:{number}: expected six columns')
            scope, names, arm, state, fex, check = cells
            for name in tokens(names):
                if (scope, name) in seen:
                    raise ValueError(f'{DOCUMENT.name}:{number}: duplicate {scope}.{name}')
                seen.add((scope, name))
                if overlay and arm == 'same':
                    _, arm, _, previous_check = cls.inventory[scope][name]
                    if check == 'same':
                        check = previous_check
                cls.inventory[scope][name] = (state, arm, fex, check)

    def covered(self, scope, expected):
        self.assertEqual(set(self.inventory[scope]), set(expected), f'{scope}: update the inventory for source changes: '
                         f'undocumented={sorted(set(expected) - self.inventory[scope].keys())}, '
                         f'stale={sorted(self.inventory[scope].keys() - set(expected))}')

    def test_stored_fields_and_decoders(self):
        for scope, (file, name) in MODELS.items():
            with self.subTest(scope=scope):
                self.covered(scope, fields(self.code[file], name))
        # Detect computed-property mistakes and a new stored field forgotten by the custom decoder.
        decoded = set(re.findall(r'forKey:\s*\.(\w+)', self.code['PrefixSettings'].split('struct PrefixSettings:')[1]))
        self.covered('prefix', decoded)

    def test_ui_catalogues_and_preferences(self):
        for scope, (file, name) in ENUMS.items():
            self.covered(scope, cases(self.code[file], name))
        self.covered('app', preference_keys(self.code))
        self.covered('known', re.findall(r'KnownVariable\("(\w+)"', self.code['KnownVariables']))
        steam = self.code['SteamGameSettings']
        choices = steam.split('public static let all: [SteamGameSetting] = [')[1].split('\n    ]')[0]
        names = re.findall(r'(?:toggle\(|list\(|name: )"(FINEWINE_\w+)"', choices)
        if 'list(graphicsVariable,' in choices:
            names.append(re.search(r'graphicsVariable = "(\w+)"', steam)[1])
        self.covered('steam', names)
        self.covered('action', ACTIONS)
        swift = '\n'.join(v for k, v in self.code.items() if k not in HELPERS)
        for key, marker in ACTIONS.items():
            self.assertTrue(marker in swift, f'Review action.{key}: missing {marker}')

    def test_choices(self):
        enums = {name: 'PrefixSettings' for name in re.findall(r'^public enum (\w+):', self.code['PrefixSettings'], re.M)}
        enums.update(AppLanguage='LanguageManager', AccentPalette='Theme', SettingsIconStyle='MainWindow',
                     UpdateChannel='AppUpdate', OpenedFilePolicy='OpenedFile', ShaderOverlayDetail='ShaderOverlay',
                     ProtectedMacFolder='MacFolderAccess', TagColor='PrefixTags', CrossOverBackend='CrossOverTools')
        self.assertEqual(set(self.choices), set(enums))
        for name, file in enums.items():
            with self.subTest(enum=name):
                self.assertCountEqual(self.choices[name], cases(self.code[file], name))

    def test_evidence_and_acceptance(self):
        self.assertEqual(set(self.inventory), MODELS.keys() | ENUMS.keys() | {'app', 'known', 'steam', 'action'})
        for scope, entries in self.inventory.items():
            for name, (state, arm, fex, check) in entries.items():
                with self.subTest(setting=f'{scope}.{name}'):
                    self.assertIn(state, STATES)
                    self.assertGreaterEqual(len(check), 12)
                    for evidence in (arm, fex):
                        refs = re.findall(r'([\w.+-]+):(\d+)\b', evidence)
                        self.assertTrue(refs, 'Missing File:line consumer or boundary: ' + evidence)
                        for file, line in refs:
                            self.assertIn(file, self.code)
                            self.assertTrue(1 <= int(line) <= len(self.code[file].splitlines()), evidence)
                    if state == 'unrelated':
                        self.assertIn('only', fex.lower(), 'Explain why this is outside the target')

    def test_plan_and_negotiation(self):
        # Require every actual plan field and display capability to appear *in the FEX evidence*.
        column = '\n'.join(v[2] for group in self.inventory.values() for v in group.values())
        plan = self.code['DarwinFEXPlan']
        projected = fields(plan, 'DarwinFEXPlan')
        self.assertEqual(set(re.findall(r'\bplan\.(\w+)', column)), projected)
        features = cases(plan, 'FEXDisplayFeature')
        if self.candidate:
            features.update(cases(plan, 'FEXSettingsFeature'))
        self.assertEqual(set(re.findall(r'\bhello\.(\w+)', column)), features)
        consumers = self.code['run-fex'] + self.code['runner.py'] + self.code.get('graphics.py', '')
        for key in projected:
            self.assertTrue(re.search(rf"(?:options|config)(?:\[|\.get\()'{key}'", consumers),
                            f'No runner reader for plan.{key}')
        for flag in re.findall(r'case \w+ = "(fex\.[^"]+)"', plan):
            self.assertIn(flag, self.code['runner.py'])

    def test_prefix_projection_is_not_inferred_from_storage(self):
        # Read direct Swift inputs and explicitly follow the four derived groups. These are the
        # only prefix fields the baseline launch helper projects. A new route needs a review.
        plan = self.code['DarwinFEXPlan']
        prefix = self.code['PrefixSettings']
        stored = set(self.inventory['prefix'])
        readers = [plan]
        if self.candidate:
            readers += [self.code['DarwinFEX' + name] for name in ('Registry', 'Graphics', 'Input', 'LaunchPolicy')]
        inputs = set(re.findall(r'\bsettings\.(\w+)', '\n'.join(readers))) & stored
        for helper in ('fexCompilerOptions', 'effectiveDPI', 'renderScaleForBackend', 'defaultWineDebugChannels'):
            self.assertIn('settings.' + helper, plan)
            body = re.search(rf'\b(?:func|var) {helper}\b.*?\n    }}', prefix, re.S)[0]
            inputs.update(set(re.findall(r'\b\w+\b', body)) & stored)
        # Only the locale subset of environmentVariables passes the runner's filter.
        if 'settings.environmentVariables(' in plan:
            inputs.add('environment')
        documented = {key for key, row in self.inventory['prefix'].items() if re.search(r'\b(?:plan|policy)\.', row[2])}
        self.assertEqual(inputs, documented)
        for key, (state, _, fex, _) in self.inventory['prefix'].items():
            if state == 'supported':
                self.assertRegex(fex, r'\b(?:plan|policy)\.', key)
        if self.candidate:
            # Host-folder consent is deliberately *not* a profile control. The rest of the
            # projected inputs must have a home in the typed FEX preview partition.
            partition = self.code['FEXProfileApplication']
            selected = set(re.findall(r'take\(\\\.(\w+)|used\.(\w+)', partition))
            selected = {a or b for a, b in selected} & stored
            self.assertEqual(selected, inputs - {'keepFEXDownloadsInPrefix'})
        self.assertIn('if isOnRunner(prefix) { return prefix }', self.code['PrefixService'])

    def test_tools_agree_with_the_actual_dispatch_table(self):
        aliases = dict(re.findall(r'case \.(\w+): return "(\w+)"', self.code['PrefixService+Runner']))
        tree = ast.parse(self.code['runner.py'])
        tools = next(node.value for node in tree.body if isinstance(node, ast.Assign)
                     and any(isinstance(t, ast.Name) and t.id == 'TOOLS' for t in node.targets))
        offered = {ast.literal_eval(key) for key in tools.keys}
        documented = {aliases[key] for key, row in self.inventory['tool'].items() if row[0] == 'supported'}
        self.assertEqual(offered, documented)

    def test_profile_and_local_authority_are_separate(self):
        preview = self.code['ProfilePreviewSheet']
        if not self.candidate:
            self.assertIn('!model.isOnRunner($0)', preview)
            return
        self.assertIn('FEXProfileApplication(', preview)
        self.assertIn('FEXProgramDraft.supports', preview)
        self.assertIn('DarwinFEXDownloads.isShared(in: prefix)', self.code['AppModel'])
        self.assertIn('DarwinFEXDownloads.isShared(in: prefix)', self.code['PrefixService+Runner'])
        self.assertIn('profile.settings.keepFEXDownloadsInPrefix = true', self.code['SettingsProfile'])
        self.assertNotIn('recordChoice(', self.code['FEXProfileApplication'] + preview)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, add_help=False)
    source = parser.add_mutually_exclusive_group()
    source.add_argument('--worktree', dest='revision', action='store_const', const='worktree')
    source.add_argument('--ref', dest='revision')
    opts, rest = parser.parse_known_args()
    REVISION = opts.revision
    unittest.main(argv=[sys.argv[0], *rest])

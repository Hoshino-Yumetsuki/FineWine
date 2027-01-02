# SPDX-License-Identifier: LGPL-2.1-or-later
"""Read-only source audit: merged current inventory, pinned pre-integration ref or frozen baseline."""
import argparse
import ast
from collections import Counter, defaultdict
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import unittest


ROOT = Path(__file__).resolve().parents[1]
DOCUMENT = ROOT / 'docs/fex-settings-parity.md'
SIDECARS = ROOT / 'docs/fex-settings-sidecars.md'
SWIFT = 'finewine-app/Sources'
RUNNER = 'scripts/fex-x64'
SCRIPTS = ('runner.py', 'run-fex', 'wine-session.sh', 'shared-wine.py', 'graphics.py', 'heap-series.py',
           'display-identity.py', 'native-alert-series.py', 'native-file-series.py', 'msi.py', 'build-host.sh',
           'native-live-series.py', 'stage-display-policy.sh', 'stage-controllers.sh', 'controller-series.py',
           'dualsense-guest.h', 'dualsense-host.c', 'obelisk-live.h',
           'build.py', 'stage-files.sh', 'stage-progress.sh', 'obelisk-control.h', 'wine12-display.py', 'obelisk-file.h', 'build-dxmt-native.py', 'shader-recipes.py')
EXTRA_SOURCES = ('patches/fex-darwin/host/0054-game-focus.patch',
                 'patches/fex-darwin/host/0044-audio-follow-output.patch', 'patches/fex-darwin/host/0045-startup-activation.patch',
                 'runtime-extras/mac-host/FineWineControls.h', 'runtime-extras/mac-host/FineWineFiles.h', 'patches/fex-darwin/host/0026-native-files.patch',
                 'patches/dxmt/0022-winemetal-per-prefix-mtl-binary-archive.patch',
                 'patches/fex-darwin/host/0033-live-metalfx.patch',
                 'runtime-extras/mac-host/FineWineDisplayPolicy.h', 'runtime-extras/mac-host/FineWineShell.h',
                 'runtime-extras/mac-host/FineWineLiveControls.h', 'patches/fex-darwin/kernel/0015-private-zero-backing.patch',
                 'patches/fex-darwin/abi12/0025-wined3d-mesa.patch', 'patches/fex-darwin/wine/0034-display-gamma.patch')
HELPERS = {Path(path).name for path in (*SCRIPTS, *EXTRA_SOURCES)}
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
    helpers = [f'{RUNNER}/{name}' for name in SCRIPTS] + list(EXTRA_SOURCES)
    if rev == 'worktree':
        paths = [p for p in (ROOT / SWIFT).rglob('*.swift') if not p.is_symlink()]
        paths.extend(ROOT / f for f in helpers if not (ROOT / f).is_symlink() and (ROOT / f).is_file())
        items = [(p, p.read_text(encoding='utf-8')) for p in paths]
    else:
        oid = rev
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


REVISION = 'worktree'
REPORT = None
CURRENT = '<!-- current-inventory -->'
END_CURRENT = '<!-- /current-inventory -->'
HISTORY = '<!-- historical-af9bea0 -->'


def current_table(inventory):
    """Render only reviewed classifications. Do not turn an unknown field into a PASS."""
    lines = ['| Scope | Status | Count | Keys |', '|---|---|---:|---|']
    first = ['app', 'prefix', 'program', 'profile', 'action']
    for scope in first + sorted(set(inventory) - set(first)):
        for state in ('supported', 'builtin', 'missing', 'unrelated'):
            keys = sorted(key for key, row in inventory[scope].items() if row[0] == state)
            if keys:
                names = ' '.join(f'`{key}`' for key in keys)
                lines.append(f'| {scope} | {state} | {len(keys)} | {names} |')
    return '\n'.join(lines)


class Inventory(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        doc = DOCUMENT.read_text(encoding='utf-8')
        current, marker, base = doc.partition(HISTORY)
        if not marker:
            raise ValueError('Missing boundary between current and historical inventories')
        baseline = re.search(r'(?m)^Baseline: `([0-9a-f]{40})`', base)[1]
        cls.rev = baseline if REVISION == 'baseline' else REVISION
        if cls.rev != 'worktree':
            cls.rev = git('rev-parse', '--verify', '--end-of-options', cls.rev + '^{commit}').decode().strip()
        cls.candidate = cls.rev != baseline
        # Only the exact integration parent uses its own published matrix. Do not infer
        # a historical audit from missing files in a broken worktree or a later commit.
        parent = re.search(r'(?m)^Integration base: `([0-9a-f]{40})`', current)[1]
        cls.integrated = cls.candidate and cls.rev != parent
        if cls.rev == parent:
            current = git('cat-file', 'blob', f'{parent}:docs/fex-settings-parity.md').decode().split(HISTORY, 1)[0]
        review = 'current' if cls.integrated else ('pre-integration' if cls.candidate else 'historical baseline')
        cls.code = sources(cls.rev)
        cls.inventory = defaultdict(dict)
        cls.choices = {}
        cls.read_inventory(base)
        cls.published = current.partition(CURRENT)[2].partition(END_CURRENT)[0].strip()
        if cls.candidate:
            current_rows = set()
            cls.read_inventory(current.split('## Current evidence updates', 1)[1], current_rows)
            if cls.integrated:
                cls.read_inventory(SIDECARS.read_text(encoding='utf-8'), current_rows, SIDECARS)
        if REPORT == 'summary':
            print(current_table(cls.inventory))
        elif REPORT == 'json':
            print(json.dumps({
                'source': cls.rev, 'review': review, 'baseline': baseline, 'choices': cls.choices,
                'entries': [{'scope': scope, 'key': key, 'state': row[0], 'arm': row[1],
                             'fex': row[2], 'acceptance': row[3]}
                            for scope, items in sorted(cls.inventory.items()) for key, row in sorted(items.items())]
            }, ensure_ascii=False, indent=2))
        else:
            print('Inventory source:', cls.rev, f'({review})')
            for scope, items in sorted(cls.inventory.items()):
                print(f'{scope}: {len(items)}', dict(sorted(Counter(row[0] for row in items.values()).items())))

    def test_published_current_inventory(self):
        if self.candidate:
            self.assertEqual(self.published, current_table(self.inventory),
                             'Review both evidence files, then regenerate the merged table with --summary')
        else:
            self.assertNotIn('keepFEXDownloadsInPrefix', self.inventory['prefix'])

    @classmethod
    def read_inventory(cls, doc, current_rows=None, source=DOCUMENT):
        # A key may override its historical row once, not once per current document.
        seen = set() if current_rows is None else current_rows
        for number, cells in rows(doc):
            if len(cells) == 2:
                name, values = cells
                if name in cls.choices:
                    raise ValueError(f'Duplicate enum: {name}')
                cls.choices[name] = tokens(values)
                continue
            if len(cells) != 6:
                raise ValueError(f'{source.name}:{number}: expected six columns')
            scope, names, arm_cell, state, fex, check_cell = cells
            for name in tokens(names):
                # Each member of a grouped row inherits its own ARM witness and acceptance.
                arm, check = arm_cell, check_cell
                if (scope, name) in seen:
                    raise ValueError(f'{source.name}:{number}: duplicate {scope}.{name}')
                seen.add((scope, name))
                if current_rows is not None and 'same' in (arm, check):
                    _, previous_arm, _, previous_check = cls.inventory[scope][name]
                    if arm == 'same':
                        arm = previous_arm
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
                            self.assertTrue(file in self.code, f'Unresolved consumer: {file}')
                            self.assertTrue(1 <= int(line) <= len(self.code[file].splitlines()), evidence)
                    if state == 'unrelated':
                        self.assertIn('only', fex.lower(), 'Explain why this is outside the target')

    def test_grouped_evidence_preserves_individual_checks(self):
        for keys in (('windowsVersion', 'windowsBuild', 'virtualDesktop', 'dllOverrides'),
                     ('leftOptionIsAlt', 'rightOptionIsAlt', 'rawMouse')):
            for column in (1, 3):  # ARM witness, acceptance
                self.assertEqual(len({self.inventory['prefix'][key][column] for key in keys}), len(keys), keys)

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
        consumers = '\n'.join(self.code.get(name, '') for name in ('run-fex', 'runner.py', 'graphics.py', 'display-identity.py'))
        indirect = set()
        if self.integrated:
            # These booleans are consumed by one table-driven WSD policy.
            script = self.code['run-fex']
            policy = next(n for n in ast.parse(script).body if isinstance(n, ast.FunctionDef) and n.name == 'display_policy')
            loop, = (n for n in policy.body if isinstance(n, ast.For) and isinstance(n.iter, ast.Tuple))
            self.assertEqual([v.id for v in loop.target.elts], ['key', 'variable', 'default'])
            self.assertIn('value = options.get(key, default)', ast.get_source_segment(script, loop))
            self.assertIn('display_env.update(display_policy(options))', script)
            mapping = {name: (env, default) for name, env, default in ast.literal_eval(loop.iter)}
            self.assertEqual(mapping, {'restoreGamma': ('FINEWINE_RESTORE_GAMMA', True),
                                       'activationFixes': ('FINEWINE_ACTIVATION_FIXES', True),
                                       'nativeDisplayMode': ('FINEWINE_NATIVE_DISPLAY_MODE', False),
                                       'macDockAndNotifications': ('FINEWINE_MAC_SHELL', True),
                                       'liveMacControls': ('FINEWINE_LIVE_CONTROLS', False)})
            indirect = set(mapping)
            self.assertLessEqual(indirect, projected)
        for key in projected - indirect:
            method = 'pop' if self.integrated and key == 'streamlineLog' else 'get'
            self.assertTrue(re.search(rf"(?:options|config)(?:\[|\.{method}\()'{key}'", consumers),
                            f'No runner reader for plan.{key}')
        for flag in re.findall(r'case \w+ = "(fex\.[^"]+)"', plan):
            self.assertTrue(flag in self.code['runner.py'], f'Missing runner feature: {flag}')

    def test_prefix_projection_is_not_inferred_from_storage(self):
        # Follow only reviewed helper calls, not every field in a shared settings model.
        plan = self.code['DarwinFEXPlan']
        prefix = self.code['PrefixSettings']
        stored = set(self.inventory['prefix'])
        readers = [plan]
        if self.candidate:
            readers += [self.code['DarwinFEX' + name] for name in ('Registry', 'Graphics', 'Input', 'LaunchPolicy')]
            readers.append(self.code['DarwinFEXUnreal'])
            # Only the shared UE policy is used by both runners, not the entire ARM LaunchPlan.
            readers.append(self.code['LaunchPlan'].split('struct UnrealPolicy:', 1)[1].split('\n    }', 1)[0])
        inputs = set(re.findall(r'\bsettings\.(\w+)', '\n'.join(readers))) & stored
        helpers = dict.fromkeys(('fexCompilerOptions', 'effectiveDPI', 'renderScaleForBackend', 'defaultWineDebugChannels'), plan)
        if self.integrated:
            helpers.update(dualSenseVariables=plan, keepsFEXDownloadsPrivate=plan,
                           shaderCacheLimits=self.code['DarwinFEXGraphics'])
        for helper, consumer in helpers.items():
            self.assertIn('settings.' + helper, consumer)
            body = re.search(rf'\b(?:func|var) {helper}\b.*?\n    }}', prefix, re.S)[0]
            inputs.update(set(re.findall(r'\b\w+\b', body)) & stored)
        # Only the locale subset of environmentVariables passes the runner's filter.
        if 'settings.environmentVariables(' in plan:
            inputs.add('environment')
        documented = {key for key, row in self.inventory['prefix'].items() if re.search(r'\b(?:plan|policy)\.\w+', row[2])}
        self.assertEqual(inputs, documented)
        for key, (state, _, fex, _) in self.inventory['prefix'].items():
            if state == 'supported':
                self.assertRegex(fex, r'\b(?:plan|policy)\.\w+', key)
        if self.candidate:
            # Host-folder consent is deliberately *not* a profile control. The rest of the
            # projected inputs must have a home in the typed FEX preview partition.
            partition = self.code['FEXProfileApplication']
            selected = set(re.findall(r'take\(\\\.(\w+)|used\.(\w+)', partition))
            selected = {a or b for a, b in selected} & stored
            # Preview normalizes unsupported D3D9 values to the effective Default.
            # Count only direct sources of `used`, never stored-only assignments.
            for rhs in re.findall(r'^ +used\.\w+ = (.*)$', partition, re.M):
                selected.update(set(re.findall(r'\bsource\.(\w+)', rhs)) & stored)
            local = {'keepFEXDownloadsInPrefix'}
            if self.integrated:
                local.add('foldersKeptInPrefix')
            self.assertEqual(selected, inputs - local)
        service = self.code['PrefixService']
        if self.integrated:
            apply = service.split('func applySettings(to prefix:', 1)[1].split('\n    }', 1)[0]
            guard = 'if prefix.metadata.runtimeID == RuntimeStore.fexRunnerID || isOnRunner(prefix) { return prefix }'
            self.assertLess(apply.index('try validateSettingsRuntime(prefix)'), apply.index(guard))
            self.assertLess(apply.index(guard), apply.index('try saveSettings(updated)'))
        else:
            self.assertIn('if isOnRunner(prefix) { return prefix }', service)

    def test_negotiated_settings_and_payload_readers(self):
        if not self.candidate:
            self.assertNotIn('enum FEXSettingsFeature:', self.code['DarwinFEXPlan'])
            return
        swift = self.code['DarwinFEXPlan']
        features = dict(re.findall(r'case (\w+) = "(fex\.[^"]+)"', swift))
        tree = ast.parse(self.code['runner.py'])
        tables = {node.targets[0].id: {ast.literal_eval(key) for key in node.value.keys}
                  for node in tree.body if isinstance(node, ast.Assign) and isinstance(node.targets[0], ast.Name)
                  and node.targets[0].id in ('SETTINGS_CONSUMERS', 'NATIVE_UI')}
        settings = cases(swift, 'FEXSettingsFeature')
        self.assertEqual(tables['SETTINGS_CONSUMERS'], {features[k] for k in settings})
        display = cases(swift, 'FEXDisplayFeature')
        self.assertEqual(tables['NATIVE_UI'], {features[k] for k in display if k.startswith('native')})
        gates = set(re.findall(r'settingsFeatures\.contains\(\.(\w+)\)', self.code['RunnerViews']))
        # Variable-only capability names live beside the actual projection.
        if self.integrated:
            gates.update(re.findall(r'features\.contains\(\.(\w+)\)', self.code['DarwinFEXGuestOptions']))
        self.assertEqual(gates, settings)
        self.assertEqual(self.inventory['prefix']['macMessageBoxes'][0], 'builtin')
        self.assertTrue('stage-alerts.sh' in self.code['build-host.sh'])
        # The plans share a JSON object, but program policy values have separate destinations.
        evidence = '\n'.join(v[2] for group in self.inventory.values() for v in group.values())
        policy = fields(self.code['DarwinFEXLaunchPolicy'], 'Projection')
        self.assertEqual(set(re.findall(r'\bpolicy\.(\w+)', evidence)), policy)
        for field in policy:
            self.assertTrue(re.search(rf"(?:options|config)(?:\[|\.(?:get|pop)\()'{field}'",
                                      self.code['runner.py'] + self.code['run-fex']), field)

    def test_shared_prefix_controls_and_guest_adapters(self):
        if not self.integrated:
            return
        # The x64 path shares the normal cards. Only multi-target runners
        # need an extra picker; adding a second settings flow is a regression.
        for source in ('MainWindow', 'ImportBottleSheet', 'ConfigurationTab'):
            self.assertEqual(self.code[source].count('RuntimePicker('), 1, source)
        for source in ('PrefixService', 'OpenedFile', 'DarwinFEXBottleImport', 'FEXRuntimeMaintenance', 'PrefixService+GameFixes'):
            self.assertIn('targets.hasSingleFEXTarget', self.code[source], source)
        ui = self.code['ConfigurationTab']
        for key in ('macAppearance', 'macDockAndNotifications', 'liveMacControls'):
            self.assertEqual(ui.count('Toggle(isOn: $draft.' + key + ')'), 1, key)
        self.assertNotIn('runner.fex.programs_button', ui)
        self.assertNotIn('FEXCommandReceipt', self.code['RunCommandSheet'])
        self.witnesses({
            'MainWindow': ['RuntimePicker(', 'choices: model.usableRuntimes', 'runtime.creationTarget('],
            'ConfigurationTab': ['RuntimePicker(', 'choices: runtimeChoices', 'runner.showsDualSense', 'dualSenseCard',
                                 'runner.showsNativeDisplayMode', 'runner.showsRestoreGamma', 'runner.showsNativeShell',
                                 'runner.showsLiveControls', 'settings.preserveFEXFolders(from: prefix.metadata.settings)'],
            'RunnerViews': ['return settings.keepsFEXDownloadsPrivate'],
            'PrefixSettings': ['keepFEXDownloadsInPrefix || foldersKeptInPrefix.contains(.downloads)'],
            'DarwinFEXDownloads': ['!prefix.metadata.settings.keepsFEXDownloadsPrivate',
                                   'defaults.string(forKey: key(prefix)) == prefix.directory.standardizedFileURL.path'],
            'DarwinFEXPlan': ['settings.nativeDisplayMode && !settings.retinaMode', 'settings.dualSenseVariables()'],
            'run-fex': ['controller_options(options)', 'env.update(controllers)', "values.get('FINEWINE_DS_XINPUT') == 'pad'",
                        "options.get('retinaMode') is not False", "options.get('drawMacControls') is not True"],
            'build-host.sh': ['stage-display-policy.sh', 'stage-controllers.sh'],
            'stage-display-policy.sh': ['0077-*.patch'],
            'FineWineDisplayPolicy.h': ['fw_display_active && !g_retina', '!w.fullscreen', 'finewine_release_native_mode(',
                                        'finewine_hold_native_mode(', 'client.gammaTable = table', 'FINEWINE_RESTORE_GAMMA'],
            'wine12-display.py': ['0034-display-gamma.patch', '0033-native-shell.patch'],
            '0034-display-gamma.patch': ['FineWine.RestoreGamma.Unix.v1', 'gamma_table = ramp'],
            'FineWineShell.h': ['FINEWINE_MAC_SHELL', 'fw_badge_handle(', 'fw_post_balloon('],
            'shared-wine.py': ['controller-series.py'],
            'stage-controllers.sh': ["'0084'", "'0085'", "'0087'", "'0088'"],
            'controller-series.py': ['dualsense-guest.h', 'dlls/hidclass.sys/pnp.c', 'dlls/xinput1_3/main.c'],
            'dualsense-host.c': ['FINEWINE_FEX_DUALSENSE', 'IOHIDManagerSetDeviceMatchingMultiple', 'fw_monitor()'],
            'dualsense-guest.h': ['FINEWINE_FEX_DUALSENSE', 'bus_event_queue_input_report', 'FW_PAD_REMOVE'],
        })

    def test_preparation_memory_and_child_logging_use_distinct_consumers(self):
        if not self.integrated:
            return
        self.assertEqual(self.inventory['prefix']['startWineAhead'][0], 'missing', 'one-shot preparation is not residency')
        self.witnesses({
            'ConfigurationTab': ['runner.showsWineAhead', 'runner.showsZeroPages', 'runner.showsStreamlineLog'],
            'AppModel': ['selection == prefixID', 'service.value.startWineAhead(in: prefix)',
                         'started && !prefix.isFEXMetadataPrefix'],
            'PrefixService': ['wineAheadGate.whileNotHeld(', 'setup.client.prepareWine(prefix:'],
            'Runner': ['contains(.wineAhead)', '["prepare", "--prefix", prefix.path'],
            'runner.py': ["metadata.get('steamAppID') or config.get('startWineAhead') is not True", 'preparation_gate(args.prefix',
                          "settings = dict(settings, streamlineLog=False)", "config.pop('streamlineLog', None)",
                          'stage_windows_environment(request, windows)'],
            'DarwinFEXLaunchPolicy': ['PrefixSettings.streamlineLogVariables', 'windowsEnvironment: windows'],
            'wine-session.sh': ['set -- wineboot.exe --update --restart', 'set -- wineboot.exe --restart', 'run_prefix_setup bootstrap', 'if [ -f /request/prepare ]; then'],
            'run-fex': ["options.get('zeroPages') is True", "LKD_FINEWINE_ZERO_PAGES='1'"],
            '0015-private-zero-backing.patch': ['LKD_FINEWINE_ZERO_PAGES', 'len >= 16 * mm_hps',
                                                'MAP_PRIVATE, zero_backing', 'MAP_PRIVATE | MAP_ANON'],
        })
        for key in ('SL_LOG_NAME', 'SL_LOG_PATH', 'SL_LOG_LEVEL'):
            self.assertIn(key, self.code['PrefixSettings'])
            self.assertNotIn(key, self.code['runner.py'], 'the shared Swift projection must own the fixed values')
        session = self.code['wine-session.sh']
        self.assertLess(session.index('if [ -f /request/prepare ]; then'), session.index('cp /opt/finewine/*.exe'))

    def test_renderer_budgets_are_not_backend_parity(self):
        if not self.integrated:
            return
        self.assertEqual(self.inventory['prefix']['graphicsBackend'][0], 'missing', 'DXVK is not covered by WineD3D')
        for key in ('mesa', 'archive'):
            self.assertEqual(self.inventory['limits'][key][0], 'supported')
        self.witnesses({
            'ConfigurationTab': ['DarwinFEXGraphics.supportedBackends : GraphicsBackend.allCases', 'runner.usesMesa(for: draft)'],
            'Runner': ['env[DarwinFEXGraphics.globalArchiveVariable]', 'env[DarwinFEXGraphics.globalMesaVariable]'],
            'DarwinFEXGraphics': ['[.dxmt, .wined3d]', 'settings.shaderCacheLimits(', 'software || split ? try Self.budget(limits.mesa',
                                  '!software && settings.metalPipelineArchive', 'archive ? try Self.budget(limits.archive'],
            'runner.py': ["dxmt.pop('mesaShaderMiB', None)", "requested['fex.mesa-graphics.v1']"],
            'run-fex': ["['guest_graphics_environment'](options)"],
            'graphics.py': ["'GALLIUM_DRIVER': 'llvmpipe'", 'mib // 1024 or MAX_GIB', 'MESA_SHADER_CACHE_MAX_SIZE'],
            'wine-session.sh': ['FINEWINE_FEX_SOFTWARE_GL', 'dxgi=b;d3d12,d3d12core=d'],
            '0025-wined3d-mesa.patch': ['FINEWINE_FEX_SOFTWARE_GL'],
        })

    def test_runtime_maintenance_and_partial_guest_operations(self):
        if not self.integrated:
            return
        for key in ('runtimeInstall', 'runtimeRegenerate', 'runtimeRemove', 'runtimeMove'):
            self.assertEqual(self.inventory['action'][key][0], 'supported')
        for key in ('importBottle', 'winetricks'):
            self.assertEqual(self.inventory['action'][key][0], 'missing')
        self.witnesses({
            'MainWindow': ['!model.service.runtimes.fexMoveDestinations(for: runtime).isEmpty', 'model.requestFEXRuntimeMaintenance(for: runtime)'],
            'RegenerateRuntimeSheet': ['RuntimeStore.isFEXPackage(folder)', 'store.installFEX(from: selection)', 'store.regenerateFEX()'],
            'Runtime': ['FEXRuntimeMaintenance.removeManaged(from: self)'],
            'FEXRuntimeMaintenance': ['store.bundledFEXRuntime', 'Self.compareTree(reference.folder, selected',
                                      'try verifyStagedRuntime(', 'LOCK_EX | LOCK_NB', 'RENAME_EXCL : RENAME_SWAP'],
            'runner.py': ['with managed_runtime_lock()', 'fcntl.LOCK_SH | fcntl.LOCK_NB'],
            'MoveRuntimeSheet': ['model.service.runtimes.fexMoveDestinations(for: runtime)', 'try store.move(runtime: selected'],
            'ImportBottleSheet': ['RuntimePicker(', 'FEXBottleProgram(bottle: bottle, executable: file)', 'try service.importFEXBottlePrograms('],
            'BottleImport': ['func applyPreferences(', 'init?(fex hello: RunnerHello)'],
            'DarwinFEXBottleImport': ['bottle.is64Bit', 'bottle.err_running', 'metadata.settings.windowsVersion = version',
                                      'try tree.copyTree(leaf, from: source.parent', 'try drive.executable(program.parts)',
                                      'preferences.applyPreferences(to: &metadata.settings, support: support)'],
            'PrefixService+Winetricks': ['let catalog = try fexWinetricksSetup(for: prefix).catalog', 'return await catalog.refreshed(in: prefix)', 'try await installFEXWinetricks('],
            'DarwinFEXWinetricks': ['contains(.winetricksSettings)', 'let verbs = try catalog.selection(names)', 'commands.enumerated()', 'fexWineD3D: features.contains(.mesaGraphics)',
                                    'client.running(prefix: prefix.directory).isEmpty'],
        })
        self.assertEqual(cases(self.code['DarwinFEXWinetricks'], 'DarwinFEXWinetricks'),
                         {'fontsmooth', 'fontgamma', 'theme', 'csmt', 'cfc', 'gsm', 'psm', 'vsm', 'renderer',
                          'videomemorysize', 'shaderBackend'})
        self.witnesses({'WinetricksCatalog': ['DarwinFEXWinetricks.allCases', '!$0.wineD3D || fexWineD3D', 'verb.fexChoice = choice'],
                        'DarwinFEXWinetricks': ['let choices = verbs.compactMap(\\.fexChoice)', 'CheckFloatConstants', 'MaxShaderModel',
                                               'FontSmoothingType', 'VideoMemorySize', 'dword("csmt", 3)',
                                               'FontSmoothingGamma', 'AppsUseLightTheme', 'shader_backend',
                                               'let missing = choices.filter { !$0.matches(after) }']})

    def test_shared_runtime_options_are_not_arbitrary_environment_forwarding(self):
        if not self.integrated:
            return
        self.witnesses({
            'DarwinFEXGuestOptions': ['FINEWINE_MAC_DROPDOWNS', 'FINEWINE_AUDIO_FOLLOW_OUTPUT',
                                      'FINEWINE_FORCE_ACTIVATION', 'FINEWINE_ACTIVATION_FIXES', 'LaunchPlanner.mesaCacheSizeVariable'],
            'DarwinFEXPlan': ['guestOptions = try DarwinFEXGuestOptions', 'splitD3D9: splitD3D9'],
            'DarwinFEXGraphics': ['!settings.useDefaultD3D9', 'settings.direct3D9Backend == .wined3d'],
            'ConfigurationTab': ['runner.d3d9Binding($draft)', 'runner.usesMesaCache(for: settings)'],
            'build.py': ['FINEWINE_MAC_DROPDOWNS', 'FINEWINE_AUDIO_FOLLOW_OUTPUT', 'FINEWINE_FORCE_ACTIVATION'],
            'runner.py': ['settings_digest(record, \'fex.mesa-graphics.v1\')', "requested['fex.d3d9-split.v1']"],
            'run-fex': ['guest_options(options)', 'FINEWINE_MAC_DROPDOWNS', 'HOST_SWITCHES.items()'],
            '0044-audio-follow-output.patch': ['kAudioUnitSubType_HALOutput', 'kAudioHardwarePropertyDefaultOutputDevice'],
            '0054-game-focus.patch': ['fw_sync_game_focus', 'FINEWINE_ACTIVATION_FIXES', 'FineWine.GameFocus.WSD.v1'],
            '0045-startup-activation.patch': ['fw_watch_start_activation', 'g_ever_active', '!target'],
            'stage-display-policy.sh': ['0146-*.patch', 'FineWineActivation.inc'],
            'AppModel': ['FEXDiscordIdentity.requestsWineHelperOptOut(', 'discordRefresh?.cancel()', 'guard !Task.isCancelled, showsDiscordPresence'],
            'DarwinFEXShaderCaches': ['collect("mesa"', 'under: ["home", ".cache"]'],
            'DarwinFEXTreeCopy': ['omitMesaCache', 'path == ["home", ".cache", "mesa"]'],
        })

    def test_file_memory_options_have_both_guest_consumers(self):
        if not self.integrated:
            return
        for name in ('WINE_DISABLE_SFN', 'WINE_RAM_REPORTING_BIAS'):
            row = self.inventory['known'][name]
            self.assertEqual(row[0], 'supported')
            self.assertIn('plan.fileMemoryOptions', row[2])
            self.assertIn('hello.fileMemoryOptions', row[2])
        self.witnesses({
            'RunnerViews': ['settingsFeatures.contains(.fileMemoryOptions)', 'fileMemoryProblem(in:'],
            'FEXProfileApplication': ['features.contains(.fileMemoryOptions)', 'fileMemoryOptions(from:'],
            'DarwinFEXPlan': ['fileMemoryOptions = try DarwinFEXLaunchPolicy.fileMemoryOptions('],
            'runner.py': ["'fex.file-memory-options.v1': (WINE_LIB + 'x86_64-unix/ntdll.so', "
                          "WINE_LIB + 'x86_64-windows/kernelbase.dll')", 'settings_digest(record, feature)'],
            'build.py': ["['presentation']['fileMemoryOptions']", 'FineWine.MemoryLoad.Pages.v1'],
            'run-fex': ["options.get('fileMemoryOptions'", 'FILE_MEMORY_LIMITS', 'variables[key] = str(value)'],
            'heap-series.py': ['!disable_sfn && is_legal_8dot3_name', 'finewine_ram_bias(', 'ram_reporting_bias /'],
        })

    def test_edit_and_offline_recovery_recheck_the_current_destination(self):
        if not self.integrated:
            return
        self.witnesses({
            'AppModel': ['currentProgramTarget(', 'DarwinFEXDrive.executableURL(', 'try target.validated('],
            'ProgramEditTarget': ['OpenedFilePresenter.sameTarget(', 'FEXCommandTarget.acceptsCommandLine(',
                                  'DarwinFEXLaunchPolicy.validateProgramEnvironment('],
            'PrefixDetailView': ['model.showExecutable(target)', 'OpenedFilePresenter.browseCommand('],
            'RunCommandSheet': ['OpenedFilePresenter.browseCommand(', 'DarwinFEXLaunchPolicy.validateProgramEnvironment('],
            'AppModel+Copies': ['SnapshotRecoverySections(', 'disconnected: disconnectedPrefixes', 'snapshot.copyKey'],
            'SnapshotViews': ['model.snapshotRecovery', 'recovery.offline', 'offlineDriveName != nil'],
        })

    def test_current_boundaries_not_runtime_outcomes(self):
        if not self.candidate:
            self.assertNotIn('FEXDiscordIdentity', self.code['AppModel'])
            return
        # Source witnesses, never run user code, examine real state, or infer a system effect.
        self.witnesses({
            'DarwinFEXPlan': ['ntSync = settings.syncMode != .standard', 'gameMode = settings.gameMode'],
            'run-fex': ["options.get('ntSync') is False", "env['LKD_NTSYNC'] = '0'",
                        "variables['FINEWINE_UNREAL_ENGINE_VIDEOS'] = '1'"],
            'display-identity.py': ["options.get('gameCandidate')", "options.get('gameMode')", 'GCSupportsGameMode=True'],
            'runner.py': ["'--apply-unreal'", "config['unreal']", "config['gameCandidate']"],
            'FineWineRunnerPlan.main': ['DarwinFEXUnreal.apply('],
            'DarwinFEXUnreal': ['settings.unrealEngineVideos', 'LaunchPlanner.UnrealPolicy(settings)'],
            'AppModel': ['FEXDiscordIdentity.executableNames(in: prefix.metadata, running: running)',
                         'fexNames ?? service.value.runningExecutableNames', 'fexNames ?? plannedExe'],
            'FEXDiscordIdentity': ['FEXProgramDraft.supports', 'matches.count == 1', '!program.isCommand'],
        })

    def witnesses(self, checks):
        for file, markers in checks.items():
            for marker in markers:
                with self.subTest(file=file, witness=marker):
                    self.assertTrue(marker in self.code.get(file, ''), f'Review {file}: {marker}')

    def test_finder_route_has_both_an_entrypoint_and_a_destination(self):
        state = self.inventory['app']['OpenedFilePolicy'][0]
        if not self.integrated:
            self.assertEqual(state, 'missing')
            self.assertIn('usableWineRuntimes.first', self.code['AppModel'])
            return
        self.assertEqual(state, 'supported')
        self.witnesses({
            'MainWindow': ['model.openedFilePolicy = $0'],
            'FineWineApp': ['await AppModel.shared.open(executable: url)'],
            'OpenedFilePresenter': ['switch route', 'ask(choices,', 'model.canOpenFile(in: current)', 'current.metadata.runnerTarget',
                                    'await model.runOpenedFile(file, in: current)', 'filter.accepts(file)', 'support.accepts(url)',
                                    'DarwinFEXDrive.windowsPath(for: url, in: prefix)', 'WindowsPath.directory(path)'],
            'AppModel': ['let policy = openedFilePolicy', 'policy.route(for: url', 'OpenedFilePresenter.choose(route',
                         'await runOpenedFile(url, in: prefix)', 'case .external: runInstaller(url, in: current)',
                         'start(program, in: current, memoryTrace: false, driverTrace: false)',
                         'DarwinFEXDrive.url(for: prefix)', 'makePrefix(name: name, runtime: runtime, runnerTarget: target)',
                         'current.metadata.runnerTarget == target', 'runInstaller(url, in: current)'],
            'OpenedFile': ['guard let destination = existing(owner) else { return .unavailable }',
                           'guard !excluded.contains(prefix.id)', 'listed?.contains(prefix.id)',
                           'targets.hasSingleFEXTarget', 'client.check(prefix:',
                           'guard self == .ask', 'if self == .autoCreate'],
        })
        self.witnesses({'Runner': ['var hasSingleFEXTarget: Bool', 'count == 1 && self[0].id == RuntimeStore.fexTarget && self[0].isAvailable']})
        route = self.code['OpenedFile'].split('drive: DarwinFEXDrive) -> OpenedFileRoute {', 1)[1].split('\n    }', 1)[0]
        self.assertLess(route.index('DarwinFEXDrive.isInState(url)'), route.index('OpenedFileInput(url)'))
        self.assertLess(route.index('drive.owner(of: url'), route.index('WindowsExecutable.owningPrefix'))
        self.assertLess(route.index('WindowsExecutable.owningPrefix'), route.index('for runtime in runtimes'))
        self.assertLess(route.index('runnerTarget: nil'), route.index('runnerTarget: RuntimeStore.fexTarget'))

    def test_fex_directory_and_runtime_guards(self):
        if not self.integrated:
            return
        self.witnesses({
            'Prefix': ['func requireDirectoryOperation(', 'hasFEXMetadata(at: prefix.directory)'],
            'PrefixService+Copies': ['try prefixes.requireDirectoryOperation(prefix)'],
            'PrefixService': ['try prepareForCopy(prefix, requireIdle: false)', 'policy.allows(runtimeID, in: available)'],
            'PrefixSnapshots': ['try requireDirectoryOperation(prefix)', 'try requireDirectoryOperation(restored)',
                                'entry.exists(DarwinFEXSnapshot.sentinel)', 'directory.contents(for: snapshot)'],
            'DarwinFEXDrive': ['withState(id: prefix.id', 'exclusive: true', 'O_NOFOLLOW_ANY', 'try verify()'],
            'AppModel': ['try service.validateSettingsSelection(', 'guard !prefix.isFEXMetadataPrefix'],
            'FineWineApp': ['model.showDriveC(prefix)', 'directoryIdle'],
            'MainWindow': ['model.showDriveC(prefix)', 'prefix.isFEXMetadataPrefix'],
            'ShellViews': ['model.showDriveC(p)', 'p?.isFEXMetadataPrefix'],
        })
        self.assertEqual(self.inventory['action']['duplicate'][0], 'supported')
        self.witnesses({
            'Prefix': ['return try duplicateFEX(', 'copy.metadata.settings.keepFEXDownloadsInPrefix = true'],
            'DarwinFEXDuplicate': ['states.withState(', 'exclusive: true', 'try verify()', 'try guest.publish(',
                                   'try entry.publish(', 'RENAME_EXCL', 'DarwinFEXTreeCopy(', '"runner.owner"'],
            'DarwinFEXTreeCopy': ['fclonefileat(', 'fcopyfile(', 'key.filename(for:', 'checkCancellation()', 'func fingerprint('],
            'AppModel': ['guard canDuplicate(prefix)', 'duplicatePrefix(prefix, as: name)'],
            'FineWineApp': ['prefix.map(model.canDuplicate)'], 'ShellViews': ['p.map(model.canDuplicate)'],
            'MainWindow': ['!model.canDuplicate(prefix)'], 'PrefixDetailView': ['!model.canDuplicate(prefix)'],
        })
        self.assertEqual(self.inventory['action']['movePrefix'][0], 'supported')
        self.witnesses({
            'AppModel+Copies': ['hello.has("fex.move-prefix.v1")', 'DarwinFEXDownloads.recordChoice(in: privateCopy)'],
            'runner.py': ["features.append('fex.move-prefix.v1')", "has_marker(anchor / '.finewine-move')"],
            'PrefixSnapshots': ['try moveFEX(prefix, to: place', 'DarwinFEXMoveTransaction.recover('],
            'PrefixStore+FEXMove': ['FEXProgramDraft.supports(prefix.metadata)', 'DarwinFEXMoveTransaction.begin(',
                                    'try guest.create("runner.owner"', 'try tx.commit('],
            'DarwinFEXMoveTransaction': ['RENAME_EXCL', 'RENAME_SWAP', 'Placement.journal', 'owner == record.previous',
                                         'owner == record.next', 'static func recover('],
        })

    def test_full_fex_snapshots_require_a_guest_and_recovery(self):
        if not self.integrated:
            return
        self.assertEqual(self.inventory['action']['snapshots'][0], 'supported')
        self.witnesses({
            'PrefixSnapshots': ['DarwinFEXSnapshot.open(', 'takeFEXSnapshot(', 'restoreNewFEXSnapshot(',
                                'restoreFEXSnapshot(', 'recoverFEXRestore(of:', 'checkedSnapshotFolder('],
            'PrefixService+Copies': ['prefixes.restoreFEXSnapshot(', 'keepingCurrent: keepingCurrent'],
            'DarwinFEXSnapshot': ['states.withState(', 'exclusive: true', '"home", GameFileBackups.folderName',
                                  'DarwinFEXTreeCopy(', 'metadataDigest', 'try trees.bootstrap()', 'try stage.publish('],
            'PrefixStore+FEXRestore': ['try saveFEXSnapshot(', 'try archive.verify(', 'DarwinFEXRestoreTransaction.begin(',
                                       'copy.metadata.settings.keepFEXDownloadsInPrefix = true', '"runner.owner"',
                                       'DarwinFEXSnapshotDownloads.validate(', 'archive.manifest.digests'],
            'DarwinFEXRestoreTransaction': ['".finewine-restore"', 'RENAME_SWAP', 'RENAME_EXCL', 'try rollback()'],
            'runner.py': ["'.finewine-snapshot'", "'.finewine-restore'", "check_no_pending_restore(Path('.'))"],
            'AppModel+Copies': ['canTakeSnapshot(', 'SnapshotKind(snapshot)', 'service.prefixes.restoreAsNew('],
            'SnapshotViews': ['model.canTakeSnapshot(', 'snapshot.isFEXMetadataOnly', 'model.restoreAsNew('],
            'FineWineApp': ['prefix.map(model.canTakeSnapshot)'], 'ShellViews': ['p.map(model.canTakeSnapshot)'],
            'MainWindow': ['!model.canTakeSnapshot(prefix)'],
        })

    def test_built_in_font_picker_is_not_0137_or_the_color_contract(self):
        if not self.integrated:
            return
        panels = self.inventory['prefix']['macColorFontPanels']
        self.assertEqual(panels[0], 'builtin')
        self.assertNotIn('settings.macColorFontPanels', self.code['DarwinFEXPlan'])
        for feature in ('fex.native-color.v1', 'fex.native-font-picker.v1'):
            self.assertIn(feature, panels[2])
            self.assertIn(feature, self.code['runner.py'])
        self.witnesses({
            'wine12-display.py': ['0030-native-font-picker.patch', 'obelisk-font-picker.h'],
            'run-fex': ['FINEWINE_FEX_GRAY_TEXT'],
            'build.py': ['FINEWINE_FEX_GRAY_TEXT', 'x86_64-unix/win32u.so'],
        })

    def test_fex_report_observes_one_session_before_consent(self):
        if not self.integrated:
            return
        self.assertEqual(self.inventory['action']['report'][0], 'supported')
        self.witnesses({
            'ConfigurationTab': ['else if fex { FEXPerformanceReportingCard(prefix: prefix) }'],
            'PerformanceReporting': ['client.running(prefix: directory)', 'current == initial',
                                     'backend: "unavailable", avgFps: nil', 'consent && Self.publicTitle(title)',
                                     'snapshot.target == target', 'current == snapshot.session',
                                     'try await send(report, endpoint)'],
        })

    def test_builtin_file_panels_and_separate_installer_receipt(self):
        if not self.integrated:
            self.assertEqual(self.inventory['prefix']['macFileDialogs'][0], 'missing')
            self.assertEqual(self.inventory['action']['installer'][0], 'missing')
            return
        panels = self.inventory['prefix']['macFileDialogs']
        installer = self.inventory['action']['installer']
        self.assertEqual(panels[0], 'builtin')
        self.assertIn('fex.native-files.v1', panels[2])
        self.assertNotIn('settings.macFileDialogs', self.code['DarwinFEXPlan'])
        self.assertEqual(installer[0], 'supported')
        self.assertIn('fex.msi.v1', installer[2])
        # MSI is a run-file capability, not an FEXSettingsFeature or a profile preference.
        runner = ast.parse(self.code['runner.py'])
        assignments = {node.targets[0].id: node.value for node in runner.body if isinstance(node, ast.Assign)
                       and isinstance(node.targets[0], ast.Name)}
        native = ast.literal_eval(assignments['NATIVE_UI'])
        self.assertEqual({Path(part).name for part in native['fex.native-files.v1']},
                         {'wineobelisk.so', 'wineobelisk.drv', 'comdlg32.dll', 'shell32.dll'})
        consumers = {Path(node.value).name for node in ast.walk(assignments['INSTALLER_CONSUMERS'])
                     if isinstance(node, ast.Constant) and isinstance(node.value, str)}
        self.assertEqual(consumers, {'msi.py', 'msiexec.exe', 'msi.dll'})
        self.witnesses({
            'build-host.sh': ['stage-files.sh'], 'shared-wine.py': ['native-file-series.py'],
            'stage-files.sh': ['FineWineFiles.h'], 'wine12-display.py': ['0021-native-files.patch'],
            '0026-native-files.patch': ['FW_WSD_FILE_BEGIN', 'FW_WSD_FILE_END'],
            'FineWineFiles.h': ['FW_WSD_FILE_EVENT', 'FW_FILE_CANCELLED', 'mounts.shared'],
            'obelisk-file.h': ['wsd_send( FW_WSD_FILE_BEGIN', 'FW_FILE_CHOSEN'],
            'native-file-series.py': ['FW_WSD_FILE_BEGIN', 'FW_WSD_FILE_END'],
            'build.py': ["runner['INSTALLER_CONSUMERS']", "runner['NATIVE_UI']", "'msi.py'"],
            'run-fex': ["installer['verify_msi'](package)", "installer['msi_arguments'](flags)"],
            'PrefixService': ['return try launchOnRunner(executable: executable'],
            'runner.py': ["features.append('fex.msi.v1')", "'fex.msi.v1' not in display_features()",
                          "parser['verify_msi'](dest)", 'for p in INSTALLER_CONSUMERS'],
            'OpenedFile': ['.fex(msi: hello.has("fex.msi.v1"))', 'input.kind != .msi || msi', 'input.canStageOnFEX'],
            'PrefixService+Runner': ['runnerHello?.has("fex.msi.v1")', 'ext == "msi" ? nil', 'environment.isEmpty'],
            'msi.py': ["[MSIEXEC, '/i', PACKAGE]", "('/qn', '/quiet')", 'check_tables(storage)'],
        })

    def test_live_upscale_is_a_separate_acknowledged_display_action(self):
        if not self.integrated:
            return
        self.assertEqual(self.inventory['action']['liveUpscale'][0], 'supported')
        self.witnesses({
            'LiveUpscaling': ['display.contains(.metalFX)', 'display.contains(.liveMetalFX)', 'running.count == 1', '.applied'],
            'MenuBarView': ['FEXUpscalingButton(prefix: prefix, inMenu: true)', 'FEXUpscalingButton(prefix: prefix, inMenu: false)'],
            'FEXUpscalingMenu': ['LiveUpscaling.fexSession', 'stillRunning == shown.session', 'current(shown.session)'],
            'build.py': ['FineWine.LiveMetalFX.WSD.v1', 'live_metalfx_digest'],
            'runner.py': ["'fex.live-metalfx.v1'", "backend(state, request, lock, launch['launch'])"],
            'run-fex': ["display_env['FINEWINE_FEX_LAUNCH_ID'] = launch_id"],
            '0033-live-metalfx.patch': ['notify_register_dispatch', 'notify_set_state(g_fx_applied', 'fw_stop_live_metal_fx'],
        })

    def test_guest_game_files_are_not_metadata_or_whole_prefix_snapshots(self):
        if not self.integrated:
            return
        self.assertEqual(self.inventory['action']['gameFiles'][0], 'supported')
        self.witnesses({
            'GameFilesViews': ['DarwinFEXGameFiles.scan', 'DarwinFEXGameFiles.finderURL', 'target.current(in: model)'],
            'ConfigEditorSheet': ['DarwinFEXGameFiles.open', 'DarwinFEXGameFiles.save', 'DarwinFEXGameFiles.restore'],
            'DarwinFEXGameFiles': ['exclusive: true', 'DarwinFEXDrive.openLocked', 'RENAME_SWAP', 'reservingSlot: true'],
            'Prefix': ['volume.freeBytes(metadataFolder: destination)'],
            'DarwinFEXCreationVolume': ['DarwinFEXShaderCaches.stateRoot', 'fstatfs(fd, &volume)'],
        })

    def test_static_appearance_and_live_controls_have_separate_readers(self):
        if not self.integrated:
            self.assertIn('initialColors', fields(self.code['DarwinFEXPlan'], 'DarwinFEXPlan'))
            return
        self.assertEqual(self.inventory['prefix']['macAppearance'][0], 'supported')
        self.assertEqual(self.inventory['prefix']['liveMacControls'][0], 'supported')
        self.assertNotIn('initialColors', fields(self.code['DarwinFEXPlan'], 'DarwinFEXPlan'))
        self.witnesses({
            'RunnerViews': ['settingsFeatures.contains(.appearance)', 'displayFeatures?.contains(.nativeControls)'],
            'DarwinFEXPlan': ['drawMacControls = settings.macAppearance',
                              'liveMacControls = settings.macAppearance && settings.liveMacControls'],
            'obelisk-live.h': ['live_geometry(', 'wsd_send( FW_WSD_LIVE'],
            'FineWineLiveControls.h': ['FINEWINE_LIVE_CONTROLS', 'fw_live_update(', 'fw_live_forget('],
            'shared-wine.py': ['native-live-series.py'], 'native-live-series.py': ['0110'],
            'native-alert-series.py': ['obeliskdrv_unix_func_control', 'dlls/uxtheme/macdraw.c'],
            'stage-progress.sh': ['FineWineControlDrawing.inc', 'FineWineControls.h'],
            'FineWineControls.h': ['draw_control_part(', 'FW_WSD_CONTROL_PIXELS', 'FINEWINE_MAC_CONTROLS'],
            'obelisk-control.h': ['wsd_send( FW_WSD_DRAW_CONTROL', 'slot->received == bytes'],
            'FEXProfileApplication': [r'features.contains(.appearance) { take(\.macAppearance)'],
            'ConfigurationTab': ['runner.showsMacAppearance', '$draft.macAppearance'],
            'DarwinFEXRegistry': ['enabled: settings.macAppearance', 'return .preserved', 'MacStyle.removalEdits()'],
            'run-fex': ["wine_registry['state']", "options.get('wineRegistry')", "options.get('drawMacControls')"],
            'wine-session.sh': ['wine regedit.exe /S', 'registry-owner'],
        })

    def test_legacy_arm_scope_and_diagnostic_boundaries(self):
        if not self.integrated:
            return
        self.assertEqual(self.inventory['prefix']['aceKernelCallbacks'][0], 'unrelated')
        self.assertNotIn('aceKernelCallbacks', self.code['DarwinFEXPlan'])
        self.assertEqual(self.inventory['prefix']['debugLogging'][0], 'supported')
        self.assertEqual(self.inventory['action']['hang'][0], 'supported')
        self.assertEqual(self.inventory['app']['LaunchLogLimitMiB'][0], 'supported')
        self.assertEqual(self.inventory['app']['LaunchLogsUnlimited'][0], 'supported')
        self.assertEqual(self.inventory['prefix']['debugChannels'][0], 'supported')
        self.witnesses({
            'ConfigurationTab': ['$draft.debugChannels', '$draft.debugLogging', 'HangSnapshotCard(prefix: prefix)',
                                 'runner.usesFEX && FEXProgramDraft.supports(prefix.metadata)'],
            'LaunchLogLimit': ['LogCollector.isLaunchLogName', 'defaultMiB = 100'],
            'AppModel': ['limit.apply(to: logs)'],
            'DarwinFEXGraphics': ['archive && settings.debugLogging'],
            'HangSnapshot': ['DarwinFEXHangSnapshot'],
            'DarwinFEXHangSnapshot': ['tracked.count == 1', 'runner.parent == getpid()', 'leaders.count == 1',
                                      'try verified(target)', 'try session() == active', 'Self.callGraph('],
            'Runner': ['O_APPEND', 'runtimeID == RuntimeStore.fexRunnerID ? DarwinFEXLaunchLog.header('],
            'run-fex': ["'WINEDEBUG': options['debugChannels']"],
            'PrefixService+Runner': ['DarwinFEXLaunchLog(prefix:', 'audit?.record(line)', 'audit?.finish(outcome)', 'DarwinFEXCommand.environment(for:', 'commandOutput: output'],
            'DarwinFEXLaunchLog': ['FEXProgramDraft.supports(', 'limit()?.bytes', 'outcome.result?.status == "exited"',
                                   'outcome=unconfirmed', 'Self.shorten(', 'PrefixService.debugLogFoldersKept',
                                   'FEXLayerTimeline(parent:', 'events.truncated=1', 'min(limit ?? Self.maximum, Self.maximum)'],
            'RunCommandSheet': ['target.commandLog(for:', 'runner.allowsCommandLog(', 'CommandLog(file: logFile ?? defaultFile()'],
            'DarwinFEXCommand': ['log.wineDebugChannels(appendingTo: base)', 'DarwinFEXPlan(settings:', 'name: "WINEDEBUG"'],
        })
        for key in ('file', 'extraChannels'):
            self.assertEqual(self.inventory['command'][key][0], 'supported')
        self.assertIn('DarwinFEXLaunchLog.openCommandOutput(', self.code['Runner'])
        drained = self.code['Runner'].split('group.notify(queue: .global())', 1)[1]
        self.assertLess(drained.index('handle.close()'), drained.index('onExit(outcome)'))

    def test_icon_metadata_has_a_dedicated_reader_and_editor(self):
        if not self.integrated:
            self.assertEqual(self.inventory['program']['iconPath'][0], 'missing')
            return
        self.assertEqual(self.inventory['program']['iconPath'][0], 'supported')
        read = self.code['PrefixService'].split('func iconData(for program:', 1)[1].split('\n    }', 1)[0]
        self.assertLess(read.index('return DarwinFEXProgramIcon.data('), read.index('WindowsPath.macURL('))
        self.assertNotIn('WindowsPath.macURL(', self.code['DarwinFEXProgramIcon'])
        self.witnesses({
            'PrefixDetailView': ['DarwinFEXProgramIcon.importIcon(', 'program.iconPath = token', 'program.iconPath = nil',
                                 'program.runnerKey == nil', '!program.isCommand', 'FEXProgramDraft.supports(',
                                 'model.update(program, arguments: arguments, target: target, hello: hello)', 'PrefixService.iconData(for: program, in: prefix)'],
            'AppModel': ['updated.metadata.programs[index] = program', 'try service.prefixes.save(updated)'],
            'PrefixService': ['Self.iconData(for: program, in: prefix)'],
            'DarwinFEXProgramIcon': ['return token + name', 'Self.isToken(path)', 'state.read("runner.owner"',
                                     'return ICNS.data(fromICO:', 'Self.guestPicture(program.windowsPath'],
        })

    def test_background_dxmt_requires_capture_replay_and_actual_archive_consumer(self):
        row = self.inventory['app']['PrepareShadersInBackground']
        if not self.integrated:
            self.assertEqual(row[0], 'missing')
            self.assertNotIn('fex.dxmt-recipes.v1', self.code['runner.py'])
            return
        self.assertEqual(row[0], 'supported')
        self.assertIn('fex.dxmt-recipes.v1', row[2])
        self.assertIn('FINEWINE_FEX_PREPARE_SHADERS', row[2])
        # A built recorder, an opt-in, an archive, or a scheduler by itself is not sufficient.
        self.witnesses({
            'ShaderPreparationCard': ['@AppStorage(ShaderPreparation.prepareKey)'],
            'ShaderPreparation': ['defaults.bool(forKey: prepareKey)'],
            'Runner': ['ShaderPreparation.prepares', 'DarwinFEXShaderPreparation.supports(hello)',
                       'env[DarwinFEXGraphics.prepareVariable] = "1"'],
            'DarwinFEXGraphics': ['"FINEWINE_FEX_PREPARE_SHADERS"'],
            'build-dxmt-native.py': ["runpy.run_path(str(RECIPE_ADAPTER))['apply'](src)"],
            'build.py': ["['dxmtRecipes'] = True", 'FW_DXMT_RECIPES_DIR', '.dxmtrecipe'],
            'runner.py': ["record.get('dxmtRecipes') is True", "'fex.pipeline-archive.v1' in features",
                          "features.append('fex.dxmt-recipes.v1')", "config.pop('recordDXMT', None)",
                          "os.getenv('FINEWINE_FEX_PREPARE_SHADERS') == '1'", "config['recordDXMT'] = True",
                          "'pipelineArchiveMiB' in dxmt", 'scope.enter_context(claim(prefix, state))',
                          'session = nullcontext(held) if held is not None else claim(prefix, state)',
                          'session as lock, shader_session(state, config)'],
            'run-fex': ["graphics_env.update(", "['renderer_environment']("],
            'graphics.py': ["options.get('recordDXMT') is True", "safe_directory(state / 'dxmt-recipes')",
                            "env['FW_DXMT_RECIPES_DIR'] = str(recipes)"],
            'shader-recipes.py': ['getenv("FW_DXMT_RECIPES_DIR")', 'fw_dxmt_save(blob, @".metallib")',
                                  'fw_dxmt_save(data, @".dxmtrecipe")', 'fw_dxmt_capture_compute(', 'fw_dxmt_capture_render('],
            'AppModel': ['ShaderPreparationScheduler.shared.start()'],
            'ShaderPreparationScheduler': ['ShaderPreparation.prepares && onPower', 'idleSeconds >= idleNeeded',
                                           'DarwinFEXShaderPreparation.pending(', '"--prepare-shaders", "--dxmt-local-v1"',
                                           'writer.write(contentsOf: data)', 'job.terminate()'],
            'App.main': ['PrepareShadersCommand.run('],
            'PrepareShadersCommand': ['"--dxmt-local-v1"', 'decode(DarwinFEXShaderPreparation.self', 'request.run {'],
            'DarwinFEXShaderPreparation': ['"fex.dxmt-recipes.v1"', 'hello.has(feature)', 'hello.has("fex.pipeline-archive.v1")',
                                           's.fits(st.st_size)', 'RENAME_EXCL', 'current.markPrepared()', 'local.prepare('],
            'DXMTShaderRecipes': ['addComputePipelineFunctions(', 'addRenderPipelineFunctions(', 'output.serialize(',
                                  'replay([reloaded] + lookup, verify: true)', 'try publish(path)'],
            '0022-winemetal-per-prefix-mtl-binary-archive.patch': ['hasSuffix:@".mtlarchive"',
                                                                   'descriptor.binaryArchives = fw_dxmt_archive.lookup_archives'],
        })

    def test_restricted_launch_modes_share_existing_consumers(self):
        if not self.integrated:
            return
        self.assertEqual(self.inventory['program']['isCommand'][0], 'missing')  # no general shell
        self.assertEqual(self.inventory['metadata']['steamAppID'][0], 'missing')  # no Steam Play channel
        self.witnesses({
            'DarwinFEXCommand': ['DarwinFEXDocument.supported(by: hello)', 'fex.command-open.v1',
                                 'walk.checkFile(components)', '"system32", "notepad.exe"',
                                 'DarwinFEXDocument.pastedCommand(', '!DarwinFEXDocument.isNotepad(path)'],
            'RunCommandSheet': ['FEXCommandTarget.parse(text, in: prefix)'],
            'DarwinFEXLaunchLookup': ['DarwinFEXDrive.openLocked(', 'O_NOFOLLOW_ANY', 'LOCK_EX | LOCK_NB'],
            'DarwinFEXSteam': ['SteamClient.isCanonicalGameAppID', 'WindowsSteam.installedFolder(', 'drive.executable(',
                               'SteamGameSettings.assignment(', 'SteamGameSettings.normalized(', 'setting.apply(&settings, value)'],
            'FineWineRunnerPlan.main': ['DarwinFEXDocument.check(', 'DarwinFEXSteam.verifiedAppID('],
            'runner.py': ["'--check-document'", "'--check-steam-program'", "config.pop('steamAppID', None)",
                          "'fex.steam-app-id.v1'", "'fex.command-open.v1'", 'settings_digest(record, name)',
                          "'fex.steam-options.v1'", "saved.get('arguments') == argv", 'installed_app(held, guest_path(args.path)',
                          "config.pop('steamOptionIndices', None)"],
            'wine-session.sh': ['--steam-app-id "$app_id"'],
            'build.py': ['FineWine.SteamAppID.PE.v1', 'steamProgramAppID', 'DOCUMENT_HANDLER'],
        })

    def test_local_shader_work_is_not_icloud_sharing_or_shared_cache_deletion(self):
        self.assertEqual(self.inventory['app']['ShaderCacheLimitsPerPrefix'][0], 'supported' if self.integrated else 'missing')
        for key in ('SyncShaderListsWithICloud', 'ShaderListOffersShown'):
            self.assertEqual(self.inventory['app'][key][0], 'missing')
        if not self.integrated:
            return
        self.assertEqual(self.inventory['action']['clearCache'][0], 'supported')
        self.witnesses({
            'ShaderRecipePolicy': ['!runtime.isRunner', '!prefix.metadata.looksLikeRunnerPrefix'],
            'ShaderPreparationScheduler': ['ShaderPreparation.kosmicKrispRecipeDriver(', 'guard !eligible.isEmpty',
                                           'let driver = driverBuild(for: prefix)'],
            'ConfigurationTab': ['ShaderCacheCard(prefix: prefix, settings: $draft', 'model.clearShaderCaches(for: prefix'],
            'AppModel': ['DarwinFEXShaderCaches.entries(for: prefix)', 'guard !includingShared else',
                         'DarwinFEXShaderCaches.clear(for: prefix)'],
            'DarwinFEXShaderCaches': ['"dxmt-cache"', '"dxmt-pipelines"', '"dxmt-recipes"', 'LOCK_EX', 'Self.verifyOwner('],
        })
        launch = self.code['Runner'].split('func startEnvironment(', 1)[1].split('\n    }', 1)[0]
        self.assertNotIn('ShaderPreparation.syncs', launch)
        self.assertNotIn('ShaderPreparation.records', launch)
        self.assertNotIn('ShaderListSync', self.code['DarwinFEXShaderPreparation'])

    def test_installed_shortcuts_are_not_runner_probe_keys(self):
        if not self.integrated:
            return
        self.assertEqual(self.inventory['action']['discoverPrograms'][0], 'supported')
        self.witnesses({
            'RunnerViews': ['model.runnerProgramChoices(in: prefix)', 'selection: $selectedPaths',
                            'model.addRunnerPrograms(keys, installed: paths, to: prefix)'],
            'PrefixService+Runner': ['DarwinFEXPrograms.scan(in: prefix)', 'DarwinFEXPrograms.scan(in: prefix, drive: drive)',
                                     'updated.metadata.programs.append(current)', 'prefixes.save(updated, replacingFEX: prefix.metadata)'],
            'PrefixService': ['prefixes.save(updated, replacingFEX: prefix.metadata)'],
            'Prefix': ['if let expected, disk?.metadata != expected'],
            'FineWineApp': ['model.chooseProgram(in: prefix)'], 'ShellViews': ['model.chooseProgram(in: p)'],
            'AppModel+Runner': ['OpenedFilePresenter.browseCommand(', 'installedOnly: true', 'draft.program(in: current.metadata)'],
            'DarwinFEXPrograms': ['drive.withDrive(for: prefix)', 'ShellLink(data:', 'ProgramScanner.isProgram(',
                                  'drive.executable(parts)', 'draft.program(in: metadata)'],
        })

    def test_prefix_details_use_the_owning_guest_tree(self):
        if not self.integrated:
            return
        self.assertEqual(self.inventory['action']['health'][0], 'supported')
        self.witnesses({
            'PrefixDetailView': ['DarwinFEXRegistrySnapshot.read(for: prefix)', '$0 != .snapshots || prefix.supportsSnapshots'],
            'StorageView': ['DarwinFEXStorage.report(for: prefix', 'DarwinFEXStorage.finderURL(for: prefix',
                            'DarwinFEXStorage.freeBytes(for: prefix)'],
            'DarwinFEXRegistrySnapshot': ['caches.withState(', 'exclusive: true', 'try verify()'],
            'DarwinFEXStorage': ['drive.withDrive(for: prefix)', 'AT_SYMLINK_NOFOLLOW', 'Failure.budgetExceeded'],
            'PrefixHealth': ['DarwinFEXHealth()', 'runtime.isRunner'],
            'DarwinFEXHealth': ['LOCK_SH | LOCK_NB', 'runner.owner', 'fexLocalInitialized'],
        })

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
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group()
    source.add_argument('--worktree', dest='revision', action='store_const', const='worktree')
    source.add_argument('--baseline', dest='revision', action='store_const', const='baseline',
                        help='compare the original inventory with its pinned commit')
    source.add_argument('--ref', dest='revision', help='audit a local Git revision (pinned historical refs use their own matrices)')
    output = parser.add_mutually_exclusive_group()
    output.add_argument('--summary', dest='report', action='store_const', const='summary', help='print the Markdown table')
    output.add_argument('--json', dest='report', action='store_const', const='json', help='print the expanded audit to stdout')
    opts, rest = parser.parse_known_args()
    REVISION = opts.revision or 'worktree'
    REPORT = opts.report
    unittest.main(argv=[sys.argv[0], *rest])

# SPDX-License-Identifier: LGPL-2.1-or-later
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest.mock import Mock, patch


audit = runpy.run_path(str(Path(__file__).parent / 'runtime/kmdf-imports.py'))


class ImportInventory(unittest.TestCase):
    def test_provider_machine_and_case(self):
        block = 'Import {\n  Name: HAL.DLL\n  Symbol: OrchardRead (5)\n}\n'
        for fmt, arch in [('ARM64', 'ARM64'), ('x86-64', 'AMD64')]:
            text = 'Format: COFF-' + fmt + '\n' + block
            self.assertEqual(audit['imports'](text), (arch, {('hal.dll', 'OrchardRead')}))
            for bad in (text + block, text.replace('OrchardRead ', ''), text.replace('HAL', 'Orchard'),
                        text.replace(fmt, 'i386'), text + 'DelayImport {\n}\n'):
                with self.assertRaises(ValueError):
                    audit['imports'](bad)

    def test_hybrid_views(self):
        item = 'Export {\n  Ordinal: 3\n  Name: OrchardRead\n  RVA: 0x1234\n}\n'
        text = '\nFormat: COFF-ARM64X\n' + item + 'HybridObject {\n  Format: COFF-ARM64EC\n'
        target = 'ntoskrnl.exe.OrchardRead'
        text += item.replace('RVA: 0x1234', 'ForwardedTo: ' + target) + '}\n'
        self.assertEqual(audit['exports'](text, 'ARM64'), {'OrchardRead': None})
        self.assertEqual(audit['exports'](text, 'AMD64'), {'OrchardRead': target})
        for bad in (text.split('HybridObject')[0], text + text, text.replace(item, item * 2),
                    text.replace('RVA:', 'Address:'), text.replace('0x1234', '0x0')):
            with self.assertRaises(ValueError):
                audit['exports'](bad, 'ARM64')

    def test_mixed_providers_keep_their_export_view_and_input_order(self):
        def readobj(path, option):
            if option == '--coff-imports':
                return f'Format: COFF-{path.stem}\n' + 'Import {\n  Name: HAL.DLL\n  Symbol: Read (5)\n}\n'
            item = 'Export {\n  Ordinal: 1\n  Name: Read\n  RVA: 0x1000\n}\n'
            return ('\nFormat: COFF-ARM64X\n' + item + 'HybridObject {\n  Format: COFF-ARM64EC\n'
                    + item.replace('Read', 'Other') + '}\n')

        with tempfile.TemporaryDirectory() as tmp:
            for directory in audit['MODULES'].values():
                folder = Path(tmp) / 'dlls' / directory
                folder.mkdir(parents=True)
                (folder / (directory + '.spec')).write_text('')
            argv = ['inventory', tmp, tmp, 'ARM64.sys', 'x86-64.sys', 'ARM64.sys']
            output = StringIO()
            with patch('sys.argv', argv), patch.dict(audit['main'].__globals__, readobj=readobj), redirect_stdout(output):
                self.assertEqual(audit['main'](), 0)
        arm = 'ARM64: 1 imports, 1 named (not spec-stubs), 0 absent, 0 spec-stubs'
        amd = 'AMD64: 1 imports, 0 named (not spec-stubs), 1 absent, 0 spec-stubs'
        self.assertEqual(output.getvalue().splitlines(), [arm, amd, '  absent: hal.dll!Read', arm])

    def test_forwarded_target(self):
        symbols = {'OrchardRead': None}
        tables = {'hal.dll': {'Orchard': 'NTOSKRNL.EXE.OrchardRead'}, 'ntoskrnl.exe': symbols}
        stubs = {module: set() for module in tables}
        key = ('hal.dll', 'Orchard')
        self.assertEqual(audit['classify'](key, tables, stubs), 'named')
        stubs['ntoskrnl.exe'].add('OrchardRead')
        self.assertEqual(audit['classify'](key, tables, stubs), 'spec-stub')
        symbols.clear()
        self.assertEqual(audit['classify'](key, tables, stubs), 'absent')
        stubs['ntoskrnl.exe'].clear()
        for link in ('hal.dll.Orchard', 'unknown.dll.Orchard', 'hal.#12', 'hal.dll.', 'Orchard'):
            symbols['OrchardRead'] = link
            with self.assertRaises(ValueError):
                audit['classify'](key, tables, stubs)

    def test_forwarder_depth_limit(self):
        symbols = {f'S{i}': f'hal.S{i + 1}' for i in range(33)}
        symbols['S33'] = None
        tables, stubs = {'hal.dll': symbols}, {'hal.dll': set()}
        self.assertEqual(audit['classify'](('hal.dll', 'S1'), tables, stubs), 'named')
        with self.assertRaisesRegex(ValueError, 'depth'):
            audit['classify'](('hal.dll', 'S0'), tables, stubs)

    def test_spec_stubs_by_view(self):
        spec = '''@ stub -arch=arm64,i386 -private Native(ptr long)
42 stub -arch=x86_64 Hybrid
@ stub -arch=!arm64ec NativeOnly
@ stub -arch=!arm64 HybridOnly
@ stub -arch=win64 Both # comment
@ stub -arch=i386 Neither
@ stdcall Real()
# @ stub Ignored
'''
        self.assertEqual(audit['spec_stubs'](spec, 'ARM64'), {'Native', 'NativeOnly', 'Both'})
        self.assertEqual(audit['spec_stubs'](spec, 'AMD64'), {'Hybrid', 'HybridOnly', 'Both'})

    def test_routine_precedence_and_ambiguity(self):
        tables = {'hal.dll': {'Read': None}, 'ntoskrnl.exe': {'Read': None}}
        stubs = {'hal.dll': set(), 'ntoskrnl.exe': {'Read'}}
        kind, line = audit['routine_lookup']('Read', tables, stubs)
        self.assertEqual(kind, 'spec-stub')  # A stub gets an address; no HAL fallback.
        self.assertIn('via ntoskrnl.exe', line)
        self.assertIn('hal.dll=named', line)
        self.assertIn('ambiguous', line)
        stubs['ntoskrnl.exe'].clear()
        self.assertIn('ambiguous', audit['routine_lookup']('Read', tables, stubs)[1])
        tables['hal.dll']['Read'] = 'NTOSKRNL.EXE.Read'
        kind, line = audit['routine_lookup']('Read', tables, stubs)
        self.assertEqual(kind, 'named')
        self.assertIn('hal.dll -> ntoskrnl.exe!Read=named', line)
        self.assertNotIn('ambiguous', line)

    def test_routine_forward_chain_and_fallback(self):
        tables = {'ntoskrnl.exe': {'Read': 'HAL.Other', 'End': None},
                  'hal.dll': {'Other': 'ntoskrnl.exe.End', 'Read': None}}
        stubs = {'ntoskrnl.exe': {'End'}, 'hal.dll': set()}
        kind, line = audit['routine_lookup']('Read', tables, stubs)
        self.assertEqual(kind, 'spec-stub')
        self.assertIn('ntoskrnl.exe -> hal.dll!Other -> ntoskrnl.exe!End=spec-stub', line)
        del tables['ntoskrnl.exe']['End']  # A .spec entry alone is not an export.
        kind, line = audit['routine_lookup']('Read', tables, stubs)
        self.assertEqual(kind, 'named')
        self.assertIn('via hal.dll', line)
        self.assertIn('ntoskrnl.exe!End=absent', line)
        self.assertNotIn('ambiguous', line)
        self.assertEqual(audit['routine_lookup']('read', tables, stubs)[0], 'absent')


def export_dump(native, hybrid):
    def item(name):
        return f'Export {{\n  Ordinal: 1\n  Name: {name}\n  RVA: 0x1234\n}}\n'
    return ('\nFormat: COFF-ARM64X\n' + item(native) +
            'HybridObject {\n  Format: COFF-ARM64EC\n' + item(hybrid) + '}\n')


@patch('subprocess.run')
@patch.object(Path, 'read_text', autospec=True)
class InventoryCLI(unittest.TestCase):
    def invoke(self, *args):
        self.out, self.err = StringIO(), StringIO()
        with redirect_stdout(self.out), redirect_stderr(self.err):
            return audit['main'](['runtime', 'source', *args])

    def test_wdk_only_reads_system_exports(self, spec, run):
        run.side_effect = [Mock(stdout=export_dump('Read', 'Write')),
                           Mock(stdout=export_dump('Tick', 'Tick'))]
        spec.side_effect = ['', '@ stub -arch=arm64 Tick\n']
        self.assertEqual(self.invoke('--wdk-names', 'Read', 'Tick'), 0)
        root = Path('runtime/lib/wine/aarch64-windows').resolve()
        self.assertEqual([call.args[0] for call in run.call_args_list], [
            ['llvm-readobj', '--coff-exports', str(root / 'ntoskrnl.exe')],
            ['llvm-readobj', '--coff-exports', str(root / 'hal.dll')]])
        self.assertEqual([call.args[0] for call in spec.call_args_list], [
            Path('source/dlls/ntoskrnl.exe/ntoskrnl.exe.spec'), Path('source/dlls/hal/hal.spec')])
        self.assertEqual(self.out.getvalue().splitlines(), [
            'ARM64X (native ARM64): 2 WDK names, named=1, spec-stub=1, absent=0',
            '  Read: named via ntoskrnl.exe (ntoskrnl.exe=named; hal.dll=absent)',
            '  Tick: spec-stub via hal.dll (ntoskrnl.exe=absent; hal.dll=spec-stub)',
            'ARM64EC: 2 WDK names, named=1, spec-stub=0, absent=1',
            '  Read: absent (ntoskrnl.exe=absent; hal.dll=absent)',
            '  Tick: named via hal.dll (ntoskrnl.exe=absent; hal.dll=named)'])

    def test_wdk_rejects_unsupported_forwarder_without_partial_report(self, spec, run):
        dump = export_dump('Read', 'Read')
        bad = export_dump('Other', 'Read').replace('RVA: 0x1234', 'ForwardedTo: wdfldr.sys.Read')
        run.side_effect = [Mock(stdout=dump), Mock(stdout=bad)]
        spec.return_value = ''
        self.assertEqual(self.invoke('--wdk-names', 'Read'), 2)
        self.assertEqual(self.out.getvalue(), '')
        self.assertIn('outside the driver modules: wdfldr.sys', self.err.getvalue())
        self.assertEqual(run.call_count, 2)

    def test_exclusive_modes_and_bare_names(self, spec, run):
        invalid = [[], ['--wdk-names'], ['provider.sys', '--wdk-names', 'Read'],
                   ['--wdk-names', 'Read', 'Read'], ['--wdk-names', 'Read', '--wdk-names', 'Read']]
        invalid.extend(['--wdk-names', name] for name in ('', 'dir/file', 'a.sys', 'HAL!Read', '#1', '1a', 'Ré'))
        for args in invalid:
            with self.subTest(args=args):
                with self.assertRaises(SystemExit) as error:
                    self.invoke(*args)
                self.assertEqual(error.exception.code, 2)
        spec.assert_not_called()
        run.assert_not_called()

    def test_legacy_providers_keep_output_and_module_scope(self, spec, run):
        provider = ('Format: COFF-ARM64\nImport {\n  Name: HAL.DLL\n  Symbol: Read (1)\n'
                    '  Symbol: Tick (2)\n}\nImport {\n  Name: wdfldr.sys\n  Symbol: Bind (3)\n}\n')
        modules = [Mock(stdout=export_dump(name, name)) for name in ('Read', 'Tick', 'Bind')]
        run.side_effect = [Mock(stdout=provider), *modules, Mock(stdout=provider.replace('ARM64', 'x86-64'))]
        spec.return_value = '@ stub Tick\n'
        self.assertEqual(self.invoke('arm.sys', 'amd.sys'), 0)
        expected = (': 3 imports, 1 named (not spec-stubs), 1 absent, 1 spec-stubs\n'
                    '  absent: hal.dll!Read\n  spec-stub: hal.dll!Tick\n')
        self.assertEqual(self.out.getvalue(), 'ARM64' + expected + 'AMD64' + expected)


if __name__ == '__main__':
    unittest.main()

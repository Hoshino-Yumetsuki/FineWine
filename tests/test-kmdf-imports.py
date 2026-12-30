# SPDX-License-Identifier: LGPL-2.1-or-later
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest.mock import patch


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
        for bad in (text.split('HybridObject')[0], text.replace(item, item * 2),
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
        for link in ('hal.dll.Orchard', 'unknown.dll.Orchard'):
            symbols['OrchardRead'] = link
            with self.assertRaises(ValueError):
                audit['classify'](key, tables, stubs)


if __name__ == '__main__':
    unittest.main()

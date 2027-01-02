# SPDX-License-Identifier: LGPL-2.1-or-later
"""Exercise guest and native graphics launch boundaries without Wine, WSD or Metal."""

import json
from pathlib import Path
import runpy
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[1] / 'scripts/fex-x64'
graphics = runpy.run_path(str(SCRIPTS / 'graphics.py'))
renderer_environment = graphics['renderer_environment']
guest_graphics_environment = graphics['guest_graphics_environment']
safe_directory = runpy.run_path(str(SCRIPTS / 'run-fex'))['safe_directory']


class GraphicsEnvironment(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='FEX graphics ')
        self.addCleanup(temp.cleanup)
        self.state = Path(temp.name).resolve()
        self.archive = self.state / 'dxmt-pipelines'

    def test_mesa_is_opt_in_and_only_the_guest_receives_its_bundled_paths(self):
        for plan in ({}, {'dxmt': {}}, {'dxmt': {'pipelineArchiveMiB': 4096}},
                     {'wineD3D': True, 'MESA_SHADER_CACHE_DIR': '/outside'}):
            self.assertEqual(guest_graphics_environment(plan), {})
        for mib, expected in ((1024, '1G'), (16384, '16G'), (0, '8589934591G'),
                              (8589934591 * 1024, '8589934591G')):
            plan = dict(dxmt=dict(wineD3D=True, mesaShaderMiB=mib,
                                  MESA_SHADER_CACHE_DIR='/outside', GALLIUM_DRIVER='other'))
            env = guest_graphics_environment(plan)
            self.assertEqual(env['MESA_SHADER_CACHE_MAX_SIZE'], expected)
            self.assertEqual(env['MESA_SHADER_CACHE_DIR'], '/home/user/.cache/mesa')
            self.assertEqual(env['GALLIUM_DRIVER'], 'llvmpipe')
            self.assertEqual(env['FINEWINE_FEX_SOFTWARE_GL'], '1')
            self.assertEqual(env['__EGL_VENDOR_LIBRARY_FILENAMES'], '/opt/finewine/50_mesa.json')
            self.assertEqual(json.loads((SCRIPTS / '50_mesa.json').read_bytes())['ICD'],
                             {'library_path': 'libEGL_mesa.so.0'})
            self.assertEqual(renderer_environment(plan, self.state, safe_directory), {})
            self.assertNotIn('NPT_BACKEND', env)
        self.assertEqual(list(self.state.iterdir()), [])

    def test_split_mode_reuses_mesa_and_keeps_the_dxmt_archive(self):
        plan = dict(dxmt=dict(wineD3D9=True, mesaShaderMiB=4096, pipelineArchiveMiB=3072))
        guest = guest_graphics_environment(plan)
        self.assertEqual(guest['FINEWINE_FEX_D3D9_ONLY'], '1')
        self.assertEqual(guest['MESA_SHADER_CACHE_MAX_SIZE'], '4G')
        host = renderer_environment(plan, self.state, safe_directory)
        self.assertEqual(host['FW_DXMT_PIPELINE_ARCHIVE_MAX_MB'], '3072')
        self.assertFalse(set(guest).intersection(host))
        for malformed in ({'wineD3D9': True, 'wineD3D': True}, {'wineD3D9': 1}, {'wineD3D9': False}):
            with self.assertRaises(ValueError):
                guest_graphics_environment(dict(dxmt=dict(malformed, mesaShaderMiB=4096)))

    def test_typed_mesa_override_uses_existing_guest_cache_and_never_the_renderer(self):
        base = dict(dxmt=dict(wineD3D=True, mesaShaderMiB=5120))
        for size, expected in [(0, '8589934591G'), (512, '512M'), (1024, '1G'), (1536, '1536M')]:
            opts = dict(guestOptions=dict(mesaCacheMiB=size))
            self.assertEqual(guest_graphics_environment(opts), {})
            env = guest_graphics_environment(dict(base, **opts))
            self.assertEqual(env.pop('MESA_SHADER_CACHE_MAX_SIZE'), expected)
            normal = guest_graphics_environment(base)
            self.assertEqual(normal.pop('MESA_SHADER_CACHE_MAX_SIZE'), '5G')
            self.assertEqual(env, normal)
        for bad in [-1, '16G', None, {}, False, 8589934592 * 1024]:
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                guest_graphics_environment(dict(base, guestOptions={'mesaCacheMiB': bad}))

    def test_incomplete_or_non_integer_mesa_controls_are_rejected(self):
        invalid = [None, [], False, {'wineD3D': True}, {'mesaShaderMiB': 0},
                   {'wineD3D': 1, 'mesaShaderMiB': 1024}, {'wineD3D': False, 'mesaShaderMiB': 0}]
        invalid += [{'wineD3D': True, 'mesaShaderMiB': mib}
                    for mib in (True, False, None, -1024, 1, 1024.0, '1024', 1 << 43)]
        for plan in invalid:
            with self.subTest(plan=plan), self.assertRaises(ValueError):
                guest_graphics_environment({'dxmt': plan})

    def test_disabled_and_legacy_plans_do_not_touch_any_cache(self):
        for options in ({}, {'graphics': True}, {'dxmt': {}}, {'dxmt': {'logArchive': False}}):
            self.assertEqual(renderer_environment(options, self.state, safe_directory), {})
        self.assertFalse(self.archive.exists())

    def test_only_renderer_owned_archive_and_typed_settings_are_used(self):
        for mib in (0, 1024, 32768, ((1 << 33) - 1) * 1024):
            plan = {'pipelineArchiveMiB': mib, 'logArchive': True, 'NPT_BACKEND': 'other',
                    'DXMT_CONFIG': 'unexpected', 'FW_DXMT_PIPELINE_ARCHIVE_DIR': '/tmp'}
            env = renderer_environment({'dxmt': plan}, self.state, safe_directory)
            self.assertEqual(env, {'FW_DXMT_PIPELINE_ARCHIVE_DIR': str(self.archive),
                                   'FW_DXMT_PIPELINE_ARCHIVE_MAX_MB': str(mib),
                                   'FW_DXMT_PIPELINE_ARCHIVE_LOG': '1'})
            self.assertTrue(self.archive.is_dir())
        self.assertNotIn('FW_DXMT_PIPELINE_ARCHIVE_LOG',
                         renderer_environment({'dxmt': {'pipelineArchiveMiB': 0}}, self.state, safe_directory))

    def test_recording_only_uses_a_private_state_sibling_with_a_real_archive(self):
        recipes = self.state / 'dxmt-recipes'
        key = 'FW_DXMT_RECIPES_DIR'
        options = {'dxmt': {key: '/tmp', 'recordDXMT': True, 'pipelineArchiveMiB': 0}}
        for value in (None, False, 1, '1', '/tmp'):
            self.assertNotIn(key, renderer_environment(dict(options, recordDXMT=value), self.state, safe_directory))
        self.assertNotIn(key, renderer_environment({'recordDXMT': True, 'dxmt': {}}, self.state, safe_directory))
        self.assertFalse(recipes.exists())
        options['recordDXMT'] = True
        env = renderer_environment(options, self.state, safe_directory)
        self.assertEqual(env[key], str(recipes))
        self.assertEqual(recipes.stat().st_mode & 0o777, 0o700)
        recipes.chmod(0o755)
        with self.assertRaises(ValueError):
            renderer_environment(options, self.state, safe_directory)
        recipes.rmdir()
        recipes.symlink_to(self.archive)
        with self.assertRaises(ValueError):
            renderer_environment(options, self.state, safe_directory)
        for path in ('Library/Mobile Documents', 'library/CloudStorage'):
            dest = self.state / path / 'home'
            dest.mkdir(parents=True)
            self.assertNotIn(key, renderer_environment(options, dest, safe_directory))
            self.assertFalse((dest / 'dxmt-recipes').exists())

    def test_invalid_budget_never_degrades_to_unlimited_or_creates_a_directory(self):
        invalid = [None, [], '0', True, {'logArchive': 1}]
        invalid += [{'pipelineArchiveMiB': mib} for mib in (None, True, False, '0', 0.0, -1024, 1, 1 << 43)]
        for plan in invalid:
            with self.subTest(plan=plan), self.assertRaises(ValueError):
                renderer_environment({'dxmt': plan}, self.state, safe_directory)
        self.assertFalse(self.archive.exists())

    def test_stale_worker_cleanup_never_follows_links_or_removes_unrelated_files(self):
        self.archive.mkdir()
        stale = self.archive / '123-456-7.mtlarchive.tmp'
        stale.write_bytes(b'incomplete')
        (self.archive / '123-456-8.mtlarchive.tmp').mkdir()
        (self.archive / '123-456-9.mtlarchive.tmp').symlink_to(stale)
        (self.archive / '123-456-7.mtlarchive').write_bytes(b'complete')
        (self.archive / 'other.tmp').touch()
        original = set(self.archive.iterdir())
        renderer_environment({'dxmt': {}}, self.state, safe_directory)
        self.assertEqual(set(self.archive.iterdir()), original)
        for _ in range(2):
            renderer_environment({'dxmt': {'pipelineArchiveMiB': 0}}, self.state, safe_directory)
            self.assertEqual(set(self.archive.iterdir()), original - {stale})

    def test_no_redirection_into_the_shader_database(self):
        shader_db = self.state / 'dxmt-cache'
        shader_db.mkdir()
        self.archive.symlink_to(shader_db)
        with self.assertRaises(ValueError):
            renderer_environment({'dxmt': {'pipelineArchiveMiB': 1024}}, self.state, safe_directory)
        self.assertEqual(list(shader_db.iterdir()), [])


if __name__ == '__main__':
    unittest.main()

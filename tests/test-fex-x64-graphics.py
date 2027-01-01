# SPDX-License-Identifier: LGPL-2.1-or-later
"""Exercise the native renderer's launch boundary without Wine, WSD or Metal."""

from pathlib import Path
import runpy
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[1] / 'scripts/fex-x64'
renderer_environment = runpy.run_path(str(SCRIPTS / 'graphics.py'))['renderer_environment']
safe_directory = runpy.run_path(str(SCRIPTS / 'run-fex'))['safe_directory']


class GraphicsEnvironment(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='FEX graphics ')
        self.addCleanup(temp.cleanup)
        self.state = Path(temp.name).resolve()
        self.archive = self.state / 'dxmt-pipelines'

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

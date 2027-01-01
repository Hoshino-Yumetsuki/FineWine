# SPDX-License-Identifier: LGPL-2.1-or-later
"""Synthetic offline captures only. No WebView2, prefix, runtime, or private logs."""

from contextlib import redirect_stdout
import io
import json
from pathlib import Path
import runpy
import sys
import tempfile
import unittest
from unittest.mock import patch


CHECK = runpy.run_path(str(Path(__file__).parent / 'runtime/fex-x64-webview-lifecycle.py'))
analyze = CHECK['analyze']
CLEAN = dict(protocol=1, status='exited', exitCode=0, exitCodeHex='0x00000000')
FAULT = '[FEXCore E] NoExec instruction in entry block: 123abc\n'
DESTROY = 'wsd: window 2 [destroy]: visible=0 overlay_presented=0\n'
END = DESTROY + 'wsd: signal 14, restoring input state and exiting\nfex-darwin-x64: exit 0 (0x00000000)\n'


def attach(child=40, presenter=8, owner=7):
    return f'wsd: window 2: child {child} attached, owner {owner} presenter {presenter}\n'


def detach(frames, child=40):
    return f'wsd: window 2: child {child} detached after {frames} shown\n'


HIDE = 'wsd: window 2: child 40 visible 0\n'
FIRST = attach() + FAULT + detach(11) + 'wsd: client 8 disconnected\n'
RECOVERY = FIRST + attach(presenter=9) + HIDE + detach(3) + END
NORMAL = attach() + HIDE + detach(11) + END


class PresentationTests(unittest.TestCase):
    def test_shutdown_is_not_a_worker_crash_or_a_guest_exit_observation(self):
        report = analyze((FAULT * 2 + NORMAL).encode(), CLEAN)
        self.assertEqual(report['status'], 'PASS')
        self.assertTrue(report['presentation']['closed'])
        self.assertEqual(report['webview']['status'], 'UNOBSERVED')
        self.assertEqual(report['presentation']['recovered'], 0)
        self.assertEqual(report['presentation']['noexec_while_attached'], 0)

    def test_same_child_new_worker_resets_counter(self):
        # Neither polling totals, per-120 batches nor a reused child ID are detach counts.
        noise = ('neptune unixlib wsi (wsd): 900 presents (880 shown events), window 40\n'
                 'wsd: window 40 pid 8: 120 shown, queue 0 ms\n')
        report = analyze(noise + RECOVERY, CLEAN)
        self.assertEqual(report['status'], 'RECOVERED')
        frames = report['presentation']
        self.assertEqual(frames['shown_by_attach'], [11, 3])
        self.assertEqual(frames['shown'], 14)
        self.assertEqual(frames['same_child_worker_changes'], 1)
        self.assertEqual(frames['child_changes'], 0)
        self.assertEqual(frames['recovered'], 1)
        self.assertEqual(frames['noexec_while_attached'], 1)

    def test_new_child_and_presenter(self):
        report = analyze(FIRST + attach(41, 9) + detach(52, 41) + END, CLEAN)
        self.assertEqual(report['status'], 'RECOVERED')
        frames = report['presentation']
        self.assertEqual(frames['child_changes'], 1)
        self.assertEqual(frames['presenter_changes'], 1)
        self.assertEqual(frames['same_child_worker_changes'], 0)
        self.assertEqual(frames['shown'], 63)

    def test_untagged_signal_vs_new_progress_on_the_exact_same_plane(self):
        batch = 'wsd: window 40 pid 8: 120 shown, queue 1 ms\n'
        for line, status in ((batch, 'PASS'), (batch.replace('pid 8', 'pid 9'), 'FAIL'),
                             (batch.replace('window 40', 'window 41'), 'FAIL')):
            report = analyze(attach() + FAULT + line + HIDE + detach(150) + END, CLEAN)
            self.assertEqual(report['status'], status)
            self.assertEqual(report['presentation']['shown'], 150)

    def test_hidden_sibling_or_slot_reuse_cannot_heal_other_plane(self):
        for log in (attach() + FAULT + attach(41, 9) + detach(1) + detach(2, 41) + END,
                    FIRST + 'wsd: client 7 disconnected\n' + NORMAL,
                    FIRST + attach(41, 9, owner=22) + detach(1, 41) + END):
            report = analyze(log, CLEAN)
            self.assertEqual(report['status'], 'FAIL')
            self.assertEqual(report['presentation']['recovered'], 0)

    def test_same_slot_destroy_must_follow_detach_and_be_unambiguous(self):
        two_owners = attach() + attach(41, 9, 22) + detach(5) + detach(3, 41) + END
        self.assertIn('ambiguous-destroy', analyze(two_owners, CLEAN)['missing'])
        self.assertEqual(analyze(attach() + DESTROY + detach(5) + END, CLEAN)['status'], 'PASS')

    def test_repeating_detach_vs_repeating_lifetime(self):
        log = attach() + detach(7) * 2 + attach() + detach(7) + END
        frames = analyze(log, CLEAN)['presentation']
        self.assertEqual(frames['shown_by_attach'], [7, 7])
        self.assertEqual(frames['shown'], 14)
        self.assertEqual(frames['duplicate_detaches'], 1)
        self.assertEqual(frames['presenter_changes'], 0)

    def test_replacement_after_deliberate_hide_is_not_a_fault(self):
        report = analyze(attach() + HIDE + detach(1) + attach(41, 9) + detach(3, 41) + END, CLEAN)
        self.assertEqual(report['presentation']['presenter_changes'], 1)
        self.assertEqual(report['status'], 'PASS')

    def test_interleaved_children_and_new_root_are_independent(self):
        log = (attach() + attach(41, 10) + detach(3) + detach(9, 41) + DESTROY +
               attach(42, 11, 13) + detach(5, 42) + END)
        report = analyze(log, CLEAN)
        self.assertEqual(report['status'], 'PASS')
        self.assertEqual(report['presentation']['shown_by_attach'], [3, 9, 5])
        self.assertEqual(report['presentation']['child_changes'], 0)

    def test_mismatched_or_truncated_lifetimes_are_not_clean(self):
        for log in (attach() + detach(1), attach() + END, detach(2) + END, attach() * 2 + detach(3) + END,
                    attach() + detach(2) + detach(9) + END, attach() + detach(4, 41) + END,
                    DESTROY + attach() + detach(2), attach() + DESTROY + detach(1), END):
            with self.subTest(log=log):
                self.assertEqual(analyze(log, CLEAN)['status'], 'INCOMPLETE')

    def test_zero_frames_stale_frames_and_other_roots_do_not_recover(self):
        for log in (attach() + detach(0) + END, FIRST + END, FIRST + attach(41, 9) + detach(0, 41) + END,
                    FIRST + DESTROY + NORMAL, FIRST + DESTROY + attach(owner=22) + detach(100) + END,
                    FIRST + attach(presenter=9) + FAULT + detach(19) + END):
            with self.subTest(log=log):
                report = analyze(log, CLEAN)
                self.assertEqual(report['status'], 'FAIL')
                self.assertIn('unrecovered-presentation', report['failures'])

    def test_failure_cannot_be_erased_by_clean_shutdown_or_recovery(self):
        for event in ('fex-darwin-x64: terminated', 'fex-darwin-x64: failed runner: diagnostic',
                      'fex-darwin-x64: exit 256 (0x00000100)', 'wsd: signal 11, exiting',
                      '[1:2:0000:FATAL:gpu_data_manager_impl_private.cc(3)] GPU process is not usable',
                      '[1:2:0000:ERROR:gpu_process_host.cc(123)] GPU process exited unexpectedly: exit_code=1'):
            report = analyze(event + '\n' + RECOVERY, CLEAN)
            self.assertEqual(report['status'], 'FAIL', event)
            self.assertEqual(report['presentation']['recovered'], 1)

    def test_runner_dword_not_shell_byte_and_invalid_result(self):
        for result in (dict(CLEAN, exitCode=256), dict(CLEAN, exitCodeHex='0x00000100'),
                       dict(status='terminated'), dict(status='failed'), dict(CLEAN, failure='runner')):
            self.assertEqual(analyze(RECOVERY, result)['status'], 'FAIL')
        for result in (None, {}, dict(CLEAN, protocol=7), dict(CLEAN, exitCode=False), dict(CLEAN, exitCode='0')):
            self.assertEqual(analyze(NORMAL, result)['status'], 'INCOMPLETE')


def wv(*events):
    return ''.join(f'wv +{i}ms {event}\r\n' for i, event in enumerate(events))


GPU = 'process kind=4 pid=30 watch=1'
GPU_EXIT = 'exit kind=4 pid=30 available=1 code=0x00000000 closing=1'
RENDERER_EXIT = 'exit kind=1 pid=20 available=1 code=0x00000000 closing=1'
BROWSER_EXIT = 'exit kind=0 pid=10 available=1 code=0x00000000 closing=1'
EVENT = 'BrowserProcessExited pid=10 kind=0 closing=1'
BEAT = 'heartbeat round=1 seq=2 frames=4'
PAGE = 'page-loop completed=1/1 heartbeats=2 result=PASS'
SUMMARY = 'summary completed=1/1 heartbeats=2 ProcessFailed=0 renderer_AV=0 browser_exit=1 result=PASS'
BEGIN = ['process kind=0 pid=10 watch=1', GPU, 'process kind=1 pid=20 watch=1',
         'NavigationCompleted round=1 success=1 status=0', 'heartbeat round=1 seq=1 frames=3']
CLOSE = [PAGE, 'Close hr=0x00000000', RENDERER_EXIT, GPU_EXIT, BROWSER_EXIT, EVENT,
         'renderer-exits=1/1 browser-exit-event=1',
         'renderer evidence=complete open-failed=0 read-failed=0 pending=0 renderer_AV_page=0 renderer_AV_shutdown=0',
         SUMMARY]
PROBE = wv(*BEGIN, BEAT, *CLOSE)


class ProbeTests(unittest.TestCase):
    def test_soak_requires_one_renderer_wasm_and_a_complete_advancing_document(self):
        begin = 'begin mode=soak rounds=1 seconds=330 host=1'
        end = 'soak elapsed_ms=330014 frames=4 renderers=1 wasm=1'
        wasm = 'soak wasm-validate=1'
        log = wv(begin, *BEGIN[:-1], wasm, BEGIN[-1], BEAT, end, *CLOSE)
        report = analyze(log, CLEAN)
        self.assertEqual(report['status'], 'PASS')
        self.assertEqual(report['webview']['soak_ms'], 330014)
        self.assertTrue(report['webview']['wasm_validated'])
        for old, new in ((begin, ''), (wasm, ''), (wasm, 'soak wasm-validate=0'), (end, ''),
                         (end, end.replace('330014', '100')), (end, end.replace('frames=4', 'frames=6')),
                         (BEAT, BEAT.replace('frames=4', 'frames=3')), (BEAT, BEAT.replace('seq=2', 'seq=5')),
                         (begin, begin.replace('seconds=330', 'seconds=99')), (end, 'soak script-error')):
            with self.subTest(replacement=new):
                self.assertNotEqual(analyze(log.replace(old, new), CLEAN)['status'], 'PASS')

    def test_normal_browser_handle_and_event_either_order(self):
        for log in (PROBE, wv(*BEGIN, BEAT, *CLOSE[:4], EVENT, BROWSER_EXIT, *CLOSE[6:]),
                    wv(*BEGIN, BEAT, PAGE, EVENT, *CLOSE[1:5], *CLOSE[6:])):
            report = analyze(log, CLEAN)
            self.assertEqual(report['status'], 'PASS')
            self.assertEqual(report['webview']['gpu_workers'], 1)
            self.assertEqual(report['presentation']['status'], 'UNOBSERVED')

    def test_normal_renderer_replacement_during_navigation(self):
        log = wv(*BEGIN, 'process kind=1 pid=21 watch=1', RENDERER_EXIT.replace('closing=1', 'closing=0'),
                 BEAT, *CLOSE).replace('renderer-exits=1/1', 'renderer-exits=2/2')
        report = analyze(log.replace(RENDERER_EXIT, RENDERER_EXIT.replace('pid=20', 'pid=21')), CLEAN)
        self.assertEqual(report['status'], 'PASS')
        self.assertEqual(report['webview']['renderers'], 2)

    def test_short_lived_extra_gpu_is_not_a_recovery_or_a_free_pass(self):
        second = GPU.replace('pid=30', 'pid=31')
        exit_second = GPU_EXIT.replace('pid=30', 'pid=31').replace('closing=1', 'closing=0')
        clean = wv(*BEGIN, second, exit_second, BEAT, *CLOSE)
        report = analyze(clean, CLEAN)
        self.assertEqual(report['status'], 'PASS')
        self.assertEqual(report['webview']['gpu_overlaps'], 1)
        across = wv(*BEGIN, second, BEAT, exit_second, *CLOSE)
        self.assertEqual(analyze(across, CLEAN)['status'], 'PASS')
        self.assertEqual(report['webview']['gpu_recovered'], 0)
        self.assertEqual(analyze(clean.replace(exit_second, exit_second.replace('00000000', 'c0000005')), CLEAN)['status'],
                         'FAIL')
        self.assertEqual(analyze(clean.replace(exit_second, ''), CLEAN)['status'], 'INCOMPLETE')
        # The prior worker exits with another one already present. Require a
        # fresh heartbeat before treating this as a recovered handoff.
        new_tail = [x.replace('pid=30', 'pid=31') for x in CLOSE]
        report = analyze(wv(*BEGIN, second, GPU_EXIT.replace('closing=1', 'closing=0'), BEAT, *new_tail), CLEAN)
        self.assertEqual(report['status'], 'RECOVERED')

    def test_gpu_replacement_needs_later_progress_and_cannot_hide_nonzero_exit(self):
        early = GPU_EXIT.replace('closing=1', 'closing=0')
        tail = [event.replace('pid=30', 'pid=31') for event in CLOSE]
        new_gpu = GPU.replace('pid=30', 'pid=31')
        for code, expected in [('00000000', 'RECOVERED'), ('c0000005', 'FAIL')]:
            log = wv(*BEGIN, early.replace('00000000', code), new_gpu, BEAT, *tail)
            report = analyze(log, CLEAN)
            self.assertEqual(report['status'], expected)
            self.assertEqual(report['webview']['gpu_recovered'], 1)
        for log in (wv(*BEGIN, BEAT, early, new_gpu, *tail), wv(*BEGIN, early, BEAT, *CLOSE).replace(GPU_EXIT, '')):
            self.assertIn('unrecovered-gpu-exit', analyze(log, CLEAN)['failures'])
        stale = wv(*BEGIN, early, new_gpu, BEGIN[-1], *tail)
        self.assertIn('unrecovered-gpu-exit', analyze(stale, CLEAN)['failures'])

    def test_close_breakpoint_not_a_renderer_av_even_with_page_pass(self):
        log = PROBE.replace(BROWSER_EXIT, BROWSER_EXIT.replace('00000000', '80000003'))
        report = analyze(RECOVERY + log.replace(EVENT, EVENT.replace('kind=0', 'kind=1')), CLEAN)
        self.assertEqual(report['status'], 'FAIL')
        self.assertEqual(report['presentation']['status'], 'RECOVERED')
        self.assertIn('browser-shutdown-breakpoint', report['failures'])
        self.assertNotIn('renderer-av-shutdown', report['failures'])

    def test_page_and_shutdown_renderer_av(self):
        for phase, closing in [('page', '0'), ('shutdown', '1')]:
            event = RENDERER_EXIT.replace('00000000', 'c0000005').replace('closing=1', 'closing=' + closing)
            self.assertIn('renderer-av-' + phase, analyze(PROBE.replace(RENDERER_EXIT, event), CLEAN)['failures'])

    def test_failure_wins_even_when_summary_claims_success(self):
        for event in ('ProcessFailed kind=3 reason=1 available=1 code=0xc0000005 closing=0', 'no-heartbeat',
                      'shutdown incomplete browser-exit-event=0 pending-renderers=0', 'heartbeat-stalled',
                      'NavigationCompleted round=1 success=0 status=1', 'Close hr=0x80004005'):
            self.assertEqual(analyze(wv(event) + PROBE, CLEAN)['status'], 'FAIL', event)
        for old, new in ((GPU_EXIT, GPU_EXIT.replace('00000000', '00000001')),
                         (EVENT, EVENT.replace('closing=1', 'closing=0')), (EVENT, EVENT.replace('kind=0', 'kind=1')),
                         (SUMMARY, SUMMARY.replace('ProcessFailed=0', 'ProcessFailed=1')),
                         (SUMMARY, SUMMARY.replace('PASS', 'FAIL')), (PAGE, PAGE.replace('1/1', '0/1'))):
            self.assertEqual(analyze(PROBE.replace(old, new), CLEAN)['status'], 'FAIL', old)

    def test_partial_evidence_never_passes(self):
        for missing in (BEAT, PAGE, SUMMARY, EVENT, BROWSER_EXIT, GPU_EXIT, RENDERER_EXIT, CLOSE[1], CLOSE[-2]):
            self.assertEqual(analyze(PROBE.replace(missing, ''), CLEAN)['status'], 'INCOMPLETE', missing)
        for log in (PROBE.replace(GPU, '').replace(GPU_EXIT, ''), PROBE.replace('watch=1', 'watch=0'),
                    PROBE + wv(BEAT), PROBE.replace(RENDERER_EXIT, RENDERER_EXIT.replace('closing=1', 'closing=0')),
                    PROBE.replace(EVENT, EVENT.replace('pid=10', 'pid=11')), PROBE.replace('pending=0', 'pending=1'),
                    PROBE.replace(GPU_EXIT, GPU_EXIT.replace('available=1', 'available=0')),
                    PROBE.replace('renderer-exits=1/1', 'renderer-exits=1/2')):
            self.assertEqual(analyze(log, CLEAN)['status'], 'INCOMPLETE')


class CommandTests(unittest.TestCase):
    def test_invalid_result_does_not_mask_failure_in_log_or_vice_versa(self):
        with tempfile.TemporaryDirectory() as tmp:
            log, result = Path(tmp) / 'log', Path(tmp) / 'result'
            for text, receipt in (('fex-darwin-x64: terminated', 'invalid'), ('', '{"status":"failed"}')):
                log.write_text(text)
                result.write_text(receipt)
                argv = ['checker', str(log), '--result', str(result)]
                with patch.object(sys, 'argv', argv), redirect_stdout(io.StringIO()):
                    self.assertEqual(CHECK['main'](), 1)

    def test_cli_only_prints_aggregate_json_and_distinct_exit_codes(self):
        with tempfile.TemporaryDirectory() as tmp:
            log, result = Path(tmp) / 'private-fixture', Path(tmp) / 'result'
            result.write_text(json.dumps(dict(CLEAN, reason='private-fixture')))
            for capture, status, code in ((NORMAL, 'PASS', 0), (FIRST + END, 'FAIL', 1), ('', 'INCOMPLETE', 2),
                                          (RECOVERY, 'RECOVERED', 3), (None, 'INCOMPLETE', 2)):
                if capture is None:
                    result.write_text('private-fixture')
                else:
                    log.write_bytes(b"title='private-fixture wsd: window 2: child 40 detached after 999 shown'\xff\n" +
                                    capture.encode())
                out = io.StringIO()
                with patch.object(sys, 'argv', ['checker', str(log), '--result', str(result)]), redirect_stdout(out):
                    self.assertEqual(CHECK['main'](), code)
                self.assertEqual(json.loads(out.getvalue())['status'], status)
                self.assertNotIn('private-fixture', out.getvalue())
                self.assertNotIn(tmp, out.getvalue())
                self.assertEqual(set(Path(tmp).iterdir()), {log, result})


if __name__ == '__main__':
    unittest.main()

#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Read ONE completed FEX launcher or offline WebView2 probe capture.

  python3 -IB tests/runtime/fex-x64-webview-lifecycle.py LOG --result RESULT.json

Print aggregate JSON only. Exit 0 PASS, 1 FAIL, 2 INCOMPLETE, 3 RECOVERED.
For a launcher without `wv +...` instrumentation the scope is presentation,
not guest process health. For the dedicated-GPU probe require closure of all
three observed roles. Recovery requires fresh evidence; it never clears a
runner, WebView or process failure. No prefix, dump or live process access.
"""

import argparse
from dataclasses import dataclass
import io
import json
from pathlib import Path
import re
import sys


EXIT = {'PASS': 0, 'FAIL': 1, 'INCOMPLETE': 2, 'RECOVERED': 3}


@dataclass
class Plane:
    child: int
    presenter: int
    shown: int | None = None
    hidden: bool = False
    fault: bool = False


class Presentation:
    """WSD slots are client-local. A detach closes one attach, not the HWND forever."""

    def __init__(self):
        self.planes = []
        self.current = {}  # (slot, child) -> last attach, including a possible repeated detach
        self.roots = {}    # (slot, owner) -> independent child histories until destroy
        self.histories = []
        self.duplicates = self.noexec = self.live_noexec = 0
        self.failures = set()
        self.missing = set()

    def event(self, line):
        if m := re.match(r'\[FEXCore E\] NoExec instruction in entry block: (?:0x)?([0-9a-fA-F]+)\b', line):
            # No PID: never infer a browser/GPU crash. Startup messages also
            # appear in successful runs. Only correlate a single live plane.
            self.noexec += 1
            live = [p for p in self.current.values() if p.shown is None]
            self.live_noexec += bool(live)
            if len(live) == 1:
                live[0].fault = True
            elif live:
                self.missing.add('ambiguous-fault')
            elif not m[1].strip('0'):
                self.missing.add('unattributed-zero-noexec')
            return
        if m := re.match(r'wsd: window (\d+) pid (\d+): [1-9]\d* shown,', line):
            # An untagged NoExec need not have affected this presenter. A new
            # live batch from it is progress, never another detach count.
            child, presenter = map(int, m.groups())
            for plane in self.current.values():
                if plane.shown is None and (plane.child, plane.presenter) == (child, presenter):
                    plane.fault = False
            return
        if m := re.match(r'wsd: client (\d+) disconnected\b', line):
            # The same PID and slot can later denote an unrelated root.
            for key in list(self.roots):
                if key[1] == int(m[1]):
                    self.missing.add('owner-without-destroy')
                    del self.roots[key]
            return
        if m := re.match(r'wsd: signal (\d+)\b', line):
            if m[1] != '14':  # run-fex uses SIGALRM for orderly teardown
                self.failures.add('wsd-signal')
            return
        if m := re.match(r'wsd: window (\d+) \[destroy\]:', line):
            roots = [key for key in self.roots if key[0] == int(m[1])]
            if len(roots) == 1 and all(h[-1].shown is not None for h in self.roots[roots[0]]):
                del self.roots[roots[0]]
            elif len(roots) > 1:
                self.missing.add('ambiguous-destroy')
            return
        m = re.match(r'wsd: window (\d+): child (\d+) (.*)', line)
        if not m:
            return
        slot, child, detail = int(m[1]), int(m[2]), m[3]
        plane = self.current.get((slot, child))
        if a := re.match(r'attached, owner (\d+) presenter (\d+)\b', detail):
            if plane and plane.shown is None:
                self.missing.add('overlapping-attach')
            siblings = self.roots.setdefault((slot, int(a[1])), [])
            # Never use an unrelated sibling's frames as recovery evidence.
            history = next((h for h in siblings if h[-1].child == child), None)
            if history is None and len(siblings) == 1 and siblings[0][-1].shown is not None:
                history = siblings[0]
            if history is None:
                history = []
                siblings.append(history)
                self.histories.append(history)
            plane = Plane(child, int(a[2]))
            self.current[slot, child] = plane
            self.planes.append(plane)
            history.append(plane)
        elif d := re.match(r'detached after (\d+) shown\b', detail):
            if not plane:
                self.missing.add('orphan-detach')
            elif plane.shown is None:
                plane.shown = int(d[1])
            elif plane.shown == int(d[1]):
                self.duplicates += 1
            else:
                self.missing.add('conflicting-detach')
        elif plane and plane.shown is None and (v := re.match(r'visible ([01])\b', detail)):
            plane.hidden = v[1] == '0'

    def report(self, failures, missing):
        shown = [p.shown for p in self.planes]
        if self.roots or None in shown:
            self.missing.add('unfinished-presentation')
        children = presenters = workers = recovered = 0
        for history in self.histories:
            pending = False
            for i, plane in enumerate(history):
                if i:
                    old = history[i - 1]
                    children += old.child != plane.child
                    presenters += old.presenter != plane.presenter
                    workers += old.child == plane.child and old.presenter != plane.presenter
                    if not old.hidden and (old.child != plane.child or old.presenter != plane.presenter):
                        pending = True
                if pending and plane.shown:
                    recovered += 1
                    pending = False
                # A detach's cumulative count cannot prove progress AFTER a fault.
                if plane.fault or plane.shown == 0:
                    pending = True
            if pending and history[-1].shown is not None:
                self.failures.add('unrecovered-presentation')
        failures.update(self.failures)
        missing.update(self.missing)
        status = verdict(self.failures, self.missing, recovered)
        return dict(status='UNOBSERVED' if not shown and status == 'PASS' else status,
                    shown_by_attach=shown, shown=sum(n for n in shown if n is not None),
                    duplicate_detaches=self.duplicates, child_changes=children,
                    presenter_changes=presenters, same_child_worker_changes=workers,
                    noexec_signals=self.noexec, noexec_while_attached=self.live_noexec, recovered=recovered,
                    closed=bool(shown) and not self.missing)


ROLES = {0: 'browser', 1: 'renderer', 4: 'gpu'}


class Probe:
    """Only process events from the private fex-x64-webview.cpp environment."""

    def __init__(self):
        self.observed = self.close = self.evidence = False
        self.beats = 0
        self.last_beat = (0, 0)
        self.page = self.summary = self.browser = self.renderer_count = None
        self.processes = set()
        self.exits = set()
        self.gpu_pending = False
        self.gpu_recovered = 0
        self.gpu_overlaps = 0
        self.continuous_gpu = set()
        self.soak_ms = self.elapsed_ms = self.first_ms = self.last_ms = None
        self.frames = 0
        self.wasm = False
        self.failures = set()
        self.missing = set()

    def process_exit(self, kind, pid, available, code, closing):
        if (kind, pid) not in self.processes or (kind, pid) in self.exits or not available:
            self.missing.add('process-exit')
        self.exits.add((kind, pid))
        if available and code:
            if kind == 0 and code == 0x80000003 and closing:
                self.failures.add('browser-shutdown-breakpoint')
            elif kind == 1 and code == 0xc0000005:
                self.failures.add('renderer-av-shutdown' if closing else 'renderer-av-page')
            else:
                self.failures.add(ROLES[kind] + '-nonzero-exit')
        # The probe sets closing just after page-loop. Close itself may
        # synchronously dispatch an exit before printing its HRESULT.
        if closing != (self.page is not None):
            self.missing.add('close-order')
        if not closing:
            if kind == 0:
                self.failures.add('early-browser-exit')
            elif kind == 4:
                # WebView can create an extra short-lived GPU process while
                # the original worker keeps presenting. A zero exit from the
                # extra process is not a restart. Never forgive a nonzero exit.
                if (available and not code and (kind, pid) not in self.continuous_gpu
                        and self.continuous_gpu.intersection(self.processes - self.exits)):
                    self.gpu_overlaps += 1
                else:
                    self.gpu_pending = True
            # A renderer may exit normally on navigation.

    def event(self, text, ms):
        self.observed = True
        if text.startswith('begin mode=soak'):
            m = re.fullmatch(r'begin mode=soak rounds=1 seconds=(\d{1,3}) host=\d+', text)
            if not m or self.soak_ms is not None or self.beats or not (2 <= int(m[1]) <= 90 or 300 <= int(m[1]) <= 900):
                self.missing.add('soak-start')
            else:
                self.soak_ms = int(m[1]) * 1000
        elif text.startswith('soak '):
            if self.soak_ms is None or self.page is not None:
                self.missing.add('soak-order')
            if text == 'soak wasm-validate=1':
                if self.beats or self.wasm:
                    self.missing.add('soak-order')
                self.wasm = True
            elif m := re.fullmatch(r'soak elapsed_ms=(\d+) frames=(\d+) renderers=1 wasm=1', text):
                if self.elapsed_ms is not None or not self.frames or self.frames != int(m[2]):
                    self.missing.add('soak-end')
                self.elapsed_ms = int(m[1])
            else:
                self.failures.add('soak-page')
        if self.summary is not None:
            self.missing.add('events-after-summary')
        if text.startswith('ProcessFailed '):
            self.failures.add('process-failed')
        elif text.startswith(('startup-timeout', 'round-timeout', 'no-heartbeat', 'heartbeat-stalled')):
            self.failures.add('page-timeout')
        elif text.startswith('shutdown incomplete'):
            self.failures.add('shutdown-timeout')
        elif text.startswith('process evidence=insufficient'):
            self.missing.add('process-exit')
        elif re.match(r'NavigationCompleted round=\d+ success=0\b', text) and self.page is None:
            self.failures.add('navigation-failed')
        if re.search(r'\bhr=0x[89a-fA-F][0-9a-fA-F]{7}\b', text):
            self.failures.add('failed-hresult')
        if m := re.match(r'process kind=([014]) pid=(\d+) watch=([01])\b', text):
            key = int(m[1]), int(m[2])
            if key in self.processes or m[3] != '1':
                self.missing.add('process-watch')
            self.processes.add(key)
        elif m := re.match(r'exit kind=([014]) pid=(\d+) available=([01]) '
                           r'code=0x([0-9a-fA-F]{8}) closing=([01])\b', text):
            self.process_exit(int(m[1]), int(m[2]), m[3] == '1', int(m[4], 16), m[5] == '1')
        elif m := re.match(r'BrowserProcessExited pid=(\d+) kind=(-?\d+) closing=([01])\b', text):
            if self.browser is not None or m.group(2, 3) != ('0', '1'):
                self.failures.add('abnormal-browser-exit')
            if self.page is None:
                self.missing.add('close-order')
            self.browser = int(m[1])
        elif m := re.match(r'heartbeat round=([1-9]\d*) seq=([1-9]\d*) frames=(\d+)\b', text):
            beat = tuple(map(int, m.group(1, 2)))
            if self.soak_ms is not None:
                if (not self.wasm or self.elapsed_ms is not None or beat != (1, self.beats + 1)
                        or int(m[3]) <= self.frames or (self.last_ms is not None and ms < self.last_ms)):
                    self.missing.add('soak-progress')
                if self.first_ms is None:
                    self.first_ms = ms
                self.frames, self.last_ms = int(m[3]), ms
            if self.page is not None or beat <= self.last_beat:
                self.missing.add('heartbeat-order')
                return
            self.last_beat = beat
            self.beats += 1
            live = {key for key in self.processes - self.exits if key[0] == 4}
            # Keep the observations spanning consecutive beats. A secondary
            # helper may start and exit on either side of a heartbeat.
            self.continuous_gpu = self.continuous_gpu.intersection(live) or live
            if self.gpu_pending and live:
                self.gpu_pending = False
                self.gpu_recovered += 1
        elif text == 'Close hr=0x00000000':
            if self.page is None or self.close:
                self.missing.add('close-order')
            self.close = True
        elif m := re.fullmatch(r'renderer-exits=(\d+)/(\d+) browser-exit-event=1', text):
            self.renderer_count = tuple(map(int, m.groups()))
        elif text.startswith('renderer evidence='):
            self.evidence = text == ('renderer evidence=complete open-failed=0 read-failed=0 pending=0 '
                                     'renderer_AV_page=0 renderer_AV_shutdown=0')
            if not self.evidence:
                self.missing.add('renderer-evidence')
            if re.search(r'renderer_AV_(?:page|shutdown)=1', text):
                self.failures.add('renderer-av')
        elif m := re.fullmatch(r'(page-loop|summary) completed=(\d+)/(\d+) heartbeats=(\d+)'
                               r'(?: ProcessFailed=(\d+) renderer_AV=(\d+) browser_exit=(\d+))?'
                               r' result=(PASS|FAIL)', text):
            counts = tuple(map(int, m.group(2, 3, 4)))
            if m[8] == 'FAIL':
                self.failures.add('failed-' + m[1])
            if counts[0] != counts[1] or not all(counts):
                self.failures.add('incomplete-pages')
            if m[1] == 'page-loop':
                if self.page is not None:
                    self.missing.add('multiple-probes')
                self.page = counts
            else:
                if m.group(5, 6, 7) != ('0', '0', '1'):
                    self.failures.add('failed-summary')
                if not self.close or self.browser is None or not self.evidence:
                    self.missing.add('summary-order')
                self.summary = counts
        elif text.startswith(('page-loop ', 'summary ')):
            self.missing.add('malformed-summary')
            if 'result=FAIL' in text:
                self.failures.add('failed-summary')

    def report(self, failures, missing):
        if not self.observed:
            return dict(status='UNOBSERVED')
        renderers = sum(k == 1 for k, _ in self.processes)
        gpus = sum(k == 4 for k, _ in self.processes)
        if (not self.page or self.page != self.summary or not self.close or self.beats != self.page[2]
                or self.last_beat[0] != self.page[0]):
            self.missing.add('page-close-summary')
        if not self.evidence or not renderers or self.renderer_count != (renderers, renderers):
            self.missing.add('renderer-evidence')
        browsers = {pid for k, pid in self.processes if k == 0}
        if not gpus or self.processes != self.exits or browsers != {self.browser}:
            self.missing.add('process-coverage')
        if self.gpu_pending:
            self.failures.add('unrecovered-gpu-exit')
        if self.soak_ms is not None:
            # Host log stamps are taken separately from the message callback's
            # elapsed counter. Validate the declared minimum, not exact equality.
            if (not self.wasm or self.beats < 2 or self.elapsed_ms is None or self.elapsed_ms < self.soak_ms
                    or self.first_ms is None or self.last_ms is None or self.last_ms < self.first_ms
                    or renderers != 1):
                self.missing.add('soak-evidence')
        failures.update(self.failures)
        missing.update(self.missing)
        return dict(status=verdict(self.failures, self.missing, self.gpu_recovered),
                    renderers=renderers, renderer_exits=sum(k == 1 for k, _ in self.exits),
                    gpu_workers=gpus, gpu_exits=sum(k == 4 for k, _ in self.exits),
                    gpu_recovered=self.gpu_recovered, gpu_overlaps=self.gpu_overlaps, heartbeats=self.beats,
                    **(dict(soak_ms=self.elapsed_ms, js_frames=self.frames, wasm_validated=self.wasm)
                       if self.soak_ms is not None else {}))


def verdict(failures, missing, recovered):
    if failures:
        return 'FAIL'
    if missing:
        return 'INCOMPLETE'
    return 'RECOVERED' if recovered else 'PASS'


def analyze(log, result):
    """Accept bytes, text or a line iterator plus the runner's decoded result JSON."""
    failures, missing = set(), set()
    presentation, probe = Presentation(), Probe()
    if not isinstance(result, dict):
        result = {}
    code = result.get('exitCode')
    if type(result.get('protocol')) is not int or result['protocol'] != 1:
        missing.add('runner-protocol')
    if result.get('status') in ('failed', 'terminated') or result.get('failure') is not None:
        failures.add('runner-failure')
    elif result.get('status') != 'exited' or type(code) is not int or not 0 <= code <= 0xffffffff:
        missing.add('runner-result')
    elif code or result.get('exitCodeHex', '0x00000000') != '0x00000000':
        failures.add('runner-exit')

    if isinstance(log, bytes):
        log = io.BytesIO(log)
    elif isinstance(log, str):
        log = io.StringIO(log)
    for line in log:
        if isinstance(line, bytes):
            line = line.decode('ascii', 'replace')
        line = line.strip()
        if m := re.match(r'wv \+(\d{1,15})ms (.+)', line):
            probe.event(m[2], int(m[1]))
        elif re.match(r'\[\d+:\d+:[^\]]*:ERROR:gpu_process_host\.cc\(\d+\)\] GPU process exited unexpectedly', line):
            failures.add('chromium-gpu-exit')
        elif re.match(r'\[\d+:\d+:[^\]]*:FATAL:', line):
            failures.add('chromium-fatal')
        elif line.startswith('fex-darwin-x64: '):
            if re.match(r'fex-darwin-x64: (?:terminated|failed|exit (?!0 \(0x00000000\)))', line):
                failures.add('runner-log')
        else:
            presentation.event(line)
    frames = presentation.report(failures, missing)
    webview = probe.report(failures, missing)
    if not presentation.planes and not probe.observed:
        missing.add('no-lifecycle')
    return dict(status=verdict(failures, missing, frames['recovered'] or probe.gpu_recovered),
                presentation=frames, webview=webview, failures=sorted(failures), missing=sorted(missing))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('log', type=Path)
    parser.add_argument('--result', required=True, type=Path)
    args = parser.parse_args()
    # Never echo paths, unknown fields, process arguments, titles or log fragments.
    # Missing evidence on one channel must not mask a failure on the other.
    result = None
    try:
        if args.result.is_file() and args.result.stat().st_size <= 65536:
            result = json.loads(args.result.read_bytes())
    except (OSError, ValueError, RecursionError):
        pass
    try:
        if not args.log.is_file():
            raise ValueError
        with args.log.open('rb') as stream:
            report = analyze(stream, result)
    except (OSError, ValueError):
        report = analyze('', result)
    print(json.dumps(report, sort_keys=True))
    return EXIT[report['status']]


if __name__ == '__main__':
    sys.exit(main())

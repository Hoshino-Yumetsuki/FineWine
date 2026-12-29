#!/usr/bin/env python3
"""Unit tests for scripts/triage-bundle.py."""

import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT_PATH = REPO_ROOT / "scripts" / "triage-bundle.py"

spec = importlib.util.spec_from_file_location("triage_bundle", SCRIPT_PATH)
assert spec is not None and spec.loader is not None
triage_bundle = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = triage_bundle  # Python 3.9 dataclasses resolve annotations via sys.modules.
spec.loader.exec_module(triage_bundle)


SAMPLE_SUMMARY = """FineWine log collection, 2026-12-20T22:00:00Z

FineWine:  3.5.2
macOS:     Version 27.2.1
Mac:       MacBookPro18,2, Apple M1 Pro, 16 GB
Displays:
  Display 1 (main, built-in): 1728x1117 pt -> 3456x2234 px (2x), 120 Hz
Runtime:   FineWine 3.5.2 (finewine), Wine 12.0
  from:    inside the app; built 2026-12-18; FineWine abc1234, runtime patches to 0150
Prefix:    Silver Palace (Silver-1234)
Graphics:  dxmt, Direct3D 9: dxvk, Vulkan driver: kosmickrisp, Direct3D 12: vkd3d
Settings:  Windows win11, Sync: msync, Retina: on, MetalFX: on
Debug logging: on

Programs:
  Game: C:\\Game\\Game.exe [x64, APIs: D3D11/DXGI]

Prefix health:
  notice: Microsoft's Visual C++ libraries are in system32 (vcruntime140)
"""

SAMPLE_WINE_LOG = """0100:0104:err:module:import_dll Library MSVCP140.dll not found
0100:0108:err:seh:call_seh_handlers RtlVirtualUnwind2 stack overflow 1424 bytes
0100:010c:warn:dxmt: Memory pressure: WARN (budget scaled to 75%)
FineWine: the program exited with status 5
"""

SAMPLE_IPS = (
    '{"app_name":"wine64-preloader","bug_type":"309"}\n'
    '{"procName":"wine64-preloader","exception":{"type":"EXC_BAD_ACCESS","signal":"SIGSEGV"},'
    '"termination":{"indicator":"Segmentation fault: 11"}}\n'
)

SAMPLE_HANG = """Program: Game.exe
Thread 0104: busy waiting on lock
"""


class TriageBundleTests(unittest.TestCase):
    def test_triage_zip_bundle_extracts_env_patches_findings_and_reproducers(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            bundle = tmp_path / "logs.zip"
            with zipfile.ZipFile(bundle, "w") as zf:
                zf.writestr("summary.txt", SAMPLE_SUMMARY)
                zf.writestr("finewine/2026-12-20 22.00.00 Game.log", SAMPLE_WINE_LOG)
                zf.writestr("crash-reports/wine64-preloader.ips", SAMPLE_IPS)
                zf.writestr("hang-snapshots/2026-12-20-hang.txt", SAMPLE_HANG)
                zf.writestr("finewine/debug/bad.metal", "shader source should be skipped")

            fake_repo = tmp_path / "repo"
            (fake_repo / "patches" / "runtime").mkdir(parents=True)
            (fake_repo / "patches" / "runtime" / "0150-old.patch").write_text("")
            (fake_repo / "patches" / "runtime" / "0155-vcruntime-fix.patch").write_text("")

            report = triage_bundle.triage(bundle, fake_repo)
            self.assertEqual(report["files_scanned"], 4)  # .metal skipped
            self.assertEqual(report["environment"]["finewine"], "3.5.2")
            self.assertEqual(report["environment"]["runtime_patch_level"], 150)
            self.assertEqual(report["missing_runtime_patches"], ["0155-vcruntime-fix.patch"])

            categories = {f["category"] for f in report["findings"]}
            self.assertIn("fex-memory", categories)
            self.assertIn("missing-dll", categories)
            self.assertIn("crash", categories)
            self.assertIn("memory-pressure", categories)
            self.assertIn("exit-code", categories)

            self.assertEqual(len(report["hang_hints"]), 1)
            self.assertTrue(any(s["category"] == "fex-memory" for s in report["next_steps"]))

            md = triage_bundle.format_markdown(report)
            self.assertIn("### FineWine Triage Summary", md)
            self.assertIn("0155-vcruntime-fix.patch", md)
            self.assertIn("Game · 2026-12-20 22:00:00", md)

            txt = triage_bundle.format_text(report)
            self.assertIn("Suggested next steps / reproducers:", txt)

    def test_triage_single_log_file_and_json_cli(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            log_file = Path(tmp) / "run.log"
            log_file.write_text("MTLLibraryErrorDomain: shader compilation failed\n")
            report = triage_bundle.triage(log_file, REPO_ROOT)
            self.assertEqual(report["files_scanned"], 1)
            self.assertEqual(len(report["findings"]), 1)
            self.assertEqual(report["findings"][0]["category"], "graphics-shader")
            # Ensure JSON serializable
            encoded = json.dumps(report)
            self.assertIn("graphics-shader", encoded)

    def test_driver_only_cli_omits_names_paths_and_free_form_output(self) -> None:
        header = '  1.222:0034:0048:trace:driverinit:'
        log = [
            'FineWine: Wine was already running. Driver traces may be missing or in an earlier log.',
            '[FineWine: the file is 9000 bytes. Kept: its start, the last lines of each process, and its end]',
            '0004:err:module:import_dll Library PrivateModule.dll not found',
            header + 'svcctl_ControlService Service L"Orchard": SCM STOP request (driver, host 012c).',
            '012c:0130:trace:driverinit:device_handler Service L"Orchard": forwarded STOP.',
            '012c:0130:trace:wdfldr:get_service_path Component L"Orchard", target 1.15.0, minimum minor 15, 444 functions.',
            header + 'svcctl_ControlService Service L"Orchard": SCM STOP result (reply), Win32 170.',
            header + 'unload_driver Service L"Private Label": DriverUnload returned.',
            header + 'unload_driver Service L"PrivateKey": DriverUnload returned. Private tail',
        ]
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'PrivateLaunch.log'
            path.write_bytes(('\r\n'.join(log) + '\r\n').encode())
            data = subprocess.check_output([sys.executable, '-I', '-B', str(SCRIPT_PATH), str(path),
                                            '--format', 'driver-json'], text=True)
            for private in ('Private', 'Orchard', tmp, 'source', 'findings', 'environment'):
                self.assertNotIn(private, data)
            report = json.loads(data)
            self.assertTrue(report['existing_host_note'] and report['clipping_note'])
            self.assertEqual(report['unmatched_trace_lines'], 1)
            events = report['driver_events']
            self.assertEqual([e['line'] for e in events], [4, 5, 6, 7, 8])
            self.assertEqual([e.get('service') for e in events],
                             ['service-1', 'service-1', None, 'service-1', '[redacted]'])
            self.assertNotEqual(events[2]['component'], 'service-1')
            self.assertEqual(events[0]['host_pid'], events[1]['pid'])
            self.assertEqual(events[3]['win32'], '170')
            self.assertFalse(report['driver_events_truncated'])
            for target in (Path(tmp), Path(tmp) / 'bundle.zip'):
                run = subprocess.run([sys.executable, '-I', '-B', str(SCRIPT_PATH), str(target),
                                      '--format', 'driver-json'], capture_output=True)
                self.assertEqual((run.returncode, run.stdout), (2, b''))

    def test_driver_only_tracks_gaps_without_exporting_unknown_lines(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'launch.log'
            path.write_text('0020:trace:driverinit:service_handler Host received STOP.\n' * 2049 +
                            '0020:trace:driverinit:unknown ' + 'x' * 1000 + '\n')
            report = triage_bundle.driver_only(path)
            self.assertEqual(len(report['driver_events']), 2048)
            self.assertEqual((report['driver_events_gap_after'], report['driver_events_omitted']), (1024, 1))
            self.assertEqual(report['unmatched_trace_lines'], 1)
            self.assertFalse(report['existing_host_note'] or report['clipping_note'])
            self.assertEqual(report['driver_events'][-1]['line'], 2049)
            path.write_text('ordinary output\n[FineWine: 104 bytes left out here; the file is 400 bytes]\n')
            empty = triage_bundle.driver_only(path)
            self.assertTrue(empty['clipping_note'])
            self.assertEqual(empty['driver_events'], [])

    def test_loader_json_extracts_images_but_not_entry_or_bind_results(self) -> None:
        lines = [
            r'1.003:0020:0030:trace:loaddll:build_module Loaded L"C:\\Orchard\\services.exe" at 1234ABCD: builtin',
            r'0020:0030:trace:loaddll:build_module Loaded L"C:\\Orchard\\winedevice.exe" at 00007FF62100ABCD: builtin',
            r'0030:trace:loaddll:build_module Loaded L"ntoskrnl.exe" at 1234ABCD: builtin',
            r'0030:trace:loaddll:build_module Loaded L"C:\\Orchard\\WdfLdr.SYS" at 1234ABCD: builtin',
            r'0030:trace:loaddll:build_module Loaded L"C:\\Orchard\\Private.sys" at 1234ABCD: native',
            r'0030:trace:loaddll:free_modref Unloaded module L"C:\\Orchard\\Private.sys" : native',
            r'0030:trace:loaddll:free_modref Unloaded module L"WdfLdr.SYS" : builtin',
            r'0030:trace:loaddll:build_module Loaded L"C:\\Orchard\\WDF01000.SYS" at 1234ABCD: native',
            r'0030:trace:loaddll:build_module Loaded L"Private.dll" at 1234ABCD: native',
            r'0030:trace:loaddll:build_module Loaded L"PrivateWdf01000.sys" at 1234ABCD: native',
            r'0030:trace:loaddll:build_ntdll_module Loaded L"ntdll.dll" at 1234ABCD: builtin',
            r'0030:trace:loaddll:build_module Loaded L"Orchard.sys.dll" at 1234ABCD: native',
        ]
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'Private.log'
            path.write_bytes(('\r\n'.join(lines) + '\r\n').encode())
            data = subprocess.check_output([sys.executable, '-I', '-B', str(SCRIPT_PATH), str(path),
                                            '--format', 'loader-json'], text=True)
            for private in ('Orchard', 'Private', '1234ABCD', '00007FF62100ABCD', tmp, '.sys', '.exe', '.dll'):
                self.assertNotIn(private, data)
            report = json.loads(data)
            self.assertEqual(report['driver_events'], [])
            self.assertEqual(report['loaddll_records'], len(lines))
            self.assertEqual(report['unmatched_loader_lines'], 0)
            events = report['loader_events']
            self.assertEqual([e['module'] for e in events], ['scm', 'driver-host', 'kernel', 'wdf-loader',
                                                           'sys', 'sys', 'wdf-loader', 'wdf01000', 'sys'])
            self.assertEqual([e['line'] for e in events if e['stage'] == 'module-unload'], [6, 7])
            self.assertEqual(events[0], dict(line=1, stage='module-load', time='1.003', pid='0020',
                                             tid='0030', module='scm', kind='builtin'))
            self.assertEqual(events[4]['kind'], 'native')
            self.assertNotIn('loader_events', triage_bundle.driver_only(path))

    def test_loader_errors_keep_only_categories_and_observed_codes(self) -> None:
        lines = [
            r'0010:err:module:import_dll Library WDFLDR.SYS (which is needed by L"C:\\Private\\Orchard.sys") not found',
            r'0010:err:module:import_dll Loading library Private Helper (x64).dll (which is needed by L"Wdf01000.sys") failed (error C000007B).',
            r'0010:err:module:loader_init Importing dlls for L"C:\\Orchard.exe" failed, status c0000135',
            r'0010:err:module:LdrInitializeThunk Initializing dlls for L"winedevice.exe" failed, status c0000142',
            r'0010:err:module:loader_init Initializing system dll for L"Private.exe" failed, status c0000005',
            r'0010:err:ntoskrnl:load_driver cannot open key L"\\Registry\\Private", err=2',
            r'0010:err:service:service_start_process failed to create process object for L"Private", error = 4294967295',
            r'0010:err:service:process_send_start_message service L"Orchard" failed to start',
            r'0010:trace:wdfldr:WdfVersionBind Service lookup failed, status 0xc0000034.',
            r'0010:trace:driverinit:init_driver Service L"Orchard": DriverEntry returned status 0xc0000034.',
        ]
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'one.log'
            path.write_text('\n'.join(lines))
            report = triage_bundle.driver_only(path, include_loader=True)
            self.assertEqual(report['driver_events'], triage_bundle.driver_only(path)['driver_events'])
            self.assertEqual(report['unmatched_loader_lines'], 0)
            self.assertEqual(report['loaddll_records'], 0)
            self.assertNotRegex(json.dumps(report), 'Private|Orchard|Registry|WDFLDR')
            events = report['loader_events']
            self.assertEqual([e['stage'] for e in events], ['import-missing', 'import-error', 'process-import',
                'process-init', 'system-init', 'driver-key', 'service-process', 'service-start'])
            self.assertEqual((events[0]['dependency'], events[0]['module']), ('wdf-loader', 'sys'))
            self.assertNotIn('status', events[0])  # Wine did not print one.
            self.assertEqual((events[1]['module'], events[1]['dependency']), ('wdf01000', 'dll'))
            self.assertEqual([e['status'] for e in events if 'status' in e],
                             ['0xc000007b', '0xc0000135', '0xc0000142', '0xc0000005'])
            self.assertEqual([e['win32'] for e in events if 'win32' in e], ['2', '4294967295'])
            self.assertNotIn('win32', events[-1])

    def test_loader_distinguishes_scm_bootstrap_from_driver_status(self) -> None:
        line = "1.678:0028:002c:err:wineboot:start_services_process Couldn't start services.exe: error 267"
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'run.log'
            path.write_text('\n'.join([line, line + ' private', line.replace('267', '4294967296'),
                                       line.replace('services.exe', 'Private.exe'),
                                       line.replace(':wineboot:', ':other:')]))
            report = triage_bundle.driver_only(path, include_loader=True)
            self.assertEqual(report['loader_events'], [dict(line=1, stage='scm-create', time='1.678',
                                                           pid='0028', tid='002c', win32='267')])
            self.assertEqual(report['unmatched_loader_lines'], 3)
            self.assertEqual(report['driver_events'], [])
            self.assertNotRegex(json.dumps(report), 'private|Private|services.exe')

    def test_loader_validates_pointer_width_and_initial_ntdll(self) -> None:
        load = '0010:trace:loaddll:build_module Loaded L"Private.sys" at 1234ABCD: native'
        initial = load.replace('build_module', 'build_ntdll_module').replace('Private.sys', 'ntdll.dll')
        lines = [load.replace('1234ABCD', 'ABC'), load.replace('1234ABCD', '123456789'),
                 initial, initial.replace('native', 'builtin').replace('ntdll.dll', 'Private.sys'),
                 initial.replace('native', 'builtin')]
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'run.log'
            path.write_text('\n'.join(lines))
            report = triage_bundle.driver_only(path, include_loader=True)
        self.assertEqual(report['unmatched_loader_lines'], 4)
        self.assertEqual(report['loaddll_records'], 1)
        self.assertEqual(report['loader_events'], [])

    def test_loader_rejects_malformed_and_does_not_displace_driver_timeline(self) -> None:
        load = '0010:trace:loaddll:build_module Loaded L"Private.sys" at 1234ABCD: native'
        trace = '0010:trace:wdfldr:WdfVersionBind Provider bind status 0.'
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'one.log'
            malformed = [load + ' private tail', load.replace('1234ABCD', 'private'),
                         load.replace('Private', 'x' * 1200),
                         '0010:err:module:loader_init Importing dlls for L"Private" failed, status c00000051',
                         '0010:err:ntoskrnl:load_driver cannot open key L"Private", err=4294967296']
            path.write_text('\n'.join([trace] + [load] * 2049 + malformed + [trace, 'banner ' + load,
                load.replace(':trace:', ':fixme:'), '0010:err:module:other unrelated',
                'FineWine: Wine was already running. Driver traces may be missing or in an earlier log.',
                '[FineWine: 12 bytes left out here; the file is 20 bytes]']))
            report = triage_bundle.driver_only(path, include_loader=True)
            self.assertEqual(report['unmatched_loader_lines'], len(malformed))
            self.assertTrue(report['clipping_note'] and report['existing_host_note'])
            self.assertEqual(report['loaddll_records'], 2049)
            self.assertEqual((report['loader_events_gap_after'], report['loader_events_omitted']), (1024, 1))
            self.assertEqual(report['loader_events'][-1]['line'], 2050)
            self.assertTrue(report['loader_events_truncated'])
            self.assertEqual(len(report['driver_events']), 2)
            self.assertFalse(report['driver_events_truncated'])
            self.assertNotIn('Private', json.dumps(report))
            for target in (Path(tmp), Path(tmp) / 'private.zip', Path(tmp) / 'private.ips'):
                if target != Path(tmp):
                    target.write_text(load)
                run = subprocess.run([sys.executable, '-I', '-B', str(SCRIPT_PATH), str(target),
                                      '--format', 'loader-json'], capture_output=True)
                self.assertEqual((run.returncode, run.stdout), (2, b''))
                self.assertNotIn(tmp.encode(), run.stderr)

    def test_benign_and_noisy_lines_produce_zero_false_positives(self) -> None:
        benign = "\n".join(
            [
                "0100:0104:fixme:d3d11:check Stub for stack overflow or out of memory",
                "0100:0104:trace:module:import_dll Optional dll not found",
                "Info: Stack overflow protection enabled",
                "Config: out of memory warning threshold = 256MB",
                "EasyAntiCheat initialized: 0 errors",
                "mhypbase: error_code=0",
                "airconv: verified (0 errors)",
                "winecoreaudio: initialized without error",
                "Help: use --strict to return exit code 1 on lint warnings",
                "FineWine: the program exited with status 0",
            ]
        )
        with tempfile.TemporaryDirectory() as tmp:
            log_file = Path(tmp) / "healthy.log"
            log_file.write_text(benign + "\n")
            report = triage_bundle.triage(log_file, REPO_ROOT)
            self.assertEqual(report["findings"], [])

    def test_driver_trace_keeps_order_without_guessing_associations(self) -> None:
        first = "finewine/2026-12-27 12.00.00 Orchard.log"
        second = "other.log"
        lines = [
            '  1.000:0010:0004:trace:driverinit:init_driver Service L"Orchard": calling DriverEntry.',
            '  1.001:0010:0004:trace:wdfldr:get_service_path Component L"OrchardKit", target 1.31.0, minimum minor 25, 458 functions.',
            '  1.002:0020:0004:trace:wdfldr:WdfVersionBind Service lookup failed, status 0xc0000034.',
            '  1.003:0010:0004:trace:wdfldr:get_service_path Selected service L"Grove" at version depth 2.',
            '  1.004:0010:0004:trace:driverinit:init_driver Service L"Grove": calling DriverEntry.',
            '  1.005:0010:0004:trace:wdfldr:WdfRegisterLibrary Library registration status 0xc0000184.',
            '  1.006:0010:0004:trace:wdfldr:WdfRegisterLibrary Library registration status 0.',
            '  1.007:0010:0004:trace:driverinit:init_driver Service L"Grove": DriverEntry returned status 0.',
            '  1.008:0010:0004:trace:wdfldr:WdfVersionBind Provider bind status 0.',
            '  1.009:0010:0004:trace:driverinit:init_driver Service L"Orchard": DriverEntry returned status 0xc0000022.',
            '[FineWine: the end of the file]',
            '0004:trace:wdfldr:WdfVersionUnbind Client unbind status 0x80000011.',
        ]
        with tempfile.TemporaryDirectory() as tmp:
            bundle = Path(tmp) / "logs.zip"
            with zipfile.ZipFile(bundle, "w") as zf:
                zf.writestr(first, "\r\n".join(lines))
                zf.writestr(second, '0004:trace:wdfldr:WdfVersionBind Provider bind status 0xc0000142.')
                zf.writestr("summary.txt", lines[2])
            report = triage_bundle.triage(bundle, REPO_ROOT)
        events = report["driver_events"]
        self.assertEqual([e["stage"] for e in events], ["call", "request", "lookup", "selection", "call", "registration",
                                                        "registration", "return", "bind", "return", "unbind", "bind"])
        self.assertEqual((events[1]["target"], events[1]["minimum_minor"], events[1]["functions"]), ("1.31.0", "25", "458"))
        self.assertEqual((events[2]["time"], events[2]["pid"], events[2]["tid"]), ("1.002", "0020", "0004"))
        self.assertEqual((events[3]["service"], events[3]["depth"]), ("Grove", "2"))
        self.assertEqual((events[8]["status"], events[9]["status"]), ("0x00000000", "0xc0000022"))
        self.assertEqual((events[-2]["line"], events[-1]["source"]), (12, second))
        for index in (2, 5, 8, 10, 11):
            self.assertNotIn("component", events[index])
            self.assertNotIn("service", events[index])
        self.assertFalse(report["driver_events_truncated"])
        self.assertEqual(len(report["findings"]), 5)
        self.assertEqual({(f["category"], f["severity"]) for f in report["findings"]}, {("driver", "warning")})
        self.assertEqual([s["category"] for s in report["next_steps"]], ["driver"])
        for output in [triage_bundle.format_text(report), triage_bundle.format_markdown(report)]:
            self.assertIn("component=OrchardKit", output)
            self.assertIn("DriverEntry (Orchard) returned 0xc0000022", output)
            self.assertNotIn("missing-dll", output)

    def test_named_failures_survive_summary_limit_without_reordering_events(self) -> None:
        log = '''0004:trace:wdfldr:WdfVersionBind Service lookup failed, status 0xc0000034.
0004:trace:wdfldr:WdfVersionBind Provider bind status 0xc0000142.
0004:trace:driverinit:init_driver Service L"Kit": image load failed, status 0xc0000142.
0004:trace:driverinit:init_driver Service L"Client": DriverEntry returned status 0xc0000142.'''
        events = []
        findings = triage_bundle.analyze_logs([("session.log", log)], limit=2, on_driver_event=events.append)
        self.assertEqual([f.summary for f in findings], ["Driver image load (Kit) returned 0xc0000142",
                                                        "DriverEntry (Client) returned 0xc0000142"])
        self.assertEqual([e["stage"] for e in events], ["lookup", "bind", "image", "return"])

    def test_stop_and_host_control_are_distinct_from_unload_cleanup(self) -> None:
        log = r'''0004:trace:driverinit:device_handler Service L"Grove": forwarded STOP.
0004:trace:driverinit:ZwUnloadDriver Service L"Grove": unload request rejected, status 0x80000011.
0004:trace:driverinit:unload_driver Service L"Grove": unload setup failed, status 0xc0000120.
0004:trace:driverinit:unload_driver Service L"Grove": calling DriverUnload (unload request).
0004:trace:driverinit:unload_driver Service L"Grove": DriverUnload returned.
0004:trace:driverinit:unload_driver Service L"Grove": unload cleanup status 0.
0004:trace:driverinit:service_handler Host received STOP.
0010:trace:driverinit:unload_driver Service L"Kit": calling DriverUnload (host shutdown).
0010:trace:driverinit:unload_driver Service L"Kit": DriverUnload returned.
0010:trace:driverinit:unload_driver Service L"Kit": unload cleanup status 0xc0000120.
0010:trace:driverinit:abandon_driver Service L"C:\Private\Provider": shutdown retained image, status 0x80000011.
0010:trace:driverinit:ServiceMain Host loop returned status 0xc00000b5.
0014:trace:driverinit:service_handler Host received SHUTDOWN.
0014:trace:driverinit:ServiceMain Host loop returned status 0.
0014:trace:driverinit:service_handler Host received RESTART.
0014:trace:driverinit:init_driver Service L"Wrong": unload cleanup status 0xc0000120.
0014:trace:driverinit:unload_driver Service L"Wrong": DriverUnload returned status 0xc0000120.'''
        events = []
        findings = triage_bundle.analyze_logs([('run.log', log)], on_driver_event=events.append)
        self.assertEqual([e['stage'] for e in events], [
            'stop', 'unload-rejected', 'unload-setup', 'unload-call', 'unload-return', 'unload-cleanup',
            'host-control', 'unload-call', 'unload-return', 'unload-cleanup', 'retained', 'host-loop',
            'host-control', 'host-loop',
        ])
        self.assertEqual([e['reason'] for e in events if 'reason' in e], ['unload request', 'host shutdown'])
        self.assertNotIn('status', events[4])  # DriverUnload returns void.
        self.assertNotIn('service', events[6])
        self.assertEqual(events[10]['service'], '[redacted]')
        self.assertEqual(len(findings), 5)
        self.assertTrue(all('Private' not in f.summary and f.category == 'driver' for f in findings))

    def test_scm_trace_mixes_with_driver_events_without_associating_pids(self) -> None:
        log = '''1.250:0020:0030:trace:driverinit:svcctl_ControlService Service L"Orchard": SCM STOP request (driver, host 012c).
1.251:012c:0030:trace:driverinit:device_handler Service L"Orchard": forwarded STOP.
1.252:0020:0030:trace:driverinit:svcctl_ControlService Service L"Orchard": SCM STOP result (reply), Win32 4294967295.
1.253:0010:0030:trace:driverinit:svcctl_SetServiceStatus Service L"Orchard": reported STOP_PENDING, host 012c, Win32 0, specific 4294967295.
1.254:012c:0030:trace:wdfldr:WdfVersionBind Provider bind status 0.
1.255:0010:0030:trace:driverinit:svcctl_SetServiceStatus Service L"Orchard": shared shutdown requested, host 012c.
1.256:0020:0030:trace:driverinit:shutdown_callback Shared host 012c: sending STOP.
1.257:012c:0030:trace:driverinit:unload_driver Service L"Orchard": unload cleanup status 0xc0000120.
1.258:0020:0030:trace:driverinit:process_monitor_thread_proc Service L"Orchard": host 012c exited, SCM set STOPPED, Win32 1067.
1.259:0020:0030:trace:driverinit:process_terminate Service L"Orchard": SCM termination set STOPPED, host 0000.'''
        events = []
        findings = triage_bundle.analyze_logs([('run.log', log)], on_driver_event=events.append)
        expected = [
            ('scm-stop-request', '0020', dict(service='Orchard', target='driver', host_pid='012c')),
            ('stop', '012c', dict(service='Orchard')),
            ('scm-stop-result', '0020', dict(service='Orchard', exchange='reply', win32='4294967295')),
            ('scm-status', '0010', dict(service='Orchard', state='STOP_PENDING', host_pid='012c',
                                       win32='0', specific='4294967295')),
            ('bind', '012c', dict(status='0x00000000')),
            ('scm-shutdown', '0010', dict(service='Orchard', host_pid='012c')),
            ('scm-host-stop', '0020', dict(host_pid='012c')),
            ('unload-cleanup', '012c', dict(service='Orchard', status='0xc0000120')),
            ('scm-host-exit', '0020', dict(service='Orchard', host_pid='012c', win32='1067')),
            ('scm-terminate', '0020', dict(service='Orchard', host_pid='0000')),
        ]
        self.assertEqual(events, [
            dict(source='run.log', line=i + 1, stage=stage, pid=pid, tid='0030', time=f'1.{250 + i}', **fields)
            for i, (stage, pid, fields) in enumerate(expected)
        ])
        self.assertEqual([(f.category, f.severity, f.summary) for f in findings], [
            ('driver', 'warning', 'Driver unload cleanup (Orchard) returned 0xc0000120'),
        ])

    def test_scm_trace_accepts_only_exact_records(self) -> None:
        request = 'svcctl_ControlService Service L"Orchard": SCM STOP request (host, host AbCd012C).'
        result = 'svcctl_ControlService Service L"Orchard": SCM STOP result ({exchange}), Win32 0.'
        status = 'svcctl_SetServiceStatus Service L"Orchard": reported {state}, host 0000, Win32 0, specific 0.'
        host_stop = 'shutdown_callback Shared host 12345: sending STOP.'
        host_exit = 'process_monitor_thread_proc Service L"Orchard": host 012c exited, SCM set STOPPED, Win32 1067.'
        prefix = '0030:trace:driverinit:'
        accepted = [request, result.format(exchange='not sent'), result.format(exchange='exchange failed'),
                    status.format(state='RUNNING'), status.format(state='STOPPED'), host_stop]
        rejected = [
            prefix + request + ' -> scm-stop-request',
            prefix + request + ' extra.',
            prefix + request[:-1],
            prefix + request.replace('STOP request', 'stop request'),
            prefix + request.replace('(host,', '(shared,'),
            prefix + request.replace('host, host', 'host,  host'),
            prefix + request.replace('svcctl_ControlService', 'svcctl_controlservice'),
            prefix + request.replace('Service L"', 'Service l"'),
            prefix + result.format(exchange='sent'),
            prefix + status.format(state='START_PENDING'),
            prefix + status.format(state='STOPPED').replace('Win32', 'win32'),
            prefix + host_stop.replace('Shared host', 'Shared Host'),
            prefix + host_stop.replace('STOP.', 'STOP!'),
            prefix + host_exit.replace('1067', '1068'),
            '0030:fixme:driverinit:' + request,
            '0030:trace:wdfldr:' + request,
            '0030:trace:other:' + request,
            'banner ' + prefix + request,
            '030:trace:driverinit:' + request,
        ]
        log = '\n'.join([prefix + body for body in accepted] + rejected)
        events = []
        self.assertEqual(triage_bundle.analyze_logs([('run.log', log)], on_driver_event=events.append), [])
        self.assertEqual([e['stage'] for e in events], [
            'scm-stop-request', 'scm-stop-result', 'scm-stop-result', 'scm-status', 'scm-status', 'scm-host-stop',
        ])
        self.assertEqual((events[0]['target'], events[0]['host_pid']), ('host', 'AbCd012C'))
        self.assertEqual([e['exchange'] for e in events[1:3]], ['not sent', 'exchange failed'])
        self.assertEqual([e['state'] for e in events[3:5]], ['RUNNING', 'STOPPED'])
        self.assertEqual(events[-1]['host_pid'], '12345')
        self.assertTrue(all(e['pid'] is None and e['time'] is None and e['tid'] == '0030' for e in events))

    def test_scm_trace_rejects_invalid_dwords_and_host_pids(self) -> None:
        result = '0030:trace:driverinit:svcctl_ControlService Service L"Orchard": SCM STOP result (reply), Win32 {}.'
        status = ('0030:trace:driverinit:svcctl_SetServiceStatus Service L"Orchard": '
                  'reported STOPPED, host {}, Win32 {}, specific {}.')
        log = [status.format('0000', '3221225506', '4294967295'), result.format('0')]
        for bad in ('4294967296', '99999999999', '-1', '+1', '0xc0000022', '1_000', '1.0', ' 1', '１', ''):
            log.extend((result.format(bad), status.format('012c', bad, '0'), status.format('012c', '0', bad)))
        for bad in ('', '12c', '123456789', '0x12c', '-12c', 'gggg', '１２３４'):
            log.append(status.format(bad, '0', '0'))
        events = []
        self.assertEqual(triage_bundle.analyze_logs([('run.log', '\n'.join(log))], on_driver_event=events.append), [])
        self.assertEqual([e['line'] for e in events], [1, 2])
        self.assertEqual((events[0]['host_pid'], events[0]['win32'], events[0]['specific']),
                         ('0000', '3221225506', '4294967295'))
        self.assertEqual(events[1]['win32'], '0')

    def test_scm_trace_redacts_names_in_all_report_formats(self) -> None:
        record = ('0020:0030:trace:driverinit:svcctl_SetServiceStatus Service L"{}": '
                  'reported STOPPED, host 0000, Win32 1067, specific 0.')
        private_names = [r'C:\Private\Orchard', 'Grove\x1b[31m', 'x' * 256]
        lines = [record.format(name) for name in ['Orchard.Kit-1', *private_names, 'y' * 301]]
        lines.append(record.format('Orchard') + ' extra private tail')
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'run.log'
            path.write_text('\n'.join(lines))
            report = triage_bundle.triage(path, REPO_ROOT)
        self.assertEqual([e['service'] for e in report['driver_events']], ['Orchard.Kit-1'] + ['[redacted]'] * 3)
        self.assertEqual(report['findings'], [])
        self.assertEqual(report['next_steps'], [])
        for render in (json.dumps, triage_bundle.format_text, triage_bundle.format_markdown):
            text = render(report)
            self.assertIn('Orchard.Kit-1', text)
            self.assertIn('[redacted]', text)
            for sensitive in ('Private', 'Grove', 'x' * 256, 'y' * 301, 'private tail'):
                self.assertNotIn(sensitive, text)
        for render in (triage_bundle.format_text, triage_bundle.format_markdown):
            self.assertIn('0020:0030 scm-status state=STOPPED host_pid=0000 win32=1067 specific=0', render(report))

    def test_scm_events_share_the_existing_timeline_limit(self) -> None:
        bind = '0030:trace:wdfldr:WdfVersionBind Provider bind status 0.\n'
        stop = '0020:0030:trace:driverinit:shutdown_callback Shared host 012c: sending STOP.\n'
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'run.log'
            path.write_text('normal launch output\n' * 20000 + (bind + stop) * 1025)
            report = triage_bundle.triage(path, REPO_ROOT)
        events = report['driver_events']
        self.assertEqual(len(events), 2048)
        self.assertTrue(report['driver_events_truncated'])
        self.assertEqual(report['driver_events_omitted'], 2)
        self.assertEqual(report['driver_events_gap_after'], 1024)
        self.assertEqual([(events[i]['line'], events[i]['stage']) for i in (0, 1023, 1024, -1)], [
            (20001, 'bind'), (21024, 'scm-host-stop'), (21027, 'bind'), (22050, 'scm-host-stop'),
        ])
        self.assertEqual(report['findings'], [])

    def test_driver_trace_accepts_exact_messages_only(self) -> None:
        log = r'''0004:trace:wdfldr:WdfVersionBind Provider bind status 0.
0004:trace:wdfldr:WdfVersionBind Provider bind status 0x40000001.
0004:trace:wdfldr:WdfVersionBind Provider bind status 0xc0000142. extra
0004:trace:wdfldr:WdfVersionUnbind Provider bind status 0xc0000142.
0004:trace:wdfldr:WdfVersionBind Invalid bind request, status 0xc0000034.
0004:trace:driverinit:init_driver Service L"Orchard": no entry point.
0004:trace:driverinit:init_driver Service L"Orchard": DriverEntry returned status 0.
0004:fixme:wdfldr:WdfVersionBind Provider bind status 0xc0000142.
0004:trace:other:WdfVersionBind Provider bind status 0xc0000142.
banner 0004:trace:wdfldr:WdfVersionBind Provider bind status 0xc0000142.
0004:trace:wdfldr:WdfVersionBind Provider bind status 0xc00000142.'''
        events = []
        self.assertEqual(triage_bundle.analyze_logs([("orchard.log", log)], on_driver_event=events.append), [])
        self.assertEqual([e["stage"] for e in events], ["bind", "bind", "no-entry", "return"])

    def test_driver_trace_bounds_and_redacts_without_hiding_later_failures(self) -> None:
        log = r'''0004:trace:wdfldr:get_service_path Component L"C:\Private\Orchard", target 1.25.0, minimum minor 25, 453 functions.
0004:trace:driverinit:init_driver Service L"C:\Private\Orchard": image load failed, status 0xc0000142.
'''
        log += "0004:trace:wdfldr:WdfVersionBind Provider bind status 0.\n" * triage_bundle.MAX_DRIVER_EVENTS
        log += '0004:trace:driverinit:init_driver Service L"Grove": entry setup failed, status 0xc0000017.\n' * 2
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "run.log"
            path.write_text(log)
            report = triage_bundle.triage(path, REPO_ROOT)
        self.assertTrue(report["driver_events_truncated"])
        self.assertEqual(len(report["driver_events"]), triage_bundle.MAX_DRIVER_EVENTS)
        self.assertNotIn("Private", json.dumps(report["driver_events"]) + json.dumps(report["findings"]))
        self.assertEqual(len(report["findings"]), 2)
        self.assertIn("Driver entry setup (Grove) returned 0xc0000017", triage_bundle.format_markdown(report))

    def test_trace_retains_both_ends_and_reports_the_exact_gap(self) -> None:
        limit = triage_bundle.MAX_DRIVER_EVENTS
        middle = limit // 2
        entry = '0004:trace:driverinit:init_driver Service L"Grove": calling DriverEntry.\n'
        bind = '0004:trace:wdfldr:WdfVersionBind Provider bind status 0.\n'
        failure = '0004:trace:driverinit:unload_driver Service L"Grove": unload cleanup status 0xc0000120.\n'
        end = '0010:trace:driverinit:ServiceMain Host loop returned status 0.\n'
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'run.log'
            for overflow in (0, 1, 20, limit + 1):
                with self.subTest(overflow=overflow):
                    path.write_text(entry + bind * (middle - 1) + failure + bind * (limit - middle - 2 + overflow) + end)
                    report = triage_bundle.triage(path, REPO_ROOT)
                    events = report['driver_events']
                    self.assertEqual(report['driver_events_truncated'], bool(overflow))
                    self.assertEqual(report['driver_events_omitted'], overflow)
                    self.assertEqual(report['driver_events_gap_after'], middle if overflow else None)
                    self.assertEqual([event['line'] for event in events],
                                     list(range(1, middle + 1)) + list(range(middle + overflow + 1, limit + overflow + 1)))
                    self.assertEqual((events[0]['stage'], events[-1]['stage']), ('call', 'host-loop'))
                    self.assertEqual(report['findings'][0]['summary'], 'Driver unload cleanup (Grove) returned 0xc0000120')
                    for render in (triage_bundle.format_text, triage_bundle.format_markdown):
                        text = render(report)
                        self.assertIn('host-loop', text)
                        self.assertIn(f'{limit + overflow - 30} observations omitted from preview', text)

    def test_late_driver_evidence_survives_generic_scan_limit(self) -> None:
        log = "normal launch output\r\n" * 20000 + (
            "fatal error: generic rules stay capped\r\n"
            "  5.002:0030:0020:trace:wdfldr:WdfVersionBind Invalid bind request, status 0xc000000d.\r\n"
            "  5.003:0030:0020:trace:wdfldr:WdfVersionBind Invalid bind request, status 0xc000000d. extra\r\n"
            '  5.004:0030:0020:trace:driverinit:init_driver Service L"Grove": DriverEntry returned status 0.\r\n'
        )
        events = []
        findings = triage_bundle.analyze_logs([("late.log", log)], on_driver_event=events.append)
        self.assertEqual([(e["stage"], e["line"]) for e in events], [("invalid", 20002), ("return", 20004)])
        self.assertEqual([f.summary for f in findings], ["WDF bind request returned 0xc000000d"])
        self.assertNotIn("component", events[0])

    def test_logcollector_excerpt_overhead_and_member_limit(self) -> None:
        from unittest.mock import patch

        trace = '0004:trace:wdfldr:WdfVersionBind Invalid bind request, status 0xc000000d.'
        with tempfile.TemporaryDirectory() as tmp, patch.object(triage_bundle, "MAX_BUNDLE_MEMBER", len(trace)):
            folder = Path(tmp) / "collected"
            folder.mkdir()
            bundle = Path(tmp) / "logs.zip"
            with zipfile.ZipFile(bundle, "w") as zf:
                for name, text in [("clipped.log", trace), ("larger.log", trace + "\n")]:
                    (folder / name).write_text(text)
                    zf.writestr(name, text)
            for source in (folder, bundle):
                events = triage_bundle.triage(source, REPO_ROOT)["driver_events"]
                self.assertEqual([(e["source"], e["stage"]) for e in events], [("clipped.log", "invalid")])

    def test_unclassified_captures_unknown_wine_errors_and_fatal_ntstatus(self) -> None:
        log = "\n".join(
            [
                "0100:0104:err:win32u:new_display_bug unexpected mode switch",
                "0100:0104:err:win32u:second_line_same_module_deduped",
                "Fatal error: aborting with status 0xc0000409",
            ]
        )
        with tempfile.TemporaryDirectory() as tmp:
            log_file = Path(tmp) / "unknown.log"
            log_file.write_text(log + "\n")
            report = triage_bundle.triage(log_file, REPO_ROOT)
            unclassified = [f for f in report["findings"] if f["category"] == "unclassified"]
            self.assertEqual(len(unclassified), 2)
            self.assertEqual(unclassified[0]["severity"], "error")
            self.assertEqual(unclassified[1]["severity"], "warning")


if __name__ == "__main__":
    unittest.main()

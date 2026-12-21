#!/usr/bin/env python3
"""Unit tests for scripts/triage-bundle.py."""

import importlib.util
import json
import tempfile
import unittest
import zipfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT_PATH = REPO_ROOT / "scripts" / "triage-bundle.py"

spec = importlib.util.spec_from_file_location("triage_bundle", SCRIPT_PATH)
triage_bundle = importlib.util.module_from_spec(spec)
assert spec.loader is not None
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

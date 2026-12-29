#!/usr/bin/env python3
"""
FineWine Log Bundle Triage CLI

Analyzes a FineWine LogCollector .zip bundle, extracted log folder, or single log/.ips file
to help contributors and maintainers diagnose user issues without owning the game.

Features:
- Extracts environment, display topology, runtime patch level, settings, and PrefixHealth.
- Cross-checks the user's runtime patch level against patches/runtime/ in this repository.
- Classifies error and warning signatures across Wine logs, program logs, macOS .ips crash
  reports, unified logs, and hang snapshots.
- Suggests relevant synthetic reproducer tests in tests/runtime/ or scripts/ so fixes can
  be verified locally without the game binary.

Zero external dependencies (Python 3 standard library only).
"""

from __future__ import annotations

import argparse
import json
import re
import sys
import zipfile
from collections import deque
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Callable, Iterable, List, Optional, Tuple


@dataclass(frozen=True)
class Finding:
    severity: str  # "error" | "warning"
    category: str
    source: str
    summary: str
    sample_line: str
    program_name: Optional[str] = None
    timestamp: Optional[str] = None


LAUNCH_LOG_META_RE = re.compile(r"^(\d{4}-\d{2}-\d{2}) (\d{2})\.(\d{2})\.(\d{2}) (.+)\.log$", re.IGNORECASE)


def parse_launch_metadata(path: str) -> Tuple[Optional[str], Optional[str]]:
    name = Path(path).name
    m = LAUNCH_LOG_META_RE.match(name)
    if not m:
        return None, None
    stamp = f"{m.group(1)} {m.group(2)}:{m.group(3)}:{m.group(4)}"
    prog = m.group(5).strip() or None
    return prog, stamp


BENIGN_MARKERS = (
    ":trace:",
    ":fixme:",
    "0 errors",
    "errors: 0",
    "error: 0",
    "error=0",
    "error_code=0",
    "error_count=0",
    "no error",
    "no errors",
    "without error",
    "protection enabled",
    "handler registered",
    "warning threshold",
    "fallback pool",
)


def is_benign_line(lower: str) -> bool:
    return any(marker in lower for marker in BENIGN_MARKERS)


# Match only complete records and keep each observation independent: loads can
# nest on a thread, and LogCollector may clip the file or group excerpts by process.
WINE_RECORD_PREFIX = (
    r"(?:(?P<time>[0-9]{1,10}\.[0-9]{3}):)?(?:(?P<pid>[a-fA-F0-9]{4,8}):)?"
    r"(?P<tid>[a-fA-F0-9]{4,8}):"
)
DRIVER_HEADER = re.compile(WINE_RECORD_PREFIX + r"trace:(?P<body>(?:wdfldr|driverinit):.*)")
DRIVER_NAME = r'L"(?P<name>[^"\r\n]{1,300})"'
DRIVER_STATUS = r"(?P<status>0|0[xX][a-fA-F0-9]{1,8})\."
SCM_HOST_PID = r"(?P<host_pid>[a-fA-F0-9]{4,8})"
SCM_DWORD = r"[0-9]{1,10}"
DRIVER_RECORDS = {
    "request": re.compile(
        r"wdfldr:get_service_path Component " + DRIVER_NAME
        + r", target (?P<target>[0-9]{1,10}\.[0-9]{1,10}\.[0-9]{1,10}), "
          r"minimum minor (?P<minimum_minor>[0-9]{1,10}), (?P<functions>[0-9]{1,10}) functions\."
    ),
    "selection": re.compile(r"wdfldr:get_service_path Selected service " + DRIVER_NAME
                            + r" at version depth (?P<depth>[0-3])\."),
    "invalid": re.compile(r"wdfldr:WdfVersionBind Invalid bind request, status (?P<status>0[xX][cC]000000[dD])\."),
    "lookup": re.compile(r"wdfldr:WdfVersionBind Service lookup failed, status " + DRIVER_STATUS),
    "registration": re.compile(r"wdfldr:WdfRegisterLibrary Library registration status " + DRIVER_STATUS),
    "bind": re.compile(r"wdfldr:WdfVersionBind Provider bind status " + DRIVER_STATUS),
    "unbind": re.compile(r"wdfldr:WdfVersionUnbind Client unbind status " + DRIVER_STATUS),
}
for stage, message in (
    ("image", "image load failed, status " + DRIVER_STATUS),
    ("setup", "entry setup failed, status " + DRIVER_STATUS),
    ("no-entry", r"no entry point\."),
    ("call", r"calling DriverEntry\."),
    ("return", "DriverEntry returned status " + DRIVER_STATUS),
):
    DRIVER_RECORDS[stage] = re.compile("driverinit:init_driver Service " + DRIVER_NAME + ": " + message)

for stage, function, message in (
    ("stop", "device_handler", r"forwarded STOP\."),
    ("unload-rejected", "ZwUnloadDriver", "unload request rejected, status " + DRIVER_STATUS),
    ("unload-setup", "unload_driver", "unload setup failed, status " + DRIVER_STATUS),
    ("unload-call", "unload_driver", r"calling DriverUnload \((?P<reason>host shutdown|unload request)\)\."),
    ("unload-return", "unload_driver", r"DriverUnload returned\."),
    ("unload-cleanup", "unload_driver", "unload cleanup status " + DRIVER_STATUS),
    ("retained", "abandon_driver", "shutdown retained image, status " + DRIVER_STATUS),
    ("scm-stop-request", "svcctl_ControlService", rf"SCM STOP request \((?P<target>driver|host), host {SCM_HOST_PID}\)\."),
    ("scm-stop-result", "svcctl_ControlService",
     rf"SCM STOP result \((?P<exchange>not sent|exchange failed|reply)\), Win32 (?P<win32>{SCM_DWORD})\."),
    ("scm-status", "svcctl_SetServiceStatus",
     rf"reported (?P<state>RUNNING|STOP_PENDING|STOPPED), host {SCM_HOST_PID}, "
     rf"Win32 (?P<win32>{SCM_DWORD}), specific (?P<specific>{SCM_DWORD})\."),
    ("scm-shutdown", "svcctl_SetServiceStatus", rf"shared shutdown requested, host {SCM_HOST_PID}\."),
    ("scm-host-exit", "process_monitor_thread_proc",
     rf"host {SCM_HOST_PID} exited, SCM set STOPPED, Win32 (?P<win32>1067)\."),
    ("scm-terminate", "process_terminate", rf"SCM termination set STOPPED, host {SCM_HOST_PID}\."),
):
    DRIVER_RECORDS[stage] = re.compile(f"driverinit:{function} Service " + DRIVER_NAME + ": " + message)
DRIVER_RECORDS["host-control"] = re.compile(r"driverinit:service_handler Host received (?P<control>STOP|SHUTDOWN)\.")
DRIVER_RECORDS["host-loop"] = re.compile(r"driverinit:ServiceMain Host loop returned status " + DRIVER_STATUS)
DRIVER_RECORDS["scm-host-stop"] = re.compile(rf"driverinit:shutdown_callback Shared host {SCM_HOST_PID}: sending STOP\.")

DRIVER_LABELS = {
    "unload-rejected": "Driver unload request", "unload-setup": "Driver unload setup",
    "unload-cleanup": "Driver unload cleanup", "retained": "Driver image retained at shutdown",
    "host-loop": "Driver host loop",
    "invalid": "WDF bind request",
    "lookup": "WDF service lookup", "registration": "WDF library registration",
    "bind": "WDF provider bind", "unbind": "WDF explicit client unbind",
    "image": "Driver image load", "setup": "Driver entry setup", "return": "DriverEntry",
}
# Reserve space for both startup and shutdown, even for a long session.
MAX_DRIVER_EVENTS = 2048


def driver_event(line: str) -> Optional[dict]:
    if len(line) > 512:
        return None
    header = DRIVER_HEADER.fullmatch(line)
    if not header:
        return None
    for stage, pattern in DRIVER_RECORDS.items():
        match = pattern.fullmatch(header['body'])
        if not match:
            continue
        fields = match.groupdict()
        # SCM codes are decimal DWORDs, not NTSTATUS; keep the captured strings.
        if any(int(fields[key]) > 0xffffffff for key in ('win32', 'specific') if key in fields):
            return None
        if 'name' in fields:
            name = fields.pop('name')
            # Do not copy paths, escapes or arbitrary message text to a report.
            fields['component' if stage == 'request' else 'service'] = (
                name if re.fullmatch(r'[A-Za-z0-9_.-]{1,255}', name) else '[redacted]'
            )
        if 'status' in fields:
            fields['status'] = f"0x{int(fields['status'], 16):08x}"
        return dict(stage=stage, tid=header['tid'], pid=header['pid'], time=header['time'], **fields)
    return None


RULES: List[Tuple[str, str, str, re.Pattern[str]]] = [
    (
        "error",
        "fex-memory",
        "FEX/ARM64EC executable range fault or non-SEC_IMAGE section remap",
        re.compile(
            r"exception_execute_fault|status_section_not_image|rtlvirtualunwind2.*stack overflow",
            re.IGNORECASE,
        ),
    ),
    (
        "error",
        "crash",
        "Wine/Windows unhandled exception or access violation",
        re.compile(
            r"unhandled exception|exception_access_violation|exception_illegal_instruction|status_access_violation|0xc00000fd|(?:err:|exception|ntdll|wine).*stack overflow|stack overflow.*(?:\d+\s*bytes|addr)",
            re.IGNORECASE,
        ),
    ),
    (
        "error",
        "missing-dll",
        "Missing Windows DLL or module load failure",
        re.compile(
            r"err:module:import_dll.*not found|status_dll_not_found|0xc0000135|err:module:ldrinitializethunk.*failed",
            re.IGNORECASE,
        ),
    ),
    (
        "error",
        "graphics-shader",
        "Metal / DXMT / Vulkan shader or pipeline compilation failure",
        re.compile(
            r"mtllibraryerrordomain|shader compilation failed|airconv.*(assertion|assert|failed|err:|error:)|vk_error_device_lost|gpu hang|com\.apple\.agx.*(fault|hang)",
            re.IGNORECASE,
        ),
    ),
    (
        "error",
        "memory-pressure",
        "Out-of-memory or critical macOS memory pressure",
        re.compile(
            r"e_outofmemory|vk_error_out_of_device_memory|0xc0000017|memory pressure:\s*critical|(?:err:|fatal|failed|cannot allocate|allocation).*\bout of memory\b|\bout of memory\b.*(?:failed|fatal)",
            re.IGNORECASE,
        ),
    ),
    (
        "warning",
        "memory-pressure",
        "macOS memory pressure warning",
        re.compile(r"memory pressure:\s*warn", re.IGNORECASE),
    ),
    (
        "warning",
        "anti-cheat",
        "Anti-cheat module or initialization error detected",
        re.compile(
            r"(mhypbase|easyanticheat|battleye|ace-base|gameguard).*(err:|error:|failed|crash|unhandled|access violation)",
            re.IGNORECASE,
        ),
    ),
    (
        "warning",
        "audio",
        "Audio backend / CoreAudio initialization error",
        re.compile(
            r"(winecoreaudio|coreaudio|wasapi).*(err:|error:|failed)",
            re.IGNORECASE,
        ),
    ),
    (
        "warning",
        "exit-code",
        "Program exited with a non-zero status code",
        re.compile(
            r"(?:finewine: the program exited with status|exited with status|terminated with exit code)\s+(-?[1-9]\d*)\b",
            re.IGNORECASE,
        ),
    ),
]

REPRODUCER_HINTS = {
    "fex-memory": (
        "Check ARM64EC/FEX signal & virtual memory handling (dlls/ntdll/signal_arm64ec.c, "
        "patches/runtime/0151+); reproduce with tests/arm64ec-unwind.c or a minimal NtMapViewOfSection test."
    ),
    "crash": (
        "Inspect crash-reports/*.ips and the last lines of the failing Wine process; "
        "enable +seh,+loaddll debug channels if stack frames are missing."
    ),
    "missing-dll": (
        "Check PrefixHealth (system32 VC++ DLLs vs Wine builtins) and runtime patch 0155; "
        "verify DLL overrides in prefix-settings.json."
    ),
    "graphics-shader": (
        "Check backend (DXMT vs KosmicKrisp vs MoltenVK), failed .metal shaders in debug folders, "
        "and run scripts/diagnose-vulkan.sh or tests/kosmickrisp/ / tests/runtime/."
    ),
    "memory-pressure": (
        "Check unified RAM size, Retina scaling (High-resolution mode vs MetalFX), and DXMT/KosmicKrisp "
        "VRAM budget; reproduce budget/pressure with tests/runtime/d3d11-vram-budget.c."
    ),
    "audio": (
        "Reproduce audio endpoint/period behavior with tests/runtime/audio-endpoints.c and "
        "tests/runtime/audio-period.c."
    ),
    "anti-cheat": (
        "Check ARM64EC thunking/unwinding and read-only freeze capture (avoid intrusive debuggers "
        "while anti-cheat is active)."
    ),
    "exit-code": (
        "Correlate exit code with the last process lines in finewine/*.log and Prefix health findings."
    ),
    "driver": (
        "Compare the WDF request, lookup and provider results with the service's DriverEntry return. "
        "A bind alone does not establish startup. See tests/runtime/driver-checks.sh --trace-wdf."
    ),
    "unclassified": (
        "New or uncatalogued error signature: inspect the full surrounding lines in the referenced log "
        "and enable targeted WINEDEBUG channels (e.g. +seh,+loaddll or the failing Wine module) to isolate root cause."
    ),
}

UNCLASSIFIED_FATAL_RE = re.compile(
    r"assertion failed|fatal error:|abort trap|bus error|segmentation fault|0xc000[0-9a-f]{4}",
    re.IGNORECASE,
)
WINE_ERR_MODULE_RE = re.compile(r":err:([a-z0-9_]+):", re.IGNORECASE)


# LogCollector can add a 64 KiB driver excerpt plus omission markers
# outside its 32 MiB text budget. Still bound each uncompressed member.
MAX_BUNDLE_MEMBER = (32 << 20) + (64 << 10) + 1024


def load_files(target: Path) -> List[Tuple[str, str]]:
    """Loads (relative_path, utf8_text) from a .zip bundle, directory, or single file."""
    entries: List[Tuple[str, str]] = []
    if target.is_file() and target.suffix.lower() == ".zip":
        with zipfile.ZipFile(target, "r") as zf:
            for info in zf.infolist():
                if info.is_dir():
                    continue
                if info.filename.lower().endswith(".metal"):
                    continue
                if info.file_size > MAX_BUNDLE_MEMBER:
                    continue
                try:
                    raw = zf.read(info)
                    entries.append((info.filename, raw.decode("utf-8", errors="replace")))
                except Exception:
                    continue
        return entries

    if target.is_dir():
        for path in sorted(target.rglob("*")):
            if not path.is_file() or path.suffix.lower() == ".metal":
                continue
            if path.stat().st_size > MAX_BUNDLE_MEMBER:
                continue
            rel = path.relative_to(target).as_posix()
            try:
                entries.append((rel, path.read_text(encoding="utf-8", errors="replace")))
            except Exception:
                continue
        return entries

    if target.is_file():
        entries.append((target.name, target.read_text(encoding="utf-8", errors="replace")))
        return entries

    raise FileNotFoundError(f"Input path does not exist: {target}")


def parse_summary(text: str) -> dict:
    info: dict = {
        "finewine": None,
        "macos": None,
        "mac": None,
        "runtime": None,
        "runtime_source": None,
        "runtime_patch_level": None,
        "graphics": None,
        "settings": None,
        "displays": [],
        "programs": [],
        "prefix_health": [],
    }
    section = None
    for raw in text.splitlines():
        line = raw.rstrip()
        if not line:
            section = None
            continue
        if line.startswith("FineWine:"):
            info["finewine"] = line.split(":", 1)[1].strip()
        elif line.startswith("macOS:"):
            info["macos"] = line.split(":", 1)[1].strip()
        elif line.startswith("Mac:"):
            info["mac"] = line.split(":", 1)[1].strip()
        elif line.startswith("Runtime:"):
            info["runtime"] = line.split(":", 1)[1].strip()
        elif line.strip().startswith("from:"):
            info["runtime_source"] = line.split(":", 1)[1].strip()
            m = re.search(r"runtime patches to (\d{4})", line)
            if m:
                info["runtime_patch_level"] = int(m.group(1))
        elif line.startswith("Graphics:"):
            info["graphics"] = line.split(":", 1)[1].strip()
        elif line.startswith("Settings:"):
            info["settings"] = line.split(":", 1)[1].strip()
        elif line == "Displays:":
            section = "displays"
        elif line == "Programs:":
            section = "programs"
        elif line == "Prefix health:":
            section = "prefix_health"
        elif line in ("Detected errors & warnings:", "Files:"):
            section = None
        elif section and line.startswith("  "):
            val = line.strip()
            if val not in ("none", "nothing found"):
                info[section].append(val)
    return info


def parse_ips_report(path: str, text: str) -> Optional[Finding]:
    parts = text.split("\n", 1)
    if len(parts) < 2:
        return None
    try:
        payload = json.loads(parts[1])
    except json.JSONDecodeError:
        return None
    if not isinstance(payload, dict):
        return None
    proc = payload.get("procName") or "unknown"
    exc = payload.get("exception") if isinstance(payload.get("exception"), dict) else {}
    term = payload.get("termination") if isinstance(payload.get("termination"), dict) else {}
    details = [
        exc.get("type"),
        exc.get("signal"),
        exc.get("subtype"),
        term.get("indicator"),
    ]
    details = [d for d in details if isinstance(d, str) and d]
    if not details:
        return None
    return Finding(
        severity="error",
        category="crash",
        source=path,
        summary=f"macOS crash report (.ips) for {proc}",
        sample_line=f"{proc}: {' / '.join(details)}",
    )


def extract_hang_hints(entries: Iterable[Tuple[str, str]]) -> List[str]:
    hints: List[str] = []
    for path, text in entries:
        if "hang-snapshots/" not in path and not path.endswith("-hang.txt"):
            continue
        lines = [ln.strip() for ln in text.splitlines() if ln.strip()]
        interesting = [
            ln
            for ln in lines[:40]
            if any(k in ln.lower() for k in ("program:", "busy", "blocked", "deadlock", "thread ", "wait"))
        ]
        if interesting:
            hints.append(f"{path}: " + " | ".join(interesting[:3]))
    return hints


def analyze_logs(entries: Iterable[Tuple[str, str]], limit: int = 25, *,
                 on_driver_event: Optional[Callable[[dict], None]] = None) -> List[Finding]:
    findings: List[Finding] = []
    seen = set()
    unclassified_count = 0
    max_unclassified = 5

    def record(f: Finding, dedup_key: Optional[Tuple[str, ...]] = None) -> bool:
        key = dedup_key or (f.category, f.summary, f.source)
        if key not in seen:
            seen.add(key)
            findings.append(f)
            return True
        return False

    for path, text in entries:
        base = Path(path).name.lower()
        if base in ("summary.txt", "prefix-settings.json"):
            continue
        if path.lower().endswith(".ips"):
            ips = parse_ips_report(path, text)
            if ips:
                record(ips)
            continue

        program_name, timestamp = parse_launch_metadata(path)

        for idx, raw in enumerate(text.splitlines()):
            # A clipped launch can have over 20,000 lines in its head alone.
            # Keep the expensive generic rule scan bounded, not the narrow trace.
            if ':trace:wdfldr:' in raw or ':trace:driverinit:' in raw:
                event = driver_event(raw.strip())
                if event:
                    if on_driver_event is not None:
                        on_driver_event(dict(source=path, line=idx + 1, **event))
                    status = event.get('status')
                    if status and int(status, 16) >= 0x80000000:
                        label = DRIVER_LABELS[event['stage']]
                        if 'service' in event:
                            label += f" ({event['service']})"
                        ids = ':'.join(x for x in (event['pid'], event['tid']) if x)
                        record(Finding('warning', 'driver', path, f'{label} returned {status}',
                                       f'line {idx + 1}, {ids}: {status}', program_name, timestamp))
                continue
            if idx >= 20000:
                continue
            line = raw.strip()
            if not line or is_benign_line(line.lower()):
                continue
            matched_specific = False
            for severity, category, summary, pattern in RULES:
                if pattern.search(line):
                    clipped = line if len(line) <= 220 else line[:217] + "..."
                    record(Finding(severity, category, path, summary, clipped, program_name, timestamp))
                    matched_specific = True
                    break
            if not matched_specific and unclassified_count < max_unclassified:
                if UNCLASSIFIED_FATAL_RE.search(line):
                    clipped = line if len(line) <= 220 else line[:217] + "..."
                    if record(
                        Finding(
                            "error",
                            "unclassified",
                            path,
                            "Unclassified fatal error or NTSTATUS fault",
                            clipped,
                            program_name,
                            timestamp,
                        ),
                        dedup_key=("unclassified-fatal", path, clipped[:60]),
                    ):
                        unclassified_count += 1
                else:
                    m = WINE_ERR_MODULE_RE.search(line)
                    if m:
                        mod = m.group(1).lower()
                        clipped = line if len(line) <= 220 else line[:217] + "..."
                        if record(
                            Finding(
                                "warning",
                                "unclassified",
                                path,
                                f"Unclassified Wine error in module '{mod}'",
                                clipped,
                                program_name,
                                timestamp,
                            ),
                            dedup_key=("unclassified-wine-err", mod, path),
                        ):
                            unclassified_count += 1

    # Keep errors first, and newest timestamps first within each severity
    findings.sort(
        key=lambda f: (
            0 if f.severity == "error" else 1,
            "" if not f.timestamp else "".join(chr(255 - ord(c)) for c in f.timestamp),
            f.category,
            f.source,
            # Keep named service failures ahead of repeated WDF retries in the same log.
            f.category == "driver" and f.summary.startswith("WDF "),
        )
    )
    return findings[:limit]


def check_missing_patches(patch_level: Optional[int], repo_root: Path) -> List[str]:
    if patch_level is None:
        return []
    runtime_dir = repo_root / "patches" / "runtime"
    if not runtime_dir.is_dir():
        return []
    newer = []
    for p in sorted(runtime_dir.glob("*.patch")):
        m = re.match(r"^(\d{4})-(.+)\.patch$", p.name)
        if m and int(m.group(1)) > patch_level:
            newer.append(p.name)
    return newer


class DriverTimeline:
    def __init__(self) -> None:
        self.first: List[dict] = []
        self.last: deque[dict] = deque(maxlen=MAX_DRIVER_EVENTS - MAX_DRIVER_EVENTS // 2)
        self.count = 0

    def observe(self, event: dict) -> None:
        self.count += 1
        if len(self.first) < MAX_DRIVER_EVENTS // 2:
            self.first.append(event)
        else:
            self.last.append(event)

    def report(self, key: str = 'driver_events') -> dict:
        omitted = self.count - len(self.first) - len(self.last)
        return {
            key: [*self.first, *self.last],
            key + '_truncated': omitted > 0,
            key + '_omitted': omitted,
            key + '_gap_after': len(self.first) if omitted else None,
        }


# Default debug logging includes loaddll but not the dedicated driver channels.
# These are image observations, never evidence of DriverEntry or service status.
LOADER_PATH = r'L"(?P<module>[^"\x00-\x1f]+)"'
LOADER_ADDRESS = r'[0-9A-Fa-f]{8}(?:[0-9A-Fa-f]{8})?'  # Wine %p prints two digits per byte.
LOADER_IMPORT = r'(?P<dependency>[^"\x00-\x1f]+) \(which is needed by ' + LOADER_PATH + r'\)'
LOADER_STATUS = r'(?P<status>[0-9A-Fa-f]{1,8})'
LOADER_INIT = (
    ('process-import', re.compile('Importing dlls for ' + LOADER_PATH + ' failed, status ' + LOADER_STATUS)),
    ('process-init', re.compile('Initializing dlls for ' + LOADER_PATH + ' failed, status ' + LOADER_STATUS)),
    ('system-init', re.compile('Initializing system dll for ' + LOADER_PATH + ' failed, status ' + LOADER_STATUS)),
)
LOADER_RECORDS = {
    'trace:loaddll:build_module': (('module-load', re.compile(
        'Loaded ' + LOADER_PATH + ' at ' + LOADER_ADDRESS + r': (?P<kind>builtin|native)')),),
    'trace:loaddll:build_ntdll_module': (('module-load', re.compile(
        r'Loaded L"(?P<module>(?:[^"\x00-\x1f]*[\\/])?(?i:ntdll\.dll))" at ' + LOADER_ADDRESS + r': (?P<kind>builtin)')),),
    'trace:loaddll:free_modref': (('module-unload', re.compile(
        'Unloaded module ' + LOADER_PATH + r' : (?P<kind>builtin|native)')),),
    'err:module:import_dll': (
        ('import-missing', re.compile('Library ' + LOADER_IMPORT + ' not found')),
        ('import-error', re.compile('Loading library ' + LOADER_IMPORT + r' failed \(error ' + LOADER_STATUS + r'\)\.')),
    ),
    'err:module:loader_init': LOADER_INIT,
    'err:module:LdrInitializeThunk': LOADER_INIT,
    'err:wineboot:start_services_process': (('scm-create', re.compile(
        rf"Couldn't start services\.exe: error (?P<win32>{SCM_DWORD})")),),
    'err:ntoskrnl:load_driver': (('driver-key', re.compile(
        rf'cannot open key L"[^"\r\n]+", err=(?P<win32>{SCM_DWORD})')),),
    'err:service:service_start_process': (('service-process', re.compile(
        rf'failed to create process object for L"[^"\r\n]+", error = (?P<win32>{SCM_DWORD})')),),
    'err:service:process_send_start_message': (('service-start', re.compile(
        r'service L"[^"\r\n]+" failed to start')),),
}
LOADER_HEADER = re.compile(WINE_RECORD_PREFIX + r'(?P<record>' + '|'.join(map(re.escape, LOADER_RECORDS)) + r') ')
LOADER_MODULES = {'services.exe': 'scm', 'winedevice.exe': 'driver-host', 'ntoskrnl.exe': 'kernel',
                  'wdfldr.sys': 'wdf-loader', 'wdf01000.sys': 'wdf01000'}


def module_category(path: str) -> str:
    # Classify the final name only. Do not export the path, module name or image address.
    name = path.replace('\\', '/').rsplit('/', 1)[-1].lower()
    if name in LOADER_MODULES:
        return LOADER_MODULES[name]
    suffix = name.rpartition('.')[2]
    return suffix if '.' in name and suffix in ('exe', 'dll', 'sys') else 'other'


class LoaderTimeline(DriverTimeline):
    def __init__(self) -> None:
        super().__init__()
        self.loads = self.unmatched = 0

    def parse(self, line: int, text: str) -> None:
        header = LOADER_HEADER.match(text)
        if not header:
            return
        if len(text) <= 1024:
            for stage, pattern in LOADER_RECORDS[header['record']]:
                match = pattern.fullmatch(text, header.end())
                if not match:
                    continue
                fields = match.groupdict()
                if 'win32' in fields and int(fields['win32']) > 0xffffffff:
                    break
                if 'status' in fields:
                    fields['status'] = f"0x{int(fields['status'], 16):08x}"
                for key in ('module', 'dependency'):
                    if key in fields:
                        fields[key] = module_category(fields[key])
                if 'kind' in fields:
                    self.loads += 1
                    if fields['module'] in ('dll', 'exe', 'other'):
                        return  # Count general loaddll coverage without exporting the app's module list.
                self.observe(dict(line=line, stage=stage, time=header['time'], pid=header['pid'],
                                  tid=header['tid'], **fields))
                return
        self.unmatched += 1


def driver_only(target: Path, *, include_loader: bool = False) -> dict:
    """One launch log, no file names, environment, free-form samples or raw service keys."""
    timeline = DriverTimeline()
    loader = LoaderTimeline() if include_loader else None
    clipped = existing_host = False
    unmatched = 0
    with target.open(encoding='utf-8', errors='replace') as stream:
        for line, raw in enumerate(stream, 1):
            text = raw.strip()
            if text.startswith('[FineWine: the file is ') or (text.startswith('[FineWine: ') and ' bytes left out here;' in text):
                clipped = True
            if text == 'FineWine: Wine was already running. Driver traces may be missing or in an earlier log.':
                existing_host = True
            if loader is not None:
                loader.parse(line, text)
            if ':trace:driverinit:' not in raw and ':trace:wdfldr:' not in raw:
                continue
            event = driver_event(text)
            if event:
                timeline.observe(dict(line=line, **event))
            else:
                unmatched += 1

    report = timeline.report()
    # Alias only retained events so the name map is bounded too. Don't merge
    # different spellings, or give already redacted names a false identity.
    names: dict[Tuple[str, str], str] = {}
    for event in report['driver_events']:
        for key in ('service', 'component'):
            if key in event and event[key] != '[redacted]':
                event[key] = names.setdefault((key, event[key]), f'{key}-{len(names) + 1}')
    if loader is not None:
        report.update(loader.report('loader_events'), loaddll_records=loader.loads,
                      unmatched_loader_lines=loader.unmatched)
    return dict(report, existing_host_note=existing_host, clipping_note=clipped, unmatched_trace_lines=unmatched)


def triage(target: Path, repo_root: Path) -> dict:
    entries = load_files(target)
    summary_text = next(
        (text for path, text in entries if Path(path).name.lower() == "summary.txt"),
        None,
    )
    env = parse_summary(summary_text) if summary_text else {}
    timeline = DriverTimeline()
    findings = analyze_logs(entries, on_driver_event=timeline.observe)
    hang_hints = extract_hang_hints(entries)
    missing_patches = check_missing_patches(env.get("runtime_patch_level"), repo_root)

    categories_present = []
    for f in findings:
        if f.category not in categories_present:
            categories_present.append(f.category)

    next_steps = [
        {"category": cat, "suggestion": REPRODUCER_HINTS[cat]}
        for cat in categories_present
        if cat in REPRODUCER_HINTS
    ]

    last_run_logs = {
        "launch": sorted(
            [p for p, _ in entries if p.startswith("finewine/") and p.endswith(".log")],
            reverse=True,
        )[:2],
        "game": [p for p, _ in entries if p.startswith("programs/")][:4],
    }

    return {
        "input": str(target),
        "files_scanned": len(entries),
        "environment": env,
        "last_run_logs": last_run_logs,
        "missing_runtime_patches": missing_patches,
        "findings": [asdict(f) for f in findings],
        **timeline.report(),
        "hang_hints": hang_hints,
        "next_steps": next_steps,
    }


def format_driver_events(report: dict, markdown: bool = False) -> List[str]:
    events = report.get('driver_events', [])
    if not events:
        return []
    title = 'Driver trace (observations in file order)'
    lines = ['', ('#### ' if markdown else '') + title]
    preview = events if len(events) <= 30 else events[:15] + events[-15:]
    skipped = len(events) - len(preview) + report.get('driver_events_omitted', 0)
    for index, event in enumerate(preview):
        if index == 15 and skipped:
            lines.append(f'  … {skipped} observations omitted from preview …')
        ids = ':'.join(x for x in (event['pid'], event['tid']) if x)
        fields = ' '.join(f'{k}={v}' for k, v in event.items()
                          if k not in ('source', 'line', 'time', 'pid', 'tid', 'stage'))
        row = f"{event['source']}:{event['line']} {ids} {event['stage']} {fields}"
        lines.append(f'- `{row}`' if markdown else f'  {row}')
    if report.get('driver_events_truncated'):
        lines.append(f"JSON retains {len(events)} events; {report['driver_events_omitted']} omitted from the middle.")
    elif skipped:
        lines.append('Use --format json for the full event list.')
    return lines


def format_text(report: dict) -> str:
    lines = [f"FineWine Triage Report: {report['input']} ({report['files_scanned']} files scanned)"]
    env = report.get("environment") or {}
    if env:
        lines.append("\nEnvironment:")
        for key, label in (
            ("finewine", "FineWine"),
            ("macos", "macOS"),
            ("mac", "Mac"),
            ("runtime", "Runtime"),
            ("graphics", "Graphics"),
            ("settings", "Settings"),
        ):
            if env.get(key):
                lines.append(f"  {label}: {env[key]}")
        if env.get("displays"):
            lines.append("  Displays:")
            for d in env["displays"]:
                lines.append(f"    - {d}")
        if env.get("programs"):
            lines.append("  Programs:")
            for p in env["programs"]:
                lines.append(f"    - {p}")
        if env.get("prefix_health"):
            lines.append("  Prefix health:")
            for h in env["prefix_health"]:
                lines.append(f"    - {h}")

    missing = report.get("missing_runtime_patches") or []
    if missing:
        lines.append(f"\nRuntime patch gap: {len(missing)} newer runtime patch(es) in repo:")
        for p in missing[:10]:
            lines.append(f"  - {p}")
        if len(missing) > 10:
            lines.append(f"  ... and {len(missing) - 10} more")

    findings = report.get("findings") or []
    lines.append(f"\nFindings ({len(findings)}):")
    if not findings:
        lines.append("  None detected.")
    else:
        for f in findings:
            ctx = " · ".join(x for x in (f.get("program_name"), f.get("timestamp")) if x)
            ctx_part = f" ({ctx})" if ctx else ""
            lines.append(
                f"  [{f['severity']}/{f['category']}]{ctx_part} {f['summary']} ({f['source']})\n"
                f"    > {f['sample_line']}"
            )

    lines += format_driver_events(report)
    hangs = report.get("hang_hints") or []
    if hangs:
        lines.append("\nHang snapshots:")
        for h in hangs:
            lines.append(f"  - {h}")

    steps = report.get("next_steps") or []
    if steps:
        lines.append("\nSuggested next steps / reproducers:")
        for s in steps:
            lines.append(f"  - [{s['category']}] {s['suggestion']}")

    return "\n".join(lines) + "\n"


def format_markdown(report: dict) -> str:
    env = report.get("environment") or {}
    lines = ["### FineWine Triage Summary", ""]
    if env:
        lines.append("| Field | Value |")
        lines.append("|---|---|")
        for key, label in (
            ("finewine", "FineWine"),
            ("macos", "macOS"),
            ("mac", "Mac"),
            ("runtime", "Runtime"),
            ("graphics", "Graphics"),
            ("settings", "Settings"),
        ):
            if env.get(key):
                lines.append(f"| {label} | `{env[key]}` |")
        if env.get("displays"):
            lines.append(f"| Displays | {'; '.join(env['displays'])} |")
        lines.append("")

    missing = report.get("missing_runtime_patches") or []
    if missing:
        lines.append(
            f"> **Runtime behind repo by {len(missing)} patch(es):** "
            + ", ".join(f"`{p}`" for p in missing[:5])
            + (" ..." if len(missing) > 5 else "")
        )
        lines.append("")

    findings = report.get("findings") or []
    lines.append(f"#### Detected errors & warnings ({len(findings)})")
    if not findings:
        lines.append("- None detected.")
    else:
        for f in findings:
            ctx = " · ".join(x for x in (f.get("program_name"), f.get("timestamp")) if x)
            ctx_part = f" **{ctx}** —" if ctx else ""
            lines.append(
                f"- **[{f['severity']}/{f['category']}]**{ctx_part} {f['summary']} (`{f['source']}`)\n"
                f"  `{f['sample_line']}`"
            )

    lines += format_driver_events(report, markdown=True)
    steps = report.get("next_steps") or []
    if steps:
        lines.append("")
        lines.append("#### Suggested reproducers / next steps")
        for s in steps:
            lines.append(f"- **`{s['category']}`**: {s['suggestion']}")

    return "\n".join(lines) + "\n"


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Triage a FineWine LogCollector .zip bundle, folder, or log file."
    )
    parser.add_argument("input", type=Path, help="Path to .zip bundle, extracted folder, or .log/.ips file")
    parser.add_argument(
        "--format",
        choices=("text", "markdown", "json", "driver-json", "loader-json"),
        default="text",
        help="Output format (default: text). driver-json aliases service and component names in one launch log. "
             "loader-json adds image categories and selected loader errors from the same log.",
    )
    parser.add_argument(
        "--repo-root",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="Path to FineWine repo root for runtime patch comparison",
    )
    args = parser.parse_args(argv)

    if args.format in ('driver-json', 'loader-json'):
        try:
            if not args.input.is_file() or args.input.suffix.lower() in ('.zip', '.ips'):
                parser.error(f'{args.format} requires one plain-text launch log')
            report = driver_only(args.input, include_loader=args.format == 'loader-json')
            print(json.dumps(report, indent=2))
        except OSError:
            parser.error('cannot read launch log')
        return 0

    try:
        report = triage(args.input, args.repo_root)
    except FileNotFoundError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    if args.format == "json":
        print(json.dumps(report, indent=2))
    elif args.format == "markdown":
        print(format_markdown(report), end="")
    else:
        print(format_text(report), end="")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

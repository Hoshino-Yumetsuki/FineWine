# patches/

Every patch this repository applies to someone else's source code. There are two consumers:

- **FineWine Patcher** (`patcher-app/`) patches a copy of CrossOver 26.3 for Arknights: Endfield.
  Its series are `x64/` (CrossOver 26.3's Wine 11.0 under Rosetta 2) and `ARM/` (public Wine
  11.21, for the CrossOver ARM preview). Full story:
  [docs/project-information/13-working-solution.md](../docs/project-information/13-working-solution.md).
- **FineWine** (`finewine-app/`) builds its own runtime from upstream sources pinned in
  [`finewine-sources.lock`](../finewine-sources.lock): Wine 12.0-rc1 (`runtime/` on top of
  `ARM/`), FEX-2612 (`fex/`), DXMT (`dxmt/`), DXVK's Direct3D 9 (`dxvk/`), GLDirect
  (`gldirect/`), mtld3d (`mtld3d/`), MoltenVK v1.4.2 (`moltenvk/` on top of `x64/moltenvk/`),
  KosmicKrisp from Mesa 27.0.0-devel (`kosmickrisp/`) and vkd3d-proton (`vkd3d-proton/`).

**Licensing.** Each patch is a change to another project and stays under that project's licence:
LGPL-2.1-or-later for the Wine, vkd3d-proton and DXMT series, Apache-2.0 for MoltenVK and
SPIRV-Cross, MIT for FEX and Mesa (KosmicKrisp), and the upstream project's own licence for the
rest. The repository's top-level [GPL-3.0 licence](../LICENSE) does not apply to this
directory. Details and authorship: [Licence and provenance](#licence-and-provenance).

## Contents

- [Series at a glance](#series-at-a-glance)
- [Licence and provenance](#licence-and-provenance)
- Patcher (CrossOver) series
  - [What the x64 series fixes](#what-the-x64-series-fixes)
  - [Applying the x64 series](#applying-the-x64-series)
  - [`x64/stage1-macos/`](#x64stage1-macos--macos-and-rosetta-2-fixes)
  - [`x64/stage2-dwproton/`](#x64stage2-dwproton--the-ported-dw-proton-anti-cheat-patches)
  - [`x64/moltenvk/`](#x64moltenvk--moltenvk-for-both-patcher-variants)
  - [`ARM/`](#arm--the-crossover-arm-series-on-wine-1121)
- FineWine runtime series
  - [`runtime/`](#runtime--finewines-own-wine-runtime) (Wine)
  - [`fex/`](#fex--the-x64-emulator) (FEX)
  - [`dxmt/`](#dxmt--direct3d-10-and-11-on-metal) (DXMT)
  - [`dxvk/`](#dxvk--dxvks-direct3d-9-for-the-finewine-runtime) (DXVK)
  - [`gldirect/`](#gldirect--gldirect-5-opengl-1x-on-direct3d-9) (GLDirect)
  - [`mtld3d/`](#mtld3d--mtld3ds-mac-side) (mtld3d)
  - [`moltenvk/`](#moltenvk--finewines-additions-to-moltenvk) (MoltenVK, FineWine flavour)
  - [`kosmickrisp/`](#kosmickrisp--kosmickrisp-the-runtimes-second-vulkan-driver) (Mesa)
  - [`vkd3d-proton/`](#vkd3d-proton--direct3d-12-on-kosmickrisp) (vkd3d-proton)
- [`spike-32bit/`](#spike-32bit--not-applied) (not applied)

## Series at a glance

| Folder | Patches | Applied to | Applied by | Used by |
|---|---|---|---|---|
| `x64/stage1-macos` | 15 | CrossOver 26.3 Wine source (Wine 11.0) | `scripts/build-wine.sh apply` | Patcher, x64 |
| `x64/stage2-dwproton` | 41 (`misc` 4, `em-backports` 17, `ace-core` 20) | same | same | Patcher, x64 |
| `x64/moltenvk` | 7 + 1 SPIRV-Cross | MoltenVK v1.4.2 | `scripts/build-moltenvk.sh` | Patcher (x64 and ARM payloads) and FineWine |
| `ARM` | 17 (`stage1-macos` 7, `stage2-dwproton/ace-core` 6, `misc` 4) + `winemac-shim/fwalpha.m` | Wine 11.21 | `scripts/build-wine-arm.sh apply` | Patcher, ARM; also the base of FineWine's runtime |
| `runtime` | 262 | Wine 12.0-rc1, after `ARM` | `scripts/build-finewine-runtime.sh apply` | FineWine |
| `fex` | 23 | FEX-2612 | `scripts/build-fex.sh` | FineWine |
| `dxmt` | 25 + meson cross file | DXMT (`DXMT_COMMIT`) | `scripts/build-dxmt.sh` | FineWine |
| `dxvk` | 3 | DXVK 1.10.3 from CrossOver's source archive | `scripts/build-dxvk.sh` | FineWine |
| `gldirect` | 1 | GLDirect (`GLDIRECT_COMMIT`) | `scripts/build-gldirect.sh` | FineWine |
| `mtld3d` | 3 | mtld3d v0.18.0 | `scripts/build-mtld3d.sh build` | FineWine |
| `moltenvk` | 10 + 1 SPIRV-Cross | MoltenVK v1.4.2, after `x64/moltenvk` | `MVK_FLAVOR=finewine scripts/build-moltenvk.sh` | FineWine |
| `kosmickrisp` | 53 | Mesa 27.0.0-devel (`MESA_COMMIT`) | `scripts/build-kosmickrisp.sh` | FineWine |
| `vkd3d-proton` | 16 | vkd3d-proton (`VKD3D_PROTON_COMMIT`) | `scripts/build-vkd3d-proton.sh` | FineWine |
| `spike-32bit` | 2 diffs | Wine 11.21 and FEX of 2026-11-20 | nothing | record only |

Names in capitals are the keys in `finewine-sources.lock`, which holds the exact commits.

## Licence and provenance

These patches modify **Wine** (https://www.winehq.org/), which is **LGPL-2.1-or-later**, and the
other projects named above. As derivative works, the Wine patches (`x64/stage1-macos`,
`x64/stage2-dwproton`, `ARM`, `runtime`, `spike-32bit/wine-32bit-window.diff`) are
**LGPL-2.1-or-later**. The project's top-level licence (GPL-3.0, which covers the apps,
`scripts/` and `docs/`) does **not** apply to this directory.

| Series | Licence | Upstream authorship carried |
|---|---|---|
| Wine series (`x64/stage1-macos`, `x64/stage2-dwproton`, `ARM`, `runtime`) | LGPL-2.1-or-later | `stage2-dwproton/*` retain upstream authorship (Etaash Mathamsetty, Ziia Shi / mkrsym1, NelloKudo and other dw-proton contributors); `ace-core` also carries patches by Mary (mary-ext), shxrrydw, Nello De Gregoris and Alexandre Julliard; `runtime` ports name Proton, MacGameFix and Siliconium where they come from |
| `x64/moltenvk`, `moltenvk` (and their `spirv-cross/`) | Apache-2.0, like MoltenVK and SPIRV-Cross | `x64/moltenvk` 0001-0006 and its SPIRV-Cross patch from mary-ext/crossover-wine-endfield |
| `fex` | MIT, like FEX | FineWine's own; local only (FEX does not accept AI-written code) |
| `dxmt` | LGPL-2.1-or-later, like DXMT | FineWine's own, `0020` contributed in pull request 144 |
| `dxvk` | as DXVK | FineWine's own |
| `gldirect` | MIT (Siliconium's patch) | Siliconium |
| `mtld3d` | Zlib, like mtld3d | FineWine's own |
| `kosmickrisp` | MIT, like Mesa | 0001-0003, 0006-0016, 0022-0023 from Mach9 (github.com/athei/mesa); the rest FineWine's own |
| `vkd3d-proton` | LGPL-2.1-or-later, like vkd3d-proton | 0001-0008 from Mach9 (github.com/athei/vkd3d-proton, Alexander Theißen); 0009-0017 FineWine's own |

This directory does not contain Wine or any other upstream project itself — only diffs to be
applied to source trees you fetch separately (the build scripts do that).

---

# Patcher (CrossOver) series

## What the x64 series fixes

```
STAGE 1  EndfieldBase.dll (VMProtect/TenProtect "tpshell") faults on a plain 0F 1F NOP that Rosetta 2
         wrongly rejects → execute-fault loop at 0x6CD268 → stack overflow.   FIXED (stage1-macos)
STAGE 2  ACE init: missing ntoskrnl exports + KiUser*Dispatcher detection + timing + a privileged
         CR3 read Rosetta mis-reports.                                        FIXED (dwproton + stage1-macos)
```

```
patches/x64/   the full series for CrossOver 26.3 (x86_64 Wine under Rosetta 2)
patches/ARM/   the series for the ARM variant, on public Wine 11.21
```

`patches/x64/moltenvk` serves both variants. Known residual: ACE also called
`ntoskrnl.exe.PsGetProcessExitStatus`, which dw-proton's maintainer found "not really related";
one background ACE thread used to abort on it. It is now implemented by `ace-core/0006`, so that
abort is gone.

## Applying the x64 series

All 53 Wine patches are unified diffs, applied with `git apply` in this order:
`em-backports/*` (numeric) → `misc/*` (numeric) → `ace-core/*` (numeric) → `stage1-macos/*`
(numeric). This is automated by [`../scripts/build-wine.sh apply`](../scripts/build-wine.sh).
Expect to rebase if CrossOver's Wine base changes (the dw-proton set targets the `b816be489`
snapshot; the latest lives baked into `dawn.wine/dawn-winery/wine-dwproton` branch `base`).
The MoltenVK series is applied separately by `scripts/build-moltenvk.sh`.

## `x64/stage1-macos/` — macOS and Rosetta 2 fixes

Original to this project (plus build and MSync fixes). Applied last.

| Patch | What it does | Origin / upstream |
|---|---|---|
| `0000` | lets the minimal (no-Vulkan) build compile | FineWine |
| `0001` | Rosetta 2: skip the `0F 1F` NOP; deliver `mov reg,cr3` as a privileged instruction | FineWine; cleared stage 1 and ACE "driver error 13" |
| `0004` | MSync: don't close the alert index on thread exit | FineWine fix to CrossOver's MSync |
| `0005` | MSync: correct WaitAll rollback | FineWine fix to CrossOver's MSync |
| `0006` | MSync server: one waiter node per thread | FineWine fix to CrossOver's MSync |
| `0007` | replace the stale `ntdll.so` symlink in the winetemp folder | FineWine fix to CW HACK 22144 |
| `0008` | rundll32's helper window is not visible | FineWine; WineHQ bug 59595, no fix upstream |
| `0009`, `0010` | no black margin around the Gryphline launcher (blur-behind windows) | FineWine; dw-proton fixes the same in `winex11` |
| `0011` | reuse client surfaces when a swapchain is recreated | backport of Wine 11.16 (Rémi Bernon) |
| `0012` | `pipe2()` only where macOS has it | FineWine |
| `0013` | the Dock gets a program's largest icon, drawn as a Mac app icon | FineWine (`runtime/0030` for CrossOver) |
| `0014` | Rosetta 2: retry a signal whose delivery faults at `_sigtramp` instead of killing the thread (`WINE_SIGTRAMP_RETRY=0` turns it off) | FineWine |

The two Rosetta fixes live in `dlls/ntdll/unix/signal_x86_64.c` (`segv_handler`, `TRAP_x86_PRIVINFLT`):

- `0001-macos-rosetta-signal-fixes-nop-and-privinstr.patch`
  - **`0F 1F` NOP skip** — Rosetta raises an illegal-instruction fault on the multi-byte NOP VMProtect emits pervasively; CrossOver's `handle_cet_nop` handled `0F 1E` but not `0F 1F`. We decode the NOP length and advance past it. *Cleared stage 1.* ([12-stage1-protector-fault.md](../docs/project-information/12-stage1-protector-fault.md))
  - **Privileged-instruction fix** — Rosetta reports `mov reg,cr3` (ACE-BASE.sys's anti-VM CR3 read) as invalid-opcode instead of `#GP`, so Wine handed ACE `EXCEPTION_ILLEGAL_INSTRUCTION` where Linux gives `EXCEPTION_PRIV_INSTRUCTION`; we call Wine's existing `is_privileged_instr()` on the Rosetta path and deliver the right code. *Cleared ACE "driver error 13."* ([13-working-solution.md](../docs/project-information/13-working-solution.md))
  - Contains an optional `CWC-ILLEGAL-INSTR` debug `ERR` line (harmless; remove for production).
- `0000-build-fix-win32u-vulkan-soname-fallback.patch` — lets the minimal (no-vulkan) build compile.
- `0004-ntdll-don-t-close-the-msync-alert-index-on-thread-exit.patch`, in `dlls/ntdll/unix/thread.c`:
  skips closing `alert_fd` on thread exit under MSync: it holds a shared-memory index owned by the server. Closing it can close another thread's wineserver pipe and cause Unity's "SuspendThread loop failed" error.
- `0005-msync-fix-waitall-rollback.patch`, in `dlls/ntdll/unix/msync.c`:
  when another thread wins an object partway through a WaitAll, the rollback now leaves recursively owned mutexes alone, restores abandoned mutexes as abandoned, and wakes waiters on every object it puts back. Test: `python3 tests/test-msync-waitall.py <wine-src>`.
- `0006-msync-server-one-waiter-node-per-thread.patch`, in `server/msync.c`:
  a multi-object wait that returns early (an object became available while the client spun) leaves its registration in the wineserver until the object is signaled. On a rarely signaled object, such as a quit event, every lost race added another node for the same thread: the node pool ran out, the server printed a warning on every allocation and grew by about 1 MB/s. `add_tid()` now skips a thread that is already on the list, so each object holds at most one node per thread, and the warning prints once. The client is unchanged. Test: `tests/fixtures/msync-wait-stress.c` (build and run instructions in the file).
- `0007-ntdll-replace-stale-ntdll-symlink-in-winetemp-dir.patch`, in `dlls/ntdll/unix/loader.c`:
  CW HACK 22144 re-execs each process through a link to the loader in `$TMPDIR/winetemp-<loader inode>-…/`, next to an `ntdll.so` symlink. The folder is keyed on the loader's inode, which survives renaming or moving the app, but the symlink was only created once, so after a rename every process fails with `could not load ntdll.so`. The symlink is now replaced atomically each time.
- `0008-rundll32-don-t-create-a-visible-window.patch`, in `programs/rundll32/rundll32.c`:
  rundll32's helper window was created with `WS_VISIBLE`. On macOS 26 (Tahoe) that makes
  winemac.drv foreground the process (`transformProcessToForeground`), whose activation
  callbacks re-post display-change events and the clipboard manager's 2 s timer
  (`CLIPBOARD_UPDATE_DELAY`), re-entering the `CreateWindowW` message pump — rundll32 never
  reaches `InstallHinfSection`, and bottle creation dies at
  `setup:error: 'rundll32 win11Install crossover.inf' failed` / hangs (WineHQ **bug 59595**,
  reported against prefix creation on macOS 26 in March 2026; no fix merged upstream as of
  Wine master, and CrossOver 26.3 still carries the `WS_VISIBLE` window). The window is only
  a message sink for the called entry point, so the patch keeps it hidden on every platform —
  which also stops rundll32 stealing focus during bottle creation. macOS 27 is unaffected
  either way (verified on a macOS 27.2 machine: bottle creation succeeds before and after the
  patch, ~14-17 s). This is why `rundll32.exe` is now part of the shipped module set
  (`build-wine.sh` MODULES, `package.sh`, `apply-modules.sh`, `swap-into-crossover.sh`, and
  the patcher's payload) and why it is ad-hoc signed like `wineserver` (an exec'd Mach-O).
- **`0009-winemac-composite-the-alpha-of-blur-behind-windows.patch`** and
  **`0010-dwmapi-mark-blur-behind-windows-for-the-mac-driver.patch`** — remove the black
  margin around the Gryphline launcher. The launcher is a rounded Qt window inside a transparent
  margin; it calls `DwmEnableBlurBehindWindow`, and on Windows DWM composites that alpha. dwproton
  fixes the same symptom in `winex11` (commit `50182fc3f58c`), which macOS doesn't use, so this is a
  separate `winemac` implementation. `0010` marks windows that request blur-behind with a window
  property and pokes the driver with a no-op `SetWindowPos`. For those windows only, `0009` keeps
  per-pixel alpha across `SetLayeredWindowAttributes`, makes the Metal view and layer non-opaque,
  and stops the window surface drawing behind the Metal view. No paths or executable names are
  checked, so the game stays opaque wherever it is installed (issue #87). See
  [16-launcher-black-margin.md](../docs/project-information/16-launcher-black-margin.md).
- **`0011-win32u-reuse-client-surfaces-on-swapchain-recreation.patch`** — backports Wine 11.16's
  client-surface lifetime fix to CrossOver 26.3's Wine 11.0 API. Reuses the macOS surface after
  Endfield recreates its swapchain, preventing DXMT's white/blank output after resolution,
  display-mode, V-Sync, or focus changes (issue #82).
  This is why `winemac.so` and `dwmapi.dll` are part of the shipped module set; `winemac.so`
  needs the same `lib64` rpath as `ntdll.so`.
- **`0012-ntdll-use-pipe2-only-where-macos-has-it.patch`** — `pipe2()` exists from macOS 27
  only, and the SDK declares it with no availability annotation, so modules built with the
  macOS 27 SDK called it unconditionally and crashed on macOS 26 and older at the first pipe
  (bottle creation failed at "'rundll32 win11Install crossover.inf' failed"). It is now a weak
  reference used only when present, with Wine's `pipe()` fallback otherwise. See
  `scripts/lib/macos-gated-apis.txt`.
- **`0013-winemac-the-dock-shows-a-program-s-largest-icon-drawn-as-a-mac-app-icon.patch`** —
  `runtime/0030` done for CrossOver's older Mac driver. Every size of a program's icon reaches the
  Dock (the bitmap sizes were read off a reused stack and lost). The program's own icon is read
  once per process, not on every new window; that replaces CrossOver's Helldivers 2 hack. A
  window's larger icon replaces it, but Wine's stand-in logo never does. Icons are drawn the way
  FineWine draws them (every size up to 1024 pixels, a shape sized by its visible part, small
  icons crisp) in place of CrossOver's mask, which stays as the fallback. `FINEWINE_MAC_ICONS=0`
  turns the drawing off. Ships `winemac.so` and its Windows half `winemac.drv`. x64 only: the
  ARM payload is built from upstream Wine, whose `winemac.drv` would not match CrossOver ARM's
  own `winemac.so`. The runtime's Chinese, Japanese and Korean font work (`runtime/0029`) is
  FineWine's only, by the user's decision.

## `x64/stage2-dwproton/` — the ported dw-proton anti-cheat patches

The Endfield-relevant subset of dw-proton's fix commit `b816be489`, from the
`dawn-winery/dwproton-mirror` (fetched by
[`../scripts/fetch-dwproton-patches.sh`](../scripts/fetch-dwproton-patches.sh)), plus `ace-core/`
for the newer ACE-CORE driver. Analysis:
[02-dwproton-ace-patches.md](../docs/project-information/02-dwproton-ace-patches.md).

### `misc/`

| Patch | What it does | Origin |
|---|---|---|
| `0008` | wintrust winex11/winewayland bypass. **macOS-irrelevant** (targets `winex11.drv`); applies cleanly, does nothing on `winemac.drv`; kept for completeness | dw-proton |
| `0009` | int3-stub `GetProcAddress` spoof of `KiUserApcDispatcher`/`KiUserCallbackDispatcher` (`/* workaround for tpshell */`; fired 2× in the working run) | dw-proton |
| `0010` | gates the int3 hack to `Endfield.exe` / `EM-Win64-Shipping.exe` | dw-proton |
| `0011` | `NtDelayExecution` relative wait via QueryPerformanceCounter (ACE is timing-sensitive) | dw-proton; in Wine since 12.0-rc1 |

### `em-backports/`

The `ntoskrnl.exe` functions ACE calls. `0010` (`PsGetProcessImageFileName`) is the exact
WineHQ-bug-59411 Linux blocker. All from dw-proton (some are backports of Etaash Mathamsetty's
older work); the ARM series drops them because Wine 11.21 has them.

| Patch | Function |
|---|---|
| `0001`, `0002` | `KeAcquireGuardedMutex`, `KeReleaseGuardedMutex` |
| `0003`, `0004`, `0005` | `PsGetProcessSessionId`, `PsGetProcessCreateTimeQuadPart`, `PsGetThreadProcess` |
| `0006`, `0007`, `0008` | stubs for `KeRegisterBugCheckCallback`, `KeRegisterBugCheckReasonCallback`, `KeDeregisterBugCheckReasonCallback` |
| `0009` | semi-stub for `MmGetVirtualForPhysical` |
| `0010`, `0011`, `0012`, `0013` | `PsGetProcessImageFileName`, `SeLocateProcessImageName`, `PsReferencePrimaryToken`, `PsGetContextThread` |
| `0014`, `0015` | fixups: `create_process_object` bugs, `SeLocateProcessImageName` |
| `0016` | stub for `KeCapturePersistentThreadState` |
| `0017` | `MmGetPhysicalMemoryRanges` |

### `ace-core/`

Support for the `ACE-CORE<version>.sys` anti-cheat driver that replaced `ACE-BASE.sys` in
October 2026 and made the game stop launching (`KeBugCheckEx 0x65636157`). Ported from the
downstream fork [`mary-ext/crossover-wine-endfield`](https://github.com/mary-ext/crossover-wine-endfield),
which solved it, then extended here. Full analysis:
[14-ace-core-regression.md](../docs/project-information/14-ace-core-regression.md).

| Patch | What it does | Origin |
|---|---|---|
| `0001` | the `ntoskrnl.exe` imports ACE-CORE needs and Wine lacks | mary-ext |
| `0002` | update the driver security cookie once relocation has happened | upstream Wine (Alexandre Julliard) |
| `0003` | **the bugcheck fix**: `DriverInit` called with bits 48–63 of the return address set | dw-proton `09a9cb034e` (mkrsym1) |
| `0004` | `MmCopyMemory` stub | dw-proton `593daa15ba` |
| `0005` | only the service name in `DriverExtension->ServiceKeyName` | dw-proton `4acd1acf8a` |
| `0006` | `PsGetProcessExitStatus` | mary-ext macos/0005 |
| `0007` | an `lsass.exe` stub started by `wineboot` | mary-ext macos/0007 |
| `0008`–`0014` | token and directory kernel objects, MDL/section views, remaining imports and stubs, upstream alignment, `PsGetContextThread` thunk | Nello De Gregoris, FineWine, shxrrydw |
| `0015` | real `ObRegisterCallbacks` | FineWine |
| `0016` | `IoThreadToProcess` | FineWine |
| `0017` | process/thread notify routines (experimental, tested negative) | FineWine |
| `0018` | cross-process Ob handle notifications | FineWine |
| `0019` | cross-process load-image notifications | FineWine |
| `0020` | a driver host's own handle opens are not reported to it | FineWine (untested with the game) |

- `0001` — the new `ntoskrnl.exe` imports CORE requests but Wine lacks: `PsGetCurrentThreadTeb`, `KeIpiGenericCall`, `KeTryToAcquireGuardedMutex`, `KeSetSystemGroupAffinityThread`, `KeRevertToUserGroupAffinityThread`, `KeGetProcessorNumberFromIndex`, `ObDereferenceObjectDeferDelete`, plus a `KeGetCurrentIrql` stub. (Necessary plumbing, **not** the bugcheck fix on its own.)
- `0002` — update the driver security cookie once relocation has happened.
- `0003` — **the bugcheck fix:** call `DriverInit` with bits 48–63 of the return address set (`0xFFFF800000000000`), so ACE-CORE's "called by the kernel?" check passes. Ported from dwproton `09a9cb034e`.
- `0004` — `MmCopyMemory` stub (+ `MM_COPY_ADDRESS` in `wdm.h`). dwproton `593daa15ba`.
- `0005` — pass only the bare service name in `DriverExtension->ServiceKeyName` / to `DriverInit`. dwproton `4acd1acf8a`.
- `0006` — implement `PsGetProcessExitStatus` (was a `@ stub`). macos/0005 downstream.
- `0007` — add an `lsass.exe` stub and start it from `wineboot` (ACE-CORE scans the process list for `lsass.exe` and fails `DriverInit` without one). macos/0007 downstream. **Shipping this also swaps `lsass.exe` + `wineboot.exe`** — see `scripts/{build-wine,package,apply-modules,swap-into-crossover}.sh` and the patcher payload.
- `0008`–`0014` — kernel objects for tokens/directories (server), the MDL/section-view implementations, remaining imports/stubs, upstream alignment, and the `PsGetContextThread` thunk. See [14-ace-core-regression.md](../docs/project-information/14-ace-core-regression.md) §12–§13.
- `0015` — real `ObRegisterCallbacks`/`ObUnRegisterCallbacks` + the `OB_OPERATION_HANDLE_*` constants, dispatching pre/post callbacks from `ObReferenceObjectByHandle`. ACE-CORE's process/thread handle-operation callbacks now actually run (previously a fake-success stub) — a correctness improvement, but it does **not** satisfy the `"Tace"` watchdog (which needs cross-process routing). See [14 §13.9](../docs/project-information/14-ace-core-regression.md).
- `0016` — implement `IoThreadToProcess` (`PETHREAD → PEPROCESS`; was `@ stub`). Needed because ACE-CORE's Ob pre-op callback (reachable via `0015`) calls it; without it the driver host aborted into WineDbg.
- `0017` — **experimental, tested negative:** make the process/thread `PsSet*NotifyRoutine` exports register/dispatch real callbacks (from `create_process_object`/`create_thread_object`). The dispatch fires on hardware, but `KeBugCheckEx 0x65636154` ("Tace") still occurs — so ACE-CORE's runtime ~1 s watchdog waits on something else. Kept for reference. See [14 §13.9](../docs/project-information/14-ace-core-regression.md). (`0015`–`0017` are numbered in *apply* order: Ob → `IoThreadToProcess` → notify.)
- `0018` — **cross-process Ob handle notifications** (`server/` + `ntoskrnl` + regenerated protocol headers). Adds `IRP_CALL_OB` and `ob_register_callbacks`/`ob_unregister_callbacks` (**appended at the end of `protocol.def`** — inserting mid-file shifts every later `REQ_*` and crashes not-rebuilt client modules), an `ob_managers` list with `notify_ob_operation()` that queues a notification to each interested device manager from `open_process`/`open_thread`, and ntoskrnl `dispatch_ob` that resolves the pid/tid and invokes the registered callbacks. Verified on hardware: the cross-process path fires ~18,000× — but `"Tace"` still fires (it is **not** an Ob/handle watchdog). Correctness feature, not a fix. See [14 §13.9](../docs/project-information/14-ace-core-regression.md).
- `0019` — **cross-process load-image notifications** (the last untried callback family). Adds `IRP_CALL_IMG` (image name carried in the IRP input buffer), fires it from `server/mapping.c:add_process_view` on every `SEC_IMAGE` view, and on a manager's registration **replays** all currently-mapped PE images (`replay_image_loads()`); ntoskrnl `dispatch_img` invokes `PsSetLoadImageNotifyRoutineEx` callbacks. Verified on hardware: ~2,960 image-load callbacks delivered across all processes (incl. the launcher/game modules), yet `"Tace"` still fires. **Closes the callback hypothesis** — `Tace` is not callback-driven. See [14 §13.9](../docs/project-information/14-ace-core-regression.md).
- `0020` — **a driver host's own handle opens are not reported to it** (`server/device.c`). `0018`'s `dispatch_ob` opens the process or thread a notification is about (`OpenProcess`/`OpenThread`, full access), and the server reported that open back to the same manager, so each notification queued the next: an endless stream of full-access handle notifications to ACE and a driver host that was never idle (the ~18k "delivered" above). The manager now records the process that registered it (`ob_host`) and `notify_ob_operation()` skips opens made by that process. Found by reading the code for issue #132; not tested with the game.

## `x64/moltenvk/` — MoltenVK for both patcher variants

Applied by `scripts/build-moltenvk.sh` to MoltenVK v1.4.2 and its pinned SPIRV-Cross revision
(`spirv-cross/*`). Builds an x86_64 `libMoltenVK.dylib` into `build/moltenvk-out`; with
`MVK_ARCH=aarch64` the arm64 build the ARM payload carries. FineWine's MoltenVK starts from the
same series (see [`moltenvk/`](#moltenvk--finewines-additions-to-moltenvk)). Ported from
[mary-ext/crossover-wine-endfield](https://github.com/mary-ext/crossover-wine-endfield/tree/main/patches/moltenvk);
the set is applied as a series — `0004` depends on `0002`/`0003` and `0006` depends on `0002`, so
none may be omitted. `0007` is original to this project, hence the interleaving.

| Patch | What it does | Origin |
|---|---|---|
| `spirv-cross/0001` | device-scope fences around control barriers | mary-ext |
| `0001` | reject pipeline caches without the barrier fix | mary-ext |
| `0002` | Metal hazard tracking instead of barrier fences | mary-ext |
| `0003` | compile shader libraries outside the pipeline-cache lock | mary-ext |
| `0004` | defer cached shader libraries, replay recorded pipelines | mary-ext |
| `0005` | invariant vertex positions (TAA smearing) | mary-ext |
| `0006` | reuse resource-tracking nodes | mary-ext |
| `0007` | `vkWaitForPresentKHR` does not hang on a stalled present | FineWine |

- `spirv-cross/0001-msl-fence-device-scope-control-barriers.patch`: adds device-scope atomic fences around control barriers (MSL 3.2+). `threadgroup_barrier` alone leaves cross-threadgroup reads stale on Apple GPUs. Fixes the stuck work-queue shader in Snowy Forest.
- `0001-reject-pipeline-caches-without-the-barrier-fix.patch`: sets bit 31 of the Metal-features word in `pipelineCacheUUID` to reject cached MSL without the fences.
- `0002-use-metal-hazard-tracking-instead-of-barrier-fences.patch`: replaces per-stage `MTLFence`s with Metal's per-resource hazard tracking (`useResource`) so unrelated GPU passes can overlap. Retains the residency set.
- `0003-compile-shader-libraries-outside-the-pipeline-cache-lock.patch`: converts SPIR-V and compiles `MTLLibrary` objects outside the pipeline-cache lock (a per-module lock prevents duplicate compilation), and compiles libraries from a loaded cache in parallel.
- `0004-defer-cached-shader-libraries-and-replay-recorded-pipelines.patch`:
  - Compiles cached `MTLLibrary` objects on first use or in the background. Shares libraries with identical MSL and compile options.
  - Saves pipeline descriptors for background replay to warm Metal's shader cache. Verifies that each new recipe reconstructs the original descriptor; stores recipes after shader libraries so older readers ignore them.
  - `MVK_CONFIG_PIPELINE_CACHE_BACKGROUND_WORKERS` sets the worker count (default 4; 0 disables background work).
  - Retrieves and specializes Metal functions without the device-wide lock.
- `0005-make-vertex-positions-invariant.patch`: makes vertex and tessellation evaluation shader positions invariant so depth prepasses and subsequent EQUAL depth tests agree. Fixes TAA smearing.
- `0006-reuse-resource-tracking-nodes.patch`: reuses resource-table nodes across Metal encoder passes within one command encoder, invalidating usage with a generation counter (cleared on generation wrap or when more than 4096 nodes are retained). Uses a pointer-specific hash and power-of-two buckets to reduce lookup overhead. Metal resource-use calls are unchanged.
- `0007-don-t-hang-vkWaitForPresentKHR-on-a-stalled-present-completion.patch`: *(original to this project, not from mary-ext)* keeps `vkWaitForPresentKHR` (`VK_KHR_present_wait`) from freezing the picture.
  - Advances the completed-present ID from three independent events, so a single stalled Metal callback cannot strand a waiter: a newer present being queued (all older IDs are then displayed or superseded), the drawable actually being presented (`endPresentation` — the event the extension is defined against), and the command buffer completing (the pre-existing path, via `markPresentIdCompleted`).
  - Bounded waiting: `waitForPresent` polls in 100 ms slices and, after a 1 s grace, treats a never-signalled present as complete. The previous code passed the app's timeout straight to `condition_variable::wait_for`; a `UINT64_MAX` timeout overflowed the absolute deadline and degenerated into a busy spin — on Endfield (which uses `VK_KHR_present_wait2`) that hung the game on the last presented frame indefinitely.
  - Propagates a lost device/surface (`VK_ERROR_DEVICE_LOST` / `VK_ERROR_SURFACE_LOST_KHR`) instead of waiting on a present that can never complete. After a Metal GPU hang or page fault, `MVKQueue::handleMTLCommandBufferError()` marks the device lost, but the old predicate only checked `VK_ERROR_OUT_OF_DATE_KHR`, so the app kept looping in the wait with no way to learn the device was gone.

## `ARM/` — the CrossOver ARM series, on Wine 11.21

`patches/ARM/` targets Wine 11.21, the base of CrossOver ARM preview 20261111 (build 27.0.0.41303).
Applied by `scripts/build-wine-arm.sh apply` in the order `misc` → `ace-core` → `stage1-macos`.
The PE modules must come from the same Wine release as the CrossOver ARM build, because
`ntoskrnl.exe` talks to CrossOver's own wineserver and 11.18 renumbered the requests it uses. The
series keeps the x64 folders and, for the patches it shares, their numbers. The `em-backports`
and the `KeCapturePersistentThreadState` stub are gone, because Wine 11.21 includes them;
`stage1-macos/0010`, `0012` and `ace-core/0017` were rebased (doc 19). Only `ntoskrnl.exe`, `rundll32.exe`, `wdfldr.sys` and `nsi.dll` are
shipped from it, so the `kernel32`, `ntdll`, `wintrust` and `win32u` patches there have no effect
in the patcher (FineWine's runtime uses them: it applies this series first, without the two
`kernel32` hacks and `misc/0011`, which Wine 12 has). See "CrossOver variants" in
[`patcher-app/README.md`](../patcher-app/README.md#crossover-variants-x64-and-arm-experimental)
and [19-arm-wine-11.21.md](../docs/project-information/19-arm-wine-11.21.md).

Note that `stage1-macos/0010` to `0014` here are ARM-only patches; the same numbers mean different
patches in `x64/stage1-macos`.

| Patch | What it does | Origin |
|---|---|---|
| `stage1-macos/0000` | build fix (as x64) | FineWine |
| `stage1-macos/0008` | rundll32's helper window is not visible (as x64) | FineWine |
| `stage1-macos/0010` | `wdfldr.sys`: a loader stub for KMDF clients (ACE-CORE's ARM64 drivers import it) | FineWine |
| `stage1-macos/0011` | `ntoskrnl`: ignore trailing nulls in value key names | FineWine |
| `stage1-macos/0012` | `ntoskrnl`: fail imports ACE-CORE's ARM64 drivers use cleanly instead of aborting | FineWine |
| `stage1-macos/0013` | `ntoskrnl`: emulate reads of the kernel-mode shared data alias on aarch64 | FineWine |
| `stage1-macos/0014` | `nsi`: wait for cancelled change notifications | FineWine |
| `stage2-dwproton/ace-core/0003`–`0006`, `0015`, `0017` | as x64 | see x64 |
| `stage2-dwproton/misc/0008`–`0011` | as x64 | dw-proton |
| `winemac-shim/fwalpha.m` | the launcher's black margin, at run time | FineWine |

`stage1-macos/0010` to `0013` let ACE's ARM64 drivers start: a `wdfldr.sys` stub and `ntoskrnl` fixes.
`stage1-macos/0014` makes `CancelIPChangeNotify` wait for the cancelled request to finish; without it
the late status write corrupted freed memory in the game and crashed `GetAdaptersAddresses`. It goes
into `nsi.dll`, which is built as ARM64X from a second, `arm64ec,aarch64` build tree (doc 19).
See [17-arm-logo-freeze.md](../docs/project-information/17-arm-logo-freeze.md).

`winemac-shim/fwalpha.m` is the ARM version of `x64/stage1-macos/0009` (the launcher's black margin).
CrossOver ARM's `winemac.so` can't be rebuilt, so this library applies the same change at runtime,
for both the Metal and the OpenGL drawing paths, and the patcher adds a load command for it to
`winemac.so`. `patches/x64/moltenvk` also serves ARM: the ARM payload carries an arm64 build. See
[16-launcher-black-margin.md](../docs/project-information/16-launcher-black-margin.md).

---

# FineWine runtime series

## `runtime/` — FineWine's own Wine runtime

Applied by `scripts/build-finewine-runtime.sh apply` to upstream Wine 12.0-rc1 (`WINE_TAG` and
`WINE_COMMIT` in `finewine-sources.lock`), after the `patches/ARM` series minus three patches
(`SKIP_ARM_PATCHES`): the two x86-only `kernel32` hacks, which cannot be built as ARM64EC, and
`misc/0011`, which Wine has since 12.0-rc1. The runtime moved from Wine 11.21 to 12.0-rc1 on
2026-12-07; every patch kept its number, three were reworked and two dropped (see the end of the
list, and [54-wine-12-rebase.md](../docs/project-information/54-wine-12-rebase.md)).
Doc numbers below refer to [`docs/project-information/`](../docs/project-information/).

| Patch | What it does | Origin / upstream |
|---|---|---|
| `0001` | MSync: Mach-semaphore synchronisation (`WINEMSYNC=1`) | CrossOver 26.3 source (CodeWeavers) + this project's fixes |
| `0002` | run on a stock Mac: no x18, no memory below 4 GB | FineWine; reworked for Wine 12 |
| `0003` | writable and executable pages switched on demand | FineWine |
| `0004` | emulate reads of the shared data page | FineWine |
| `0005` | repair TEB accesses made through x18 | FineWine |
| `0006` | search `WINEDLLPATH` before the built-in directory | FineWine |
| `0007` | Direct3D 12 keeps working with DXMT's DXGI (`winedxgi.dll`) | FineWine; DXMT half is `dxmt/0001` |
| `0008` | wined3d reports an Apple GPU as what it is | FineWine |
| `0009` | vkd3d: `nvngx.dll` can record MetalFX work in a command list | FineWine |
| `0010` | report the GPU a prefix asks for | FineWine |
| `0011` | Game Mode: a program can run as a game | FineWine |
| `0012` | full screen in a Space or borderless; Metal HUD toggle | FineWine |
| `0013` | `<prefix>/.finewine-alive` held open (Force Shut Down) | FineWine |
| `0014` | do-nothing stand-in for 32-bit runtime setup programs | FineWine |
| `0015` | Chromium GPU compositing in the process that owns the window | FineWine |
| `0016` | zero partial host pages on decommit (16K pages) | FineWine |
| `0017` | programs go by their own name; tray icons in the menu bar | FineWine |
| `0018` | round corners for windows without a Mac title bar | FineWine |
| `0019` | export `macdrv_functions` for DXMT | FineWine |
| `0020` | step past addresses macOS will not map | FineWine |
| `0021` | a connected socket's real local port | FineWine |
| `0022` | Command-C/V/X/A/Z as the Control combinations | FineWine |
| `0023` | one switch for the Metal HUD | FineWine |
| `0024` | each program starts from a bundle of its own name | FineWine |
| `0025` | a display with a camera housing is the part below it | FineWine |
| `0026` | DXMT views survive paints; blur-behind transparency | FineWine (`x64/stage1-macos/0009`, `0010` for this Wine) |
| `0027` | ARM64EC stack walks stop at the real frames | FineWine (source form of the patcher's `ArmNtdllFix`) |
| `0028` | `pipe2()` only where macOS has it | FineWine (`x64/stage1-macos/0012`) |
| `0029` | Chinese, Japanese and Korean text with the Mac's fonts | FineWine |
| `0030` | the Dock shows a program's largest icon as a Mac app icon | FineWine |
| `0031` | jump past macOS mappings when looking for free memory | FineWine |
| `0032` | a program's bundle carries its icon for Game Mode | FineWine |
| `0033` | re-read the displays on activation only when they changed | FineWine |
| `0034` | memory log (`FINEWINE_MEMORY_TRACE`) | FineWine |
| `0035` | commit the ARM64EC code map as it is read | FineWine |
| `0036` | zero pages from a file (`FINEWINE_ZERO_PAGES`) | FineWine |
| `0037` | switch to commit the code map whole | FineWine; changed for Wine 12 |
| `0038` | report hardware GPU scheduling | FineWine |
| `0039` | a stand-in under the Windows file name for Discord | FineWine |
| `0040` | MetalFX upscaling menu switch and render size | FineWine |
| `0041` | playback follows the Mac's output device | FineWine |
| `0042` | Steam's client library redirected to the bridge to the Mac's Steam | FineWine, after Proton's Wine |
| `0043` | 32-bit programs in a window above 4 GB | FineWine |
| `0044` | opengl32: 32-bit pointers, sizes and buffer offsets | FineWine |
| `0045` | 32-bit programs keep their address space to themselves | FineWine |
| `0046` | unmap a library whose imports fail; 32-bit Steam bridge | FineWine |
| `0047` | a display mode a program asks for is emulated in a Space | FineWine; partly upstream since Wine 12 (d9590c21) |
| `0048` | Vulkan for 32-bit programs | FineWine |
| `0049` | resolve a multisampled back buffer before the Vulkan blit | FineWine |
| `0050` | Direct3D 9 texture formats for the Vulkan renderer | FineWine |
| `0051` | whole-number vertex elements reach D3D9 shaders as floats on Vulkan | FineWine |
| `0052` | a sampler's largest mip level on Vulkan | FineWine |
| `0053` | the emulator's wait does not take a 32-bit program's wake-up | FineWine |
| `0054` | write-only OpenGL mappings copied by the range | FineWine |
| `0055` | MSync: shared page address hint | FineWine |
| `0056` | the Mac's open and save panels for file dialogs | FineWine |
| `0057` | what Honkai: Star Rail needs to start | ported from the Linux builds (DWProton) |
| `0058` | Proton's compatibility switches | Proton |
| `0059` | single-game cases from Proton's Wine | Proton |
| `0060` | the runtime's own GStreamer plugins | FineWine |
| `0061` | a key goes to the input method only when it takes it | FineWine |
| `0062` | timer overflow, IOSB store, flush buffers | MacGameFix, Siliconium |
| `0063` | dual-stack IPv4 socket options | MacGameFix |
| `0064` | no host credential is not a failure in `CredEnumerate` | MacGameFix |
| `0065` | functions games and launchers ask for | doc 36 |
| `0066` | what GPUI programs need to open a window | MacGameFix 0039, 0040 |
| `0067` | media source buffers are 2D buffers | MacGameFix |
| `0068` | D3D9Ex shared resource creation fails cleanly | MacGameFix |
| `0069` | rumble does not hold up the controller | Siliconium |
| `0070` | raw mouse movement for games | Siliconium; reworked for Wine 12 |
| `0071` | the gamma ramp comes back after Command-Tab | Siliconium |
| `0072` | the device's own buffer size | Siliconium |
| `0073` | a GPU's 32-bit memory size | Siliconium |
| `0074` | WIC conversions to 64bppRGBA | Siliconium |
| `0075` | `InternetGetConnectedState` does not scan every adapter | Siliconium |
| `0076` | a full-screen game comes back after Command-Tab | Siliconium |
| `0077` | full screen at the display's own resolution | Siliconium |
| `0078` | audio endpoints through SetupAPI | MacGameFix 0009, 0010 |
| `0079` | XAudio2 mastering voice on the device asked for | MacGameFix 0011 |
| `0080` | a wired DualSense and its speaker are one device | MacGameFix 0001-0003 |
| `0081` | D3D12/DXGI answers MacGameFix found games relying on | MacGameFix |
| `0082` | Windows Media reader samples report their length | FineWine |
| `0083` | VP9 decoder and WebM byte stream handler | MacGameFix |
| `0084` | Bluetooth DualSense shown as wired | MacGameFix 0004, 0005, 0030 |
| `0085` | XInput rumble and trigger effects on a DualSense | MacGameFix 0006-0008 |
| `0086` | DualSense Edge audio as a DualSense's | MacGameFix 0012 |
| `0087` | DualSense shown as a DualShock 4 | MacGameFix 0013 |
| `0088` | trigger effects in place of the game's; rumble flag 0x02 | MacGameFix 0014, 0016 |
| `0090` | vkd3d-shader: fx_2_0 effects with compiled shaders and samplers | FineWine |
| `0091` | the default x64 program range is free at start | FineWine |
| `0092` | the CPU's ARM features from macOS | FineWine |
| `0093` | illegal-instruction bytes in the SEH trace | FineWine |
| `0094` | ARM64EC: x64 debug registers kept and read back | FineWine |
| `0095` | a second Vulkan driver (KosmicKrisp) per process | FineWine |
| `0096` | DXGI swap chains for vkd3d-proton queues | FineWine |
| `0097` | winevulkan: layered API properties reach the driver | FineWine (upstream bug) |
| `0098` | an overlay while shaders compile | FineWine |
| `0099` | FineWine's signed `nvngx.dll` trusted only when the prefix opts in | FineWine |
| `0100` | an OpenGL context freed on a Wine thread is not released again | FineWine (upstream bug) |
| `0101` | a fault on a non-Wine thread crashes instead of hanging | FineWine |
| `0102` | 32-bit network sends and receives find their buffers | FineWine |
| `0103` | message boxes and controls drawn as the Mac's | FineWine (doc 41) |
| `0106` | Burn's own children and Paradox's launcher stubs run for real | FineWine |
| `0107` | Windows menus as Mac menus | FineWine (doc 42) |
| `0108` | taskbar progress on the Dock icon; balloons as notifications | FineWine (doc 43) |
| `0109` | task dialogs, colour and font panels as the Mac's | FineWine (doc 43) |
| `0110` | live AppKit controls over Win32 controls (experimental) | FineWine (doc 44) |
| `0111` | tab controls as a Mac segmented control | FineWine (doc 41) |
| `0112` | combo box lists as Mac menus | FineWine (doc 42) |
| `0113` | a game's overlay program in the game's full-screen Space | FineWine (issue 135) |
| `0114` | input method text handled on the window's thread | FineWine, as CrossOver does it |
| `0115` | Windows-sized wheel steps without momentum | FineWine (doc 45) |
| `0116` | HDR swapchains and an HDR output on an EDR screen | FineWine (doc 46) |
| `0117` | shader overlay counts pipelines; detail setting | FineWine |
| `0118` | tell FineWine when macOS privacy refuses a folder | FineWine (doc 47) |
| `0119` | throttle `GetConnectivity` for DEATH STRANDING 2 | Valve 1729f00e (experimental_10.0 only) |
| `0120` | WebView2 startup on ARM64 | Proton |
| `0121` | Proton's H.264 decoder cases for four games | Proton |
| `0122` | `WINE_IGNORE_STARTUP_SHOW_WINDOW` | Proton |
| `0123` | a Steam game's volume root is not a mount point | Proton (CW bug 28091) |
| `0124` | spatial audio objects go inactive | Valve (CW bug 28119) |
| `0126` | a thread joined by the owner of its lock ends | FineWine |
| `0127` | a builtin loaded from a program folder finds its imports in system32 | FineWine |
| `0128` | DXGI swap chain methods take x64 hooks on ARM64EC | FineWine |
| `0129` | Lucida Console is a Mac monospaced font | after Proton 11.0-3 (Valve 138d30cc) |
| `0130` | Mac progress panels; the configuration update as one | FineWine (doc 55) |
| `0131` | `IProgressDialog` as a Mac progress panel | FineWine (doc 55) |
| `0132` | file operation confirmations as Mac alerts | FineWine (doc 55) |
| `0133` | Mono and Gecko installers as a Mac alert and progress panel | FineWine (doc 55) |
| `0134` | the program error dialog as a Mac alert | FineWine (doc 55) |
| `0135` | `ShellAbout` as a Mac alert | FineWine (doc 55) |
| `0136` | a program not answering at shut down as a Mac alert | FineWine (doc 55) |
| `0137` | Wine's own dialogs and programs in the Mac's system font | FineWine (doc 55) |
| `0138` | live Mac controls in Wine's own programs | FineWine (doc 55) |
| `0139` | Mac-looking tooltips in Wine's own programs | FineWine (doc 55) |
| `0140` | a key waits at most 250 ms for the Mac input method | FineWine (doc 35) |
| `0141` | ending a job holds each process while it ends the others | FineWine; upstream bug, still in 12.0-rc1 |
| `0142` | game windows type in English whatever the input source | FineWine |
| `0143` | a plain keyboard layout is never an input-method layout | FineWine |
| `0144` | raw mouse input from GameController only while it delivers | FineWine |
| `0145` | a program's bundle starts with FineWine's icon | FineWine |
| `0146` | a program macOS leaves inactive activates itself once | FineWine |
| `0147` | each program's bundle has its own identifier and starts with its own icon | FineWine |
| `0155-arm64ec` | supply exit thunks for implicit C runtime calls in nine Wine modules (doc 61) | FineWine |
| `0155-ntdll` | stop an ARM64EC exception search that repeats the same leaf frame | FineWine |
| `0156` | start fixed low-address x64 MinGW executables with recognizable startup tables | FineWine |
| `0157` | enforce mixed 4K page protections during concurrent accesses and notify FEX of data views | FineWine |
| `0158` | check x64 instructions without repeatedly faulting on a protected neighbour | FineWine |
| `0159` | skip empty MSync wakes, block instead of spinning on multi-object registration and let WaitAll take abandoned mutexes (restart the prefix before switching builds) | FineWine |
| `0160` | reduce mixed-page cache collisions and check individual x64 data reads | FineWine |
| `0161` | shorten single-object and address waits, spread independent locks across cache lines and avoid duplicate multi-wait notifications | FineWine |
| `0163` | read a native DLL's own version and resources when Wine has a builtin of its name | FineWine |
| `0164` | msi: set UPGRADINGPRODUCTCODE when removing an older product | FineWine |
| `0165` | end the Visual C++ redistributable with 0 when a newer runtime is installed (`FINEWINE_VCREDIST_STRICT=1` keeps 1638) | FineWine |
| `0166` | ole32: `RevokeDragDrop` refuses another process's window instead of releasing its pointer (Tauri/WebView2 launchers crashed) | FineWine |
| `0167` | ntdll: use `_longjmp` in `handle_syscall_fault` on macOS | FineWine |
| `0168` | ntdll: give `MEM_RESET` memory back to macOS by mapping fresh pages | FineWine |
| `0169` | winemac: Retina mode only when a display has Retina pixels (on 1x displays it quadrupled the pixels drawn and halved cursors; `FINEWINE_RETINA_ON_1X=1` keeps it) | FineWine |
| `0170` | ntdll: MAP_JIT code buffers for an x64 emulator on macOS, with a per-thread write scope (paired with fex 0024; `FINEWINE_JIT=0` turns it off) | FineWine |
| `0171` | winemac: publish the initial display mode atomically so a cold start cannot halve the Retina work area | FineWine |
| `0172` | win32u, winemac: keep a full-screen game's hidden or confined pointer off the Dock | FineWine |
| `0173` | winemac: keep the compact shader overlay off cache-only and short bursts | FineWine |
| `0174` | ntdll: acquire an idle SRW lock with one CAS and wake only armed thread-alert waiters | FineWine |
| `0175` | msync: skip the relative timeout clock read on an already mapped, ready event | FineWine |
| `0176` | msync: look up shared slots only as needed for non-alertable zero-time WaitAny polls | FineWine |
| `0177` | msync: check WaitAll polls during slot lookup and skip acquisition for manual events after rechecking | FineWine |
| `0178` | msync: try a mapped first event before reading the clock for a relative WaitAny | FineWine |
| `0179` | ntdll: skip repeated resets of the idle absolute threadpool timer | FineWine |
| `0180` | winemac, server: confine the pointer to the focused game and restore its lock on click | FineWine |
| `0181` | winemac: size a full-screen Space independently of the desktop menu bar | FineWine |
| `0182` | ntdll: promote interleaved mixed-page reads and avoid per-hit signal-mask calls on Apple silicon | FineWine |
| `0183` | win32u, winemac, server: recapture on a stationary click and center the hidden fullscreen camera | FineWine |
| `0184` | win32u, winemac: hide the resize frame around client-drawn captions | FineWine |
| `0185` | ntdll: keep low-fragmentation heap groups separate from ordinary allocations | FineWine |
| `0186` | winemac: pin the native pointer in a hidden fullscreen camera and recover across activation | FineWine |
| `0187` | winemac: hand off fullscreen focus before the first click after launch | FineWine |
| `0188` | ntdll: correlate long direct MSync waits with handled memory faults | FineWine |
| `0189` | ntdll: separate repeated mixed read faults from ineligible loads and alias fills | FineWine |
| `0193` | win32u: expose Mac system fonts to programs that read the Windows Fonts folder directly | FineWine |
| `0195` | winemac: a display attached after Wine started gets its original mode recorded, so Retina mode reports it in pixels (it was reported in points, and windows on it were half size) | FineWine |
| `0196` | ntdll: protect tracked views and count remapped zero pages on `MEM_RESET` | FineWine |
| `0197` | ntoskrnl: report the current thread's owning process, PID and user TEB | DWProton port |
| `0198` | ntoskrnl, server, ntdll, wow64: enumerate loaded driver images in both system module lists | DWProton port, reworked for Wine 12 |
| `0199` | ntoskrnl, ntdll, wow64: keep data section views alive while locked MDLs alias them | DWProton behavior, reworked for Wine 12 |
| `0200` | ntoskrnl: return referenced lower and base devices from an attachment stack | FineWine |
| `0201` | ntoskrnl: query file information using a file object or a device request | FineWine |
| `0202` | services, winedevice: select the driver host from the PE machine type on ARM64 | FineWine |
| `0203` | ntoskrnl: open ordinary files with `IoCreateFileSpecifyDeviceObjectHint` and a NULL hint | FineWine |
| `0204` | ntdll, ntoskrnl: share generic AVL table operations, including kernel Full lookup and insertion | FineWine |
| `0205` | server: route concurrent Mach port messages to the sending thread without blocking other clients | FineWine |
| `0206` | ntoskrnl: select the file's base device and the top of its associated stack | FineWine |
| `0207` | ntoskrnl, services: release failed driver loads and report refused driver stops | FineWine |
| `0208` | server, ntoskrnl, HTTP and HID drivers: separate last-handle cleanup from final device file close | FineWine |
| `0209` | ntoskrnl, server: open named devices in the calling driver host with `IoGetDeviceObjectPointer` | FineWine |
| `0210` | ntoskrnl, sechost: reserve driver names through startup and unload, and separate driver stops from Win32 dispatcher exit | FineWine |
| `0211` | wdfldr, ntoskrnl: load a registered framework in the driver host and bind clients to its callbacks | FineWine, registry layout from DWProton |
| `0212` | wdfldr: trace framework lookup separately from provider binding | FineWine |
| `0213` | ntoskrnl: report driver startup failures in the stopped service status | FineWine |
| `0214` | ntoskrnl: allocate and look up client extensions on the driver object | FineWine |
| `0215` | ntoskrnl: trace image load failures and actual DriverEntry calls and returns | FineWine |
| `0216` | wdfldr: distinguish invalid client requests from registry lookup failures | FineWine |
| `0217` | ntoskrnl: map processor numbers, restore nested group affinities and synchronize processor broadcasts | FineWine |
| `0218` | ntoskrnl: support nonblocking guarded mutex acquisition and track guarded regions per thread | FineWine |
| `0219` | ntoskrnl: transfer a final deferred object reference to a worker | FineWine |
| `0220` | wdfldr: expose the standard loader and diagnostic query interfaces | FineWine |
| `0221` | wdfldr, ntoskrnl, server: open the registering provider's control device and close it before unload | FineWine |
| `0222` | kernel32: support thread profiling queries and hardware counter profiles | FineWine |
| `0223` | riched20: read explicit UTF-8 RTF and show saved field results | FineWine |
| `0224` | ntoskrnl: driver-specific keys, image paths, framework startup queries, fast mutexes and deferred calls | FineWine, informed by TUR |
| `0225` | ntoskrnl, server: enforce device DACLs, class settings and exclusive opens before dispatch | FineWine |
| `0226` | ntoskrnl, hal: track logical IRQL across locks, DPCs and processor broadcasts | FineWine |
| `0227` | server, ntdll, ntoskrnl: measure sleep bias and report interrupt times in 100 ns units | FineWine |
| `0228` | ntoskrnl: honor driver file creation context or fail before touching the file | FineWine |
| `0229` | ntoskrnl, winedevice: trace service STOP, driver unload and host shutdown separately | FineWine |
| `0230` | ntoskrnl: waitable executive timers, queued callbacks and deletion after callback completion | FineWine |
| `0231` | services: distinguish driver and host STOP requests, status reports and process exit cleanup | FineWine |
| `0232` | ntoskrnl: set DO_DEVICE_INITIALIZING on new device objects so KMDF can create the default queue | FineWine |
| `0233` | ntoskrnl, ddk: size MDLs with pointer-sized page entries and support partial I/O buffers | FineWine |
| `0234` | msvcrt: read FH4 exception descriptors with basic block transformation flags and full-width compact integers | FineWine |
| `0235` | ntoskrnl, ddk: implement coalescable WDM timers, read signal state and queue timer DPCs | FineWine |
| `0236` | ntdll: honor a strict deadline inserted inside a threadpool timer window | FineWine |
| `0237` | ntoskrnl, ddk: implement IoSetCompletionRoutineEx, propagate pending and select callbacks by current IRP status | FineWine |
| `0238` | ntoskrnl, ddk: track thread activity IDs, IRP activity IDs and per-request wake marks | FineWine |
| `0239` | ntoskrnl, ddk: map a device object to a stable 32-bit WMI provider ID | FineWine |
| `0240` | server: optionally trace termination requests separately from final process exit codes | FineWine |
| `0241` | cfgmgr32: size and terminate ANSI and Unicode device interface lists in the caller's encoding | FineWine |
| `0242` | ntoskrnl, ddk: enumerate registered device interfaces by class, PDO and enabled state | FineWine |
| `0243` | ntoskrnl, ddk: deliver and drain local device interface notifications, defer activation until PnP start succeeds | FineWine |
| `0244` | server, ntoskrnl, mountmgr: forward device-relative names at CREATE and reject unresolved raw-volume children | FineWine |
| `0245` | server, ntoskrnl, ntdll, wow64: query the driver for the name of an open device file | FineWine |
| `0246` | ntoskrnl, server, ddk: deliver file-target notifications and service nested I/O within a driver host | FineWine |
| `0247` | ntoskrnl: query WOW64 and debug-port state for the referenced process, including native ARM64 | FineWine, after DWProton |
| `0248` | services: track independently reported nested driver instances across host shutdown | FineWine |
| `0249` | ntoskrnl, ddk: track bug-check reason callback registration and removal in the supplied record | FineWine |
| `0250` | ntoskrnl, ddk: implement shared and exclusive executive push locks, including try-acquire | FineWine |
| `0251` | ntdll: compare a known service notification code on request without logging the message or code | FineWine |
| `0252` | ntoskrnl, ddk: set one parameter in an absolute audit array without reporting an event | FineWine |
| `0253` | ntoskrnl: trace device and driver lookups, request dispatch and I/O completion separately | FineWine |
| `0254` | ntoskrnl, ddk: reject duplicate device links and trace device registration and link publication | FineWine |
| `0255` | server: trace unresolved file-object names and the last open stage for driver devices on request | FineWine |
| `0256` | server: resolve `\GLOBAL??` and `\??` to the same DOS device directory | FineWine |
| `0257` | ntoskrnl, ddk: set synchronous and alertable file flags from the open mode | FineWine |
| `0258` | server, ntoskrnl: preserve device-relative paths in link targets and local CREATE replies | FineWine |
| `0259` | server: distinguish missing DOS links, device names and pipe names in opt-in traces | FineWine |
| `0260` | server, ntdll, ntoskrnl: deliver CREATE disposition, file attributes and the actual completion result | FineWine |
| `0261` | server: report unresolved DOS drive letters separately from other DOS names | FineWine |
| `0262` | ntdll: resolve ordinary native volume file opens through an existing, verified DOS mapping | FineWine |
| `0263` | kernelbase: handle large DOS-device query buffers and long directory entries | FineWine |
| `0264` | server, ntdll, kernelbase: defer CREATE handle inheritance, preserve informational success and reserve cleanup | FineWine |
| `0265` | server, ntdll: scope temporary volume handles to the opening thread and distinguish missing paths | FineWine |
| `0266` | server, ntdll: count live process handles and enforce query access | FineWine |
| `0267` | ntdll, wow64: open existing files under `\SystemRoot` and query their attributes | FineWine |
| `0268` | ntdll: deliver completion packets after successful inline overlapped file locks | FineWine |
| `0269` | wow64, ntdll: keep DriverStore in the native file-system view | FineWine |
| `0270` | services: preserve dependencies on unrelated updates and reject starts of deleted services | FineWine |
| `0271` | services: use the native DriverStore exception when selecting a driver host | FineWine |
| `0272` | ntdll: avoid sharing conflicts on intermediate path components | FineWine |
| `0273` | ntoskrnl: own kernel-built buffered control requests through final completion | FineWine |
| `0274` | winegstreamer: opt in to system-memory video output for Unreal Engine | winevideo, adapted for FineWine |

Not in the folder: `0089` (never used), `0104` and `0125` (upstream in Wine 12), `0105` (folded into `0015`).

### Runtime patch details

- `0001-msync-mach-semaphore-synchronization.patch` adds MSync as the macOS implementation of
  Wine's in-process synchronisation interface. The code comes from the Wine tree CodeWeavers
  publishes for CrossOver 26.3 (LGPL-2.1-or-later), with this project's fixes, moved from Wine
  11.0 to 11.21 and then to 12.0-rc1. It changes the server protocol, so the script runs `tools/make_requests` after
  applying. With `WINEMSYNC=1` a prefix boots and the server reports MSync running.
- `0002-macos-arm64-run-without-x18-or-low-memory.patch` lets Wine start on a stock Mac. macOS
  clears register x18 (where Windows on ARM keeps the TEB) and gives an ARM64 process no memory
  below 4 GB unless it holds an Apple-issued entitlement. The patch reads the TEB from
  thread-specific data slot 6 instead, moves the shared data page to `0x17ffe0000`, and links
  the loader with macOS's default layout. It covers code built from this tree only. Reworked
  for Wine 12, which has macOS ARM64 support of its own that needs Apple's entitlement:
  upstream's path is kept behind `WINE_MACOS_ARM64_ENTITLED`, which is never defined (doc 54).
- `0003-ntdll-writable-and-executable-pages-on-macos-arm64.patch` makes
  `PAGE_EXECUTE_READWRITE` memory work. macOS will not map ordinary memory writable and
  executable at once, so such a page is switched between the two on demand. Programs that
  generate code at run time, which includes any x64 emulator, need this.
- `0004-ntdll-emulate-reads-of-the-shared-data-page-on-macos.patch` handles code that still
  reads the Windows shared data page at `0x7ffe0000` (third-party ARM64 programs, and x64
  programs under FEX): the fault handler performs the read from the page's real location.
- `0005-ntdll-repair-teb-accesses-made-through-x18-on-macos.patch` repairs TEB accesses made
  through x18 by code not built from this tree: prebuilt toolchain start-up code linked into
  DLLs, compiler-generated thread-local accesses, and third-party ARM64 programs.
- `0006-ntdll-search-winedllpath-before-the-built-in-directory.patch` lets a DLL folder named in
  `WINEDLLPATH` replace Wine's built-in DLLs, which is how a prefix selects DXMT.
- `0007-d3d12-winedxgi-keep-direct3d-12-working-with-another-dxgi.patch` keeps Direct3D 12
  (vkd3d on MoltenVK) working in a prefix that has DXMT selected. It builds Wine's DXGI a second
  time as `winedxgi.dll`, which DXMT never replaces, and has Direct3D 12 use it.
- `0008-wined3d-report-an-apple-gpu-as-what-it-is.patch` makes Wine's built-in Direct3D report
  an Apple GPU by its real name ("Apple M3"), Apple's vendor id and half the shared memory,
  instead of a placeholder NVIDIA card. These are the values DXMT reports.
- `0009-vkd3d-let-nvngx-record-metalfx-work-in-a-command-list.patch` gives Direct3D 12 two
  private data GUIDs through which `nvngx.dll` gets a texture's VkImage and records DLSS work
  in a command list, to be carried out by MoltenVK as MetalFX.
- `0010-wined3d-win32u-report-the-gpu-a-prefix-asks-for.patch` lets a prefix have the GPU
  reported as another one, by name and PCI ids (an NVIDIA GeForce RTX 5080, for games that only offer DLSS
  on NVIDIA).
- `0011-loader-ntdll-win32u-let-a-program-run-as-a-game-for-game-mode.patch` is the runtime's
  half of macOS Game Mode: the loader works from inside the app bundle that says it is a
  game, a variable picks that copy of the loader for a program and its children, and using
  Vulkan or Direct3D 12 leaves a marker by which FineWine learns that a program renders.
- `0012-winemac-full-screen-like-mac-games-and-a-metal-hud-toggle.patch` lets a full-screen
  window live in a macOS full-screen Space of its own, or stay a borderless window on the
  desktop, instead of being raised above the menu bar; and adds a View menu and Option-F12 to
  show and hide Metal's performance overlay.
- `0013-ntdll-keep-a-file-in-the-prefix-open-so-its-processes-can-be-found.patch` makes every
  Wine process hold `<prefix>/.finewine-alive` open, so that a frozen program can be traced to
  its prefix and ended (Force Shut Down). `ps` cannot do it: Wine overwrites a process's
  arguments and environment with its Windows command line.
- `0014-ntdll-run-a-do-nothing-program-in-place-of-32-bit-runtime-setup-programs.patch`: written
  when the runtime could not run 32-bit Windows programs, and kept because the runtime has those
  libraries already. When a program starts the 32-bit setup program of the Visual C++ or DirectX runtime
  (`vc_redist*`, `vcredist*`, `dxsetup`, `dxwebsetup`, `directx_*`, `ue4prereqsetup*`,
  `ueprereqsetup*`), a built-in program that does nothing and succeeds runs in its place, so
  the installer that started it carries on. Other 32-bit programs run (0043), and so do Burn's own
  children (0106).
- `0015-kernelbase-keep-chromium-gpu-composition-in-the-window-owner.patch`: CEF, Electron
  and NW.js get `--in-process-gpu --disable-direct-composition`. DXMT presents in the process
  that owns the window, without Windows DirectComposition. GPU compositing stays available.
  Detection uses the loaded engine, not the game's name. Helpers and `--type=` children keep
  their arguments. `FINEWINE_CHROMIUM_FLAGS` replaces the defaults; `none` adds nothing.
  Tests: `tests/runtime/chromium.c` and `tests/runtime/cmdline.c`.
- `0016-ntdll-zero-partial-host-pages-when-memory-is-decommitted.patch`: memory that is
  decommitted and committed again must read as zeroes; with the Mac's 16K pages the 4K pages at
  the ends of a range kept their contents, and Chromium's JavaScript engine crashed on them.
- `0017-winemac-programs-go-by-their-own-name-and-tray-icons-show-in-the-menu-bar.patch`: macOS
  calls a program by its own name (the one FineWine lists it under, else its version
  information, else its file name) in the menu bar, Dock and app switcher, where it said "wine";
  and notification-area ("tray") icons are menu bar items again (they were made with a custom
  view, which macOS no longer shows).
- `0018-winemac-round-the-corners-of-windows-without-a-mac-title-bar.patch`: borderless app
  windows (launchers, games in a window) get a Mac window's round corners; not full-screen,
  small or self-shaped ones. `FINEWINE_ROUNDED_WINDOWS=0` turns it off.
- `0019-winemac-give-dxmt-the-interface-it-presents-through.patch`: exports the
  `macdrv_functions` structure DXMT looks up to put its Metal view into a window. Without it
  no Direct3D 10 or 11 program could present ("Failed to create metal view").
- `0020-ntdll-step-past-addresses-macos-will-not-map.patch`: a search for free memory "above
  4 GB" stopped at its first step, because macOS refuses everything below the program's own
  image with an error Wine took for out of memory.
- `0021-server-report-a-connected-socket-s-real-local-port.patch`: `getsockname()` on a socket
  that was connected without being bound returned port 0 on macOS. libcurl's loopback socket
  pair check then failed, and with it every name lookup of a Unity game.
- `0022-winemac-command-c-v-x-a-z-as-the-control-combinations.patch`: the Mac's copy, paste,
  cut, select-all and undo chords reach Windows programs as Control with the key.
  `FINEWINE_COMMAND_SHORTCUTS=0` turns it off.
- `0023-winemac-one-switch-for-the-metal-hud.patch`: the system's Metal HUD menu item, View >
  Show/Hide Metal HUD and the shortcuts (Control-Command-H, Option-F12) are one switch; the
  system's item did nothing before, once the layers had a HUD setting of their own.
- `0024-ntdll-winemac-start-each-program-from-a-bundle-of-its-own-name.patch`: the Dock labels a
  program with the name of the app bundle its executable is in, so every program said "wine" or
  "FineWine Game" there whatever `0017` told the rest of macOS. A program is now started through
  a small bundle of its own name in the prefix (`.finewine-apps/<game or program>/<name>.app`: a
  link to the loader and the loader's Info.plist under that name). The name is worked out before
  the program starts and handed to it in `FINEWINE_PROCESS_NAME`. Windows' own programs keep the
  plain loader. `FINEWINE_DOCK_NAMES=0` turns it off.
- `0025-winemac-a-display-with-a-camera-housing-is-the-part-below-it.patch`: with full-screen
  windows in a Space of their own, a display with a camera housing is reported without the rows
  the housing is in (3024x1898 on a 14-inch MacBook Pro) and Windows' screen coordinates start
  below them. A game that sizes its window to "the display" then fits its Space exactly; before,
  the bottom of the picture was cut off and clicks landed 33 points low.
  `FINEWINE_KEEP_CAMERA_ROWS=1` turns it off.
- `0026-winemac-dwmapi-show-what-dxmt-draws-in-windows-that-also-paint-and-keep-their-transparency.patch`:
  two fixes for launcher windows drawn with Direct3D through DXMT. A window that was also
  painted the ordinary way (Qt fills its window once) had DXMT's view hidden for good and stayed
  white; DXMT's views are no longer hidden by a paint. And a translucent window that asks
  Windows' compositor to honour its alpha (`DwmEnableBlurBehindWindow`) had its see-through
  margin drawn black; dwmapi marks such windows and the Mac driver makes them and their Metal
  layer non-opaque. The second is `patches/x64/stage1-macos/0009` and `0010` done for this Wine.
- `0027-ntdll-arm64ec-stop-stack-walks-that-leave-the-real-frames.patch`: the source form of the
  patcher's `ArmNtdllFix` for CrossOver ARM. `RtlWalkFrameChain` stops where there is no unwind
  data (as the x86_64 version does), and `RtlIsEcCode` no longer reads past its bitmap for a
  junk address. Without them Arknights: Endfield hung at its logo, its main thread walking the
  stack for IL2CPP for good.
- `0028-ntdll-msv1_0-use-pipe2-only-where-macos-has-it.patch`: the same as
  `x64/stage1-macos/0012` for this Wine, plus the two calls in `msv1_0`.
- `0029-win32u-dwrite-chinese-japanese-and-korean-text-with-the-mac-s-own-fonts.patch`: Chinese,
  Japanese and Korean text drew as empty boxes in every font, through GDI and DirectWrite
  (Chromium launchers), because Wine's font links and DirectWrite's fallback name Windows' and
  Linux's CJK fonts. `wine.inf` now maps the Windows names ("MS Gothic", "Microsoft YaHei",
  "PMingLiU", "Malgun Gothic", ...) to the Mac's own fonts (Hiragino, Songti, Heiti, Apple SD
  Gothic Neo) under `HKCU\Software\Wine\Fonts\Replacements`, which both read. The links then
  resolve, and are picked by the ANSI code page when MS Shell Dlg is set to a font they are not
  keyed on. DirectWrite falls back to the Windows names too, and matches a region locale
  ("zh-CN") to the mappings for its script ("zh-Hans"). Checked by `tests/runtime/cjk.c`.
- `0030-winemac-the-dock-shows-a-program-s-largest-icon-drawn-as-a-mac-app-icon.patch`: only one
  picture of a program's icon ever reached the Dock (Wine read the icon list off the program's
  stack after reusing it), 16 pixels as often as 256; now every size does. A window's icon
  replaces the program's when it is larger: a whole group from whichever module it was loaded
  from, or the icon itself if it was made at run time. Wine's stand-in logo for windows without
  an icon never does. The icon is drawn on Apple's icon grid, the rounded square of a Mac app
  icon: a square picture fills it, any other shape stands on a light plate.
  `FINEWINE_MAC_ICONS=0` turns the drawing off. Checked by `tests/runtime/app-icon.c`.
- `0031-ntdll-jump-past-macos-mappings-when-looking-for-free-memory.patch`: the search for free
  address space jumps past macOS's own mappings instead of stepping through them 64K at a time
  (creating 300 x64 threads: 420 s to 0.2 s). Checked by `tests/runtime/threads.c`.
- `0032-winemac-a-program-s-bundle-carries-its-icon-for-game-mode.patch`: the program's bundle in
  the prefix gets the icon as `AppIcon.icns`, which is what Game Mode's menu and notice show.
- `0033-winemac-read-the-displays-again-on-activation-only-when-they-changed.patch`: switching
  to a Wine program made Wine read every display again (modes, EDID, GPUs, registry keys) on the
  program's message thread, 2.4 seconds in a game. Now only when the displays differ from what
  Wine was last told. `FINEWINE_DISPLAY_RESYNC=always` brings the old behaviour back. Checked by
  `tests/runtime/idle-window.c` with `activate.swift` (`FINEWINE_TEST_ACTIVATE=1`).
- `0034-ntdll-a-memory-log-for-a-running-program.patch`: `FINEWINE_MEMORY_TRACE=<folder>` makes
  each process write `<program>-<pid>.log` there: every memory operation of 8 MB or more
  (`FINEWINE_MEMORY_TRACE_MIN`) with its thread and likely callers, and totals with the footprint
  every five seconds. FineWine's "Play with Memory Log" sets it. Checked by
  `tests/runtime/memtrace.c`.
- `0035-ntdll-commit-the-arm64ec-code-map-as-it-is-read-on-macos.patch`: Wine's map of which
  pages hold ARM64EC code is 4 GB and was committed in full, read-only. On macOS a page that is
  read becomes real memory, so a program that reads through its committed memory paid for all
  of it (3.6 GB in Arknights: Endfield). The map now starts reserved and a page is committed
  when it is first read. Tested by `tests/runtime/scan-memory.c` together with fex 0005. Threads that
  fault on the same page at once all get through (`tests/runtime/code-map-race.c`; the first
  version of this patch crashed there).
- `0036-ntdll-zero-pages-for-macos-behind-a-switch.patch`: with `FINEWINE_ZERO_PAGES=1`,
  memory from NtAllocateVirtualMemory and thread stacks is backed by private mappings of one
  32 MB file of zeroes instead of anonymous memory, so reading memory that was never written
  costs nothing, as on Linux. The first write to a page is about 1 µs slower. On by default
  in FineWine prefixes (PrefixSettings); can be toggled off if a program misbehaves.
- `0037-ntdll-a-switch-to-commit-the-arm64ec-code-map-whole.patch`: `FINEWINE_EAGER_CODE_MAP=1`
  commits the map whole again, as before `0035`. Costs up to 4 GB; for finding a fault only.
  Since Wine 12, which allocates a view's page protection table only when the view is committed,
  this patch also makes the lazy map of 0035 allocate its table when it is reserved (one byte
  per page, about 256 KB); without it every x64 program crashed at start (doc 54).
- `0038-win32u-report-hardware-gpu-scheduling.patch`: `D3DKMTQueryAdapterInfo` answers
  `KMTQAITYPE_WDDM_2_7_CAPS` with hardware GPU scheduling on, which Streamline reads before
  frame generation is offered.
- `0039-winemac-a-stand-in-under-the-windows-file-name-so-discord-finds-the-game.patch`: Discord
  finds a game by the file name of a running app that is not in a bundle and has a window. A
  program here runs from a bundle of its own name, so the Mac driver starts
  `finewine-presence` (`runtime-extras/presence-helper`) next to it under the Windows file
  name: no Dock icon, one clear pixel of window, gone when the program ends.
  `FINEWINE_GAME_PRESENCE=0` turns it off.
- `0040-winemac-win32u-a-menu-switch-for-metalfx-upscaling-and-a-render-size.patch`: View >
  MetalFX Upscaling (Control-Command-U) switches upscaling while a program runs.
  `FINEWINE_RENDER_SCALE=<percent>` makes programs see a smaller screen through Wine's display
  mode emulation, so games draw fewer pixels and MetalFX upscales; sizes are snapped to ones
  Wine's 16-bit scaling fractions can hold.
- `0041-winecoreaudio-playback-follows-the-mac-s-output-device.patch`: a playback stream opened on
  the Mac's output device moves to the new one when macOS changes it (headphones connected while
  a game runs), by getting a new audio unit there; its buffer and position are untouched.
  `FINEWINE_AUDIO_FOLLOW_OUTPUT=0` turns it off.
- `0042-ntdll-point-steam-s-client-library-at-the-bridge-to-the-mac-s-steam.patch`: a Steam
  game reaches Steam through `steamclient64.dll`, and there is no Windows Steam behind it on a
  Mac. With `FINEWINE_STEAM_BRIDGE` set (only FineWine's Steam tool sets it), loading a 64-bit
  `steamclient64.dll` that is not a Wine module loads Valve's bridge `lsteamclient.dll` (from
  Proton) instead, overwrites every export the two share with a jump to the bridge and makes the
  entry point return success. If the bridge cannot be loaded, the library loads as before. The
  same as Proton's Wine does, done in the loader. 0046 adds the 32-bit redirect.
- `0043-32-bit-programs-in-a-window-above-4-gb.patch` runs 32-bit Windows programs. macOS gives
  an ARM64 process no memory below 4 GB, so a 32-bit process's 4 GB are a window at 1 TB
  (`0x10000000000`, a multiple of 4 GB: a real address cut to 32 bits is the program's address).
  The memory manager places a 32-bit process's memory inside it and maps the shared user data
  page there a second time; `ULongToPtr`/`UlongToPtr` add the base in the 32-to-64 call layer
  (`wow64`, `wow64win`) and, through `include/basetsd.h` and `__wine_wow_window_base` exported
  by `ntdll.so`, in every library's Mac-side 32-bit thunks; pointer-carrying window messages
  and `NtUserCall…Param` codes are converted. The base is zero in every other process. Needs
  FEX patch 0011 and the i386 Windows side (`--enable-archs=arm64ec,aarch64,i386`). Write-up:
  [25-32-bit-programs-and-installers.md](../docs/project-information/25-32-bit-programs-and-installers.md).
- `0044-opengl32-32-bit-programs-pointers-sizes-and-buffer-offsets.patch`: Direct3D 9 and older
  (WineD3D's OpenGL renderer) and OpenGL from 32-bit programs. With 0043 the 32-bit thunks of
  the OpenGL call layer must tell addresses from numbers: a context the 32-bit side allocated
  is a pointer; sizes and offsets are not; and an argument that is an address or an offset into
  the bound buffer object (vertex array pointers, draw indices, pixel data) gets the base only
  while no buffer is bound. Changes the generated `unix_thunks.c` directly.
- `0045-ntdll-wow64-32-bit-programs-keep-their-address-space-to-themselves.patch`: found with
  Portal's "Out of memory". The 64-bit side's own allocations (the emulator's tables for each
  thread) were served from the 32-bit program's window, 150 to 500 MB a thread; only requests
  confined to the window are now. `VirtualAlloc2` from a 32-bit program with requirements that
  give no upper limit (mimalloc) gets the program's limit. And for every program: the physical
  memory size was counted in 16K pages and reported in 4K ones (24 GB shown as 6 GB).
- `0046-ntdll-a-library-whose-imports-fail-is-unmapped-steam-bridge-for-32-bit-games.patch`: a
  native library whose imports cannot be resolved was left mapped (so upstream); a Steam game
  that cannot load Steam's client library retries thousands of times, and a 32-bit one ran out
  of address space. It is unmapped now, with its thread-local slot released. Also the Steam
  redirect of 0042 for 32-bit games: `steamclient.dll` to the 32-bit `lsteamclient.dll`.
- `0047-win32u-winemac-wined3d-a-display-mode-a-program-asks-for-is-emulated-in-a-space.patch`:
  with full screen in a Space or as a borderless window, a program that sets a display mode
  (Direct3D 9 games in exclusive full screen do; Portal asks for 960x600) no longer changes the
  Mac's real mode: the mode is emulated and the picture brought to the size of the Space, by
  MetalFX for Direct3D 10/11 and Vulkan and by Wine's blit for OpenGL. For that the Mac driver
  gives Wine an OpenGL surface of the real size when Wine scales, WineD3D sizes its full-screen
  window in real pixels (programs that are not DPI aware got a window twice their screen), and
  a scaling ratio that does not fit 16 bits is shortened instead of asserting.
  `FINEWINE_EMULATE_MODES=0` turns the emulation off. Since Wine 12 the opengl.c and gdi.c parts
  are upstream (d9590c21) and only the win32u/winemac part is left (doc 54).
- `0048-win32u-winevulkan-vulkan-for-32-bit-programs.patch`: Vulkan in a 32-bit program. A
  command pool's handle (the address of the program's own structure) gets the base of the
  program's memory window, and mapped device memory is accepted when it lies inside that
  window instead of below 4 GB. With it Wine's Direct3D runs on its Vulkan renderer in 32-bit
  games (the prefix setting "Direct3D 9 and older on Vulkan"), and 32-bit Direct3D 12 starts.
- `0049-wined3d-a-multisampled-back-buffer-is-resolved-before-the-vulkan-swapchain-blit.patch`:
  WineD3D's Vulkan renderer presented an antialiased back buffer with a blit, which Vulkan
  does not allow from a multisampled image; on MoltenVK the window stayed black (Portal 2).
  It is resolved into a single-sample image first.
- `0050-wined3d-direct3d-9-texture-formats-the-vulkan-renderer-left-out.patch`: L8, A8L8, L16,
  X1R5G5B5, A2R10G10B10, X8B8G8R8, ATI1N and ATI2N in WineD3D's Vulkan format table, which the
  OpenGL renderer has and Direct3D 9 games use (Portal 2 drew garbage without them).
- `0051-wined3d-whole-number-vertex-elements-reach-direct3d-9-shaders-as-floats-on-vulkan.patch`:
  UBYTE4 and SHORT vertex elements are given to the Vulkan renderer's pipelines as SCALED
  formats for Direct3D 9 shaders, which read them as floats; as integer formats MoltenVK
  could not build the pipelines and the draws were lost (Portal 2's world).
- `0052-wined3d-the-largest-mip-level-of-a-sampler-on-vulkan.patch`: D3DSAMP_MAXMIPLEVEL and a
  texture's level of detail are applied by the Vulkan renderer's samplers; without it a game
  that streams its textures in was shown mip levels it had not filled yet (noise in Portal 2).
- `0053-ntdll-a-wait-of-the-emulator-does-not-take-the-wake-up-of-a-32-bit-program-s-wait.patch`:
  32-bit programs froze now and then with every thread waiting (Portal 2 at start). A thread
  has one alert flag; the emulator's own lock wait, 64-bit code on the program's thread, took
  the wake-up meant for the program's wait. The 64-bit wait now leaves alerts that are not
  its own and sets the flag again on the way out.
- `0054-opengl32-a-write-only-mapping-with-explicit-flushes-is-copied-by-the-range.patch`: a
  32-bit program gets a copy of a mapped OpenGL buffer; for the way WineD3D maps (the whole
  buffer, write-only, with the written ranges flushed) only those ranges are copied now, not
  the whole buffer in and out for every lock. About 16 times faster per lock in the benchmark.
- `0055-server-msync-the-address-a-shared-page-is-asked-for-at-is-set.patch`: MSync mapped
  its shared pages with an uninitialised address hint; now and then the kernel found no room
  above it, and the server crashed, leaving a game with a black window. The hint is 0.
- `0056-comdlg32-shell32-winemac-the-mac-s-open-and-save-panels-for-the-file-dialogs.patch`:
  a program that asks for a file or a folder (the item dialog, `GetOpenFileName` and
  `GetSaveFileName`, `SHBrowseForFolder`) gets the Mac's open or save panel in place of
  Wine's dialog, and Windows paths for what was chosen. Dialogs a program customises, hooks
  or gives a template stay Wine's. `FINEWINE_NATIVE_FILE_DIALOGS=0` turns it off. See
  `docs/project-information/32-mac-file-panels.md`.
- `0057-ws2_32-wintrust-what-honkai-star-rail-needs-to-start.patch`: for a program whose file
  is `StarRail.exe`, the first `connect` is refused and the first signature-catalogue lookup
  answers with success, the two special cases the Linux builds that run the game carry.
  Without them the game ends about ten seconds after it starts. `FINEWINE_STARRAIL_WORKAROUNDS`
  `=0` turns them off (a prefix setting), `=1` on for any program. Tested by
  `tests/runtime/starrail-start.c`; not tried with the game. Write-up:
  [`docs/project-information/24-steam-stand-in-for-hoyoverse.md`](../docs/project-information/24-steam-stand-in-for-hoyoverse.md).
- `0058-ntdll-ws2_32-proton-s-compatibility-switches.patch`: Proton's switches for programs
  that depend on a detail of Windows or the machine, under Proton's names: heap behaviour
  (`WINE_HEAP_DELAY_FREE`, `_ZERO_MEMORY`, `_TOP_DOWN`), a processor limit (`WINE_CPU_TOPOLOGY`,
  count only), `WINE_RAM_REPORTING_BIAS`, `WINE_DISABLE_SFN`, `WINE_BLOCK_HOSTS`, and
  `FINEWINE_HIDE_WINE_EXPORTS` (ntdll's Wine functions are not found by name; the runtime's own
  parts use two new names that stay). The app sets them for the games in Proton's table. Tested
  by `tests/runtime/compat-switches.c`. Write-up:
  [`docs/project-information/34-proton-features.md`](../docs/project-information/34-proton-features.md).
- `0059-single-game-cases-from-proton-s-wine.patch`: twelve places where Proton's Wine does
  something different for one game by its Steam app id, for thirteen games (VRChat, Far Cry 4,
  The Witcher 3, Skyrim Special Edition and others), in ntdll, xinput, gdiplus, d2d1, user32,
  rsaenh, ieframe, ddraw, d3d8, win32u and mshtml. The list and what was left out are in
  [`docs/project-information/34-proton-features.md`](../docs/project-information/34-proton-features.md).
- `0060-winegstreamer-the-runtime-s-own-gstreamer-plugins.patch`: the runtime now brings
  GStreamer (built by `scripts/build-finewine-deps.sh`, decoding through macOS's own decoders).
  Before GStreamer is initialised, winegstreamer points it at `<runtime>/lib/gstreamer-1.0`,
  found from its own location, turns off the separate plugin scanner and keeps the plugin
  list in the prefix. Tested by `tests/runtime/media.c`.
- `0061-imm32-win32u-winemac-a-key-goes-to-the-input-method-only-when-it-takes-it.patch`: with
  a Chinese input method selected on the Mac, imm32 claimed every key, so games got
  `VK_PROCESSKEY` instead of W/A/S/D (HoYoverse games, Palworld). Now a key goes to the input
  method only while it is open and only when macOS's input method takes it, decided before the
  program sees the key through a new driver call (`WINE_IME_PROCESS_KEY`, `pImeProcessKey`, driver
  version 111); English-mode typing goes through as plain keys. Also fixes the precedence bug in
  `macdrv_ActivateKeyboardLayout` and patch 0022 swallowing releases of keys it had not
  converted. Tested by `tests/runtime/ime-keys.c`. Write-up:
  [`docs/project-information/35-keys-with-a-chinese-input-method.md`](../docs/project-information/35-keys-with-a-chinese-input-method.md).
- `0062-ntdll-timer-overflow-iosb-store-flush-buffers.patch`: a relative timer close to
  -MAXLONGLONG no longer overflows in wineserver (from MacGameFix); the status of an
  asynchronous request is written and read without the ARM64 load/store-acquire/release that
  faults across 16 bytes (from MacGameFix, readers added here); NtFlushProcessWriteBuffers is
  done one thread at a time on macOS (a hang found by Siliconium). Tested by
  `tests/runtime/flush-buffers.c`. All of 0062 to 0072: [`docs/project-information/36-fixes-from-siliconium-and-macgamefix.md`](../docs/project-information/36-fixes-from-siliconium-and-macgamefix.md).
- `0063-ntdll-dualstack-ipv4-socket-options.patch`: `IP_TTL`, `IP_DONTFRAGMENT` and the
  multicast options on a dual-stack IPv6 socket are mapped to their IPv6 counterparts, which
  macOS accepts (Forza Horizon 6 online; from MacGameFix). `FINEWINE_DUALSTACK_IPV4_OPTIONS=0`
  turns it off. Tested by `tests/runtime/dualstack-sockopt.c`.
- `0064-advapi32-no-host-credential-is-not-a-failure-in-credenumerate.patch`: CredEnumerateW
  no longer fails when the Mac's keychain has nothing to add, so Xbox sign-in finds its device
  key and is not asked for at every start (Forza Horizon 6; from MacGameFix). Also fixes an
  overflow between its two passes and a NULL dereference in mountmgr for an exact name.
  Tested by `tests/runtime/cred-enumerate.c`.
- `0065-kernelbase-user32-cfgmgr32-functions-games-and-launchers-ask-for.patch`:
  `SetThreadIdealProcessorEx` (Embree), `FindPackagesByPackageFamily` (EA SPORTS FC 27),
  `GetPointerDevice` (2XKO) and the enumerator name of a device in cfgmgr32 (EA SPORTS FC 27).
  Tested by `tests/runtime/missing-functions.c`.
- `0066-dwrite-directmanipulation-what-gpui-programs-need-to-open-a-window.patch`:
  `IDWriteFontSet::GetMatchingFonts` by family, and Direct Manipulation viewports that can be
  set up, for GPUI programs (Zed, the Swofty launcher). From MacGameFix 0039 and 0040. Tested by
  `tests/runtime/dwrite-matching.c`.
- `0067-winegstreamer-media-source-buffers-are-2d-buffers.patch`: the media source's
  uncompressed video samples have 2D buffers, as on Windows (METAL GEAR SOLID: Peace Walker
  crashed; found by MacGameFix). Tested by `tests/runtime/media-2d-buffer.c`.
- `0068-d3d9-creating-a-shared-resource-fails-instead-of-returning-no-handle.patch`: a D3D9Ex
  request for a new shared resource fails with `D3DERR_NOTAVAILABLE` instead of returning
  D3D_OK and a NULL handle (Nioh, Nioh 2, Persona 5 Strikers crashed on the NULL; found by
  MacGameFix). `FINEWINE_D3D9_SHARED_FAIL=0` gives the old answer.
- `0069-xinput-winebus-rumble-does-not-hold-up-the-controller.patch`: XInputSetState records
  the vibration and a thread of xinput's own sends it, newest value first and stops at once;
  winebus.sys writes output reports without the device's lock. Controller input no longer
  waits for a rumble report over Bluetooth. From Siliconium. Tested by `tests/runtime/xinput-rumble.c`
  (without a controller).
- `0070-winemac-raw-mouse-movement-for-games.patch`: with `FINEWINE_RAW_MOUSE=1`, while a
  program hides the cursor the mouse is detached from it and moves go to the program as
  deltas, with AppKit's coalescing off, so aiming with a fast mouse stops stuttering. Always
  on: a click from before the last cursor warp no longer moves the cursor back (the jump when
  aiming and firing together), and on macOS 26 an invisible cursor replaces hiding it, which
  had lowered the frame rate. From Siliconium. Reworked for Wine 12, whose
  `macdrv_send_mouse_input` changed (doc 54); see also 0144.
- `0071-winemac-the-gamma-ramp-comes-back-after-cmd-tab.patch`: the last gamma ramp a program
  set is applied again when it becomes active or captures the displays (Call of Duty came back
  at half brightness after Command-Tab). From Siliconium. `FINEWINE_RESTORE_GAMMA=0` turns it off.
- `0072-winecoreaudio-the-device-s-own-buffer-size-when-it-is-longer-than-wine-s-period.patch`:
  the device's buffer size is asked for in the device's frames, not the stream's (a 48 kHz
  stream on a 44.1 kHz device asked for a longer block than its period), also after a move to
  another device (patch 0041); a stream whose device keeps a longer block gets that block as
  its period. From Siliconium. `FINEWINE_AUDIO_DEVICE_PERIOD=0` turns it off. Tested by
  `tests/runtime/audio-period.c`.
- `0073-win32u-the-32-bit-memory-size-of-a-gpu-is-cut-to-32-bits.patch`: a GPU's 32-bit
  `MemorySize` was cut with the Mac's 64-bit `ULONG_MAX` (0 for an exact multiple of 4 GB;
  Battle.net, Black Ops 4; Siliconium). Tested by `tests/runtime/gpu-memory-size.c`.
- `0074-windowscodecs-conversions-to-64bpprgba.patch`: 16bppGray converts to 64bppRGBA at full
  precision, and the support check asks the conversion it goes through (BO3 Mod Tools;
  Siliconium). Tested by `tests/runtime/wic-64bpp.c`.
- `0075-wininet-iphlpapi-internetgetconnectedstate-does-not-query-every-adapter-each-call.patch`:
  InternetGetConnectedState keeps its answer for a second instead of scanning every network
  adapter each call (Call of Duty: WWII online ran at 38 FPS against 65 offline; Siliconium).
  Tested by `tests/runtime/netstate.c`.
- `0076-winemac-a-full-screen-game-comes-back-after-command-tab.patch`: a window the program
  minimized before it was first active is restored when the user switches to it, and the
  Mac driver's other activation fault behind Siliconium's Command-Tab helper.
  `FINEWINE_ACTIVATION_FIXES=0` turns them off.
- `0077-winemac-full-screen-at-the-display-s-own-resolution.patch`: with
  `FINEWINE_NATIVE_DISPLAY_MODE=1` (prefix setting, off by default), a display in a scaled
  HiDPI mode is switched to the unscaled mode of the same size while a program is full screen
  on it, and back when it leaves full screen or is no longer active (from Siliconium; about
  twice the frame rate in Black Ops). Not tried by hand.
- `0078-setupapi-mmdevapi-audio-endpoints-listed-through-setupapi-and-the-container-id-as-text.patch`:
  audio endpoints are listed through SetupAPI with their container id, and
  `SPDRP_BASE_CONTAINERID` is text in the A function too (MacGameFix 0009, 0010). Tested by
  `tests/runtime/audio-endpoints.c`.
- `0079-xaudio2-a-mastering-voice-on-the-device-asked-for.patch`: `CreateMasteringVoice` plays
  on the device id it is given instead of always the default (MacGameFix 0011).
- `0080-winebus-winecoreaudio-mmdevapi-a-wired-dualsense-and-its-speaker-are-one-device.patch`:
  a DualSense on a cable and its audio output get the same container id, from the USB
  location id, so games find its haptics output (MacGameFix's engine patches 0001 to 0003).
- `0081-d3d12-dxgi-answers-macgamefix-found-games-relying-on.patch`: `QueryVideoMemoryInfo`
  fails for a node past 0 (an Unreal freeze), `D3D12CreateDevice` takes
  `D3D_FEATURE_LEVEL_1_0_CORE`, and Direct3D 12 resources have `ID3DDestructionNotifier`.
  Tested by `tests/runtime/d3d12-guards.c`.
- `0082-winegstreamer-the-windows-media-reader-s-samples-report-their-length.patch`:
  `INSSBuffer::GetLength` on a Windows Media reader sample was a stub, so a program that asks
  it after `GetBuffer` read every frame as 0 bytes. Found by `tests/runtime/media-wm.c`.
- `0083-winegstreamer-a-vp9-decoder-transform-and-a-webm-byte-stream-handler.patch`: a VP9
  decoder transform (`CLSID_MSVPxDecoder`) and `.webm`/`.mkv` byte stream handlers, for games
  that ask before they play (Ninja Gaiden 4; MacGameFix). Not registered for 32-bit programs,
  whose decoder transforms give no frames yet. Tested by `tests/runtime/media-vp9.c`.
- `0084-winebus-winecoreaudio-a-bluetooth-dualsense-shown-as-the-same-pad-on-a-cable.patch`:
  with `FINEWINE_DS_BLUETOOTH=wired` a Bluetooth DualSense is shown to games as the same pad on
  a cable, with a haptics output whose sound is sent to the pad over Bluetooth (MacGameFix 0004,
  0005, 0030). None of 0084 to 0088 was tried with a controller.
- `0085-winebus-hidclass-xinput-xinput-rumble-and-trigger-effects-on-a-dualsense.patch`:
  XInput rumble on a DualSense read through the raw HID bus, the pad as an XInput controller
  (`FINEWINE_DS_XINPUT=rumble|pad`), and trigger effects for games that set none
  (`FINEWINE_DS_TRIGGER_R2/L2`) (MacGameFix 0006 to 0008).
- `0086-winecoreaudio-a-dualsense-edge-shown-as-a-dualsense-has-a-dualsense-s-audio-device.patch`:
  with `FINEWINE_DS_EDGE=dualsense` an Edge's audio device also carries a DualSense's name
  (MacGameFix 0012).
- `0087-winebus-a-dualsense-shown-as-a-dualshock-4.patch`: with `FINEWINE_DS_PAD_AS=dualshock4`
  a DualSense is a USB DualShock 4 to games whose Sony code knows only that (Mortal Kombat 11;
  MacGameFix 0013).
- `0088-winebus-trigger-effects-in-place-of-the-game-s-and-rumble-flag-0x02-keeps-the-motors.patch`:
  the chosen trigger effects can replace a game's own (`FINEWINE_DS_TRIGGER_*_REPLACE=on`), and
  rumble flag 0x02 keeps the motors (MacGameFix 0014, 0016).
- `0090-vkd3d-shader-fx-2-0-effects-with-shaders-compiled-in-a-pass-and-samplers.patch`: Wine's
  effect compiler writes fx_2_0 effects with shaders compiled in a pass, sampler parameters and
  `Sampler[n]`/`Texture` states. GLDirect builds its pipeline from such effects and draws with
  it; run-time `.fx` files of Direct3D 9 games get the same. Tested by `tests/runtime/gl-on-d3d9.c`
  through GLDirect.
- `0091-loader-the-default-x64-program-range-is-free-when-a-program-starts.patch`: an x64
  program without relocations must load at 0x140000000, and macOS's allocator sometimes put a
  block of its own there before Wine started ("failed to create main module", c0000018; Call
  of Duty: Infinite Warfare, about one start in twenty). The loader now starts itself again
  when anything is mapped in 0x140000000-0x160000000, at most 16 times.
- `0092-ntdll-the-cpu-s-arm-features-from-macos-for-fex-and-programs.patch`: the ARM ID
  registers (`CP 4030` and the rest under `CentralProcessor`) are made from macOS's
  `hw.optional.arm.FEAT_*`; on macOS they were all 0. FEX then reported no SSE4.2, AES,
  PCLMULQDQ or SHA to x86 programs and did atomics with retry loops. FEAT_AFP is left out on
  purpose (FPCR switches at every x64/ARM64EC call cost 4-5x on calls). Tested by
  `tests/runtime/x86-features.c`.
- `0093-ntdll-the-bytes-of-an-illegal-instruction-in-the-seh-trace.patch`: with
  `WINEDEBUG=+seh`, illegal and privileged instruction exceptions also log the 16 bytes at the
  faulting address, for code that is only decrypted while it runs. A diagnostic only.
- `0094-ntdll-arm64ec-x64-debug-registers-are-kept-and-read-back.patch`: an x64 program's
  debug registers (Dr0-Dr3, Dr6, Dr7) are kept per thread, sanitized as Windows does, and read
  back through GetThreadContext and in exception contexts, kept in the thread's own TEB (no lock);
  before, a write reported success and read back zeros. Exception contexts also carry CONTEXT_SEGMENTS and CONTEXT_DEBUG_REGISTERS, as
  on Windows. They do not fire (as under Rosetta). Found needed for Call of Duty: Infinite
  Warfare, whose copy protection writes and checks them. Test: `tests/runtime/debug-registers.c`.
- `0095-win32u-winemac-a-second-vulkan-driver-chosen-per-process.patch`:
  `FINEWINE_VULKAN_DRIVER=kosmickrisp` makes a process use KosmicKrisp, Mesa's Vulkan driver on
  Metal (macOS 26 and later), in place of MoltenVK; unset, empty or `moltenvk` is MoltenVK
  exactly as before. win32u drives the driver through its ICD entry points, without the Vulkan
  loader, from `<runtime>/lib/kosmickrisp/libvulkan_kosmickrisp.dylib` (or
  `FINEWINE_VULKAN_DRIVER_PATH`, for tests). A driver that is missing or does not load gives
  one error line and MoltenVK; a line "finewine: Vulkan driver: KosmicKrisp" (or MoltenVK)
  says which one the process got. winemac accepts the driver's surface extension, and one
  win32u call that used a Vulkan 1.1 name on a 1.0 instance uses the extension's name. The
  driver must be the same for every process of a prefix, and `FINEWINE_DLSS` must not be set
  with KosmicKrisp. See docs/project-information/37 and the `kosmickrisp/` section below.
- `0096-dxgi-swap-chains-for-vkd3d-proton-queues.patch`: vkd3d-proton ships no DXGI, and a
  swap chain for one of its command queues can only be made through an interface the queue
  answers (`IDXGIVkSwapChainFactory`). Wine's DXGI did not know it and called Wine's own vkd3d
  on a foreign object. `CreateSwapChainForHwnd` now asks for that interface first and wraps
  the presenter it gets in an `IDXGISwapChain4` (new `vkd3d_proton_swapchain.c`): back
  buffers, presents, resizing, frame latency and its waitable object, colour space and frame
  statistics go to the presenter; full-screen state goes through wined3d's swap chain state,
  so FineWine's display mode emulation applies. Every other device takes the path it took
  before. The same sources build `winedxgi.dll`, so it works behind DXMT's DXGI too. Tested by
  `tests/runtime/d3d12-clear.c` with both; full-screen mode has not been run.
- `0097-winevulkan-the-vulkan-properties-inside-a-layered-api-entry-reach-the-driver.patch`:
  a program that asks a Vulkan driver what it is layered on (VK_KHR_maintenance7, with
  `VkPhysicalDeviceLayeredApiVulkanPropertiesKHR` chained to a list entry) died with
  "Exception 0xc0000005 in Unix call": winevulkan's copy of the chain left the type and chain
  of the embedded `VkPhysicalDeviceProperties2` uninitialized and followed that pointer on the
  way back. ARM64, x64 and 32-bit, on MoltenVK and on KosmicKrisp alike; vkd3d-proton's
  D3D12CreateDevice failed this way. `make_vulkan` now treats such an embedded structure as
  input; the six generated lines are added to `vulkan_thunks.c` by hand (only `winevulkan.so`
  changes). Test: `tests/runtime/vulkan-layered-api.c`.
- `0098-win32u-winemac-an-overlay-while-shaders-compile.patch`: while a program compiles Metal
  shaders and pipelines, the Mac driver shows a small capsule, "Compiling shaders… N" (and
  "(M waiting)" when a layer knows of more), with a thin progress bar under the text, in the
  top-right corner of the program's window, and fades it out 1.5 s after the last compile. The
  bar shows the share of the burst's compiles done (done / (done + compiling + waiting)); it
  never moves back (when more work turns up it holds and its rest stands for the work left
  then), is indeterminate when nothing is compiling and nothing is known to wait (rather than a
  full bar), and is shown full for 0.35 s before the fade-out. Track in the label colour, fill
  in the accent colour, its own Core Animation layers animated by the window server and set on
  the overlay's 0.1 s tick only. There is no setting: it always shows while
  shaders compile. `win32u.so` exports a block of counters, `finewine_shader_activity`
  (`include/wine/finewine_shader_activity.h`, ABI 1), which DXMT, mtld3d, MoltenVK and
  KosmicKrisp count into (their patches below); a compile costs two atomic adds and one load.
  The first compile after the overlay went idle signals a run-loop source of the overlay's own
  (no allocation, no lock); between bursts there is no timer, window or observer. The overlay
  (new `cocoa_shaderoverlay.m`) is a borderless, non-activating panel that ignores the mouse
  and can never be key, a child window of the program's frontmost visible window (one with a
  Metal view first, else one of at least 320x200), at its level, taken off during full-screen
  transitions, top-left when the Metal HUD is shown, always over the part of the window that
  is on its screen (the screen's corner when too little is). A stuck guard stops compiles that
  never end (60 s, nothing changing) from keeping it up; a later compile is never hidden by
  it. Liquid Glass (`NSGlassEffectView`) on macOS 26 and later, a HUD `NSVisualEffectView` on
  macOS 15-25. Console and windowless
  programs never show it. `WINEDEBUG=+fwoverlay` traces it; `FINEWINE_TEST_OVERLAY_FALLBACK_MATERIAL=1`
  forces the macOS 15 material for tests (it cannot hide the overlay). Tests:
  `tests/runtime/shader-activity-protocol.c`, `shader-overlay.c` with `shader-overlay-driver.m`,
  `shader-overlay-compile.c`, and `tests/moltenvk/shader-activity.c`.
- `0099-wintrust-finewine-s-signed-nvngx-dll-counts-only-when-the-prefix-opts-in.patch`:
  NVIDIA's Streamline (Control Resonant and other Streamline games) loads an NGX core library
  from `C:\windows\system32` only if `CryptQueryObject` finds an embedded signature in it and
  `WinVerifyTrust` accepts it. `scripts/build-dxmt.sh` signs FineWine's `nvngx.dll` (DXMT's
  DLSS-to-MetalFX shim) with a throwaway key; since Wine does not check who signed a file, that
  alone would make the shim load in every prefix. This patch makes `CryptSIPGetSignedDataMsg`
  for PE files treat a Wine built-in's signature as absent unless `FINEWINE_TRUST_FINEWINE_NVNGX=1`
  (the app setting "Let Streamline load FineWine's DLSS"; off by default) and the file actually
  opened, judged by its handle, is `C:\windows\system32\nvngx.dll`. A built-in is judged by the
  loader's own rule ("Wine builtin DLL" at offset 0x40). Files that are not Wine built-ins are
  never touched, and nothing is forced to success: a shown signature is checked as usual, so a
  changed file fails its digest. Test: `tests/runtime/wintrust-finewine-nvngx.c` (wired into
  `scripts/test-finewine-runtime.sh`); Streamline then reports DLSS and DLSS-G supported.
- `0100-winemac-an-opengl-context-freed-on-a-wine-thread-is-not-released-again-on-the-main-thread.patch`:
  upstream's `WineOpenGLContext` ran `[super clearDrawable]` on the main thread in an
  `OnMainThread` block that captured `self`. When `wglDeleteContext` dropped the last reference
  on a Wine thread, `-[NSOpenGLContext dealloc]` called `-clearDrawable`, the block retained the
  context mid-dealloc (a no-op), and its release on the main thread, after the Wine thread had
  gone on, reached freed memory. wined3d's OpenGL probe, run when a game makes a new DXGI
  factory (Control turning DLSS frame generation on), took that path. The blocks in
  `-clearDrawable`, `-setView:` and `-resetSurfaceIfBackingSizeChanged` now hold the context as a
  plain pointer and call the superclass through `objc_msgSendSuper` (`OnMainThread` waits for
  the body, so it is alive while that runs); `-dealloc` no longer releases the view a second
  time. Test: `tests/runtime/swapchain-churn.c` under `NSZombieEnabled=YES` (wired into
  `scripts/test-finewine-runtime.sh`: 25 Direct3D 12 rounds on vkd3d-proton/KosmicKrisp and
  150 OpenGL-only rounds); the old runtime stopped in every 150-round run, the patched one in
  none of 13 runs.
- `0101-ntdll-a-fault-on-a-thread-wine-did-not-create-crashes-the-process-instead-of-hanging-it.patch`:
  Wine's fault handlers need the faulting thread's TEB, which threads Wine did not create lack
  (the Cocoa main thread has thread data without one; GCD, Metal and Core Audio threads have no
  thread data). There `setup_raise_exception` faulted again inside the handler, with the signal
  blocked, and macOS re-ran the load forever: the process hung at full CPU with no crash report
  (Control Resonant with DLSS frame generation turned on). Now such a thread still gets the
  handling that needs no TEB (shared data page reads, write watches and write/execute page
  flips through `virtual_handle_fault`, the `CurrentEL` emulation); anything else logs one
  "not a Windows thread" line, puts the signal back to its default action and lets the
  instruction run again, so the process crashes with a normal crash report (a sent signal, such
  as `abort()`, is raised again). Test: `tests/runtime/native-thread-fault.c`, a library
  injected with `DYLD_INSERT_LIBRARIES` that faults on a pthread of its own and on the main
  thread (wired into `scripts/test-finewine-runtime.sh`, 20 s limit).
- `0102-ntdll-network-sends-and-receives-from-32-bit-programs-find-their-buffers.patch`: ws2_32
  hands socket requests to ntdll with 64-bit pointer fields that hold a 32-bit program's own
  pointers, and `socket.c` cast them back without the window base of 0043, so every send and
  receive of a 32-bit program failed with `WSAEFAULT` (the Paradox Launcher's Burn installer
  could not download the VC++ runtime). `u64_to_user_ptr` now adds the base. Tested with a
  small wininet program, 32- and 64-bit.
- `0103-user32-uxtheme-comctl32-winemac-message-boxes-and-controls-drawn-as-the-mac-s.patch`:
  message boxes become an `NSAlert`, and push buttons, check boxes, radio buttons, group boxes,
  text fields, combo boxes, progress bars, scroll bars, sliders and up-down controls are drawn
  by AppKit, light and dark. `FINEWINE_NATIVE_MESSAGE_BOXES=0` and `FINEWINE_MAC_CONTROLS=0`
  turn the two halves off; `FINEWINE_ALERT_ANSWER` answers alerts in tests. Write-up:
  [`docs/project-information/41-mac-look-for-wine-windows.md`](../docs/project-information/41-mac-look-for-wine-windows.md).
- `0105` retired: Electron 43 detection moved to `0015`. FineWine no longer forces SwiftShader.
- `0106-ntdll-run-burn-s-own-children-and-paradox-s-launcher-stubs-for-real.patch`: a program
  started with one of WiX Burn's `-burn.*` switches runs for real instead of 0014's stand-in
  (the bundle waited five minutes for a child that never connected, then failed with
  `ERROR_TIMEOUT`); and Paradox's `dowser.exe` and `bootstrapper-v2.exe`, x64 programs that can
  only load below 4 GB, are replaced by the runtime's stand-in (`runtime-extras/paradox-dowser`),
  which does their job and starts the Paradox Launcher. Tested with the Paradox Launcher's
  installer and its restart after an update.
- `0107-win32u-winemac-windows-menus-shown-as-mac-menus.patch`: pop-up menus are `NSMenu`s, and
  a window's menu bar is shown in the Mac's menu bar (through a new Mac driver call).
  `FINEWINE_MAC_MENUS=0` and `FINEWINE_MAC_MENU_BAR=0` turn them off; `FINEWINE_MENU_ANSWER`
  picks an item in tests. Write-up:
  [`docs/project-information/42-mac-menus.md`](../docs/project-information/42-mac-menus.md).
- `0108-explorerframe-winemac-taskbar-progress-on-the-dock-icon-and-balloons-as-notifications.patch`:
  `ITaskbarList3` progress and overlay icons show on the program's Dock icon, and
  notification-area balloons become Mac notifications. `FINEWINE_MAC_SHELL=0` turns them off.
  Write-up: [`docs/project-information/43-dock-notifications-and-mac-dialogs.md`](../docs/project-information/43-dock-notifications-and-mac-dialogs.md).
- `0109-user32-comctl32-shlwapi-comdlg32-winemac-task-dialogs-colour-and-font-panels-as-the-mac-s.patch`:
  task dialogs, `SHMessageBoxCheck` and Help message boxes become alerts, and the colour and font
  pickers the Mac's colour and font panels. `FINEWINE_NATIVE_MESSAGE_BOXES=0` and
  `FINEWINE_NATIVE_PICKERS=0` turn them off; `FINEWINE_PICKER_ANSWER` answers in tests. Same
  write-up as 0108.
- `0110-user32-comctl32-winemac-live-appkit-controls-over-win32-controls-experimental.patch`:
  experimental, off for programs: real AppKit controls placed over Win32 buttons and the like
  (`FINEWINE_LIVE_CONTROLS=1`). On by default in Wine's own programs since 0138. Write-up:
  [`docs/project-information/44-live-mac-controls.md`](../docs/project-information/44-live-mac-controls.md).
- `0111-uxtheme-comctl32-winemac-tab-controls-drawn-as-a-mac-segmented-control.patch`: tab
  controls are drawn as a Mac segmented control. Part of the Mac-drawn controls of 0103 (and
  their switch). See doc 41.
- `0112-user32-comctl32-win32u-winemac-combo-box-lists-as-mac-menus.patch`: a drop-down combo
  box opens its list as a Mac menu. `FINEWINE_MAC_DROPDOWNS=0` turns it off. See doc 42.
- `0113-winemac-a-game-s-overlay-program-is-shown-in-the-game-s-full-screen-space.patch`: a
  window owned by another process's full-screen window (Hypergryph's `PlatformProcess.exe`,
  whose notices sit over Arknights and Endfield) joins the game's full-screen Space, stays at
  least at the floating level, and belongs to an accessory app when its process has shown no
  ordinary window. Only with `FINEWINE_FULLSCREEN=space` (issue 135).
- `0114-winemac-win32u-input-method-text-is-handled-on-the-window-s-thread.patch`: the Mac
  driver's text-input methods ran on the macOS main thread (not a Wine thread) and called into
  win32u from there; an input method answering late made win32u post a window message from that
  thread. Suspected cause of Genshin freezing on the first key press with a Chinese input method.
  As in CrossOver, the text now goes to the window's thread as an `IM_SET_TEXT` event, handled
  straight after the input method has had the key; win32u keeps the key in hand per thread.
  Not tried with a real input method. Same write-up as 0061.
- `0115-winemac-scrolling-gives-windows-sized-wheel-steps-without-momentum.patch`: scrolling
  went much too far and kept going in Arknights. The Mac driver (upstream, same in CrossOver
  26.3) passed on macOS's momentum events, sized trackpad travel at 20 points per WHEEL_DELTA,
  turned one accelerated wheel click into several WHEEL_DELTAs, and sent fractional sizes. Now
  momentum is dropped (`ScrollMomentum=y` to keep it), each click is one step of 120, 48 points
  of travel make a step, and `UsePreciseScrolling` is off by default, so trackpad movement
  comes in whole steps. Test: `tests/runtime/wheel.c` with `wheel-events.swift`. Not tried in a
  game. Write-up: [`docs/project-information/45-scrolling.md`](../docs/project-information/45-scrolling.md).
- `0116-dxgi-d3d12-win32u-hdr-swapchains-and-an-hdr-output-on-an-edr-mac-screen.patch`: HDR
  for Direct3D 12 through Wine's DXGI (vkd3d on MoltenVK). The swapchain took sRGB only and
  always made an sRGB Vulkan swapchain, while DXMT's DXGI told games the screen was HDR10. Now
  CheckColorSpaceSupport/SetColorSpace1 take HDR10 (PQ) and scRGB when the Vulkan driver lists
  them (the swapchain is recreated on the worker thread), SetHDRMetaData reaches
  vkSetHdrMetadataEXT, and d3d12 enables VK_EXT_swapchain_colorspace / VK_EXT_hdr_metadata.
  Wine's GetDesc1 reports HDR10 (P3, 1000 nits) when win32u's advanced colour is on (the Mac
  driver's EDR check), WineD3D's Direct3D 11 swapchain says it presents sRGB only, and win32u
  answers DISPLAYCONFIG_DEVICE_INFO_GET_SDR_WHITE_LEVEL (100 nits on an EDR screen). Also built
  into `winedxgi.dll`. Test: `tests/runtime/hdr-swapchain.c`. Write-up: [`docs/project-information/46-hdr.md`](../docs/project-information/46-hdr.md).
- `0117-win32u-winemac-the-shader-overlay-counts-pipelines-and-has-a-detail-setting.patch`: the
  overlay of 0098 grows. The shared block (`include/wine/finewine_shader_activity.h`) gets
  whole-pipeline counters (48 to 72 bytes, ABI version 1), which KosmicKrisp fills, counting the
  pipelines it serves from its shader cache. Three detail levels: compact (the old capsule),
  detailed ("Building pipelines… 3,412 · 6/s · 1,204 from cache · 7 in progress") and off.
  Set at start by `FINEWINE_SHADER_OVERLAY` and live by the Darwin notification state
  `finewine.shaderoverlay` (1 off, 2 compact, 3 detailed), which FineWine's Metal HUD window sets.
  Test: `tests/runtime/shader-overlay-compile.c` vulkan with +fwoverlay (the text is traced).
- `0118-server-ntdll-tell-finewine-when-macos-privacy-refuses-a-folder.patch`: macOS privacy
  (TCC) lets a program without permission create files in Documents, Desktop or Downloads but
  refuses opening existing ones and listing folders (EPERM), so a game's saves and caches seem to
  vanish. The server's `open_fd` and ntdll's case-insensitive lookup append the refused path to
  `<prefix>/.finewine-privacy-refused` and post the Darwin notification
  `finewine.privacy-refused`; FineWine turns that into a notification with "Open Privacy
  Settings" and "Keep in Prefix" (docs/project-information/47-mac-folder-privacy.md). Statuses are
  unchanged. Test: the runtime suite's unchangeable-file check (`chflags uchg` gives the same EPERM).
- `0119-netprofm-throttle-getconnectivity-for-death-stranding-2.patch`: Valve's DEATH STRANDING 2
  fix (ValveSoftware/wine 1729f00e, only on Valve's experimental_10.0): with SteamGameId (or
  SteamAppId) 3280350, `INetworkListManager::GetConnectivity` sleeps 1 ms per call, so the game's
  tight polling loop stops taking the cores its workers need (ValveSoftware/Proton#9593). FineWine's
  Steam start now always sets SteamGameId/SteamAppId. Test: `tests/runtime/connectivity-throttle.c`.
- `0120-kernelbase-proton-webview2-startup-on-arm64.patch`: keeps Proton's ARM64 WebView2
  startup switch. Chromium graphics switches now come from `0015` rather than a table of game
  names and Steam IDs. Test: `tests/runtime/command-line-additions.c`.
- `0121-winegstreamer-proton-s-h264-decoder-cases-for-four-games.patch`: no Direct3D 11 output
  from the H.264 decoder for 2009100, 2555360 and Phantom Blade Zero (4115450), no low-latency
  decoding for 2009100, 2555360 and 1630110. Test: `tests/runtime/h264-game-cases.c`.
- `0122-win32u-wine-ignore-startup-show-window-from-proton.patch`: `WINE_IGNORE_STARTUP_SHOW_WINDOW=1`
  ignores the start-up show state (Proton sets it for Darktide; so does GameFixes).
  Test: `tests/runtime/startup-show-window.c`.
- `0123-ntdll-the-root-of-a-steam-game-s-volume-is-not-a-mount-point.patch`: the root of the volume
  in STEAM_COMPAT_INSTALL_PATH is not reported as a reparse point (Proton, CW bug 28091).
  Test: `tests/runtime/library-root.c`.
- `0124-mmdevapi-spatial-audio-objects-go-inactive-from-proton.patch`: Valve's spatial-audio series
  (CW bug 28119): SetEndOfStream/IsActive implemented, inactive objects not mixed and refused by
  GetBuffer. Test: Wine's own spatialaudio test built standalone (482 tests, 0 failures).
  What was compared and what was left out (0119-0125; 0125 has since been dropped, see the end of this list): [`docs/project-information/48-proton-update-2026-12.md`](../docs/project-information/48-proton-update-2026-12.md).
- `0126-ntdll-a-thread-joined-by-the-owner-of-the-lock-it-waits-for-ends.patch`: The Division's
  Quit hang (a thread join under a lock, lost under FEX).
- `0127-ntdll-a-builtin-loaded-from-a-program-folder-finds-its-imports-in-system32.patch`: a
  not-found import of a Wine builtin is retried in system32. The Division's DX12 setting kept
  reverting because the builtin d3dcompiler_47 loaded from its folder could not find wined3d.dll.
  Test: `tests/runtime/builtin-import-search.c`.
- `0128-dxgi-swap-chain-methods-take-x64-hooks-on-arm64ec.patch`: game overlays (Ubisoft
  Connect's, Steam's, Discord's) hook swap chains by writing an x64 jump over the start of
  their methods. On ARM64EC that jump ran as ARM64 code. The Division on DX12 with Ubisoft's
  overlay ended about 4 s in, inside `vk_swapchain_Release` (0096), with a 32-bit stack pointer and
  no crash report. Swap chain methods (Wine's D3D11/D3D12 ones and 0096's) and the factory's
  CreateSwapChain* are now hybrid patchable (`DECLSPEC_CHPE_PATCHABLE`, so not static on
  ARM64EC: `DXGI_HOOKABLE`). Their vtable entries are x64 entries with a patchable prologue. Checked
  in the built DLL; not yet run with the overlay.
- `0129-wine-inf-lucida-console-is-a-mac-monospaced-font-from-proton.patch`: Proton 11.0-3 ships
  a generated "Lucida Console" (Valve 138d30cc), because without it programs get a proportional
  font and columns overlap. FineWine ships no generated fonts, so `wine.inf` maps the name to
  Menlo, then Monaco, Andale Mono and Courier New, as 0029 does for CJK. A real Lucida Console in
  the prefix still wins. Test: `tests/runtime/lucida-console.c`.

Patches 0130 to 0139 put Wine's own windows on native Mac components (the user's decision
of 2026-12-07; write-up:
[`docs/project-information/55-native-mac-ui-by-default.md`](../docs/project-information/55-native-mac-ui-by-default.md)).
Each has a switch to bring the Win32 dialog back; none changes a game's own interface.

- `0130-winemac-wineboot-progress-panels-and-the-configuration-update-as-a-mac-panel.patch`: a
  Mac progress panel in the Mac driver (`maclook_progress_*` in `maclook_client.h`), not shown
  while a game has captured the displays; wineboot's "configuration is being updated" window is
  its first user. `FINEWINE_NATIVE_PROGRESS=0` keeps the classic dialogs.
- `0131-browseui-iprogressdialog-as-a-mac-progress-panel.patch`: `IProgressDialog` drives that
  panel; its dialog still exists, hidden, and Cancel still reaches `HasUserCancelled`.
- `0132-shell32-file-operation-confirmations-as-mac-alerts.patch`: `SHFileOperation`'s
  confirmations (delete, overwrite, move to Trash) as an `NSAlert` with the same answers and
  their translated text.
- `0133-appwiz-cpl-the-mono-and-gecko-installers-as-a-mac-alert-and-progress-panel.patch`: the
  Wine Mono / Gecko prompt as an alert, the download under a progress panel.
- `0134-winedbg-the-program-error-dialog-as-a-mac-alert.patch`: "Program Error" as a critical
  alert; Show Details opens winedbg's classic details window.
- `0135-shell32-shellabout-as-a-mac-alert.patch`: `ShellAbout` as an alert with the program's
  icon.
- `0136-wineboot-a-program-that-does-not-answer-at-shut-down-as-a-mac-alert.patch`: wineboot's
  end-task window as a non-blocking warning alert (closes if the program quits meanwhile).
- `0137-user32-win32u-wine-s-own-dialogs-and-programs-in-the-mac-s-system-font.patch`: Wine's own
  programs (winecfg, regedit, notepad and the rest) and dialogs from Wine's built-in modules use
  the Mac's system font at 13 pt; a program's own dialogs and named fonts are unchanged.
  `FINEWINE_MAC_FONT=0` turns it off. Test: `tests/runtime/mac-system-font.c`.
- `0138-user32-comctl32-live-mac-controls-in-wine-s-own-programs.patch`: the live controls of
  0110 are on by default in Wine's own programs (the list of 0137), still off for others.
- `0139-comctl32-tooltips-in-wine-s-own-programs-look-like-the-mac-s.patch`: plain tooltips in
  Wine's own programs get the Mac's tooltip colours and rounded corners.

Keyboard, mouse and activation fixes after the tester reports of 2026-12-08 (write-up for the
input-method ones:
[`docs/project-information/35-keys-with-a-chinese-input-method.md`](../docs/project-information/35-keys-with-a-chinese-input-method.md)):

- `0140-winemac-a-key-waits-at-most-250-ms-for-the-mac-input-method.patch`: the wait of 0061 and
  0114 for macOS's input method on the main thread had no limit (Genshin Impact on a Chinese Mac
  still froze on a key press). It now gives up after 250 ms: the key goes to the program as it
  is, an error line is logged, and later keys skip the input method until the late call ends.
- `0141-server-ending-a-job-holds-each-process-while-it-ends-the-others.patch`: `terminate_job`
  could walk into a process freed while it ended another, and wineserver stopped on an
  assertion, taking every program of the prefix with it (force-quitting a game the HoYoverse
  launcher started). Every process and child job is now held while the job is ended. An
  upstream Wine bug, still in 12.0-rc1.
- `0142-winemac-game-windows-type-in-english-whatever-the-mac-s-input-source.patch`: while a
  window a game draws into with the GPU is key and the Mac's input source is an input method,
  the Mac switches to the user's last ASCII-capable layout (normally ABC), and back when the
  game leaves the front. A source the user picks while playing is left alone; a record in the
  temporary folder restores the input method after a force quit.
  `FINEWINE_GAME_INPUT_SOURCE=0` turns it off.
- `0143-winemac-a-plain-keyboard-layout-is-never-an-input-method-layout.patch`: a plain keyboard
  layout of a language Windows has input methods for (Vietnamese, Devanagari, Tamil...) got
  that language's input-method HKL, so every key took the input-method path; it now gets a
  layout HKL of its own.
- `0144-winemac-raw-mouse-input-from-game-controller-only-when-it-delivers.patch`: Wine 12 takes
  raw mouse movement from GameController's `GCMouse`, which only the active app gets, so a game
  in front but not active had a camera that would not move (Star Rail, Zenless Zone Zero, Petit
  Planet). GameController now counts only while it has delivered a move in the last second;
  otherwise the ordinary mouse events carry the movement, as before Wine 12.
- `0145-ntdll-a-program-s-bundle-starts-with-finewine-s-icon.patch`: the bundle of 0024 starts
  with FineWine's icon, so a game's first start no longer shows a blank icon in the Dock and Game
  Mode's notice; 0032 still writes the program's own icon over it.
- `0146-winemac-a-program-macos-leaves-inactive-at-start-activates-itself-once.patch`: since
  macOS 14 an app is activated only if the active one yields, and a game started by a hidden
  launcher found nobody to yield. A program that has never been active and is still inactive
  one second after asking is activated once with `activateIgnoringOtherApps:`. Checked on macOS
  27.3. `FINEWINE_FORCE_ACTIVATION=0` turns it off.
- `0147-ntdll-winemac-each-program-s-bundle-has-its-own-identifier-and-icon.patch`: Screen Time
  counts an app, and Game Mode's notice finds its icon, by bundle identifier, and every bundle of
  0024 had the loader's (`org.finewine.game` / `org.finewine.program`), so Screen Time counted
  every game as "FineWine Game". Each bundle now gets its own: the loader's, the name in letters
  and digits, and a hash of the whole name (`org.finewine.game.Cool-Game-Deluxe-54899041`), the
  same in every prefix. The icon the app names in `FINEWINE_APP_ICON` goes into the bundle before
  the program starts, replacing only FineWine's icon (0145) or one put there this way before;
  an icon the program set itself (0032) stays. winemac re-registers a changed bundle with
  LaunchServices at start-up (`FINEWINE_BUNDLE_CHANGED`). Checked with a test program: macOS
  registers the running process under the new identifier; Screen Time itself not yet looked at.
- `0155-arm64ec-exit-thunks-for-the-c-runtime-calls-the-compiler-makes-on-its-own.patch`:
  nine Wine modules need exit thunks when an implicit call goes to Microsoft's x64 code.
  `vcruntime140_1` needs only `memmove` and the SEH handler. The nine rebuilt DLLs kept
  their 3.5.1 imports and passed the Visual C++ thunk check (doc 61).
- `0155-ntdll-arm64ec-stop-a-stalled-leaf-unwind-in-exception-search.patch`: after a stack
  overflow, the ARM64EC exception search spent two minutes unwinding the same frame. For a
  return address Wine looks up the preceding instruction, but a leaf with no unwind entry
  returns to the link register without moving the stack pointer. If both the actual PC and SP
  stay unchanged on such a return, stop the search with the original exception unhandled.
  This stops the spin, not the preceding stack overflow. `tests/test-arm64ec-unwind.py`
  runs the search from the patched Wine source with a bounded, scripted unwinder.
- `0156-ntdll-rebase-fixed-low-x64-mingw-images.patch`: some x64 MinGW launchers use
  RIP-relative code but their startup tables need addresses below 4 GB, unavailable on
  Apple silicon. Wine adjusts the tables in its private mapping, not the file. This needs
  GNU ld's recognizable reference, TLS and constructor tables; it cannot recover arbitrary
  missing relocations. Checked by `tests/runtime/fixed-x64.c` with MinGW GCC.
- `0157-ntdll-keep-mixed-pages-protected-and-report-section-maps.patch`: on Apple silicon,
  emulating an access no longer opens the original 16K page to all threads. Wine checks each
  4K piece, then uses a non-executable shared alias for permitted accesses, including atomics.
  Protection changes and unmaps retire aliases. An unsupported access takes the normal fault
  path rather than disabling the checks for the process. This covers images and private x64
  code with committed no-access neighbours, including replacement code in Silver Palace.
  ARM64EC and WoW64 also notify the emulator of data section maps. Ship with FEX 0020–0021.
  Tests: `tests/runtime/precise-pages.c`, `tests/runtime/code-remap.c`.
- `0158-ntdll-check-instructions-on-mixed-pages.patch`: when a 16K page has an inaccessible
  neighbour, repeatedly checking writable x64 code can stall playback. FEX 0022 can ask Wine
  for the checksum of one instruction on a readable executable 4K page. The neighbour stays
  protected. No game or prefix setting is needed.
- `0160-ntdll-cache-mixed-page-reads.patch`: pages 4 MiB apart no longer keep evicting one
  another. Wine checks current permissions for each cached scalar or vector read; split and
  denied reads take the original fault path. `FINEWINE_MIXED_STATS=1` prints a `mixed-stats:`
  line on normal process exit. `read`, `write` and `atomic` count successful signal emulations;
  `vector` and `split` are subsets. `hot` counts notifications, `hit` and `hit128` count checked
  reads up to 8 bytes and of 16 bytes, and `miss` counts rejected queries, not page-tag misses.
- `0161-ntdll-streamline-sync-waits.patch`: `FINEWINE_SYNC_STATS=1` writes cumulative per-thread
  `msync-stats:` lines to stderr every 1,048,576 counted events and on normal exit. Compare
  successive lines for the same PID and thread. `user_us` and `system_us` include all work on
  that thread, not just waits. `ready`, `poll_miss` and `retry` cover non-alertable single waits.
  `direct_wait` and `multi_wait` count kernel wait calls, not time asleep; `alert_wait` counts
  thread alert waits, including polls. Since 0174, `alert_park` and `alert_wake` count calls to
  the thread-alert wait and wake backends, not successful sleeps or threads woken. `register`
  and `notify` count multi-wait registration and signal attempts.
  Leave diagnostics off for timings. Run `tests/runtime/bench.c` as a Windows program with
  `sync-detail` to compare wall time per operation and process CPU time (rounded to OS ticks).
- `0162-conhost-use-normal-console-columns.patch`: PowerShell and other console windows no
  longer space every letter as wide as the font's widest symbol on East Asian code pages.
  Full-width text takes two columns. Existing prefixes don't need a font reset.
  Test: `tests/runtime/console-cells.c`.
- `0163-ntdll-kernelbase-read-a-native-dlls-own-resources.patch`: `GetFileVersionInfo` of a
  native DLL that Wine also builds (a Visual C++ runtime) read Wine's builtin: image views of
  Microsoft DLLs were swapped for the builtin, and a data file load returned a loaded builtin of
  the same name. Windows Installer then removed newer VC++ DLLs it took for older ones. Views
  that can run code still get the builtin. Test: `tests/runtime/native-version.c`.
- `0164-msi-tell-an-older-product-who-is-upgrading-it.patch`: `RemoveExistingProducts` passes
  `UPGRADINGPRODUCTCODE`, so a WiX dependency check in the older package no longer keeps it
  (VC++ 2019 stayed registered beside VC++ 2022). Checked by hand on a Cities: Skylines II
  prefix: no automated test, as it needs two upgrade-related MSI packages.
- `0165-ntdll-report-success-when-vc-redist-finds-a-newer-runtime.patch`: `vc_redist*.exe` and
  `vcredist*.exe` end with 0 instead of 1638 ("a newer version is installed"). On ARM64 the x64
  redistributable installs the ARM64 runtime, which installers that check for the x64 one miss;
  those that chain VC_redist without accepting 1638 (the Paradox Launcher) failed. Test:
  `tests/runtime/native-version.c`.
- `0166-ole32-revokedragdrop-refuses-another-process-s-window.patch`: `RevokeDragDrop` answers
  `DRAGDROP_E_INVALIDHWND` for a window of another process, as `RegisterDragDrop` already did and
  as Windows does, instead of releasing that process's `IDropTarget` pointer. Tauri/wry apps
  with WebView2 revoke every child window, Chromium's cross-process ones included; Hawakening
  Launcher crashed in `IDropTarget_Release`. Test: `tests/runtime/revoke-foreign-drop.c`.
- `0167-ntdll-use-_longjmp-in-handle_syscall_fault-on-macos.patch`: use `_longjmp` in the macOS syscall fault handler.
- `0168-ntdll-map-fresh-pages-for-mem_reset-on-macos.patch`: `MEM_RESET` maps fresh pages over
  the plain read-write host pages of the range, zero pages (0036) when they are on. `madvise`
  frees nothing on those. Pages the range only partly covers and MAP_JIT code buffers (0170)
  are left alone. Test: `tests/runtime/mem-reset.c`, `mem-reset.sh`.
- `0169-winemac-retina-mode-only-on-displays-with-retina-pixels.patch`: at start-up the Mac
  driver keeps Retina mode off when no active display has more pixels than points. On a 1x
  display (a 3440x1440 ultrawide) Retina mode told programs the screen was 6880x2880, so they
  drew four times the pixels for the Mac to scale back down, and their cursors were shown at
  half size (Cities: Skylines II). With a Retina display connected nothing changes.
  `FINEWINE_RETINA_ON_1X=1` keeps the old behaviour.
- `0170-ntdll-map-jit-code-buffers-for-an-x64-emulator-on-macos.patch`: `NtQueryVirtualMemory`
  class `MemoryFineWineJit` lets the emulator turn its own code buffers into MAP_JIT memory and
  open or close a write scope on the calling thread. Runtime 0003 flipped every
  `PAGE_EXECUTE_READWRITE` host page between writable and executable on each fault. FEX writes
  into running code buffers when it links and adds blocks, so every thread running from that
  page faulted back (39-47% of Cities: Skylines II's main thread). A store into a converted
  buffer made outside a scope is performed by the fault handler, so it is slower but still
  correct. `FINEWINE_JIT_STATS=1` reports conversions and flips at exit. Test:
  `tests/runtime/code-buffer-churn.c`.
- `0171-winemac-publish-the-initial-display-mode-atomically.patch`: on a cold start, one desktop
  could see the other's unfinished display key and report the work area in points even though
  the monitor was in pixels. Only a complete snapshot is renamed to `Initial Display Mode`.
  Test: `tests/runtime/retina-start.c`.
- `0172-winemac-keep-a-full-screen-games-cursor-off-the-dock.patch`: distinguish a game's
  full-display `ClipCursor` from Wine's automatic full-screen clip. On a full-screen GPU window
  the Mac confines a hidden cursor or an explicit display-sized clip two points inside its
  display. A game's tighter clip still wins and a visible, free cursor stays free. The guard
  follows the key window and releases on focus loss or leaving full screen. Test:
  `tests/winemac/run-fullscreen-cursor.sh`.
- `0173-winemac-keep-compact-shader-overlay-off-cache-hits.patch`: Compact samples a burst
  for one tick before doing window work and ignores pipeline-only traffic. Detailed still
  reports the pipeline counters and cache hits. Test: `tests/runtime/shader-overlay-driver.m`.
- `0174-ntdll-keep-idle-srw-and-early-alerts-in-user-space.patch`: an exclusive SRW acquire
  can claim an idle lock in one compare/exchange. The last reader wakes a writer only if one
  registered. Thread alerts coalesce in a pending bit; only a thread that armed its wait needs
  a wake. A zero-time poll leaves an outer wait armed. Tests: `tests/runtime/msync.c` and
  `python3 tests/test-thread-alerts.py <patched-wine-tree>`.
- `0175-msync-skip-clock-reads-for-ready-events.patch`: a non-alertable single wait with a
  relative timeout tries an already mapped event before reading the clock. A cold mapping or
  a mutex or semaphore acquisition still starts the timer first. Retries share one deadline.
  See `tests/runtime/bench.c` (`sync-detail`) and [the measurements](../docs/project-information/63-sync-and-shader-hot-paths.md).
- `0176-msync-probe-waitany-polls-on-demand.patch`: after checking and pinning **all** handles,
  a non-alertable zero-time WaitAny with multiple objects tries shared slots in index order
  without building a retry array. It stops at the first acquisition. Alertable waits, blocking
  waits and WaitAll keep their usual paths. Run `tests/runtime/msync.c` for correctness and
  `tests/runtime/bench.c` with `wait-any` for [warm poll timings](../docs/project-information/63-sync-and-shader-hot-paths.md#zero-time-waitany-polls).
- `0177-msync-check-waitall-polls-during-slot-lookup.patch`: a non-alertable zero-time WaitAll
  checks readiness as it looks up each shared slot. A miss can stop the scan, but success still
  requires a second check. Only sets made entirely of manual-reset objects skip acquisition.
  Up to two slot pointers fit on the stack. Run `tests/runtime/msync.c` and
  `python3 tests/test-msync-waitall.py <patched-wine-tree>` for mixed waits and rollback races.
  See the [wait-all benchmark and trade-offs](../docs/project-information/63-sync-and-shader-hot-paths.md#zero-time-waitall-polls).
- `0178-msync-probe-the-first-event-before-timing-waitany.patch`: after validating and pinning
  every handle, a non-alertable WaitAny with a relative timeout tries the first event if it is
  already mapped. A miss starts the clock before mapping or scanning the other slots. Run
  `python3 tests/test-msync-waitall.py <patched-wine-tree>` for deadline checks and
  `tests/runtime/bench.c` with `wait-any-timed` for [first and later hits](../docs/project-information/63-sync-and-shader-hot-paths.md#timed-waitany).
- `0179-ntdll-skip-redundant-threadpool-timer-resets.patch`: when the absolute queue is empty,
  remember a successful reset of its timer under the queue lock. Keep programming the relative
  timer. Run `tests/runtime/threadpool-timers.c` for expiry, replacement and cancellation, or
  pass `--bench 30000` to [measure relative rearms](../docs/project-information/63-sync-and-shader-hot-paths.md#threadpool-timer-rearms).
- `0180-winemac-confine-the-pointer-to-the-focused-game-and-restore-on-click.patch`: a game's
  hidden pointer stays inside its content area in windowed mode too. A click in the game checks
  the Mac's actual confinement and can restore the game's own clip after switching away, unless
  the game released or replaced it. A free, visible cursor stays free. Test:
  `tests/winemac/run-fullscreen-cursor.sh`.
- `0181-winemac-use-the-full-screen-space-height.patch`: on a display with a camera housing,
  the desktop menu bar can be taller than the area above a full-screen Space. Use the same
  inset whether the bar is visible or hidden so the picture reaches the right and bottom
  edges. `tests/runtime/fullscreen.c` checks the window against the advertised screen.
- `0182-ntdll-accelerate-checked-mixed-page-reads.patch`: on Apple silicon, a hot x64 load
  can still fault if its 4 KiB page shares a 16 KiB host page with an inaccessible neighbour.
  Keep four recent instruction addresses per set so interleaved loads reach FEX's promotion
  threshold. A checked load revalidates the page and access mask under a reader pin. If Wine
  interrupts the pinned instructions, it releases the pin and resumes at the miss return, not
  the interrupted load. Only after unpinning does Wine copy the value to the caller.

  Run `tests/runtime/code-remap.c` with no arguments for FEX promotion and suspension and
  with `--checked-reads` for invalid output buffers, permissions, split reads and load widths.
  `scripts/bench-finewine-runtime.sh` includes `tests/runtime/bench-mixed-read.c` in its x64
  column. On a 16 GB M5, seven alternating pairs of runs with the same 3.5.2 runtime and
  rebuilt Unix ntdll (patches through 0179 vs. that baseline plus 0182) gave these medians
  for 262,144 reads after warming up, in ms: ordinary byte 0.060 → 0.060, mixed byte
  116.755 → 5.288, mixed unaligned vector 117.125 → 5.706, 16 interleaved mixed sites
  430.095 → 5.451. MSync, zero pages and compact block records were on; mixed statistics
  were off. These are loop times, not game frame times. For a separate diagnostic run set
  `FINEWINE_MIXED_STATS=1` and compare `read`, `hot`, `hit` and `hit128` on the same workload.
- `0183-winemac-center-the-fullscreen-camera-and-recapture-on-click.patch`: a stationary
  activation click can arrive before the Mac key window and Wine foreground agree. Retry
  that click briefly, not a stale rectangle. In a focused fullscreen GPU window, center
  and detach the hidden Mac pointer while delivering relative motion to the game, even
  with raw mouse off. Respect narrower clips and explicit release. Rebuild `win32u.so`,
  `winemac.so` and `wineserver` together. `tests/winemac/run-fullscreen-cursor.sh` and
  `tests/winemac/run-game-input-source.sh` exercise the policy without taking the real
  pointer. For a manual check, switch away and back, click without moving or typing,
  rotate the camera, then open a menu and check that the pointer is free again.

- `0184-win32u-winemac-hide-resize-borders-on-client-drawn-captions.patch`: a resizable
  window can draw its own title bar but leave the standard resize margins on the other three
  sides. Show only the client area and allow native resizing without a second title bar.
  This keeps the unpainted strips out of both software and GPU windows at the current DPI.

- `0185-ntdll-isolate-lfh-groups-from-backend-blocks.patch`: on growable heaps, small
  low-fragmentation heap (LFH) groups no longer reuse holes between ordinary allocations.
  They get separate regions on demand. Large groups retain their own virtual allocations.
  Heap walks include both kinds of regions and still report whole groups, not individual
  slots. The existing delayed-free mode keeps LFH off. `tests/runtime/heap-lfh.c` checks
  isolation, resizing, walks, validation and destruction, including a full delayed-free queue.

- `0186-winemac-pin-the-hidden-fullscreen-camera-through-activation.patch`: when the
  focused fullscreen GPU window hides its pointer, detach before the center warp and
  confine the native pointer to a one-point square. Keep Wine's logical bounds and
  relative motion separate. Recover after a stationary press and delayed activation
  or a system grab. Release the pin for visible menus, explicit unlocks, narrower
  clips, dragging and focus loss. `tests/winemac/run-fullscreen-cursor.sh` simulates
  these transitions. A fullscreen gameplay retest confirmed that the pointer stays locked.
- `0187-winemac-hand-off-fullscreen-focus-before-the-first-click.patch`: after a launcher
  hands off to a fullscreen GPU window, AppKit can have a key window while Wine still
  routes raw input to the previous foreground queue. Recheck the current key window
  after activation, GPU setup and fullscreen entry. Only a real press can fill an empty
  key slot. Request focus before sending the press, but restore clipping and center the
  camera afterwards. `FINEWINE_ACTIVATION_FIXES=0` disables the new early handoff.
  `tests/winemac/run-fullscreen-cursor.sh` simulates first clicks and late activation.
  To retest in a game, start it from its launcher, stay in the game without switching
  apps or pressing a key, click a menu item once, then check camera capture and release.
- `0188`: with `FINEWINE_STALL_TRACE=1` and MSync on Apple silicon, log completed
  direct single-object waits of at least 100 ms on named GameThread, RenderThread
  and RHIThread threads. Match `FineWine wait` by PID and overlapping uptime
  microseconds with `0083`'s `callback_us`. Each wait samples process-wide
  SIGBUS/SIGSEGV handler counts by role and handling path, not disk page-ins.
  Overlapping waits can count the same faults. A signal candidate is a recent
  local notification for the same object, not proof of the waking thread.
  A missing line cannot exclude short repeated waits, other paths or a wait
  still in progress. Build `tests/runtime/stall-trace.c` for x64 and run with
  tracing on and off. Expect a render event with at least 128 mixed stores and an RHI
  timeout only when enabled. This switch is for diagnosis, not benchmarks.
- `0189`: partition the same mixed read faults into guest-page splits, paired or
  oversized loads, unrecognized emulator contexts, warming host PCs, notifications
  and subsequent faults at already reported host PCs. The last group does not
  establish why the translation still faults. `alias_fills` counts new single-host-page
  aliases (including writes), not all cache lookups or disk page-ins. No guest address
  or bytes are logged. `stall-trace.c` also performs 128 split reads and warms a
  regular mixed load. The six counters should sum to `mixed_load`.
- `0190-winemac-host-dxmt-child-windows-across-processes.patch`: when DXMT renders into
  a local child of another process's top-level window, host its Metal layer there through
  Wine's existing remote layer messages. Track the child in win32u so the layer follows
  its position, size, visibility and lifetime. Build `win32u.so` and `winemac.so` together.
  `tests/runtime/d3d11-host.c`, `d3d11-window.c --child` and `d3d11-host.m` check the
  visible regions of a transparent window, not just the swap chain's back buffer.
- `0191-kernelbase-use-hwnd-presentation-for-embedded-webview2.patch`: extend `0015`
  to the loaded WebView2 engine in embedded browser mode. Keep the GPU in the browser
  process and disable `ForceSWDCompWhenDCompFallbackRequired` without replacing the
  browser's other disabled features. `FINEWINE_CHROMIUM_FLAGS` still overrides the
  defaults; `none` opts out. `0120` remains a separate startup fix. Tests:
  `tests/runtime/webview-flags.c`, `command-line-additions.c` and `chromium.c`.
- `0192-winemac-preserve-source-alpha-in-metal-windows.patch`: pass `AC_SRC_ALPHA`
  through win32u. A Metal layer in a per-pixel host or a DWM blur-behind window
  needs both a clear backing colour and non-opaque presentation. Keep the host's
  own layered image, including borders and shadows. Follow changes on attached
  remote layers without polling. Constant opacity alone does not opt in. Build
  `win32u.so` and `winemac.so` together. `tests/winemac/run-metal-alpha.sh`
  checks the composited pixels; the D3D11 tests also switch modes on live layers
  in one and two processes. See [note 64](../docs/project-information/64-embedded-browser-presentation.md).
- `0193-win32u-expose-mac-system-fonts-to-file-based-loaders.patch`: some programs read
  font names straight from files under `C:\windows\Fonts`. Link the public system files
  during Wine's CoreText scan, leaving existing files alone. Skip those links in the
  earlier GDI directory scan so the external fonts stay registered for DirectWrite.
  `tests/runtime/cjk.c` enumerates the folder and reads the font headers through Win32.
  See [note 26](../docs/project-information/26-chinese-japanese-and-korean-text.md).
- `0194-winemac-defer-pending-opengl-updates-to-the-render-thread.patch`: a minimized
  window could keep downloading but stop responding to the Dock. In `viewWillDraw`,
  mark pending GL contexts for the render thread instead of attaching a drawable
  during an AppKit redraw. `tests/winemac/run-pending-gl.sh` checks both bound and
  latent contexts. See [note 64](../docs/project-information/64-embedded-browser-presentation.md).
- `0195-winemac-a-display-attached-after-wine-started-keeps-its-retina-size.patch`: Retina mode
  reports a display in pixels only while its mode matches the original mode recorded for it,
  and the modes were recorded once per Wine session for the displays attached then. A monitor
  plugged in later was reported in points, so a launcher dragged onto it was tiny and a
  full-screen game covered a quarter of it until every Wine process had quit. A display with
  no entry now gets one from its current mode when it is first looked up, published under its
  name only once complete. `tests/runtime/late-display.m` attaches a HiDPI virtual display and
  `tests/runtime/late-display.c` prints what programs see.
- `0196-ntdll-reclaim-zero-backed-pages-on-mem-reset.patch`: extend `0168` to skip write-watch,
  ARM64EC, placeholder and uncached views and invalidate aliases before remapping. On Apple
  silicon, only allocations backed by `0036` use the zero file. The memory log's `reset-remapped`
  counts MiB replaced on zero-backed resets, not unique pages or physical savings.
  `tests/runtime/mem-reset-pages.c` measures repeated resets and readback and checks mixed
  protections, write tracking and shared mappings.

- `0197-ntoskrnl-thread-information.patch`: port the current thread process, process ID and
  TEB queries from `wine-dwproton` `635747b5530b`. During an I/O request they refer to the
  client thread, not the thread dispatching the request. A system thread has no user TEB.
  The existing ARM `ace-core/0006` already refreshes pending process exit status.
- `0198-ntdll-report-loaded-driver-images.patch`: replace Wine's fixed `mountmgr.sys` entry
  with records tied to mapped driver images. Keep Wine's two kernel and HAL entries.
  Both system information classes (11 and 77) use the same list, including through WoW64.
  The server drops entries on failed initialization, final unload or host exit. Regenerate
  the protocol with `tools/make_requests` and rebuild the server and clients together
  (standalone protocol 995 here, 996 with `0208`, 997 with `0209`; not a CrossOver module replacement).
  `tests/runtime/driver-checks.sh` uses a temporary prefix, WineBus and test drivers
  to check enumeration, shared image counts and thread identity. WoW64 translates
  the 32-bit driver's base for the server
  lookup only. A native caller gets the driver's address without the window offset;
  Wine's WoW64 conversion still clears the image base in both layouts.
  These tests don't establish the continued operation of any third-party driver.
- `0199-ntoskrnl-mdl-view-lifetime.patch`: Wine aliases the original address for an MDL
  mapping. Defer unmapping the underlying data section until the last such mapping is
  released. The bookkeeping is serialized with Wine's view tree. This does not pin
  physical pages or create a second address. `tests/runtime/mdl-view-lifetime.c` checks
  two disjoint MDLs, repeated mapping and concurrent release.
- `0200-ntoskrnl-device-stack-queries.patch`: `IoGetLowerDeviceObject` and
  `IoGetDeviceAttachmentBaseRef` traverse the real attachment chain and take references
  before releasing the stack lock. `tests/runtime/driver-stack.c` checks the links on
  three devices, detachment and reference ownership. File-system VPBs aren't modeled.
- `0201-ntoskrnl-query-file-information.patch`: use `NtQueryInformationFile` on a temporary
  handle for ordinary files and send `IRP_MJ_QUERY_INFORMATION` to a device stack directly.
  `tests/runtime/driver-file.c` queries a file after closing its original handle and checks
  short buffers and invalid classes. `driver-thread.c` checks pending requests completed
  inline and from a separate system thread.
- `0202-services-select-the-driver-host-architecture.patch`: build `winedevice.exe` as
  ARM64X. On ARM64, use Wine's MSI custom action server mechanism to start its ARM64EC
  side for AMD64 driver images. Don't share a host across incompatible machines in the
  same service group. Probe the default `System32\drivers\<service>.sys` if `ImagePath`
  is absent. A WoW64 installation with both a native and a redirected x86 image keeps
  the x86 route. Select 32-bit host directories by machine, without changing general
  file redirection. Undo the pending driver association if the control lock times out
  before dispatch. `tests/runtime/driver-checks.sh` uses local drivers in a disposable
  prefix: ARM64, x64 with the MinGW DDK and FEX, and i386 with 32-bit translation.
  This Runtime doesn't build an ARM32 host.
- `0203-ntoskrnl-open-files-without-device-hint.patch`: declare the full 15-argument
  `IoCreateFileSpecifyDeviceObjectHint` interface. For ordinary files with no hint or
  special I/O manager options, pass the open to `NtCreateFile`. Explicit hints remain
  unsupported rather than silently routing to the wrong device. `driver-file.c` checks
  that a rejected hint does not create the file and a subsequent ordinary create works.
- `0204-rtl-generic-avl-tables.patch`: share one AVL implementation between `ntdll`
  and `ntoskrnl`. The kernel Full lookup and insert operations use the same nodes as
  ordinary lookup, insertion, enumeration and deletion. The caller supplies comparison,
  allocation, deallocation and locking. `tests/runtime/driver-avl.c` checks ordering,
  parent links, height, balance and stable addresses after each insert and delete, plus
  duplicate keys and allocation failure. `tests/runtime/ntdll-avl.c` runs 50,000 mixed
  inserts and deletes with variable-sized records through the separate user-mode exports.
  Indexed lookup (`RtlGetElementGenericTableAvl`) remains unimplemented.
- `0205-server-route-concurrent-mach-ports.patch`: multiple processes can send their
  startup port pairs before the server handles any one `init_process_done`. Save each
  send right on its actual thread, checking the Mach audit trailer's sender PID against
  the registered thread, and never block the server waiting on an empty queue. Both
  startup ports are required; D3DKMT also rejects a missing right. Uses macOS `libbsm`
  without another protocol change. `driver-checks.sh` concurrently launches two device
  clients and a module enumerator while a driver is running.
- `0206-ntoskrnl-file-device-queries.patch`: `IoGetBaseFileSystemDeviceObject` selects
  the file's own volume, the underlying device's volume for non-direct opens, or the
  storage device. `IoGetRelatedDeviceObject` returns the top of that stack. Both
  return borrowed pointers. Information requests take a reference before calling the
  stack. `driver-stack.c` supplies volume parameter blocks on real test devices;
  this doesn't mount file systems or add device stacks to ordinary Unix files.
- `0207-ntoskrnl-driver-load-and-stop-errors.patch`: balance the image load when
  `DriverEntry` fails in a surviving host. Reject an unsupported `ZwUnloadDriver`
  and return its error to the caller of a forwarded STOP. A second control must not
  detach the driver from the host. `driver-unload.c` tests fresh image state after
  failure, two refused stops, device I/O, and a successful stop on retry.
- `0208-server-device-file-lifetime.patch`: after a successful device open, send
  `IRP_MJ_CLEANUP` at the last handle and `IRP_MJ_CLOSE` only after outstanding
  requests and kernel references have drained. A rejected open gets neither.
  Keep the local file alive through a pending close and reject unloading its base
  driver as busy. This does not cover arbitrary filter or worker teardown.
  Match late cancellations against pending request IDs, not recycled IRP addresses.
  HTTP and HID cancel pending receives and reads at cleanup, before those requests
  can block close. `mouhid` sends the actual close operation rather than treating
  a zero IOCTL code as another create. This step introduced standalone protocol 996.
  `driver-lifetime.c` gates cleanup and close; `driver-unload.c` checks `ERROR_BUSY`
  and continued I/O. `driver-http.c` submits through a duplicate and checks for
  premature cleanup after another receive has been dispatched. It needs no listener.
  `driver-hid.c` uses a synthetic device, not physical hardware.
- `0209-ntoskrnl-open-local-device-objects.patch`: replace the static device and
  NULL file returned by `IoGetDeviceObjectPointer` with a referenced file and a
  borrowed device at the top of its stack. The server checks the name, access and
  owning host. The caller dispatches CREATE directly so an IOCTL on the request
  thread cannot queue work to itself and deadlock. Closing the temporary handle
  queues cleanup; releasing the file allows final close. `driver-pointer.c` checks
  synchronous and pending opens, a case-insensitive symbolic link, failed opens,
  deletion during CREATE and rejection of another host's device. This does not
  mount volumes, follow filesystem reparses or proxy pointers across processes.
  Regenerate standalone protocol **997** with `tools/make_requests` and rebuild
  the server and clients together.
- `0210-ntoskrnl-reserve-driver-names.patch`: reserve a case-insensitive driver
  name before running its initializer. A losing `IoCreateDriver` must not run
  its callback or remove the original registration. Take references under the
  lookup lock; keep recursive PnP startup on the initializing thread working
  without exposing a partial driver to another thread. Keep the name through
  the final service status update. Report the configured driver service type:
  a worker reporting `STOPPED` still sends the SCM update, but must not take
  the Win32 dispatcher lock while the dispatcher is waiting for that worker.
  At host exit, stop accepting registrations and wait up to five seconds for
  initialization, root enumeration and explicit unload. Remove PnP devices
  before unloading services from a separate list, not the changing name tree.
  On timeout leave teardown to process exit. `driver-register.c` checks name
  collisions, rollback and reuse; `driver-nested.c` gates startup and unload
  on system threads; `driver-shutdown.c` verifies the unload callbacks of nine
  directly loaded children. This does not track arbitrary driver workers or
  dependencies. For the specific case of WDF clients, see `0211`.
- `0211-wdfldr-bind-registered-driver-libraries.patch`: replace the standalone
  loader's shared dummy table and globals. Look up `Service` under
  `Control\Wdf\Kmdf\<component>\Versions`, from major/minor/build down to the
  base key. Only missing keys and values allow fallback. The selected driver
  must register its library in the same host. Pass the client driver and path
  to the provider; it supplies the function table and per-client globals. Hold
  the provider through registration, use and unregistration. Unload clients
  before providers at host exit. A refused decommission can be retried; a
  failed final release after `DriverUnload` reserves the name, dependency and
  code until process exit and reports the failure to the SCM. The tests cover
  malformed values, two table layouts, version negotiation between separate
  images, failure rollback and exit ordering. This **does not install KMDF**:
  without an appropriate mapping and working provider, binding now fails.
  One role per service; class extensions and cross-host binding are unsupported.
  See [driver host and WDF tests](../docs/project-information/65-driver-host-and-wdf.md).
- `0212-wdfldr-trace-framework-binding.patch`: use `WINEDEBUG=-all,trace+wdfldr`
  to see the requested version and function count before negotiation, then
  either a lookup error or the selected service and version depth. Separate
  status lines cover library registration, provider binding and explicit
  unbind. These diagnostics do not change the result or install a provider.
- `0213-ntoskrnl-report-driver-start-errors.patch`: when driver initialization
  fails, send the translated error with `STOPPED`. Previously both status
  query APIs could report exit code zero even though `StartServiceW` failed.
  Report the error without retaining the registration, so an ordinary failure
  can be retried. An irreversible framework cleanup failure still takes
  precedence in the service record. The tests check both query APIs, an
  ordinary failed `DriverEntry`, a missing mapping, a missing provider image,
  a successful retry and the case where entry and cleanup both fail.
- `0214-ntoskrnl-driver-object-extensions.patch`: implement
  `IoAllocateDriverObjectExtension` and `IoGetDriverObjectExtension` for
  driver objects owned by the host. A client identifier, including `NULL`,
  selects one zeroed allocation per object. Concurrent losers get a collision
  and a null result. Old references keep their extensions after deregistration
  or failed initialization, even when another object takes the name. The
  framework uses this facility to associate its driver with a WDM object;
  it does not by itself supply a framework. See `driver-extension.c`.
- `0215-ntoskrnl-trace-driver-initialization.patch`: `trace+driverinit` shows
  the service name, whether the host reached the PE entry point and its
  return status before cleanup. A separate record covers an image that
  could not be loaded. Use with `trace+wdfldr` to distinguish a successful
  framework bind from a successful driver start, without enabling `relay`.
- `0216-wdfldr-trace-invalid-bind-requests.patch`: `trace+wdfldr` reports an
  invalid binding structure or component before lookup. A malformed registry
  value still reports a lookup error. Neither path logs the rejected input.
- `0217-ntoskrnl-processor-groups-and-broadcasts.patch`: implement processor
  number/index conversion, group masks, nested affinity save/restore and
  `KeIpiGenericCall` in Wine's single processor group. The source callback
  runs on the calling thread. Other logical processors join it at a barrier;
  the call returns the source result only after all workers have returned.
  These are Windows-visible processor assignments, not hardware interrupts
  or physical core pinning on macOS.
  The server keeps the user's current mask while an override is active.
  This step introduced protocol **998**; a 997 server cannot apply the override.
- `0218-ntoskrnl-guarded-mutex-try-acquire.patch`: implement the nonblocking
  acquire with the same fastcall ABI as the other guarded mutex operations.
  Keep critical and guarded nesting separate in the APC state queries.
  This does not implement delivery of kernel APCs. `driver-scheduler.c`
  checks affinity, broadcasts, lock contention and the two kinds of region.
- `0219-ntoskrnl-defer-final-object-release.patch`: drop ordinary references
  immediately and queue the last one for release on a worker. A retained
  file must still get exactly one final CLOSE. See `driver-lifetime.c` and
  `driver-extension.c`.
- `0220-wdfldr-query-loader-interfaces.patch`: support `WdfLdrQueryInterface`
  for the standard and diagnostic interfaces and read DWORDs from the KMDF
  `Diagnostics` key. Never create the key as a side effect of a query.
- `0221-wdfldr-open-provider-device.patch`: when a library supplies a device
  name, open its control device in kernel mode before commissioning it.
  Finish CLOSE before unmapping the provider, including on rollback. Rebuild
  the server and clients together after regenerating protocol **999** with
  `tools/make_requests`. `driver-wdf-split.c` tests registration through the
  interface, denied opens, pending closes, refused stops and reloads.
- `0222-kernel32-thread-profiling.patch`: Wuthering Waves 4.0 reported a
  damaged `kernel32.dll` (error 39) with four thread profiling exports
  missing. Track the owner and lifetime of each profile. Unconfigured
  counters read zero at the selected indices. Dispatch accounting is not
  available and returns `ERROR_NOT_SUPPORTED`. See `missing-functions.c`.
- `0223-riched20-respect-utf8-rtf-input.patch`: preserve UTF-8 literal text
  in `EM_SETTEXTEX` and `EM_STREAMIN` without changing how hexadecimal
  escapes are decoded. Show the saved result of an RTF field, not its
  instruction. `richedit-utf8.c` checks selection, links and legacy text.
- `0224-ntoskrnl-framework-startup.patch`: open each driver's own keys,
  return the loaded path in pool memory, query system time and alignment,
  and report unavailable kernel tracing rather than aborting the host.
  Queue, cancel and flush deferred callbacks on a serial worker. See
  `driver-wdf-lookup.c`, `driver-scheduler.c` and [note 65](../docs/project-information/65-driver-host-and-wdf.md).
- `0225-ntoskrnl-secure-devices.patch`: create the named device with its
  DACL, check opens using the caller's Wine token, and pass the granted
  rights through CREATE completion. Honor class DWORDs and binary DACL-only
  descriptors. Unsupported class policy fails creation. Regenerate protocol
  **1000** and rebuild both sides. See `driver-security.c`.
- `0226-ntoskrnl-driver-execution-levels.patch`: HAL and kernel calls share
  the servicing thread's logical interrupt level. Save and restore it around
  fast mutexes, spin locks, DPCs and processor broadcasts. This does not
  mask host interrupts or confer kernel privileges. See `driver-scheduler.c`.
- `0227-ntoskrnl-interrupt-clocks.patch`: distinguish elapsed and awake time
  using macOS continuous and uptime clocks. Publish sleep bias with the shared
  interrupt time. Use 64-bit ticks and return timer intervals in 100 ns units.
  Rebuild the server, PE ntdll and ntoskrnl together. See `driver-scheduler.c`.
- `0228-ntoskrnl-file-create-context.patch`: route all three `IoCreateFile`
  variants through the same checks. Driver-local buffers (`IO_NO_PARAMETER_CHECKING`)
  use ordinary `NtCreateFile` access and sharing checks. Reject unrelated device hints,
  malformed contexts and unsupported extended attributes, initial allocation requests,
  other I/O manager options, ECPs, transactions and silos before creating a file.
  `driver-file.c` checks rejection, status propagation, creation and conflicting opens.
- `0229-ntoskrnl-trace-driver-shutdown.patch`: `trace+driverinit` distinguishes
  a forwarded service STOP from a host STOP or SHUTDOWN. Trace refused unloads,
  setup failures, the void `DriverUnload` callback, cleanup status, retained
  images and the host loop's return. This does not identify the caller or
  change unload policy. Rebuild `winedevice.exe` and `ntoskrnl.exe` together.
  See `tests/runtime/driver-checks.sh --trace-wdf` and [note 65](../docs/project-information/65-driver-host-and-wdf.md#reading-a-shutdown-trace).
- `0230-ntoskrnl-executive-timers.patch`: implement `ExAllocateTimer`,
  `ExSetTimer`, `ExCancelTimer` and `ExDeleteTimer` for ordinary synchronization
  and notification timers. A rearm cannot discard a callback already in the
  DPC queue. Deletion waits for outstanding callbacks or defers destruction.
  High-resolution and no-wake attributes are unsupported; the legacy `Ke*`
  timers are unchanged. Rebuild `ntoskrnl.exe` and its import libraries. See
  `driver-scheduler.c` and the [optional KMDF check](../docs/project-information/65-driver-host-and-wdf.md#ordinary-executive-timers).
- `0231-services-trace-driver-controls.patch`: rebuild `services.exe` to add
  SCM observations to `trace+driverinit`. Distinguish a validated driver or
  host STOP request, its Win32 result, a service reporting its own state,
  shared-host shutdown, and SCM cleanup after process exit. The associated
  host ID is not the RPC caller. No new timeout or change to STOP policy.
  See `driver-unload.c` and [note 65](../docs/project-information/65-driver-host-and-wdf.md#reading-the-service-managers-side).
- `0232-ntoskrnl-device-initialization.patch`: set `DO_DEVICE_INITIALIZING`
  before publishing ordinary and secure device objects. KMDF checks this
  flag when creating a default control-device queue and clears it during
  `WdfControlFinishInitializing`. Rebuild `ntoskrnl.exe`. No changes to
  device access, exclusivity, WDF checks or server protocol. See
  `driver-pointer.c`, `driver-security.c` and the optional [KMDF queue
  test](../docs/project-information/65-driver-host-and-wdf.md#control-device-initialization-and-io-queues).
- `0233-ntoskrnl-partial-mdls.patch`: implement `MmSizeOfMdl` and
  `IoBuildPartialMdl` in their existing export slots. Use pointer-sized page
  frame entries. Distinguish an alias borrowed from a parent MDL from one
  acquired by the partial MDL itself; only the latter holds its own `0199`
  section reference. Rebuild both `ntoskrnl.exe` images and their import
  libraries. See `driver-mdl.c`, `mdl-view-lifetime.c` and [note 65](../docs/project-information/65-driver-host-and-wdf.md#partial-io-buffers).
- `0234-msvcrt-fh4-bbt.patch`: let `__CxxFrameHandler4` read the optional
  basic block transformation (BBT) field before looking up a catch. Decode
  the five-byte form as a tag followed by a little-endian 32-bit value.
  The reserved header bit still rejects the descriptor. Rebuild both
  `vcruntime140_1.dll` and `ucrtbase.dll`. See the [x64 FH4 comparison](../docs/project-information/65-driver-host-and-wdf.md#0234-x64-fh4-exception-handling).
- `0235-ntoskrnl-coalescable-timers.patch`: implement `KeSetCoalescableTimer`
  and `KeReadStateTimer`, fix the 64-bit `KTIMER` layout and use the host DPC
  queue instead of calling driver code from the timer worker. Cancellation
  leaves already queued DPCs for the driver to drain. Rebuild `ntoskrnl.exe`
  and its import libraries for both targets. See `driver-scheduler.c`.
- `0236-ntdll-threadpool-timer-windows.patch`: recompute a coalesced wakeup
  when an insertion behind the first timer falls inside its tolerance window.
  Keep the `0179` idle timer optimization. Rebuild both Windows `ntdll.dll`
  images. See `threadpool-timers.c` and the [timer comparisons](../docs/project-information/65-driver-host-and-wdf.md#wdm-timers-and-coalescing-windows).
- `0237-ntoskrnl-irp-completion.patch`: select each callback using the current
  IRP status and cancel flag. Propagate pending across missing or filtered
  callbacks. `IoSetCompletionRoutineEx` holds the owning driver and device
  until the callback returns or is filtered out. Rebuild both `ntoskrnl.exe`
  images and their import libraries. See `driver-completion.c`, `driver-nested.c`
  and the [lifetime checks](../docs/project-information/65-driver-host-and-wdf.md#completion-selection-and-driver-lifetime).
- `0238-ntoskrnl-request-metadata.patch`: keep activity IDs on logical kernel
  threads. Store a copied activity ID and a wake mark per allocated IRP,
  clear them on reuse and remove the private entry before freeing the IRP.
  Neither operation changes the public IRP layout or driver context.
- `0239-ntoskrnl-wmi-provider-id.patch`: return a host-local 32-bit provider ID
  for a 64-bit device or its pointer value on i386. This does not register a
  provider or deliver WMI events. For `0238` and `0239`, rebuild both kernel
  images and import libraries. See [driver-metadata.c](../tests/runtime/driver-metadata.c)
  and the [three-architecture checks](../docs/project-information/65-driver-host-and-wdf.md#request-metadata-and-wmi-provider-ids).
- `0240-server-process-status.patch`: set `FINEWINE_PROCESS_STATUS=1` before
  starting the server to distinguish termination requests from the last
  thread's final 32-bit process status. Rebuild `wineserver` only. No request
  or protocol changes. See the [process exit status check](../scripts/README.md#process-exit-status-check).
- `0241-cfgmgr32-interface-lists.patch`: count UTF-16 code units for the W
  API and encoded bytes for A. Return `CR_BUFFER_SMALL` if the final list NUL
  does not fit. [interface-nodes.c](../tests/runtime/interface-nodes.c) checks
  both encodings and registers two fictional devices in the test prefix.
- `0242-ntoskrnl-device-interfaces.patch`: implement `IoGetDeviceInterfaces`
  using ConfigMgr via SetupAPI. Return an allocated list of NT paths, optionally
  filtered by physical device or including inactive interfaces. Rebuild both
  `cfgmgr32.dll` and `ntoskrnl.exe` for ARM64X and i386. See the
  [driver checks](../tests/runtime/driver-interfaces.c).
- `0243-ntoskrnl-interface-notifications.patch`: implement device interface
  subscriptions within one driver host. Defer links and arrival events until
  a pending START succeeds, share the NT link across reference strings and
  drain callbacks on `IoUnregisterPlugPlayNotificationEx`. At `0243`, file-target
  and hardware-profile subscriptions are unsupported. Rebuild ARM64X and i386
  `ntoskrnl.exe` and both import libraries. See the [pending START test](../tests/runtime/driver-pnp-start.c)
  and [notification checks](../docs/project-information/65-driver-host-and-wdf.md#device-interface-notifications).
- `0244-server-device-file-names.patch`: pass the remaining path after device
  lookup in `FILE_OBJECT.FileName`, including a reference string when present.
  Keep a per-open copy through pending CREATE, CLEANUP and CLOSE. Preserve
  object-only provider controls and reject unresolved child names on the
  mount manager and raw disks. Regenerate protocol **1001** and rebuild
  `wineserver`, Unix `ntdll.so`, and ARM64X and i386 builds of `ntoskrnl.exe`
  and `mountmgr.sys`. See the [name and access checks](../docs/project-information/65-driver-host-and-wdf.md#device-file-names-at-create).
- `0245-server-device-name-queries.patch`: send `FileNameInformation` to the
  driver of the open file. Combine its reply with the device name for
  `ObjectNameInformation`, preserving partial results for WoW64 callers.
  Within the owning host, keep the base object name without queuing back
  to the same pump. Regenerate protocol **1002** and rebuild `wineserver`,
  Unix `ntdll.so`, native ARM64 `wow64.dll` and both ARM64X and i386
  `ntoskrnl.exe` images. See the [query checks](../docs/project-information/65-driver-host-and-wdf.md#querying-an-open-device-file-name).
- `0246-ntoskrnl-target-notifications.patch`: query the open file's stack
  for the controlling physical device. Deliver copied custom reports in
  order, including those queued during surprise removal, before the final
  notification. While waiting for a pending relation or synchronous report,
  service one nested level of same-host I/O without retiring the outer call.
  Regenerate protocol **1003** and rebuild `wineserver`, Unix `ntdll.so`
  and both ARM64X and i386 `ntoskrnl.exe` images together. See the
  [file-target checks and limits](../docs/project-information/65-driver-host-and-wdf.md#file-target-notifications).
- `0247-ntoskrnl-process-properties.patch`: query the referenced object on
  demand rather than holding a creation-time debug-port snapshot. The WOW64
  pointer is available from 64-bit hosts. Keep the existing ordinal assignments.
- `0248-services-track-nested-driver-instances.patch`: keep each nested driver's
  status with its reporting handle. A second instance still running in another
  host must not disappear from SCM queries when the first one unloads. A plain
  open handle is not a report. This does not keep a process or module alive.
- `0249-ntoskrnl-bugcheck-reason-records.patch`: register and remove reason
  callbacks, reject duplicate registrations and allow record reuse. No crash
  dump processing or callback dispatch is implemented.
- `0250-ntoskrnl-executive-push-locks.patch`: use a pointer-sized SRW lock for
  ordinary shared/exclusive acquisition, try and release. The caller controls
  its critical region. Nonzero flags do not model priority boosts. See the
  [driver controls](../docs/project-information/65-driver-host-and-wdf.md#0247-to-0250-driver-controls).
- `0251-ntdll-service-notification-diagnostics.patch`: in `NtRaiseHardError`,
  require both `trace+servicenotify` and a valid `FINEWINE_SERVICE_CODE`.
  Only inspect `STATUS_SERVICE_NOTIFICATION` (with or without the error-mode
  override) with four parameters and mask 3. Check guest and host read access
  before each copy. Do not read the text if its byte count is odd, exceeds
  `MaximumLength` or covers more than 1,024 UTF-16 code units. Compare one
  complete decimal triplet up to the first NUL or the counted end. Log only
  the result, never the caption, message or numbers. No dialog or simulated
  reply: the call still returns `STATUS_NOT_IMPLEMENTED` and leaves the
  response untouched. See the [notification checks](../scripts/README.md#service-notification-checks).
- `0252-ntoskrnl-audit-parameters.patch`: `SeSetAuditParameter` replaces one
  of 32 slots in an absolute `SE_ADT_PARAMETER_ARRAY`, independent of
  `ParameterCount` and the 28-parameter generic audit limit. Copy fixed-width
  values, including pointer values, but borrow GUIDs and validated SIDs from
  the caller. Leave the header alone and the old slot intact on failure.
  Self-relative arrays and unhandled types are unsupported. No audit policy
  decision or event submission. See [driver-audit.c](../tests/runtime/driver-audit.c).
- `0253-ntoskrnl-driver-io-diagnostics.patch`: `trace+driverio` reports local
  device and driver object lookups separately from requests in the main and
  nested host loops. Trace `Begin`, dispatch `Return` and IRP `Complete` by
  operation class. Completion can precede the return or run on another thread;
  a conversion failure or a locally answered query may have no IRP. The trace
  changes no requests or statuses and omits names, addresses, control codes,
  sizes and buffer contents. See [driver I/O traces](../scripts/README.md#driver-io-traces).
- `0254-ntoskrnl-device-publication.patch`: remove `OBJ_OPENIF` from both
  `IoCreateSymbolicLink` and `IoCreateUnprotectedSymbolicLink`. A duplicate
  returns `STATUS_OBJECT_NAME_COLLISION` without taking over the original
  link or changing access checks. `trace+driverio` adds device registration
  (named, unnamed or generated), device deletion and link publication status.
  For `IoDeleteSymbolicLink` it reports only the open for deletion, not proof
  of removal. [driver-pointer.c](../tests/runtime/driver-pointer.c) checks both
  collisions and opens the original target through the same link.
- `0255-server-device-open-diagnostics.patch`: opt in with
  `FINEWINE_DEVICE_OPEN=1` at server startup. Report the last stage and
  initial status of each managed open, not its IRP completion. Ordinary
  object lookup failures have no known host. No names, handles, access
  masks or payloads. See the [trace checks](../scripts/README.md#driver-io-traces).
- `0256-server-global-dos-device-directory.patch`: name the existing global
  directory `\GLOBAL??` and resolve the root `??` component to it. Keep
  `\DosDevices` pointing to `\??`. This is still one map per prefix, not
  per-logon mappings or new Unix drive mappings. [driver-security.c](../tests/runtime/driver-security.c)
  compares directory identities, reads the same link, opens relative to each
  directory and checks access denials and exclusivity across aliases.
- `0257-ntoskrnl-file-synchronous-flags.patch`: derive `FO_SYNCHRONOUS_IO`
  and `FO_ALERTABLE_IO` from the CREATE options, not the requested access. For
  an existing handle, use the server's mode information if available. The
  [query fixture](../tests/runtime/driver-query.c) checks the flags at CREATE
  and on a later request, against the client's `FileModeInformation`.
- `0258-server-resolve-device-link-suffixes.patch`: collect the device-relative
  name from the innermost link out to the caller's suffix. Only live driver
  devices can consume a tail. Direct host-local opens now return the actual
  UTF-16 name, which can be longer than the caller's input. Retry a short
  reply before allocating handles or dispatching CREATE. Regenerate protocol
  **1004** and rebuild `wineserver`, Unix `ntdll.so` and both `ntoskrnl.exe`
  images as a set. See [driver-pointer.c](../tests/runtime/driver-pointer.c)
  and [driver-security.c](../tests/runtime/driver-security.c).
- `0259-server-unresolved-file-namespaces.patch`: classify a missing leaf by
  the actual parent reached by the file lookup. `lookup-dos`, `lookup-device`
  and `lookup-pipe` disclose no leaf text or target identifier. Other failures
  stay `lookup`. The [trace verifier](../tests/runtime/driver-io-check.py)
  requires all three controls and rejects unexpected fields.
- `0260-server-device-create-results.patch`: forward the caller's creation
  disposition and file attributes separately from object attributes and
  create options. A device open collects its handle and final status block
  from a thread-bound server result, not a client callback. Keep the full
  pointer-sized result, including zero, distinct from buffer lengths. Do not
  synthesize extended attributes or allocation size. Regenerate protocol
  **1005** and rebuild `wineserver`, Unix `ntdll.so` and both `ntoskrnl.exe`
  images together. See [driver-query.c](../tests/runtime/driver-query.c).
- `0261-server-dos-drive-lookup-diagnostics.patch`: under `FINEWINE_DEVICE_OPEN=1`,
  distinguish a missing letter-colon leaf in the DOS directory from other
  missing names. Report `lookup-drive`, never the letter. No changes to drive
  mappings or to lookup results. See [driver-security.c](../tests/runtime/driver-security.c).
- `0262-ntdll-native-volume-paths.patch`: for ordinary `FILE_OPEN` requests
  below a native hard disk volume, require an exact MountMgr record, matching
  DOS link and existing local mapping. Check the volume and each component,
  preserve sharing failures, and reject dot components, symlinks and mount
  crossings. This is not a new drive mapping or general reparse support.
  See [driver-volume.c](../tests/runtime/driver-volume.c).
- `0263-kernelbase-dos-device-queries.patch`: bound the NT character count
  before converting a Win32 buffer size to 16-bit bytes. Retry a short
  directory entry without advancing the enumeration; return an error rather
  than a partial list. [dos-device-queries.c](../tests/runtime/dos-device-queries.c)
  checks temporary links, large buffers and exact termination.
- `0264-server-claim-device-open-handles.patch`: keep a provisional CREATE
  handle non-inheritable until the opening thread claims it. Preserve a
  valid handle and completion information for informational success. Reserve
  the cleanup IRP before the driver can accept an open. The [lifetime
  fixture](../tests/runtime/driver-open-lifetime.c) keeps a child alive
  across an abandoned CREATE and checks exclusive reopen and handle flags.
- `0265-ntdll-temporary-volume-handles.patch`: a temporary MountMgr or disk
  handle stays attached to its private CREATE wait. Closing that wait or
  cleaning up the thread releases the handle. Verify volume access before
  opening the mapped directory, then check its identity. Return a missing
  path for a file used as an intermediate directory. Regenerate protocol
  **1006** and rebuild the matching `wineserver` and Unix `ntdll.so`.
  See [driver-volume.c](../tests/runtime/driver-volume.c).
- `0266-server-process-handle-count.patch`: return the number of live slots,
  not table capacity or a fixed zero. Normal allocation, handle inheritance
  and successful close update one counter per table. A limited-query process
  handle is required. Regenerate protocol **1007** and rebuild `wineserver`
  and Unix `ntdll.so`. The [self-query test](../tests/runtime/process-handle-count.c)
  uses anonymous events; the [volume test](../tests/runtime/driver-volume.c)
  also checks repeated opens for leaked handles.
- `0267-ntdll-system-root-opens.patch`: match a complete native `\SystemRoot`
  component and walk from the verified Windows drive. This supports opening
  existing files and directories and querying basic and full attributes, not
  creating files, opening reparse points or deleting on close. Rebuild Unix
  `ntdll.so` and native `wow64.dll`. See [driver-system-root.c](../tests/runtime/driver-system-root.c).
- `0268-ntdll-immediate-lock-completion.patch`: after Wine grants an overlapped
  file lock inline, use the existing completion port association. Do not post
  on a failed lock, a suppressed event or skip-on-success. Does not implement
  queued lock waits. See [file-lock-completion.c](../tests/runtime/file-lock-completion.c).
- `0269-wow64-driver-store-redirection.patch`: match the actual `DriverStore`
  directory in both redirectors and exercise the native directory and
  `FileRepository` from i386. Keep normal `System32` redirection elsewhere.
- `0270-services-configuration-lifetime.patch`: distinguish `NULL` from an
  empty dependency list, publish group and service lists together and check
  for deletion at the public SCM start entry. The SCM can still use a
  temporary driver host. Rebuild `services.exe`. See [service-configuration.c](../tests/runtime/service-configuration.c).
- `0271-services-native-driver-store.patch`: align the SCM host selector with
  `0269`. A WoW64 service installer tests native `DriverStore` and a similar
  name that must still redirect. Rebuild native `services.exe`.
- `0272-ntdll-mapped-parent-sharing.patch`: use metadata access for private
  parent handles, without changing the caller's access on the final object.
  See [driver-volume.c](../tests/runtime/driver-volume.c) and
  [driver-system-root.c](../tests/runtime/driver-system-root.c).
- `0273-ntoskrnl-buffered-control-requests.patch`: keep input, output bounds
  and ownership separate for `METHOD_BUFFERED` calls built by a driver.
  Return valid output only at final completion. Rebuild both native and i386
  `ntoskrnl.exe`. See [driver-buffered-ioctl.c](../tests/runtime/driver-buffered-ioctl.c).
- `0274-winegstreamer-opt-in-unreal-engine-system-memory-video.patch`: with
  `FINEWINE_UNREAL_ENGINE_VIDEOS=1`, use system-memory samples for Unreal Engine's Electra
  player. See [note 66](../docs/project-information/66-unreal-engine-videos.md).

Dropped in the move to Wine 12.0-rc1 because upstream has them (doc 54): `0104` (msi: x64 custom
actions in an x64/ARM64EC custom action server on ARM64; upstream a1e2ee08) and `0125` (win32u:
8-bit bitmaps from an 8-bit display DC get the default palette; upstream 80bac988, Wine bug
60531). Their numbers stay unused, as does `0089`.

## `fex/` — the x64 emulator

Applied by `scripts/build-fex.sh` to FEX at the commit pinned in `finewine-sources.lock`
(release FEX-2612). FEX's Windows ARM64EC build is installed in the runtime as `xtajit64.dll`,
and its WOW64 build (for 32-bit programs) as `xtajit.dll`. All are FineWine's own local patches:
FEX does not accept AI-written code, so none is sent upstream. Moving FEX: test the new build in
a private prefix first ([53-fex-2612-update.md](../docs/project-information/53-fex-2612-update.md)).

Both Windows builds use the ordinary calling convention for fallback helpers. The pinned
compiler's `preserve_all` code overwrote a saved register in x87 sine and cosine, corrupting
loop indices in x64 programs. `tests/runtime/x87-precision.c` checks the index and the result
in both precision modes.

| Patch | What it does |
|---|---|
| `0001` | read the TEB from thread-specific data on macOS (not x18) |
| `0002` | guard the call-return stack with whole 16K host pages |
| `0003` | name an unknown ARM CPU as the host does ("Apple M3") |
| `0004` | conditional loops can be suspended (Genshin warning-screen freeze) |
| `0005` | commit the lookup tables a piece at a time under Wine |
| `0006` | rpmalloc commits a page as its blocks are handed out |
| `0007` | commit call-return stacks and compile buffers as they are used |
| `0008` | a compact record of each thread's cached blocks |
| `0009` | remove the overcommit mark before freeing the tables (upstream ordering bug) |
| `0010` | switches to turn off piecewise commit and the loop-suspend check |
| `0011` | 32-bit guests in a window above 4 GB |
| `0012` | 32-bit guests: FEX's own data read through guest memory operations |
| `0013` | ARM64EC: dropping a block from generated code counts as inside the emulator |
| `0014` | trap writes to generated code a host page at a time (issue 128) |
| `0015` | Wine's processor count; FineWine's names for Wine's exports |
| `0016` | the hidden hypervisor bit hides the hypervisor leaves too |
| `0017` | take `CTR_EL0` from the registry, not the register (FEX-2612 on macOS) |
| `0018` | stop decoding safely when a page becomes unreadable |
| `0019` | report the first inaccessible byte of a split instruction |
| `0020` | track remaps and validate individual instructions from writable executable pages |
| `0021` | check private executable mappings on an interval miss |
| `0022` | avoid repeated faults checking writable x64 code on mixed host pages |
| `0023` | specialize repeated x64 scalar and vector reads on mixed host pages |
| `0024` | code buffers writable and executable at once on macOS (MAP_JIT through runtime 0170, write scopes around every code-buffer write; `FEX_JITBUFFERS=0` turns it off) |
| `0025` | retain colliding hot x64 load sites in the checked-read table |

- `0001-arm64ec-read-the-teb-from-thread-specific-data-on-macos.patch` replaces FEX's ten reads
  of the TEB through x18 with the thread-specific data lookup the runtime uses.
- `0002-windows-guard-the-call-ret-stack-with-whole-host-pages.patch`: the call-return stack's
  guard pages are 64 KB, whole 16 KB Mac pages, instead of 4 KB.
- `0003-cpuid-name-an-unknown-arm-cpu-as-the-host-does.patch`: x64 programs are told the Mac's
  own name for its CPU ("Apple M3") instead of "Unknown ARM CPU" (macOS does not give programs
  the CPU ID FEX names CPUs by). The source form of the patcher's `ArmEmulatorIdentity` brand
  edit for CrossOver ARM. Its other part, the hypervisor bit, is FineWine's "Hide the hypervisor
  flag" setting (`FEX_HIDEHYPERVISORBIT=1`), on by default.
- `0004-jit-let-conditional-loops-be-suspended.patch`: a thread spinning in a loop that ends in a
  conditional jump back can be suspended. FEX looked for suspend requests only at block starts
  and unconditional jumps back, so SuspendThread + GetThreadContext on such a thread waited
  forever. Garbage collectors stop threads this way; Genshin Impact froze on its warning screen.
  Costs about 5% in a three-instruction loop, less in real ones. Tested by
  `tests/runtime/suspend-spin.c`.
- `0005-windows-commit-the-lookup-tables-a-piece-at-a-time-under-wine.patch`: each emulated
  thread reserves 272 MB for its block lookup tables. Under Wine FEX committed all of it at the
  first use; on Windows it commits 64 KB around each fault, and now does the same under Wine.
  Committed memory can be read, and on macOS a page that is only read still becomes real memory.
  Arknights: Endfield reads through its writable memory and grew to 40 GB in seven minutes.
  Tested by `tests/runtime/scan-memory.c` (16 idle threads: about 5 GB before, 370 MB after).
- `0006-rpmalloc-commit-a-page-as-its-blocks-are-handed-out.patch`: FEX's allocator committed
  a whole page at first use, 4 MB for an object up to 256 KB and 64 MB for one up to 8 MB. It
  hands blocks out in address order, so a page is now committed in 64 KB pieces as far as its
  blocks have been handed out. 6.5 GB of Endfield's 15.4 GB was in these pages. The patch
  reaches into the `External/rpmalloc` submodule; `git apply` in the FEX tree handles that.
- `0007-windows-commit-call-return-stacks-and-compile-buffers-as-they-are-used.patch`: the
  4 MB call-return stack and the 8 and 16 MB compile buffers of each thread are reserved and
  committed by the fault handler 64 KB at a time (`FEXCore::Allocator::VirtualOvercommit`).
  Only for memory that system calls never see. With 0006: 32 threads that ran 24,000 blocks
  each and then had all their memory read went from 1655 MB to 265 MB; speed unchanged.
- `0008-lookup-cache-a-compact-record-of-each-threads-cached-blocks.patch`: with
  `FEX_COMPACTBLOCKRECORDS=1`, each thread's record of the blocks it has cached is a sorted
  array of 32-bit offsets for each page of guest code instead of a hash set (about 60 bytes a
  block). On by default in FineWine prefixes; can be toggled off if a game misbehaves. In a
  32-thread test FEX's heap went from 103 MB to 56 MB. Tested either way by
  `tests/runtime/code-rewrite.c`.
- `0009-lookup-cache-remove-the-overcommit-mark-before-freeing-the-tables.patch`: an exiting
  thread freed its lookup tables and then removed their mark from the list of ranges that are
  committed on a fault; a thread starting in between could get the same address and lose its
  own mark, and then hung in exception handling. An upstream ordering bug.
  `tests/runtime/thread-churn.c` hung every time before.
- `0010-switches-to-turn-off-piecewise-commit-and-the-loop-suspend-check.patch`: for finding
  a fault without another build. `FEX_EAGERCOMMIT=1` commits lookup tables, allocator pages,
  call-return stacks and compile buffers whole again (undoes `0005`-`0007` at run time, and
  their memory saving); `FEX_NOLOOPSUSPENDCHECK=1` leaves out the check of `0004` (Genshin
  Impact then hangs again). `tests/runtime/reg-fault.c` checks that registers, flags and float
  state survive the commit faults taken in translated code.
- `0011-32-bit-guests-in-a-window-above-4-gb.patch`: the WOW64 build reaches all guest memory
  through a base (`FEX_GUEST_BASE`, 1 TB; see runtime patch 0043). Generated code adds it on
  every guest memory access, using x19 and x24, which are taken out of register allocation for
  32-bit guests; the decoder, the syscall bridge and the invalidation tracker convert between
  guest and host addresses (`FEXCore/Core/GuestBase.h`). The ARM64EC build has a base of zero
  at compile time and generates the code it did before.
- `0012-32-bit-guests-fex-s-own-data-read-through-guest-memory-operations.patch`: two places
  in the 32-bit build read FEX's own data with a guest memory operation, which 0011 sends
  through the guest's window: the x87 stack's slow path (now through the state register) and
  the segment descriptor table read when a segment register is loaded (now allocated inside
  the window). They worked only while FEX's memory happened to be inside the window.
- `0013-arm64ec-dropping-a-block-from-generated-code-counts-as-inside-the-emulator.patch`: the
  dispatcher's handler for a checked block whose code has changed was not marked as inside the
  emulator, so Wine reported its memory calls back while it held the code invalidation lock and
  the thread waited for itself. x64 programs hung with `FEX_SMCCHECKS=full` and would have with
  0014's check; the 32-bit build was not affected.
- `0014-windows-trap-writes-to-generated-code-a-host-page-at-a-time.patch`: a program that
  rewrites code it generated (a regular-expression or script compiler) tells nobody, so FEX
  traps the write by taking the write permission off the page. It did so 4K page by 4K page;
  the Mac's pages are 16K and Wine gives a host page every permission any of its four pages
  has, so the trap did nothing while a neighbour was writable, and lifting it for one page
  lifted it for four. Old translations kept running: HoYoPlay crashed in a Qt regular
  expression when a second game was located (issue 128). Pages are now trapped, untrapped and
  invalidated a host page at a time (16K under Wine on macOS); code that shares a host page
  with ordinary writable data cannot be trapped and is checked before each run instead.
  `FEX_SMCGRANULE=4096` puts the old unit back. Tested by `tests/runtime/code-rewrite-silent.c`.
  Write-up: [`docs/project-information/33-rewritten-code-and-16k-pages.md`](../docs/project-information/33-rewritten-code-and-16k-pages.md).
- `0015-windows-the-processor-count-wine-reports-and-finewine-s-names-for-wine-s-exports.patch`:
  FEX replaced the processor count Wine reports with its own plus one, so x64 and 32-bit
  programs saw one processor too many (9 on an 8-core Mac); Wine's count is kept, which also
  makes it follow `WINE_CPU_TOPOLOGY`. And FEX asks ntdll for `__finewine_get_version` and
  `__finewine_get_host_version` first, which a prefix that hides Wine's exports keeps.
- `0016-cpuid-hidden-hypervisor-bit-hides-the-hypervisor-leaves-too.patch`: with
  `FEX_HIDEHYPERVISORBIT=1` (the prefix setting "Hide the hypervisor flag", on by default) the
  hypervisor leaves from 0x40000000 answer zeros too; they named FEX ("FEXIFEXIEMU") to checks
  for a virtual machine whatever the bit said. Tested by `tests/runtime/cpu-identity.c`.
- `0017-windows-take-ctr-el0-from-the-registry-not-the-register.patch`: FEX-2612 reads the host's
  ID registers at process start, `CTR_EL0` with `mrs`, which macOS does not let programs do: every
  x64 and 32-bit program ended at once with an illegal instruction inside `xtajit64.dll` /
  `xtajit.dll`. The Windows front ends now take `CTR_EL0` from Wine's processor key
  (`CP 5801`), as they already did for every other ID register. `scripts/build-fex.sh` checks
  the built DLLs for the instruction. Write-up:
  [`docs/project-information/53-fex-2612-update.md`](../docs/project-information/53-fex-2612-update.md).

- `0018` and `0019`: a concurrent protection change ends the code read without taking another
  lock. A split instruction faults on the missing part even if decoding stops early. Test:
  `tests/runtime/straddle-fault.c`.
- `0020` and `0021`: section maps use the committed protections, not a guess from a PE header.
  Releasing or replacing a view retires the old code. A missed private mapping is checked one
  page at a time against the memory manager. On 16K hosts the default checks instructions with
  bytes on writable executable pages, including instructions starting on an RX neighbour,
  without using write traps. The slower `FEX_SMCCHECKS=full` is not needed for that case.
  `tests/runtime/code-remap.c` replaces a 145 MiB allocation at the same address and runs
  code at the start, middle and last page. See also `code-rewrite.c` and `code-rewrite-silent.c`.
- `0022`: with runtime patch 0158, the emulator checks each instruction against the current
  bytes without a fault on every check. Older runtimes, split instructions and cache misses
  use the original loads. `code-remap.c` and `code-rewrite-silent.c` cover changes of protection,
  code replacement and concurrent execution.
- `0023`: paired with runtime 0160, repeated x64 reads next to inaccessible pages automatically
  use checked reads. Ordinary load sites have no runtime lookup. A site that returns to ordinary
  memory drops its checks after a sustained run of misses and can become hot again. The hint
  identifies an instruction, not a permission. Older components keep using signal emulation.
  `tests/runtime/code-remap.c` covers unaligned scalar and vector loads, live flags, loops,
  returning to ordinary memory, suspending a reader, changing permissions and reusing large allocations.
- `0024`: paired with runtime 0170. Code buffers are converted to MAP_JIT memory when they are
  allocated, and `JITWriteScope` brackets every write into one: the copy of a compiled block,
  cached code, linking, unlinking and the unaligned-atomic backpatch. Other threads keep running
  the buffer while one writes, without a fault. `tests/runtime/code-buffer-churn.c` (8 threads,
  32,000 blocks) covers x64 and 32-bit, with and without `FEX_JITBUFFERS=0`.
- `0025`: the direct-mapped table in `0023` permanently excluded a second guest
  instruction with the same index, even if the first instruction had cooled.
  Probe up to 16 slots in a 32K-entry table. Keep full tags and stable IDs so old
  translations cannot retire another site. This lookup runs during translation
  and feedback, not on each guest read. `tests/runtime/bench-mixed-read.c` places
  eight loads at guest addresses with identical old indices, cools one and checks
  updated data. Compare the timed loop with counters off, then compare `read` and
  `hit` with `FINEWINE_MIXED_STATS=1`. This is a collision test, not a frame-time test.

## `dxmt/` — Direct3D 10 and 11 on Metal

Applied by `scripts/build-dxmt.sh` to DXMT at `DXMT_COMMIT` in `finewine-sources.lock`, in name
order (two patches share the number `0009`). The DLLs are built for ARM64EC with
`build-arm64ec-finewine.txt`, and a second time for 32-bit programs.

| Patch | What it does | Origin |
|---|---|---|
| `0001` | hand Direct3D 12 swap chains to Wine's DXGI (`winedxgi.dll`) | FineWine (half of runtime 0007) |
| `0002` | NGX for Direct3D 12 and Vulkan, with frame generation | FineWine |
| `0003` | tell FineWine when a program starts rendering | FineWine |
| `0004` | upscale a picture smaller than its window with MetalFX | FineWine |
| `0005` | what Streamline asks about the GPU at start-up | FineWine |
| `0006` | register `nvngx` under the name newer NGX SDKs read | FineWine |
| `0007` | upscaling follows a switch that can be thrown while running | FineWine |
| `0008` | pointers of 32-bit programs in FineWine's memory window | FineWine |
| `0009` | Honkai: Star Rail gets the GPU identity of its sister games | FineWine |
| `0010` | tessellation quad workloads fit what the pipeline declares | Siliconium |
| `0011` | three-float typed buffer views read three floats | MacGameFix |
| `0012` | a missing multisample count falls back to the highest the GPU has | Siliconium |
| `0013` | a render target larger than the depth buffer is drawn without it | Siliconium |
| `0014` | God of War gets `defuseFma` | MacGameFix |
| `0015` | DLSS for Direct3D 12 on vkd3d-proton | FineWine |
| `0016` | shader and pipeline compiles reach the FineWine overlay | FineWine |
| `0017` | Streamline's DLSS-G sees frame interpolation available | FineWine |
| `0018` | HDR keeps its brightness and is tone-mapped to the screen | FineWine |
| `0019` | the shared overlay header has the pipeline counters | FineWine |
| `0020` | count Metal views per window (white screen on swap chain recreation) | contributed (pull request 144, issue 82) |
| `0021` | unified-memory VRAM budget without double-counting, reacting to macOS memory pressure | FineWine |
| `0022` | keep a per-prefix Metal pipeline archive with a byte budget | FineWine |
| `0023` | opt in to concurrent Metal compilation and report archive hits to the detailed overlay | FineWine |
| `0024` | a display's colour gamut is kept until the display or its profile changes | FineWine |
| `0025` | borrow shader variant keys for the duration of a SQLite operation | FineWine |

- `0001-dxgi-hand-direct3d-12-swap-chains-to-wine-s-dxgi.patch` is the DXMT half of runtime
  patch 0007: DXMT's DXGI forwards swap chain creation for a Direct3D 12 command queue to
  `winedxgi.dll`.
- `0002-nvngx-ngx-for-direct3d-12-and-vulkan-with-frame-generation.patch` adds the Direct3D 12
  and Vulkan NGX entry points to DXMT's `nvngx.dll`, with DLSS super resolution and frame
  generation. They do no rendering themselves: each evaluation is handed to MoltenVK
  (`patches/moltenvk/0004`), for Direct3D 12 through Wine's vkd3d (`patches/runtime/0009`).
- `0003-winemetal-tell-finewine-when-a-program-starts-rendering.patch` leaves the same marker
  as runtime patch 0011 when a program starts using Direct3D 10 or 11.
- `0004-d3d11-upscale-a-picture-smaller-than-its-window-with-metalfx.patch`: a swap chain whose
  buffers are smaller than its window is in display pixels (by 5% to 4x) is upscaled to the
  window's pixels with MetalFX's spatial scaler, instead of being stretched by the window
  server. `FINEWINE_METALFX_AUTO=0` turns it off.
- `0005-nvapi-dxgi-what-streamline-asks-about-the-gpu-at-startup.patch`: adds
  `NvAPI_GetLogicalGPUFromPhysicalGPU`, where NVIDIA's Streamline stopped at startup in Endfield
  with the GPU reported as NVIDIA, and makes DXGI and NVAPI report Wine's adapter LUID so it
  agrees with `D3DKMTEnumAdapters2` and Vulkan. Whether the game then offers DLSS is untested.
- `0006-dxgi-register-nvngx-under-the-name-newer-ngx-sdks-read.patch`: the NGX SDK inside
  Streamline 2.10 reads the folder of `nvngx.dll` from the value `NGXPath` (driver service key,
  then the global key), not `FullPath`. Both are now written. Without it every NGX call came
  back "not implemented" and Endfield offered no DLSS.
- `0007-d3d11-winemetal-upscaling-follows-a-switch-that-can-be-thrown-while-running.patch`: the
  Direct3D 11 upscaling of `0004` can be switched while a program runs. `FINEWINE_METALFX_AUTO=0`
  only says it starts off; the notification state `finewine.metalfx.<process id>` (1 on, 2 off)
  overrides it. `FINEWINE_METALFX_SWAPCHAIN=0` turns the mechanism off.
- `0008-winemetal-pointers-of-32-bit-programs-in-finewine-s-memory-window.patch`: DXMT for
  32-bit programs. `scripts/build-dxmt.sh` builds DXMT's Windows DLLs a second time for 32-bit
  x86 (DXMT's own `build-win32.txt`) into `lib/dxmt/i386-windows` and
  `lib/wine/i386-windows/winemetal.dll`; they call the same `winemetal.so`. Its 32-bit side
  passes pointers as 32-bit values in 64-bit fields, and the Mac side now adds the base of the
  program's memory window to them (runtime patch 0043) and takes it off a buffer's contents
  pointer that lies inside the window. The base is 0 in every other process. The NVIDIA
  stand-ins (DLSS as MetalFX) stay 64-bit only.
- `0009-config-honkai-star-rail-gets-the-gpu-identity-of-its-sister-games.patch`: adds
  `StarRail.exe` to DXMT's built-in setting that reports an AMD Radeon Pro 5300M to Genshin
  Impact and Zenless Zone Zero; it had been told "Apple M5" with vendor and device id 0.
- `0010-airconv-tessellation-quad-workloads-fit-what-the-pipeline-declares.patch`: the quad
  domain could make one tessellation workload more than its payload had room for (from
  Siliconium: Advanced Warfare, Infinite Warfare, WWII).
- `0011-d3d11-airconv-three-float-typed-buffer-views-read-three-floats.patch`: an
  `R32G32B32` buffer view gave a shader one float per element (Mortal Kombat 11's faces,
  found by MacGameFix).
- `0012-d3d11-a-multisample-count-the-gpu-lacks-falls-back-to-the-highest-it-has.patch`: a
  texture asked for with 8 samples is made with the most the GPU has instead of failing
  (Black Ops III, Siliconium).
- `0013-d3d11-a-render-target-larger-than-the-depth-buffer-is-drawn-without-it.patch`: such a
  set of views is bound without the depth buffer instead of being refused (Black Ops III,
  Siliconium).
- `0014-config-god-of-war-gets-the-unfused-multiply-add-of-shadow-of-the-tomb-raider.patch`:
  DXMT's `defuseFma` for God of War's depth prepass (white specks, MacGameFix).
- `0015-nvngx-nvapi-dlss-for-direct3d-12-on-vkd3d-proton.patch`: DLSS for Direct3D 12 on
  vkd3d-proton. nvngx.dll asks the command list's device for `ID3D12DXVKInteropDevice1`, takes
  each resource's VkImage from it and records FineWine's MetalFX request between
  `BeginVkCommandBufferInterop` and `EndVkCommandBufferInterop`, with a full barrier on either
  side; Wine's vkd3d keeps the two FineWine GUIDs of runtime patch 0009. The request goes only to
  a driver that takes it (MoltenVK's driver id, or "FineWine MetalFX" in `driverInfo`, checked
  once for the process and once for vkd3d-proton's device); elsewhere DLSS is reported as not
  available. NVAPI gains the Direct3D 12 calls Control Resonant asks for
  (`SetCreatePipelineStateOptions`) and those dxvk-nvapi answers for an Ada GPU (shader
  extensions off, graphics and ray tracing caps, meta commands none, Reflex markers as no-ops);
  the depth-bounds calls are left out, as KosmicKrisp has no depth bounds.
- `0016-winemetal-shader-and-pipeline-compiles-reach-the-finewine-overlay.patch`: DXBC→AIR
  translations (`SM50Compile` and the tessellation and geometry stage thunks, 64-bit and
  32-bit; any thread) and the pipeline states made on Direct3D 11's pipeline workers count into
  runtime 0098's `finewine_shader_activity` block. The workers mark themselves once with the
  new `WMTSetShaderCompileThread` (unix call 146, exported by both `winemetal.dll` builds);
  DXMT's own clear, copy and presenter pipelines and DXMT shader-cache hits do not count.
  Direct3D 12 is not touched.
- `0017-nvngx-streamline-s-dlss-g-sees-frame-interpolation-available.patch`: Streamline's
  `sl.dlss_g` (by its disassembly) reads both `FrameGeneration.Available` and
  `FrameInterpolation.Available` from the NGX capability parameters. The shim's `GetCapabilityParameters` (Direct3D 12 / Vulkan path, `nvngx_moltenvk.cpp`)
  now sets `FrameInterpolation.Available` (and its `FeatureInitResult` / `NeedsUpdatedDriver`)
  alongside `FrameGeneration` — supported when the driver takes the MetalFX request, not
  supported otherwise. The MetalFX frame interpolator does the work for either name. (Tested with
  Control Resonant's Streamline 2.12: DLSS-G was reported supported without this too, so it only
  keeps the two names in step.)
- `0018-d3d11-dxmt-hdr-keeps-its-brightness-and-is-tone-mapped-to-the-screen.patch`: the
  washed-out HDR picture. DXMT's present shader multiplied every HDR frame by current/potential
  EDR headroom (a quarter of the brightness at typical settings) and its tone mapping lifted
  blacks to 1 nit. Now HDR keeps its levels and only highlights above the current headroom ×
  100 nits are tone-mapped (BT.2408 EETF), from the peak the game was told about or its HDR10
  metadata, which SetHDRMetaData now passes on (upstream returned before using it). MetalFX
  upscaling of float back buffers uses the HDR mode. `FINEWINE_HDR_LOG=1` prints what the layer
  got. Write-up: [`docs/project-information/46-hdr.md`](../docs/project-information/46-hdr.md).
- `0019-winemetal-the-shared-overlay-header-has-the-pipeline-counters.patch`: the header copy
  of runtime 0117 (pipeline counters, 72 bytes). DXMT does not use the new fields.
- `0020-winemetal-refcount-metal-view-per-window.patch`: the Mac driver hands out one Metal view
  per window without retaining it, and a swap chain's teardown released it. A game that makes a
  new swap chain on the same window before releasing the old one (resolution, full-screen,
  V-Sync or focus changes) lost the view the new one presented into: a white window (issue 82,
  pull request 144). The Metal view and layer are now counted per window in
  `winemetal_unix.c` and released with the last swap chain. Numbered 0009 until 2026-12-10 (it shared
  that number with the Star Rail patch); moved to the end, where it applies cleanly and gives
  the same source. Test: `tests/runtime/d3d11-window.c`.
- `0021-dxgi-winemetal-unified-memory-vram-budget-and-pressure.patch`: DXMT reported
  `recommendedMaxWorkingSetSize` as both `DXGI_MEMORY_SEGMENT_GROUP_LOCAL` and
  `NON_LOCAL` (24 GiB combined on a 16 GiB Mac), returned cookie 0 from
  `RegisterVideoMemoryBudgetChangeNotificationEvent`, and ignored macOS memory pressure — the
  Direct3D 11 counterpart to KosmicKrisp patch 0049. Now `LOCAL` matches `DedicatedVideoMemory`
  (half of the Metal working set, or `DXMT_VRAM_BUDGET_MB`), `NON_LOCAL` takes the remainder so
  the two segments do not double-count unified memory, `winemetal_unix.c` subscribes to
  `DISPATCH_SOURCE_TYPE_MEMORYPRESSURE` (75% on `WARN`, 55% on `CRITICAL`; testable with
  `DXMT_TEST_MEMORY_PRESSURE=0|1|2`), and budget-change events get a non-zero cookie and fire on
  pressure transitions. `DXMT_UMA_BUDGET_MODE=stock` restores the old reporting. Tested by
  `tests/runtime/d3d11-vram-budget.c`.
- `0022-winemetal-per-prefix-mtl-binary-archive.patch`: per-prefix `MTLBinaryArchive` cache for
  DXMT (Direct3D 10/11), mirroring KosmicKrisp patch 0036. When `FW_DXMT_PIPELINE_ARCHIVE_DIR` is
  set (unset, empty, or `0` leaves DXMT unchanged), `winemetal_unix.c` loads prior `.mtlarchive`
  chunks, tries `MTLPipelineOptionFailOnBinaryArchiveMiss` first so hits avoid redundant writes,
  records newly compiled compute/render/mesh pipelines under a writer lock, and flushes new chunks
  atomically (`.tmp` + `rename`) only while no build is running (idle-gated timer + `atexit`).
  Startup removes incompatible chunks and stale `.tmp` files. At startup and after publishing,
  prune oldest chunks only above `FW_DXMT_PIPELINE_ARCHIVE_MAX_MB` (32768 MiB by default,
  zero for unlimited). The number of files never triggers eviction. See
  `tests/dxmt/run-archive-budget.sh` for the byte boundary and unlimited cases.
- `0023-winemetal-max-concurrent-compilation-and-overlay-cache-hits.patch`: with
  `FW_DXMT_MAX_CONCURRENT_COMPILATION=1`, ask Metal to maximize concurrent compilation even
  when the per-prefix archive is disabled. With the archive enabled, report compute, render
  and mesh pipeline hits to the detailed overlay. Cache hits alone do not show the compact
  overlay (runtime 0173). The byte budget from 0022 still applies.
- `0024-winemetal-the-display-s-colour-gamut-is-kept-until-it-changes.patch`: DXMT had macOS
  rebuild the display's ColorSync profile, a round trip to a system service, for every DXGI
  output it made, and each `EnumOutputs` and `GetContainingOutput` makes one: 12% of the game
  thread in a sample of Petit Planet (Unity). `winemetal_unix.c` now keeps the colours per
  display until macOS reports a display or colour space change; the EDR values are still read
  every time. One output request went from about 340 us to 12 us. Tests:
  `tests/runtime/dxgi-output-gamut.c`, and `tests/runtime/display-profile-change.m` beside it for
  the changes (run by hand: it adds a virtual display for a few seconds).
- `0025-winemetal-borrow-shader-cache-keys.patch`: pass each shader variant key directly to
  SQLite instead of wrapping it in `NSData`. Reset the statement once and clear the borrowed
  bindings before releasing the mapped bytes. A hit still owns a copy of the result after the
  reader unlocks. No cache format or locking change. Test: `tests/dxmt/run-shader-cache.sh`
  with a patched DXMT tree; append `--bench` to time warm hits without instrumentation.
- `build-arm64ec-finewine.txt` is the meson cross file `scripts/build-dxmt.sh` builds DXMT with.
  It is DXMT's own ARM64EC cross file plus one linker flag (see the comment in the file).

## `dxvk/` — DXVK's Direct3D 9, for the FineWine runtime

Applied by `scripts/build-dxvk.sh` to DXVK 1.10.3 as it is in CrossOver's source archive (which
has CodeWeavers' changes for MoltenVK). Only `d3d9.dll` is built, for 32-bit and 64-bit
programs; it is what the prefix setting "Direct3D 9 and older on Vulkan" uses.

| Patch | What it does | Origin |
|---|---|---|
| `0001` | builds with llvm-mingw 2025's MinGW headers | FineWine |
| `0002` | one shader variable for a sampler's binding (Metal) | FineWine |
| `0003` | a pixel shader's push constants are declared with their size (a DXVK slip) | FineWine |

- `0001-build-with-the-mingw-headers-of-llvm-mingw-2025.patch`: a structure the MinGW headers
  now define themselves, and a missing `<algorithm>`.
- `0002-d3d9-one-shader-variable-for-a-sampler-s-binding.patch`: DXVK gives every sampler a
  colour and a depth-comparing shader variable at one binding, which Metal cannot have, so no
  shader that samples a texture compiled (Portal 2: a black screen). One variable per
  sampler now (`d3d9.singleSamplerVariant`); the cost is depth-comparing sampling, which some
  games draw shadows with.
- `0003-d3d9-a-pixel-shader-s-push-constants-are-declared-with-their-size.patch`: a slip in
  DXVK (`pushConstSize = m_pushConstOffset`) left pixel shaders older than 3.0 without declared
  push constants; MoltenVK then did not bind them, the shader read an unbound buffer and the
  GPU dropped the command buffer (Portal 2 froze while loading, "Lost VkDevice").

MoltenVK's side of it is `moltenvk/0007-features-dxvk-asks-for-when-finewine-runs-direct3d-9-on-it.patch`:
with `FINEWINE_DXVK_FEATURES=1` the runtime's MoltenVK reports geometry shaders, cull
distances, 64-bit floats and depth clamping, which DXVK will not create a device without and
Direct3D 9 does not use. FineWine sets the variable only together with the setting.

## `gldirect/` — GLDirect 5, OpenGL 1.x on Direct3D 9

Applied by `scripts/build-gldirect.sh` to github.com/MrRendroc/gldirect at the commit in
`finewine-sources.lock`. Builds a 32-bit `opengl32.dll` for old OpenGL games (Call of Duty,
United Offensive), which then draw through DXVK's Direct3D 9. See
[36-fixes-from-siliconium-and-macgamefix.md](../docs/project-information/36-fixes-from-siliconium-and-macgamefix.md) for how it is used and what Wine still lacks for it.

| Patch | What it does | Origin |
|---|---|---|
| `0001` | mingw port, S3TC, effect cache, shader alpha test and fog | Siliconium (MIT), unchanged |

- `0001-siliconium-mingw-port-s3tc-effect-cache-shader-alpha-test-and-fog.patch`:
  Siliconium's `kit/patches/gldirect-cod1.patch` (MIT), unchanged below a header naming it.
  The mingw port, S3TC textures, the compiled-effect cache and worker thread, fewer effect
  variants, and the GL alpha test, fog and directional lights done in the shaders.

llvm-mingw's clang needs no source changes, only `-Wno-error=incompatible-pointer-types`
(set in the script).

## `mtld3d/` — mtld3d's Mac side

Applied by `scripts/build-mtld3d.sh build` to github.com/athei/mtld3d at the commit of the
release in `finewine-sources.lock` (`MTLD3D_*`). Only `mtld3d.so` is built from source (Rust,
the crates its `unix/Cargo.lock` pins); the DLLs are the release's.

| Patch | What it does | Origin |
|---|---|---|
| `0001` | pointers of 32-bit programs in FineWine's memory window | FineWine |
| `0002` | shader and pipeline compiles reach the FineWine overlay | FineWine |
| `0003` | the overlay block mirror has the pipeline counters | FineWine |

- `0001-unix-pointers-of-32-bit-programs-in-finewine-s-memory-window.patch`: the i386 DLLs
  pass 32-bit addresses, and `mtld3d.so` used them without the base of the program's memory
  window (runtime patch 0043), so a 32-bit program hung on its first Direct3D 9 call. One
  module (`unix/shared/src/wow_window.rs`) reads `__wine_wow_window_base` and translates; the
  completion cell handed back to the 32-bit side loses the base again. The base is 0 in every
  other process. With a built `mtld3d.so` the script also installs the release's
  `i386-windows` DLLs.
- `0002-shader-and-pipeline-compiles-reach-the-finewine-overlay.patch`: `mtld3d.so` counts
  each MSL library and render pipeline it compiles (`compile_shader_library`,
  `create_render_pipeline`; live and prewarm) into runtime 0098's block, through a Rust mirror
  of the header (`unix/unix/src/shader_activity.rs`), and reports the prewarm list as `queued`.
  Its helper pipelines (present, blit, clears, uploads, depth transfer) stay out. The Metal view
  exists before the prewarm starts (`AttachMetalLayer` comes before `spawn_native_encoder`).
- `0003-the-overlay-block-mirror-has-the-pipeline-counters.patch`: the Rust mirror of the block
  gets runtime 0117's three pipeline counters (72 bytes); mtld3d does not use them.

## `moltenvk/` — FineWine's additions to MoltenVK

Applied by `MVK_FLAVOR=finewine scripts/build-moltenvk.sh` after `patches/x64/moltenvk`, to the
MoltenVK that goes into the FineWine runtime only (`build/moltenvk-out-finewine`). The MoltenVK
builds for the CrossOver payloads do not get these. Apache-2.0, like MoltenVK.

| Patch | What it does | Origin |
|---|---|---|
| `0001` | ray queries on Metal acceleration structures | FineWine |
| `0002` | acceleration structure host commands, serialization and queries | FineWine |
| `0003` | ray tracing pipelines as one compute shader | FineWine |
| `spirv-cross/0001` | `CandidateAABBOpaque` was inverted | FineWine |
| `0004` | MetalFX as a command (DLSS); reported GPU ids | FineWine |
| `0005` | the pipeline cache header carries the reported GPU ids | FineWine |
| `0006` | upscale a swapchain smaller than its window with MetalFX | FineWine |
| `0007` | features DXVK asks for when FineWine runs Direct3D 9 on it | FineWine |
| `0008` | shader and pipeline compiles reach the FineWine overlay | FineWine |
| `0009` | HDR swapchains get HDR10 metadata so macOS tone-maps them | FineWine |
| `0010` | the shared overlay header has the pipeline counters | FineWine |

- `0001-ray-queries-on-metal-acceleration-structures.patch` adds `VK_KHR_acceleration_structure`
  and `VK_KHR_ray_query` on macOS 15 and later: acceleration structure objects, builds, updates,
  copies, build sizes, and the descriptor type, on Metal acceleration structures.
- `0002-acceleration-structure-host-commands-serialization-and-queries.patch` adds the rest of
  that extension: building and copying on the host, the compacted-size and serialization-size
  queries, and serializing a structure and reading it back. Metal cannot serialize an
  acceleration structure, so what is written is what it was built from.
- `0003-ray-tracing-pipelines-as-one-compute-shader.patch` adds `VK_KHR_ray_tracing_pipeline`.
  Metal has no ray tracing shader stages, so a new SPIR-V pass in MoltenVKShaderConverter
  merges a pipeline's shaders into one compute shader built on ray queries, and
  `vkCmdTraceRaysKHR` dispatches it with one thread per ray.
- `spirv-cross/0001-msl-candidate-aabb-opaque-was-inverted.patch` fixes a ray query operation
  SPIRV-Cross translated to its opposite; the pipeline lowering depends on it.
- `0004-metalfx-as-a-command-and-reported-gpu-ids.patch` adds a command that records a MetalFX
  upscale or frame interpolation in a command buffer, which is what DLSS is mapped to for
  Direct3D 12 and Vulkan programs, and lets a prefix choose the GPU ids Vulkan reports.
- `0005-pipeline-cache-header-carries-the-reported-gpu-ids.patch`: with another GPU reported,
  the pipeline cache header still carried Apple's ids, so Unity (Endfield) dropped its cache and
  stopped saving it. The header now carries the reported ids.
- `0006-upscale-a-swapchain-smaller-than-its-window-with-metalfx.patch`: a swapchain smaller than
  its layer is in display pixels (a lower resolution in a game, a render size, Retina mode off)
  is drawn off screen and upscaled into the drawable with MetalFX's spatial scaler at present:
  what `patches/dxmt/0004` does for Direct3D 11, for Vulkan and Direct3D 12. Same switches as
  DXMT (`FINEWINE_METALFX_AUTO`, `finewine.metalfx.<process id>`, `FINEWINE_METALFX_SWAPCHAIN=0`).
- `0007-features-dxvk-asks-for-when-finewine-runs-direct3d-9-on-it.patch`: with
  `FINEWINE_DXVK_FEATURES=1`, features DXVK will not create a device without; see the
  [`dxvk/`](#dxvk--dxvks-direct3d-9-for-the-finewine-runtime) section.
- `0008-shader-and-pipeline-compiles-reach-the-finewine-overlay.patch`: the Metal libraries,
  function specializations and pipeline states MoltenVK compiles for the program, including
  the pipeline cache's background replay, count into runtime 0098's `finewine_shader_activity`
  block (`Utility/finewine_shader_activity.h`, `MVKFineWineShaderActivity.h`), on the calling
  thread. Support shaders, the watermark and library cache hits do not count; a pipeline
  already in MoltenVK's caches still counts its pipeline state and specializations, which Metal
  makes again. Test: `tests/moltenvk/shader-activity.c`.
- `0009-hdr-swapchains-get-hdr10-metadata-so-macos-tone-maps-them.patch`: HDR swapchains
  (PQ, scRGB) get CAEDRMetadata from the start, so macOS tone-maps to the screen's current
  headroom instead of clipping; the game's metadata (vkSetHdrMetadataEXT) is built with the
  right opticalOutputScale (80 for scRGB, 10,000 otherwise; upstream's 1 makes scRGB near
  black) and is ignored for SDR swapchains; MetalFX upscaling of float swapchains uses the HDR
  colour mode. `FINEWINE_HDR_LOG=1` prints what the layer got. Write-up: [`docs/project-information/46-hdr.md`](../docs/project-information/46-hdr.md).
- `0010-the-shared-overlay-header-has-the-pipeline-counters.patch`: the header copy of runtime
  0117 (pipeline counters, 72 bytes). MoltenVK does not use the new fields.

The patches apply as a series on `0001`. Details and limits are in
[`docs/project-information/21-metal4-and-ray-tracing.md`](../docs/project-information/21-metal4-and-ray-tracing.md).

## `kosmickrisp/` — KosmicKrisp, the runtime's second Vulkan driver

Applied by `scripts/build-kosmickrisp.sh` to Mesa at the commit in `finewine-sources.lock`
(`MESA_*`), in name order. Only the KosmicKrisp driver (Vulkan on Metal) is built, for arm64
and macOS 26.0 and later; it goes into the runtime as
`lib/kosmickrisp/libvulkan_kosmickrisp.dylib`, and a prefix uses it with
`FINEWINE_VULKAN_DRIVER=kosmickrisp` (runtime patch 0095). With the variable unset the runtime uses
MoltenVK; the app sets KosmicKrisp for new prefixes on macOS 26 and later. The
first three patches close the gaps that kept vkd3d-proton from creating a device or offering
Shader Model 6.2 and above; they are ported from Mach9's Mesa fork (github.com/athei/mesa,
branch `macos-patched`; MIT, as Mesa; LLM-generated upstream of Mach9 and carried by the
user's decision). See [37-kosmickrisp-and-vkd3d-proton.md](../docs/project-information/37-kosmickrisp-and-vkd3d-proton.md).

| Patch | What it does | Origin |
|---|---|---|
| `0001` | transform feedback | Mach9 441644ace |
| `0002` | single-texel alignment for texel buffer views | Mach9 b5b1758ff |
| `0003` | denormal preserve and flush-to-zero for 32-bit floats | Mach9 6be324baa |
| `0004` | transform feedback counter copies run in order | FineWine |
| `0005` | a swapchain not the size of its layer is stretched | FineWine |
| `0006` | sampler min/max reduction emulated before Apple family 10 | Mach9 31852efe, a30df858 |
| `0007` | custom border colours and border colour swizzle by default | Mach9 c4667264 |
| `0008` | compute shader derivatives | Mach9 87d726df + FineWine fix |
| `0009` | 64-bit atomics on buffers, shared memory and R64 images | Mach9 a8a4de11 |
| `0010` | wireframe polygons through Metal's triangle fill mode | Mach9 e9f4bc19 (part) |
| `0011` | shader, image and limit fixes found by the Vulkan CTS | Mach9 11053cf4, acd5376e |
| `0012` | the emulated barrier returns to one serial thread | Mach9 0349fadc |
| `0013` | FIFO presents paced by a minimum duration | Mach9 073a4f86 |
| `0014` | the surface and its swapchains keep a reference to the layer | Mach9 4bf71394 |
| `0015` | presents the compositor holds are not waited on | Mach9 5fcb98bc |
| `0016` | drawables made resident per blit, not per queue | Mach9 9a6dbc6e |
| `0017` | render pipelines follow the colour attachments of the pass | FineWine |
| `0018` | a stand-in for a blended colour attachment the pass lacks | FineWine |
| `0019` | MetalFX as a command for DLSS on Direct3D 12 and Vulkan | FineWine |
| `0020` | upscale a swapchain smaller than its window with MetalFX | FineWine |
| `0021` | report the GPU a prefix asks for, except to vkd3d | FineWine |
| `0022` | device generated commands | Mach9 e1c0fdbf (after Hadron) |
| `0023` | device generated commands with geometry shaders | Mach9 a86f1cbe |
| `0024` | device generated commands wait for what their kernels wrote | FineWine |
| `0025` | shader and pipeline compiles reach the FineWine overlay | FineWine |
| `0026` | log GPU failures and Vulkan errors when asked | FineWine |
| `0027` | per-lane atomic operands after subgroup loops (`KK_WORKAROUND_21`) | FineWine |
| `0028` | the geometry heap grows; draws that do not fit come out empty | FineWine |
| `0029` | hang diagnostics when debug logging is on | FineWine |
| `0030` | a copy-stage barrier also waits for compute dispatches | FineWine |
| `0031` | generated draws run only the sequences the count gives (ICBs) | FineWine |
| `0032` | command allocators above a size are released, not pooled | FineWine |
| `0033` | preprocessed generated draws run inside the render pass | FineWine |
| `0034` | generated commands are sized by what their calls used | FineWine |
| `0035` | timestamp query pools above 4096 span several counter heaps | FineWine |
| `0036` | a pipeline archive on disk per prefix | FineWine |
| `0037` | shaders keep their MSL compressed once their pipelines exist | FineWine |
| `0038` | pipeline recipes for shader preparation | FineWine |
| `0039` | HDR10 swapchains get EDR and HDR metadata with the right scale | FineWine |
| `0040` | pipelines reach the FineWine overlay, with cache hits | FineWine |
| `0041` | MSL values are declared where they are defined | FineWine |
| `0042` | packed MSL uses zlib's fastest level | FineWine |
| `0043` | a cap on forced loop unrolling | FineWine |
| `0044` | compiled shaders are kept in Mesa's disk cache | FineWine |
| `0045` | compile statistics in the driver log | FineWine |
| `0046` | custom border emulation has a size budget | FineWine |
| `0047` | null descriptors read stand-in textures instead of branching | FineWine |
| `0048` | render pipelines Metal cannot build for ICBs are built without | FineWine |
| `0049` | leave CPU headroom in the shared GPU heap and report a live budget | FineWine |
| `0050` | checkpoint the Metal pipeline archive during sustained compilation | FineWine |
| `0051` | present completed drawable blits in submission order | FineWine |
| `0052` | retain Metal archives by size, not file count, and back off after a busy checkpoint | FineWine |
| `0053` | support unlimited Mesa shader caches | FineWine |
| `0054` | avoid recording Metal pipelines served by an indexed archive | FineWine |
| `0055` | reuse recently released shader objects in the device pipeline cache | FineWine |
| `0056` | reuse Metal libraries, keep variant hits independent of builds, count only compiler calls | FineWine |
| `0057` | pack each linked shader stage once and size cache records without inflating MSL | FineWine |
| `0058` | retain compatible Mesa disk shaders across driver rebuilds | FineWine |
| `0059` | shorten background archive drains and retry as captures accumulate | FineWine |
| `0060` | skip redundant queue waits when shader workers enable the same atomic64 classes | FineWine |
| `0061` | keep spatial MetalFX from recording the same unindexed pipelines at each launch | FineWine |
| `0062` | reuse identical Metal render pipelines across Vulkan state changes | FineWine |
| `0063` | look up recent checkpoints in the same process and index larger batches | FineWine |
| `0064` | correlate displayed frame intervals with compiler activity when statistics are enabled | FineWine |
| `0065` | reuse upload buffers after trimming a command pool and skip unchanged residency commits | FineWine |
| `0066` | match shown drawables to preparation times and sample task paging and GPU callbacks | FineWine |
| `0067` | avoid taking the queue mutex for ordinary submissions and non-final completions | FineWine |
| `0068` | initialize the upload pool count and free cached buffers on release-resources resets | FineWine |
| `0069` | skip expired Metal waits on events that have not reached their target | FineWine |
| `0070` | reuse recently bound dynamic Metal depth/stencil states | FineWine |
| `0071` | share Metal timestamp heaps across logical query pools | [FineWine #218](https://github.com/stoicswe/FineWine/pull/218), adapted |
| `0072` | drain archive scan temporaries per chunk | FineWine |
| `0073` | reuse hot upload buffers and pair half-heap updates | FineWine |
| `0074` | detect sustained task paging for idle allocator trimming | FineWine |
| `0075` | gradually release upload heaps unused across allocator sweeps | FineWine |
| `0076` | match the worst shown interval to its own VM and preparation data | FineWine |
| `0077` | retire idle Metal command allocators away from the recording thread | FineWine |
| `0078` | keep recent paging evidence across one bounded stall and count the long tail | FineWine |
| `0079` | scan timeline values before a wait-any and respect deadlines after late wakeups | FineWine |
| `0080` | split the worst displayed preparation gap around the matching image acquire | FineWine |
| `0081` | serialize simultaneous Metal allocator expiry on a bounded background queue | FineWine |
| `0082` | compare process signals and CPU time in the worst shown interval with regular intervals | FineWine |
| `0083` | pair shown callbacks with Wine wait timestamps | FineWine |
| `0084` | prime Metal's fallback archive search during device setup | FineWine |
| `0085` | correlate slow Metal calls with Vulkan pipeline requests and Wine waits | FineWine |
| `0086` | share large Metal libraries across concurrent and repeated requests | FineWine |
| `0087` | keep colliding stages and overlap two cold graphics libraries | FineWine |
| `0088` | bound live UMA budget headroom and release the host port after each query | FineWine |

- `0001-kk-transform-feedback.patch`: VK_EXT_transform_feedback, which vkd3d-proton will not
  create a device without ("Lacking support for transform feedback") and Direct3D stream
  output is built on. It runs through the driver's geometry shader emulation: buffer and
  counter bindings, stream queries and draws from a byte count. From Mach9 441644ace, with six
  hunks placed by hand for the locked commit.

- `0002-kk-single-texel-alignment-for-texel-buffer-views.patch`: vkd3d-proton also refuses a
  device unless texel buffer views may start at any element. Metal wants the offset aligned
  (16 bytes), so a view is created at the aligned offset below and shaders add the texels in
  between; `maxTexelBufferElements` is 15 lower. From Mach9 b5b1758ff, unchanged.

- `0003-kk-denormal-preserve-and-flush-to-zero-for-32-bit-floats.patch`: vkd3d-proton offers
  Shader Model 6.2 and above only with denormal controls for 32-bit floats. They are now
  reported, and a shader that asks for either mode gets the operations Metal treats otherwise
  done in software (new `kk_nir_lower_denorm.c`). The 16-bit preserve flag is Mach9's claim
  and was not checked. From Mach9 6be324baa, with three hunks placed by hand.

- `0004-kk-transform-feedback-counter-copies-run-in-order.patch`: FineWine's fix on top of
  0001. Stopping transform feedback into a counter buffer and resuming from it lost the
  position, and a byte-count draw drew a wrong number of vertices: the counter copies are
  compute dispatches, which Metal 4 runs in no fixed order without a barrier between them.
  Barriers are added around them. Found and checked with a native test (30 runs of 30).

- `0005-wsi-metal-a-swapchain-that-is-not-the-size-of-its-layer-is-stretched.patch`:
  FineWine's change to Mesa's Metal window code. A swap chain smaller than its layer (a render
  size below 100%, an emulated display mode) was already stretched to the window by Core
  Animation, but the driver said it supports no scaling and returned `VK_SUBOPTIMAL_KHR` from
  every present (712 of 712 at render size 75%), which makes a program create its swap chain
  again after every frame. It now reports stretching, honours the request for it, and
  presents without that result (0 of 713). Checked with `tests/runtime/vulkan-upscale.c`.

Rendering fixes for Direct3D 12 games on vkd3d-proton (phase 5, Control Resonant's grey
world). 0006 to 0016 are ported from Mach9's fork (commit ids, the author and the MIT licence
in each patch; several say they are based on Hadron's patches); 0017 and 0018 are FineWine's.
Each was checked with a native test that loads the driver directly (in
`build/kk-render-build`) and the Wine-side tests named below.

- `0006-kk-sampler-min-max-reduction-emulated-before-apple-family-10.patch`: samplerFilterMinmax
  on every Apple GPU. Metal samplers have a reduction mode only from Apple family 10, so on an
  M1 to M4 vkd3d-proton made Direct3D 12 MINIMUM/MAXIMUM samplers (depth pyramids, occlusion
  culling) into averaging ones. Before family 10 the shader now does the reduction itself
  (new `kk_nir_lower_sampler_minmax.c`). Mach9 31852efe and a30df858 plus one hunk of its sparse
  commit. 15472 native checks exact; `tests/runtime/d3d12-minmax.c` gives reductions, not
  averages, through vkd3d-proton. Review fix: the pass runs before the custom border colour
  lowering, so border texels take part in a MIN/MAX reduction with the border colour (before,
  a blend of two reductions); a clamp-to-border case added to the native test, 16336 exact.
- `0007-kk-custom-border-colours-and-border-colour-swizzle-by-default.patch`:
  VK_EXT_custom_border_color (with format-less colours, as vkd3d-proton makes them) and
  VK_EXT_border_color_swizzle reported without the experimental flag; depth comparisons take
  the border too. Mach9 c4667264. 13 of 13 native checks.
- `0008-kk-compute-shader-derivatives.patch`: VK_KHR_compute_shader_derivatives (quad and linear
  groups), one of the three things vkd3d-proton needs for Shader Model 6.6. Mach9 87d726df, plus
  FineWine's fix: in quad groups the global invocation id is rebuilt from the shuffled local id
  (before it, dFdy was 0 and implicit LODs one level too coarse). 384 of 384 native checks.
- `0009-kk-64-bit-atomics-on-buffers-shared-memory-and-r64-images.patch`: 64-bit atomics on
  buffers, shared memory and R64 images, lowered to a lock arena (Metal has almost none). With
  0008, vkd3d-proton logs "Enabling support for SM 6.6". Mach9 a8a4de11, seven hunks placed by
  hand. 9 of 9 native checks.
- `0010-kk-wireframe-polygons-through-metal-triangle-fill-mode.patch`: fillModeNonSolid through
  Metal's triangle fill mode (lines only; points are drawn as lines). Part of Mach9 e9f4bc19.
- `0011-kk-shader-image-and-limit-fixes-found-by-the-vulkan-cts.patch`: Mach9's corrections from
  the Vulkan CTS that can touch a Direct3D 12 game (fragment output types and swizzles, a 32-bit
  sampler LOD bias, alpha to coverage, 3D image views and copies, limits). Mach9 11053cf4 and
  acd5376e; three-component 32-bit texel buffers left out.
- `0012-util-the-emulated-barrier-returns-to-one-serial-thread.patch`: Mesa's emulated
  pthread barrier (macOS has none) let every thread through as the serial one. Mach9 0349fadc.
- `0013-wsi-metal-fifo-presents-paced-by-a-minimum-duration.patch`: FIFO paced by a minimum
  present duration of one refresh instead of display sync, so ProMotion panels are not held to
  a fraction of their rate. Mach9 073a4f86.
- `0014-wsi-metal-the-surface-and-its-swapchains-keep-a-reference-to-the-layer.patch`: the
  surface and its swap chains retain the CAMetalLayer (Wine releases it when a window goes).
  Mach9 4bf71394.
- `0015-wsi-metal-presents-the-compositor-holds-are-not-waited-on.patch`: a covered or minimised
  window no longer blocks vkd3d-proton's present waits; nextDrawable runs on a queue of the
  swap chain's own. Mach9 5fcb98bc.
- `0016-kk-wsi-metal-drawables-made-resident-per-blit-not-per-queue.patch`: a layer's residency
  set is used by the blit command buffer instead of being added to the queue (at most 32 per
  queue). Mach9 9a6dbc6e. 0012 to 0016 together: 0 suboptimal presents at 100% and 75% render
  size, about 120 frames a second.
- `0017-kk-render-pipelines-follow-the-color-attachments-of-the-render-pass.patch`:
  VK_EXT_dynamic_rendering_unused_attachments, which vkd3d-proton says it needs "for correct
  operation". On Apple GPUs a pipeline whose colour attachments are not the pass's writes the
  later attachments at the wrong tile offsets (each G-buffer target got the next one's colour,
  the last zeros). Render pipelines are now built per set of pass formats. FineWine's own; 84
  of 84 native checks.
- `0018-kk-a-color-attachment-a-fragment-function-blends-with-gets-a-stand-in.patch`: a pass
  with no attachment where the pipeline blends (a null RTV in a blended slot) gets a memoryless
  stand-in, as Metal refuses such a pipeline. FineWine's own; with 0017, 90 of 90 native checks
  under Metal API validation, and vkd3d-proton's unknown-RTV-format test passes.

MetalFX and DLSS (phase 8), FineWine's own, the KosmicKrisp counterparts of
`patches/moltenvk/0004` to `0006`; they carry Mesa's `Generated-by: LLM` trailer.

- `0019-kk-metalfx-as-a-command-for-dlss-on-direct3d-12-and-vulkan.patch`: the MetalFX request
  nvngx.dll records for DLSS (`vkCmdPushConstants` with a null layout and the stage mask
  0x584D5746) is taken in `kk_CmdPushConstants2KHR`: temporal upscale (MTL4FXTemporalScaler),
  frame interpolation (MTL4FXFrameInterpolator), release. The command recorder in
  `vk_cmd_queue_gen.py` skips a null layout, so replayed and secondary command buffers work.
  `driverInfo` ends in ", FineWine MetalFX", which nvngx.dll (`patches/dxmt/0015`) looks for
  before it sends a request and `scripts/build-kosmickrisp.sh` looks for before it writes
  `"metalfx": true` into the runtime's `vulkan-kosmickrisp` entry (the app then keeps
  `FINEWINE_DLSS` for prefixes on KosmicKrisp). Review fixes: effects are made for the whole
  input texture and take the render subrect per frame (dynamic resolution no longer makes them
  again every frame); the command buffer keeps every Metal object it recorded with
  (`kk_cmd_buffer::metal_objects`) until it is reset; outputs not in private storage go
  through a texture of our own; without MetalFX the colour is scaled to the output with a
  filtered blit; the marker is only reported where MTL4FXTemporalScaler runs.
- `0020-wsi-metal-kk-upscale-a-swapchain-smaller-than-its-window-with-metalfx.patch`: a swap
  chain 5% to 4x smaller than its window gets drawables of the window's size and MTL4FXSpatialScaler
  in place of the present blit; the same switch as MoltenVK's (`FINEWINE_METALFX_AUTO`,
  `finewine.metalfx.<pid>`, `FINEWINE_METALFX_SWAPCHAIN=0`). Rebased onto 0013 to 0016: the
  drawable size is set before a fetch starts, and each drawable's own size decides blit or upscale.
  Review fixes: one scaler per swap chain (new `destroy_upscale_state` hook), and the drawable
  size is set on the fetch queue just before `nextDrawable`, never under a fetch still running.
- `0021-kk-report-the-gpu-a-prefix-asks-for-except-to-vkd3d.patch`: `FINEWINE_GPU_VENDOR_ID`,
  `_DEVICE_ID` and `_NAME` written into the device's properties (so the pipeline cache header
  matches), except for instances whose engine is "vkd3d": vkd3d-proton turns on NVIDIA-only code
  paths for vendor 0x10de, and Direct3D 12 games get the adapter from DXGI and NVAPI anyway.

Device generated commands (ExecuteIndirect with per-command state), made on 0001-0005 as
`build/kk-dgc-patches/dgc-0001` to `0003` and rebased onto 0006-0021 as 0022-0024; each patch
says what the rebase changed and how it was checked.

- `0022-kk-device-generated-commands.patch`: VK_EXT_device_generated_commands, which
  vkd3d-proton builds Direct3D 12 command signatures that change root constants, root
  descriptors, vertex or index buffer views per command on; without it each command draws
  with the state bound before ("Device generated commands is not supported by
  implementation"). A libkk kernel (`kk_dgc.cl`) writes a root table and Metal indirect
  arguments per sequence, then one indirect draw or dispatch per sequence. Mach9 e1c0fdbf
  (based on Hadron's patches), MIT; three hunks placed by hand for 681b4df, and the
  extension-list line placed by hand in the rebase (0007 and 0017 had added extensions
  around it).
- `0023-kk-device-generated-commands-with-geometry-shaders.patch`: the geometry stage too, as
  vkd3d-proton turns the feature off unless every graphics stage and compute is supported;
  generated draws run through the geometry and tessellation emulation. Mach9 a86f1cbe; the
  "is a geometry stage emulated" test asks `kk_gs_info` (transform feedback, 0001, emulates
  one too).
- `0024-kk-device-generated-commands-wait-for-what-their-kernels-wrote.patch`: FineWine's own.
  Metal 4 orders nothing by itself, and nothing ordered the generation kernels before the
  draws and dispatches that read what they wrote (draws with zeroed arguments in some runs, a
  generated dispatch that never wrote). Barriers after each generation kernel, and
  VK_PIPELINE_STAGE_2_COMMAND_PREPROCESS_BIT_EXT mapped to Metal's dispatch stage. Native
  test `kkdgc` 12 of 12 cases in 10 runs of 10, also under Metal validation;
  `tests/runtime/d3d12-execute-indirect.c` passes through vkd3d-proton, ARM64 and x64 (a suite
  check; with a driver of 0001-0021 it fails 6 of 6).
- `0025-kk-shader-and-pipeline-compiles-reach-the-finewine-overlay.patch`: FineWine's own.
  KosmicKrisp's compute and graphics libraries and pipeline states, and the render-pipeline
  variants of 0017, count into runtime 0098's `finewine_shader_activity` block. Mesa's
  `vk_meta` pipelines (clears, blits, resolves) are left out through a thread-local depth
  counter around the three pipeline-creating calls in the common `src/vulkan/runtime/vk_meta.c`;
  the driver's own kernels (`kk_device_lib.c`, device generated commands) never reach the
  counted functions. A pipeline found in Mesa's cache counts nothing. Test:
  `tests/moltenvk/shader-activity.c` (with the meta exclusion off, 6 + 6 meta compiles counted).

Logging, a compiler workaround, the geometry heap and hang diagnostics, made in
`build/kk-logging`, `build/kk-atomicwa` and `build/kk-diag` and put on 0001-0025 as commits in
`build/kk-release/mesa`, which also has the build scripts and the new test `adjtest/kkadj`.
Each patch says how it was checked; all four are FineWine's own.

- `0026-kk-log-gpu-failures-and-vulkan-errors-when-asked.patch`: with `FINEWINE_KK_LOG=1`, or
  `MESA_LOG_FILE` / `MESA_LOG_FILE_AUTO` set, the instance prints Vulkan error and device-lost
  reasons (`enable_debug_logging`), failed command buffers with the whole Metal error (its
  userInfo says which fault) and command buffers slower than `FINEWINE_KK_SLOW_MS` (250 ms).
  Missing or invalid GPU timestamps do not trigger slow or hang reports. A failed submission
  still reports the Metal error, with GPU time marked unavailable if necessary.
  `MESA_LOG_FILE` takes `%n` (program) and `%p` (pid) and is then opened for appending, so the
  Steam stand-in's process no longer truncates the game's file. The driver carries the text
  `FineWine log files %n %p`, which the app looks for before it uses `%n-%p`; keep it. Off,
  nothing changes.
- `0027-kk-per-lane-atomic-operands-after-subgroup-loops.patch`: `KK_WORKAROUND_21`, two
  Metal compiler problems after loops with subgroup operations (an atomic of the loop counter
  combined as if every lane had one lane's value; a ballot in a break branch run after the
  loop by every lane). A NIR pass gives such atomics their value through a shuffle of the
  lane's own value, and such breaks get `KK_WORKAROUND_9`'s condition in every shader.
  `FW_KK_ATOMIC_WA=0` or `MESA_KK_DISABLE_WORKAROUNDS=21` turns it off. Tests `kkwf`, `kkcull`;
  `docs/drivers/kosmickrisp/workarounds.rst` has the entry.
- `0028-kk-the-geometry-heap-grows-and-draws-that-do-not-fit-come-out-empty.patch`: the
  128 MB heap that index unrolling, geometry shaders and tessellation allocate from on the GPU.
  Past its end, upstream aborted the allocating thread only (a work group waiting at a barrier
  until the GPU watchdog) and kept adding failed requests to its bottom (which could wrap).
  Now allocations can fail without moving the bottom past the end, failing draws come out
  empty (restart, adjacency and generated-draw unrolling, GS and tessellation setup), the
  GPU records what the heap would have needed for the largest failed request (the bottom, at
  most the heap's size, plus that request), and the driver grows the heap for later command
  buffers (up to 2 GB; old heaps freed with the device; a size the allocation refused is not
  asked for again). Index counts above 64M are
  treated as garbage. Left: the tessellator's per-patch point allocation still aborts its
  thread (no barrier waits on it). Tests `kkadj` (new), `kkheap heap`. In the generated-draw
  benchmark (`kkdgc_dgcstress bench`) 0001-0029 is within run-to-run spread of 0001-0025; a
  first version that reserved every request with compare-and-swap cost about 10%.
- `0029-kk-hang-diagnostics-when-debug-logging-is-on.patch`: the diagnostics of `build/kk-diag`,
  off unless `FINEWINE_KK_LOG=1` (the debug-logging box) or one of `FW_KK_HANG_TS`,
  `FW_KK_HANG_MS`, `FW_KK_DGC_SNAP`, `FW_KK_DGC_CLAMP` is set; off, each hook is one inline
  check and the generated-commands kernels take their old path. On: a record of each command
  buffer's encoders and pipelines, sparse "watchdog" timestamps by default (`FW_KK_HANG_TS`
  off / watchdog / cmdbuf / encoder), a GPU-written copy of what each generated-commands call
  processed (`FW_KK_DGC_SNAP`, 128 sequences), and for a failed command buffer or one slower
  than `FW_KK_HANG_MS` (1000) a report ("FineWine hang:" and "FineWine dgc:" lines) with the
  MSL of the pipelines involved in `kk-shaders/` beside the log file. `FW_KK_DGC_CLAMP=n`
  (zero generated draws above n instances or 64M indices) changes rendering and is never on by
  default. The ad hoc counters and "FineWine diag:" lines of `build/kk-diag` are left out
  (0026 covers them). Timestamps come from at most 4 Metal counter heaps per device (Metal
  allows 32 per process, the app's timestamp query pools included, of at most 4096 entries),
  made when needed and handed out in blocks of 64 to command buffers, which give them back
  after their report; no free block or a refused heap is logged once, never per buffer (the
  first version made a heap per command buffer and, in Control Resonant, logged 5300 heap
  errors and timed nothing). A report lists every encoder of the buffer (kind, timing, draws,
  dispatches, libkk kernels, pipelines with debug names and MSL hashes) and dumps the MSL of
  every pipeline in it (once per hash, at most 64 MB per process).
  `FW_KK_SKIP_PIPELINES=<hash>[,<hash>...]` (hashes as the reports print them) leaves out the
  draws, dispatches and generated-commands calls whose bound shaders have a listed MSL hash,
  counts them and logs each hash once, with or without the diagnostics: a bisect switch for a
  hang, never on by default. Tests `kkdgc_dgcdiag`, `kkdgc_dgcreset`, `hangtest_short` (and
  2000 short command buffers, up to 250 in flight, with no heap error and every timestamp
  back); off, the same benchmark as 0028 is within run-to-run spread of 0001-0025.
- `0030-kk-a-copy-stage-barrier-also-waits-for-compute-dispatches.patch`: FineWine's own fix for
  Control Resonant's GPU timeouts. `VK_PIPELINE_STAGE_2_COPY_BIT` now maps to blit and dispatch,
  because KosmicKrisp runs `vkCmdUpdateBuffer`/`vkCmdFillBuffer` as compute dispatches; without it
  vkd3d-proton's `cs_resolve_query` could read a stale query map in the same compute encoder and
  loop forever on a cyclic list. Found with 0029's diagnostics; confirmation in the game pending.
- `0031-kk-generated-draws-run-only-the-sequences-the-count-gives.patch`: FineWine's own change
  for Control Resonant's ExecuteIndirect cost. vkd3d-proton passes a command signature's
  MaxCommandCount as `maxSequenceCount`, and KosmicKrisp recorded one Metal draw (with a root
  table bind) per sequence up to it, empty past the count: 3,437,860 draws in one frame, 9.4 s
  of GPU time. Now the processing kernel writes the count it read into a small state buffer, a
  hand-written MSL kernel (`kk_dgc_icb.c`) encodes one Metal indirect command buffer (ICB)
  command per sequence used (root table, sampler table and per-draw data as buffers, the draw,
  or reset() when empty), and the encoder runs the ICB with that range; pipeline and encoder
  state are inherited. Indexed draws always go through `libkk_dgc_unroll` first (ICB draws have
  no index buffer length), which now runs one threadgroup per sequence used on both paths.
  Dispatches use a compute ICB the same way. Every pipeline of a device with
  `deviceGeneratedCommands` is made with `supportIndirectCommandBuffers` (no measurable compile
  or draw cost). Two ICBs per kind per command buffer, pooled per device, sized to
  `maxSequenceCount` rounded up to 4096 (about 720 bytes per command; 45,056: about 31 MB),
  with fences when one is used again in the same command buffer. ICB memory is bounded by
  `FW_KK_DGC_ICB_BUDGET_MB` (768, all ICBs; over it a call goes one by one) and
  `FW_KK_DGC_ICB_POOL_MB` (256, idle ones). Draws with the bound index buffer unroll into the
  preprocess buffer, not into a new allocation per call. The per-sequence path stays for
  tessellation, geometry shaders and transform feedback, adjacency, fans and last-vertex flat
  shading without indices, multiview, compute shaders with per-draw data, more than
  `FW_KK_DGC_ICB_MAX` (131072) sequences, calls over the budget and `FW_KK_DGC_ICB=0`; `FW_KK_DGC_ICB_LOG=1` logs
  each call's path. Native test `build/kk-final/dgctest/kkdgc` (24 new cases: 4096 sequences
  with few used, count 0 and maximum, conditional rendering, bound index buffer with negative
  vertexOffset, restart strips, 8-bit indices, occlusion, several calls, dispatches) passes
  with the switch on and off and under `MTL_DEBUG_LAYER=1`. Benchmark per call, 40,000
  sequences with 300 used (CPU record + submit and wait): 1.6 + 0.6 ms -> 0.13 + 0.33 ms
  without root tables, 9.8 + 2.4 -> 0.2-0.4 + 0.9-1.1 ms with push constants and vertex
  buffers, 11.9 + 6.5 -> 0.3 + 0.5 ms indexed. Driver `build/kk-release/libvulkan_kosmickrisp-hunt-run3.dylib`
  (0001-0031). Not checked in the game.
- `0032-kk-command-allocators-above-a-size-are-released-not-pooled.patch`: FineWine's own fix
  for memory Control Resonant kept after leaving the world (21 GB at the main menu, 17 GB of
  it IOAccelerator regions of 32 and 48 KB). A Metal 4 command allocator keeps its high-water
  size for life; KosmicKrisp pooled them per command pool and never released them before the
  pool went away. Now a command buffer keeps its allocator until it is reset or freed (when
  the GPU is done with it; before, the pool's other command buffers shared it while it was
  pending), then it is reset and pooled. Allocators over 64 MB are pooled only until they are
  10 s old, then released when they come back or found idle (`FW_KK_ALLOCATOR_KEEP_MB`,
  `FW_KK_ALLOCATOR_BIG_S`; releasing every time instead cost 32% frame time on 200,000-draw
  command buffers). `vkTrimCommandPool` releases pooled allocators too. `FW_KK_ALLOCATOR_LOG=1`
  logs every allocator that comes back. Native test `build/kk-alloc/alloctest/kkalloc`: four
  pools held 271 MB after small frames before, 15 MB after. Not checked in the game.
- `0033-kk-preprocessed-generated-draws-run-inside-the-render-pass.patch`: FineWine's own change
  for Control Resonant's ExecuteIndirect cost after 0031. Measured in the game (3024x1898, M3):
  222 render passes with generated draws took 48.9 ms a frame and the 222 compute passes between
  them 34.4 ms, because each call did its compute work in the render pass's place and so ended
  and restarted it (on Apple GPUs every split stores and reloads every attachment).
  vkd3d-proton already calls `vkCmdPreprocessGeneratedCommandsEXT` for nearly every
  ExecuteIndirect (batched before the render pass, or in an earlier command buffer); it was
  empty in KosmicKrisp. Now preprocessing does the work for draws: it uploads the state command
  buffer's root table and per-draw data, takes commands from a render indirect command buffer
  (ICB) that command buffer keeps until it is reset (16,384 commands shared by calls; a bigger
  call gets its own), and records one kernel that encodes them; execution with
  `isPreprocessed` runs that ICB inside the render pass with no compute work. One kernel per
  call (`kk_dgc_icb_process_fill_draw` / `_dispatch`) replaces `libkk_dgc_process`, the heap
  reset, `libkk_dgc_unroll` and the fill kernel, also when nothing was preprocessed; root tables
  per sequence copy only the parts in use. Indexed draws read the application's index buffer
  (token or bound) where the direct draws would (lists, strips with restart, no last-vertex flat
  shading, no 8-bit indices), with each index count clamped on the GPU to what the index buffer
  holds past firstIndex; the rest keeps the unroll. Left to execution: dispatches, conditional
  rendering, what needs the unroll, multiview, calls above `FW_KK_DGC_PRE_MAX` (65,536),
  preprocessing ICBs past 3/4 of `FW_KK_DGC_ICB_BUDGET_MB`, and re-recorded submissions (the
  queue's replay never preprocesses). Preprocessing into another command buffer: the state words
  live in the preprocess buffer, the template in the preprocessing command buffer, and the ICB is
  shared, so either command buffer may be reset first. A preprocess left to execution marks its
  preprocess buffer, so an older call preprocessed into it is not run instead. Root tables copy
  push constants up to what `vkCmdPushConstants` set too.
  Switches `FW_KK_DGC_FUSED=0`, `FW_KK_DGC_PRE=0`; `FW_KK_DGC_ICB_LOG=1` logs preprocessing and
  preprocessed executes. With hang diagnostics on, the new paths stay on (timestamps measure
  them) and only calls on the old path get "FineWine dgc:" copies; `FW_KK_DGC_DIAG=1` sends all
  there. `kkdgc` (29 new cases: batched and hoisted, re-submitted, conditional rendering after
  preprocessing, three calls sharing an ICB, a refused preprocess of a reused buffer, the state
  command buffer reset first, a replay while the state command buffer records, push constants
  past the commands layout's range) passes in every switch setting and under
  `MTL_DEBUG_LAYER=1`. Benchmark per call with two noise-filled 3024x1898 targets: 0.42 ms ->
  0.05 ms (100 small calls, batched), 0.41-0.51 -> 0.07-0.11 ms (with a few 13,000-sequence
  calls). Driver `build/kk-release/libvulkan_kosmickrisp-perf2.dylib` (0001-0033). Not checked
  in the game.
- `0034-kk-generated-commands-are-sized-by-what-their-calls-used.patch`: FineWine's own fix for
  Control Resonant losing the device when DLSS was switched to Ultra Performance. 0031 made every
  indirect command buffer (ICB) for maxSequenceCount (Control: 106,319 and 114,917, with 0-4,833
  used; about 720 bytes a command, 77 MB each), so a few command buffers in flight filled the
  768 MB budget, and the calls that did not fit ran one by one: 16 calls of 106,319 Metal draws,
  1.7 million draws and 5.2 s of GPU time in one command buffer, then an out-of-memory command
  buffer error and VK_ERROR_DEVICE_LOST. The same sizes kept 0033's preprocessing from being
  used (above `FW_KK_DGC_PRE_MAX`, or over the preprocessing budget). Now each call key
  (indirect commands layout + the power of two of maxSequenceCount; a new key starts from what
  its layout used) has a word in a small shared buffer that the processing kernel raises to the
  count it read; later calls of the key get an ICB of the next
  power of two of twice the most used (at least `FW_KK_DGC_CAP_MIN`, 4096; at most
  maxSequenceCount and `FW_KK_DGC_ICB_MAX`), preprocessing reserves that many commands, and the
  GPU runs at most that many sequences. A call above its limit draws its first sequences once,
  is counted in an overflow record (read at completion and at recording; the first one is
  logged) and the next recording is large enough. Calls without a count buffer are sized for
  maxSequenceCount. The one-by-one path draws one and a half times the most used (1024 to
  `FW_KK_DGC_SEQ_MAX`, 16,384) and at most `FW_KK_DGC_SEQ_BUDGET` (65,536, about 0.2 s of GPU
  time) per command buffer; a geometry shader, tessellation or transform feedback sequence
  restarts the render pass and counts as 128 draws (sized in steps of 16). `FW_KK_DGC_DEMAND=0`
  sizes by maxSequenceCount again. `kkdgc` has eight new cases (16 calls per command buffer,
  maxSequenceCount 120,000, count 50 -> 5000; a jump to 20,000: one frame draws 4096 per call,
  the next all; a new maxSequenceCount every frame; geometry-shader calls); all 78 checks pass in
  every switch setting and under `MTL_DEBUG_LAYER=1`, the slowest plain frame 50 ms. ICB memory in that
  case 173 MB -> 5-23 MB; 300 used per call, batched: 5.7-7.9 -> 2.3-2.8 ms per frame. Driver
  `build/kk-release/libvulkan_kosmickrisp-demand.dylib` (0001-0034). Not checked in the game.

- `0035-kk-timestamp-query-pools-above-4096-span-several-counter-heaps.patch`: FineWine's own fix.
  Metal gives a timestamp counter heap at most 4096 entries, and a timestamp query pool was one
  heap, so Unreal Engine 5's 8192-entry D3D12 timestamp heap failed (vkd3d-proton: E_OUTOFMEMORY;
  Metal Gear Solid Delta: "Out of video memory trying to allocate a rendering resource"). A pool
  now spans ceil(count / 4096) heaps. Checked with `tests/runtime/d3d12-timestamps.c`. Seen and
  not changed: only the first four timestamp writes of a command list with no other GPU work land.

- `0036-kk-a-pipeline-archive-on-disk-per-prefix.patch`: FineWine's own. With
  `FW_KK_PIPELINE_ARCHIVE_DIR` (set by the app to a folder in the prefix) the Metal 4 compilers
  record built pipelines' GPU binaries into chunk files there, and every pipeline build looks
  them up as lookup archives. Writes happen only while no pipeline is built (Metal crashes when
  a serializer writes during builds: Metal Gear Solid Delta, reproduced with Metal alone): after
  5 s without builds and at most once a minute (`FW_KK_PIPELINE_ARCHIVE_IDLE_S`, `_FLUSH_S`), at
  compiler release and at exit (waiting up to 3 s); builds, MetalFX scalers included, wait for a
  running write. 0050 and 0052 update when chunks are written and retained. Unloadable
  chunks (another macOS or GPU) are deleted. `FW_KK_MAX_CONCURRENT_COMPILATION=1` sets
  `shouldMaximizeConcurrentCompilation` (no change on an 8-core M3).

- `0037-kk-shaders-keep-their-msl-compressed-once-their-pipelines-are-made.patch`: FineWine's
  own. Shaders kept their MSL for life in nir_to_msl's doubling string buffer, plus a copy per
  stage in the linked vertex shader: gigabytes in Metal Gear Solid Delta's shader setup (15 GB
  footprint, mostly swapped out). Once a shader's pipelines are made the MSL is zlib-compressed
  and the text freed; serialization, linking copies and hang dumps unpack a temporary copy.
  `FW_KK_PACK_MSL=0` keeps the text (cut to size). Built and tested; MSL compresses to about 13%; the saving in a game is not measured yet.
- `0038-kk-pipeline-recipes-for-shader-preparation.patch`: FineWine's own. With
  `FW_KK_RECIPES_DIR` set (the app sets it when "Prepare shaders in the background" or
  "Share shader lists with your other Macs" is on, both off by default), the Metal bridge writes
  down every library (MSL + compile options, zlib) and pipeline it asks Metal for, plus which are
  already in Metal's cache on this macOS build and GPU, so FineWine can build the same while the
  Mac is idle. Each pipeline also records Metal's cache folder, the main bundle's resource folder
  and Metal's modules cache path: Metal passes the last two to its compiler as
  `-working-directory` and `-fmodules-cache-path`, and the length of that option text is part of
  every library's cache key, so a replay must show the same lengths or the game finds nothing
  (measured: with them matched, a test program sent no library builds after preparation; before,
  all 67). Pipelines match as recorded: after preparation the program sent 3 small requests
  (cold: 67 library builds, 123 function builds, ~224 others). What is left on a fresh cache is
  the same for every program (Apple's OpenGL renderer warming its own shaders at process start),
  warm after any first run.
- `0039-wsi-metal-kk-hdr10-swapchains-get-edr-and-hdr-metadata-with-the-right-scale.patch`:
  an HDR10 swapchain in A2B10G10R10 (Direct3D 12's HDR10 through vkd3d-proton) got the PQ
  colour space with EDR off, as EDR was set only for float formats, which squeezes the picture
  into SDR. PQ and HLG now get EDR in any format; HDR swapchains get CAEDRMetadata from the
  start with the right scale (80 for scRGB, not 1), and MetalFX takes float input in its HDR
  mode. Write-up: [`docs/project-information/46-hdr.md`](../docs/project-information/46-hdr.md).
- `0040-kk-pipelines-reach-the-finewine-overlay-with-cache-hits.patch`: FineWine's own. Each
  vkCreateGraphicsPipelines / vkCreateComputePipelines counts its pipelines into runtime 0117's
  pipeline counters, as "from cache" when no shader set was compiled on its thread meanwhile
  (`kk_fw_pipelines.c`); vk_meta's pipelines are left out. Carries the 72-byte header.
- `0041-kk-msl-values-are-declared-where-they-are-defined.patch`: FineWine's own. nir_to_msl
  declares an SSA value at its definition (`float t5 = ...;`) instead of at the top of the
  function, when every use is inside the loop, if or function its block is in. Metal's SROA
  and inliner were most of the compile time with 55,000 top-level locals: DEATH STRANDING 2's
  biggest shader compiles in 12 s instead of 22 s.
- `0042-kk-packed-msl-uses-zlib-s-fastest-level.patch`: FineWine's own. Patch 0037's packed MSL
  is deflated at zlib level 1 instead of 9; level 9 took about a quarter of the pipeline
  thread's time in DEATH STRANDING 2's shader setup for about a tenth more saving. Same zlib
  stream, so `util_compress_inflate` still reads it (this Mesa build has zstd disabled).
- `0043-kk-a-cap-on-forced-loop-unrolling.patch`: FineWine's own. Loops marked "unroll" (HLSL
  `[unroll]` via dxil-spirv) whose unrolled cost (instruction cost × trip count) is above
  `FW_KK_UNROLL_LIMIT` (default 4096, 0 = no cap) lose the mark before each unroll pass and
  are left to Metal's compiler; one DS2 shader had become 5 MB of MSL.
- `0044-kk-compiled-shaders-are-kept-in-mesa-s-disk-cache.patch`: FineWine's own. Mesa's disk
  cache ("kosmickrisp") plus the device's in-memory pipeline cache (vkd3d-proton passes no
  VkPipelineCache), so a game's next start skips the NIR and MSL work. Keyed by the shader
  compatibility ID (0058), driconf/workaround settings, `FW_KK_UNROLL_LIMIT`, `FW_KK_PACK_MSL`
  (since 0046/0047 also `FW_KK_CUSTOM_BORDER_LIMIT`, `FW_KK_NULL_TEXTURES`) and the GPU.
  `FW_KK_DISK_CACHE=0` turns it off.
- `0045-kk-compile-statistics-in-the-driver-log.patch`: FineWine's own, for measuring. With
  `FW_KK_COMPILE_STATS=1` the driver log gets one line per 10 s of compiling: count, summed
  time, mean and longest per stage (shader sets, NIR+MSL, packing, Metal library, Metal
  pipeline), and MSL size. Off by default.
- `0046-kk-custom-border-emulation-has-a-size-budget.patch`: FineWine's own. The custom border
  colour emulation doubles every sample (triples depth compares); shaders with more than
  `FW_KK_CUSTOM_BORDER_LIMIT` samples (default 64, counting loops that will be unrolled;
  0 = no limit) skip it and get the Metal border colour nearest to the custom one (a
  custom-border sampler's own Metal sampler now has it; the emulation's clamp-to-1 sampler is a
  third plane). The Division's DX12 shadow shader (5,600 samples, 33 MB of MSL) took Metal
  210 s to compile with the emulation, 85 s without. The default is 64 because a graphics
  settings change in The Division builds ~385 MB of MSL, two thirds of it in shaders above 64
  samples, where the emulation doubles Metal's compile time (one such shader: 3.5 s → 1.7 s).
  The resulting freeze outlasted the game's "keep these settings?" countdown. Part of the disk
  cache key. Test:
  `tests/kosmickrisp/custom-border.c`.
- `0047-kk-null-descriptors-read-stand-in-textures-instead-of-branching.patch`: FineWine's own.
  With null descriptors (vkd3d-proton requires them) every texture instruction had its own
  branch around it. Now a handle used only by texture instructions points, when its descriptor
  is null, at a 1x1 stand-in texture of the same type (2D, 2D array, 3D, cube, cube array ×
  float, signed, unsigned, depth; resource IDs in the sampler table's last 32 slots, intrinsic
  `load_null_texture_addr_kk`) and the results are zeroed with a select. Image loads, stores,
  atomics, multisampled and buffer textures keep the branch. The Division's DX12 shadow shader:
  85 s → 61 s of Metal compiling. `maxSamplerAllocationCount` 4096 → 4064.
  `FW_KK_NULL_TEXTURES=0` restores the branches; part of the disk cache key. Test:
  `tests/kosmickrisp/null-textures.c`.
- `0048-kk-render-pipelines-metal-cannot-build-for-icbs-are-built-without.patch`: FineWine's own.
  0031 builds every render pipeline with indirect command buffer support, and with it Metal's
  compiler fails some fragment functions ("second-level indirections not handled in EI uniform
  ABI"); PRAGMATA's twelve such shaders made vkd3d-proton return E_OUTOFMEMORY to the game.
  Reproduced with `MTL4Compiler` alone. A render pipeline that fails with ICB support is built
  again without; its generated draws then take the direct path, and a warning is logged once
  per shader. Write-up: [`docs/project-information/50-re-engine.md`](../docs/project-information/50-re-engine.md).

- `0049`: the Vulkan heap is at most half of physical RAM (8 GiB on a 16 GiB Mac) and no
  larger than Metal's recommended working set. See `0088` for the live budget. This is
  an advertised budget, not a cap on total process memory.
- `0050`: in addition to 0036's idle writes, pending builds trigger a checkpoint after 64
  build calls or the flush interval. New builds wait while admitted builds drain and Metal
  writes the chunk. See 0059 for the drain timeouts. The trigger counts calls, not bytes.
  Keep the prefix's pipeline archive enabled to reuse completed work on restart.
- `0051`: the Metal queue requests presentation only after the drawable blit completes,
  in submission order even when completion callbacks run out of order. Failed blits are
  discarded. FIFO pacing and immediate presentation remain separate. Exercise both with
  `tests/runtime/vulkan-upscale.c` and `MESA_VK_WSI_PRESENT_MODE=fifo` or `immediate`.
- `0052`: `FW_KK_PIPELINE_ARCHIVE_MAX_MB` sets a per-directory budget in MiB (32768 by
  default, 0 for unlimited). The oldest completed chunks go first, both at startup and
  after publishing. `FW_KK_PIPELINE_ARCHIVE_MAX_FILES` no longer applies. A drain timeout
  starts a 30-second cooldown. Idle checkpoints and, with 0059, another full batch of
  captures can retry sooner. See `tests/kosmickrisp/pipeline-archive.m`.
- `0053`: `MESA_SHADER_CACHE_MAX_SIZE=unlimited` disables size eviction. Numeric zero
  retains Mesa's 1 GiB fallback. The app offers unlimited only with both 0052 and 0053
  (`shaderCacheLimits` in the `vulkan-kosmickrisp` entry of `runtime.json`).
- `0054`: new archive chunks carry a pipeline index. A matching Metal pipeline can be reused
  without writing it again on every launch. Older chunks and missing or stale indexes still use
  the compiler lookup path. See the replay and stale-index cases in `tests/kosmickrisp/pipeline-archive.m`.
- `0055`: KosmicKrisp's internal device cache keeps recently released objects in release order
  (estimated 64 MiB, at most 512 idle objects). A hit reuses the live shader and its Metal
  pipeline states instead of reading, unpacking and rebuilding them on the calling thread.
  The estimate is not a cap on GPU memory. This does not resize application caches or the
  prefix's disk caches. See `tests/moltenvk/shader-activity.c` (`kk`, also `kk stress`).
- `0056`: reuse identical MSL libraries on one device (128 slots, at most 32 MiB of source)
  and let draws find existing render variants while another variant builds. `FW_KK_HOT_CACHE=0`
  disables both in-memory retention in 0055 and library reuse for comparison. Direct archive
  hits no longer count as compiler calls. `FW_KK_COMPILE_STATS=1` also separates library
  reuse, archive hits and checkpoint waits. No changes to the disk format or to the safety
  gate around Metal serialization. See `tests/kosmickrisp/pipeline-archive.m`.
- `0057-kk-pack-linked-msl-once.patch`: move linked stages' MSL to the vertex shader for
  compilation, then pack each source once and copy the result to the retained stages. A size
  query uses the original byte length; a cache write still emits the original text. Stages
  retain independent lifetimes. `FW_KK_PACK_MSL=0` still keeps plain text. Tests:
  `tests/kosmickrisp/msl-packing.c` and `tests/moltenvk/shader-activity.c` (`kk stress`).
- `0058`: Mesa's private disk cache survives a compatible driver rebuild. The key includes
  the Mesa revision, SPIRV-Tools version, patched compiler and serialization sources, shader
  record size, GPU family, MSL version and forced robustness. The Vulkan UUIDs still change
  with the driver build. Cover new code-generating inputs in `kk_disk_cache_abi.py` or bump
  `finewine-kk-v1` for incompatible changes outside those inputs. Debug logs and
  `FW_KK_COMPILE_STATS=1` show the ABI and final key. Run `tests/kosmickrisp/disk-cache.sh
  <shader-activity> <driver> [compatible rebuild]` to check first-use hits in fresh processes.
- `0059`: background checkpoints initially allow 2 ms for active builds to finish. After a
  deferral the budget rises to 8 ms at 128 pending captures and 32 ms at 192 or more.
  Release and exit still allow 3 seconds. These budgets do not include Metal serialization,
  which must never overlap capture. Prepare the directory before closing admission and
  snapshot the keys before reopening it, so writing the index cannot stall new builds or
  pick up the next batch. In `tests/kosmickrisp/pipeline-archive.m`, `gate` and `batch`
  hold a build through a checkpoint; run `burst` and `recover` twice each in separate
  fresh directories with limit `0` to check sustained compilation, failed staging, exit
  and cross-process replay. The admission probe measures a synthetic wait, not frame time.
- `0060`: recheck the atomic64 class mask under the submission mutex. Two workers missing
  the same class now wait for the queue once between them. New classes still require a
  drain. `tests/kosmickrisp/atomic64-lock.c` forces two misses and counts waits with a
  CPU stub; it does not measure GPU latency.
- `0061`: MetalFX spatial scaling takes a compiler but no archive lookup options. Reuse a
  non-recording compiler for spatial scalers so they do not add duplicate unindexed chunks.
  If creation fails, use the original compiler under the archive gate. Temporal scaling,
  interpolation and game pipelines are unchanged. Run `tests/kosmickrisp/spatial-archive.sh
  <runtime> <x64 d3d12-clear.exe>` on a display that triggers upscaling. It checks the
  backend and scaling logs and compares the cold and warm archives.
- `0062`: two Vulkan pipelines can differ in depth state but use the same Metal render
  pipeline. Keep up to 64 successful states per compiler and check library identity,
  entry names and the Metal descriptor fields before reusing one. `FW_KK_HOT_CACHE=0`
  disables this path too. `tests/kosmickrisp/render-reuse.c` changes the depth state
  15 times, then changes a second color attachment that must cause a new build.
- `0063`: after publishing a checkpoint, also index it for this process. Opening the
  archive runs outside the build gate and directory lock. The recent list is bounded
  by 128 chunks, 32,768 keys and 2 GiB of archive file sizes (or a smaller configured
  budget). Keep the first 512 keys in the original attribute; the optional `.extra`
  attribute extends coverage to 8,192 per chunk. Metal still checks the descriptor.
  Missing hints in old archives can still cause compiler calls, even when the compiler
  finds a binary. Do not delete those archives. In `tests/kosmickrisp/pipeline-archive.m`,
  run `idle` and `large` twice each, in separate fresh directories with limit `0`.
  The first run revisits the same pipelines after releasing the compiler, then changes
  the shader and render format. The second checks replay in a new process.
- `0064`: `FW_KK_COMPILE_STATS=1` also logs `FineWine shown frames` after about 10 s
  of displayed intervals per swapchain. Compare repeated camera turns, a pause of at
  least 60 s in the visible game, the same turns again, then a restart without clearing
  caches. Compare P99 (nearest ms, 1000+ overflow), maximum and counts over 50/100 ms.
  Among intervals over 50 ms, `compiler` includes process-wide Metal library or pipeline
  calls in flight or completed between callbacks; `archive_without_compiler` counts
  direct hits without that activity. `gate_wait` can overlap either group. These are
  observations at callback time, not proof that the render thread waited. Test the
  interval calculation with `tests/kosmickrisp/frame-stats.c`.
- `0065`: keep the upload pool count in sync with its free list after `vkTrimCommandPool`.
  Publish a device residency set on the first submit and after membership changes, under
  the existing mutex, including changes made during a replay. The set stays on the queue.
  `tests/kosmickrisp/run-submit-reuse.sh <patched mesa>` counts allocations and commits;
  `tests/kosmickrisp/trim-upload.c` checks GPU readback after repeated trims. Neither
  test measures displayed frames.
- `0066`: the same statistics switch adds `FineWine frame detail`. For intervals over
  50 ms, `matched` counts pairs with valid preparation times from the two displayed
  drawables. `prepare_gap` compares their WSI preparation times (dropped frames can
  intervene); `latency_growth` compares the change in preparation-to-display delay.
  `acquire` measures the drawable fetch wait of the second frame. `gpu_commit` counts
  intervals with feedback for at least one Metal commit taking 25 ms or more, not total
  frame GPU time. `>100ms compiler` is the compiler subset of the severe intervals.
  Compare task swap-in intervals and decompression counts over valid callback pairs
  for slow versus all intervals. GPU and VM activity is process-wide, can overlap other
  counts, and may arrive late. A zero denominator means no valid VM measurements.
- `0067`: count outstanding work atomically. Ordinary submissions and non-final
  callbacks no longer take the queue mutex just to update the count. The last
  completion still decrements and wakes idle waiters under the mutex. Presentation,
  replay and per-commit feedback keep their original ordering. Run
  `bash tests/kosmickrisp/queue-idle.sh <patched mesa>` (add `--baseline` on `0066`)
  to count locks and exercise concurrent callbacks with two idle waiters.
- `0068`: initialize the free upload count even when the allocator returns nonzero
  storage. A successful `VK_COMMAND_POOL_RESET_RELEASE_RESOURCES_BIT` reset frees
  cached upload buffers, including those just returned by the reset. Ordinary resets
  still reuse up to 32 buffers. `tests/kosmickrisp/pool-upload.c` checks both reset
  modes with zero-filled and nonzero allocations. It counts allocations, not RSS.
- `0069`: for an expired nonzero deadline, check the shared event before a zero-ms
  Metal wait. A pending event can return timeout or device loss immediately. A ready
  event costs an extra read and still goes through Metal for synchronization. Mesa's
  wait-any loop passes literal zero; skip the clock read but keep its Metal wait to
  avoid tight polling. `tests/kosmickrisp/sync-poll.sh <patched mesa> --metal` checks
  deadlines and GPU write visibility and compares the two paths on the same device.
- `0070`: cache up to 64 dynamic depth/stencil states per device. Compare the effective
  depth settings and both stencil faces, excluding separately bound references. The
  command buffer retains its own state across eviction. Run `tests/kosmickrisp/depth-reuse.c`
  with and without `FW_KK_HOT_CACHE=0`. It checks GPU readback through a 256-state
  sweep and repeated changes among four states. The timer measures CPU recording
  only; use the displayed intervals from `0064` for game comparisons.
- `0071`: adapt PR #218 (d5cb0f2). With `0035`, each logical 8192-entry timestamp
  heap still took two Metal counter heaps even before a write. The 17th could fail
  with `E_OUTOFMEMORY` despite free memory. Pool entries by device (8 × 4096),
  release on command buffer reset/destruction, and resolve into the logical pool as
  before. Capture and exhausted counters yield zero for every view, not a valid
  timing. Run `tests/runtime/d3d12-timestamps.c` with no argument and with `--many`
  (40 simultaneous heaps and writes in the first, middle and last). This allocation
  test does not create a swapchain or require a particular MetalFX setting.
  `tests/runtime/d3d12-timestamp-heaps.c` only creates heaps, of a given size and number
  (40 of 8192 by default), and says how many were made.
- `0072`: drain autoreleased temporaries per archive chunk. Retained archives, index
  ownership and eviction order are unchanged. Check `pipeline-archive.m` across restarts.
- `0073`: return idle upload BOs to the front. After a large burst the four-BO loop
  in `run-submit-reuse.sh` touches four distinct BOs rather than cycling through 32.
  Pair 64 KiB updates so small dispatch roots no longer separate every pair. In
  `pool-upload.c`, 32 full updates use 17 rather than 32 BOs. `trim-upload.c` checks
  the contents after resets and trims. These are backing objects, not measured RSS.
- `0074`: monitor pressure for allocator retirement only. Two consecutive
  windows of at least 0.5 s with ≥6 intervals, ≥50% with task swap-ins,
  ≥8192 decompressions/s and at least one interval over 50 ms activate the
  detector. Four quiet windows per level release it. A hidden window or invalid
  sample resets the estimate; see `0078` for gaps. Pressure never changes the
  application's requested presentation duration or mode. Run
  `tests/kosmickrisp/swap-pressure.c` to exercise the detector.
- `0075`: at the existing once-per-second allocator sweep, release at most two BOs
  from the idle tail beyond four spare. No background thread or sweep of inactive
  pools. `run-submit-reuse.sh` exercises a burst, sustained smaller frames, a new
  burst and explicit trim.
- `0076`: with stats enabled, `FineWine worst shown` reports the longest interval's
  own preparation gap, presentation latency and acquire time in ms when it exceeded
  100 ms. Missing times are -1. VM deltas, GPU and compiler activity are task-wide
  observations between callbacks, not durations or causes.
  `frame-stats.c` checks that independent maxima never leak into this record.
- `0077`: `FW_KK_TRIM_IDLE_ALLOCATORS=pressure` permits background release for
  two seconds after a visible submission with `0074`'s pressure detector active. Off by
  default. Only idle 8–64 MiB allocators untouched since the previous sweep are
  candidates for extra eviction; keep the newest spare and the whole active set.
  Try one extra eviction per pool sweep, at least 100 ms apart across pools.
  Ordinary age expiry still applies (see `0081` for simultaneous releases).
  Workers never access the pool or its allocation table. The device drains
  its dispatch group after queue teardown.
  `sh tests/kosmickrisp/idle-allocator.sh <mesa>` checks admission and lifetime.
  For a headless comparison, pass `--burst` after the dylib to `depth-reuse.c`
  with the option `0` then `1` (allow even without paging). On M5, six 18.6 MiB
  allocators were freed; task footprint after light work was 255 vs 143 MiB,
  though Vulkan heap usage reported about 6 MiB in both. Rebuilding on a new
  burst can cost extra recording time. This is not a gameplay measurement.
- `0078`: for a visible gap over 0.5 s and at most 2.5 s, carry the active sample
  window once if it already has six or more samples meeting the swap-in fraction
  and decompression rate thresholds, and swap-ins also occurred during the gap.
  The gap counts as late but contributes no page totals or time to the rate.
  Otherwise restart the estimate. Shown statistics always retain visible stalls.
  The worst-interval line now includes the task footprint at the second callback
  (MiB, valid with `vm_valid`), and window counts over 250 ms and over 1 s.
  Test with `swap-pressure.c` and `frame-stats.c`.
- `0079`: for multi-timeline wait-any, skip pending events using `signaledValue`
  and confirm a hit with a Metal wait. After two unsuccessful scans, request
  sleeps of at most 50 µs within the deadline instead of continuously polling.
  Scheduling can make actual wakeups later. Wait-all still uses a shared absolute
  deadline. A finite single wait now accounts for late wakeups between 100 ms
  slices. `sync-poll.sh <mesa> --metal` covers deadline arithmetic and visibility;
  `trim-upload.c <dylib> --many` checks GPU writes before queue idle, a delayed
  CPU signal, wait-all and zero-time polls over 32 timelines. On M5, a ready
  last event took 210 vs 0.33 µs (median of six run medians). This is a sync
  benchmark, not a measurement of frame time.
- `0080`: with stats on, `worst_ms(before_acquire/in_acquire/after_acquire)`
  splits the worst pair's preparation gap at entry to and return from the second
  image's Metal WSI acquire. `in_acquire` includes upscale setup, drawable fetch,
  binding and blit recording. The original `acquire` field is the fetch alone;
  do not add it again. `before_acquire` is -1 for an image acquired ahead of
  the previous preparation. Endpoints are carried by value in the token. The
  first and last segments may include application and queue work, not just WSI.
  `frame-stats.c` tests ordered, overlapping and unavailable samples.
- `0081`: under the same opt-in and pressure gate as `0077`, already-expired
  allocators bypass the discretionary trim throttle. A serial queue per device
  charges at least 8 MiB per job until release completes (256 MiB total, at most
  32 jobs). A full queue, an oversized allocator or a job allocation failure
  falls back to synchronous expiry. Optional trims skip a busy queue. Run
  `idle-allocator.sh <mesa>` with and without `SANITIZE=thread` for stalled
  disposal, concurrent admission and teardown tests. For accelerated expiry,
  run `depth-reuse <dylib> --expiry` in a private HOME with
  `FW_KK_TRIM_IDLE_ALLOCATORS=1 FW_KK_ALLOCATOR_KEEP_MB=8 FW_KK_ALLOCATOR_BIG_S=1`.
  These are test settings, not the default 64 MiB / 10 s thresholds. On M5
  the median of six runs' worst light submissions (reset through GPU idle,
  192 samples per run) fell from 24.45 to 4.47 ms. The first heavy submission
  after regrowth still took 36.40 ms. Neither includes the deliberate setup
  sleeps. This test does not create swap pressure or measure displayed frames.
- `0082`: with `FW_KK_COMPILE_STATS=1`, `FineWine task activity` reports
  `getrusage(RUSAGE_SELF)` deltas for the worst displayed interval and the
  total for valid intervals of at most 50 ms in that window. Divide each
  by its own elapsed time before comparing. Skip a worst sample with `valid=0`
  or a baseline with `regular_ms=0`. CPU times sum across threads and can
  exceed elapsed time. Signals include unrelated deliveries; these are not
  counts of page-ins, mixed-page reads or time spent waiting for swap.
  `frame-stats.c` covers counter inversion, missing data and baseline isolation.
- `0083`: with stats enabled, the task activity line includes `pid` and both
  `callback_us` endpoints on Wine `0188`'s uptime clock. Compare only ordered
  pairs. Callback delays can skew overlap; use the original Metal shown times
  for displayed intervals, not the difference between these callback stamps.
- `0084`: direct `MTL4Archive` hits need not initialize Metal's compiler-side
  `lookupArchives` search. With at least 64 MiB of startup archives, exercise
  that search once at device setup using the first successful built-in compute
  kernel. This moves work to startup, not out of the process. Use the same
  archive objects with a separate compiler without a serializer; never submit
  the result, count it as an application compile, or publish it. The original
  compiler and fallback list still handle misses, legacy chunks and stale
  hints. Skip this when `KK_WORKAROUND_11` requires a single compiler (by
  default on macOS 26). `FW_KK_PRIME_ARCHIVES=0` opts out; `1` also primes
  smaller collections on supported systems.
  Use `tests/kosmickrisp/pipeline-archive.m` in `seed` then `prime` mode on fresh
  copies of the seed. Compare prime and first render miss times separately.
- `0085`: `FW_KK_COMPILE_STATS=1` logs `FineWine archive prime` and individual
  `FineWine slow Metal` calls of at least 100 ms with PID and `uptime_us` on
  the `0083` clock. Library, direct archive and compiler calls are separate.
  `lookup_us` times the direct Metal call and `admission_us` includes the gate
  and other pre-call bookkeeping. A compiler call can still hit an archive.
  `request` marks the enclosing non-meta Vulkan pipeline creation on this
  thread, or `outside` (not necessarily a draw). `sets` counts shader sets
  entered so far on this thread during that request, not cache misses per PSO.
  `history` compares successful observations in this process by descriptor or
  function group (`functions` means a new descriptor with known functions).
  `unseen` does not mean absent on disk. History is bounded, approximate and
  diagnostic only; missing tags and exhausted probes yield `unknown`.
- `0086`: for sources of 256 KiB through 1 MiB excluding NUL, outside the
  small library cache, share up to four pending or successful libraries per
  compiler. Compare the complete MSL and all three compile settings. Unrelated
  requests bypass a full set of in-progress builds. No disk records change;
  `FW_KK_HOT_CACHE=0` also bypasses this cache. With statistics on, slow library
  calls report `source_bytes` and an advisory per-process history (`library`
  for a repeated tag, `unseen` for the first, `unknown` without a usable tag).
  The overlay counts requests at the caller, not unique Metal calls. Run
  `bash tests/kosmickrisp/large-library.sh <patched-mesa>` for call counts,
  concurrent requests, different source/options, eviction and size boundaries.
- `0087`: split the 128 small library slots into 32 four-way sets. Check the
  complete source and replace only a completed, least recently used entry
  when the set is full. A graphics request may overlap its vertex and fragment
  builds on the same compiler only when it owns both reservations. A second
  request never waits for another stage while holding an unstarted build.
  One extra worker at most per process; no dispatch for a hit, for `vk_meta`,
  for sources outside the small cache or with workaround 11 active. Set
  `FW_KK_PARALLEL_LIBRARIES=0` for serial creation with the four-way cache,
  or `FW_KK_HOT_CACHE=0` to disable both. Only the exact new `kk_shader.c`
  revision shares its predecessor's disk fingerprint; changes to translation
  or serialization still invalidate it. Run `python3 -I tests/kosmickrisp/library-pair.py
  <patched-mesa>` for deliberately colliding keys, failures and opposing
  concurrent requests. Use `disk-cache.sh` in both directions for `0086`/`0087`.
- `0088`: `VK_EXT_memory_budget` no longer treats every inactive page as free. Bound
  the inactive contribution by non-speculative file pages and the extra headroom by
  Metal's recommended working set minus the task footprint. The latter can already
  include GPU allocations. Keep `0049`'s 90% margin, heap size and resource limits.
  Release the Mach host port after each query. This is advice for Vulkan clients;
  DXMT's DXGI budget is separate. `tests/kosmickrisp/memory-budget.c` checks allocation, free and port
  references. Run `sh tests/kosmickrisp/memory-headroom.sh <patched-mesa>` to check
  the arithmetic without putting the machine under pressure.

## `vkd3d-proton/` — Direct3D 12 on KosmicKrisp

Applied by `scripts/build-vkd3d-proton.sh` to vkd3d-proton at the commit in
`finewine-sources.lock` (`VKD3D_PROTON_*`), built as ARM64X with its own `build-arm64x.txt`.
It is the prefix setting "Direct3D 12 backend" beside Wine's vkd3d, for prefixes on
KosmicKrisp: `d3d12.dll` and `d3d12core.dll` in the runtime's `lib/vkd3d-proton`, used when
that folder comes first on `WINEDLLPATH`. Wine's DXGI presents its swap chains (runtime patch
0096). Patches 0001 to 0008 are the eight commits of Mach9's vkd3d-proton
(github.com/athei/vkd3d-proton, branch `macos-patched`, by Alexander Theißen; LGPL 2.1 or
later, as vkd3d-proton), applied with no change to the code; 0009 to 0017 are FineWine's.

| Patch | What it does | Origin |
|---|---|---|
| `0001` | null descriptors written with a type each mutable set can hold | Mach9 |
| `0002` | typed views of raw buffer views stop at `maxTexelBufferElements` | Mach9 |
| `0003` | the back buffer index restarts from 0 on every ResizeBuffers | Mach9 |
| `0004` | presents to a minimized window are paced, not occluded | Mach9 |
| `0005` | the frame latency wait in Present has a deadline | Mach9 |
| `0006` | the frame latency handle is released when the GPU finishes a present | Mach9 |
| `0007` | the driver id of the API below only from a layer on Vulkan | Mach9 |
| `0008` | objects exported only when the Win32 external extensions exist | Mach9 |
| `0009` | the Vulkan properties of the API below only from a layer on Vulkan | FineWine |
| `0010` | preprocess buffers on KosmicKrisp from a pool of 32 MB blocks | FineWine |
| `0011` | KosmicKrisp reports feature level 12_0 without tiled resources | FineWine |
| `0012` | the instance enables swapchain colorspace (HDR) | FineWine |
| `0013` | RE Engine keeps transient buffer aliasing off without tiled resources | FineWine |
| `0014` | without tiled resources every reserved resource is a committed one | FineWine |
| `0015` | align heaps on Metal drivers to 64 KiB | FineWine |
| `0016` | preserve Unicode cache paths and executable names | FineWine |
| `0017` | distinguish slow graphics PSO creation from variants needed at draw time | FineWine |

- `0001-vkd3d-null-descriptors-are-written-with-a-type-each-mutable-set-can-hold.patch`: a
  null descriptor was written with the type asked for into every bindless set, also into sets
  whose mutable type list does not contain it. KosmicKrisp sizes mutable descriptors by that
  list, so the write overran its slot and overwrote the neighbour.
- `0002-vkd3d-typed-descriptors-of-raw-buffer-views-stop-at-maxtexelbufferelements.patch`: the
  typed view written beside a raw or structured buffer view was created at full size even
  above the driver's limit; Metal refuses such a texture buffer with an assertion that ends
  the process (Jurassic World Evolution 2, a structured view over a 2 GB buffer). It is now
  clamped to the limit.
- `0003-vkd3d-the-back-buffer-index-restarts-from-0-on-every-changeproperties.patch`:
  `GetCurrentBackBufferIndex` returns 0 after every successful `ResizeBuffers`, as on Windows,
  also when nothing changed.
- `0004-vkd3d-presents-to-a-minimized-window-are-paced-not-reported-as-occluded.patch`:
  `Present` to a minimized window returned `DXGI_STATUS_OCCLUDED` and queued nothing, so a
  game waiting on its frame latency handle waited for ever and others drew as fast as they
  could. Presents are now always queued, and paced by the refresh rate when there is no swap
  chain to show them.
- `0005-vkd3d-the-internal-frame-latency-wait-in-present-has-a-deadline.patch`: `Present`
  could block for ever when the program signals a fence only after more presents. Each
  `Present` now waits one second at most and carries the counts it could not take over to the
  next.
- `0006-vkd3d-the-frame-latency-handle-is-released-when-the-gpu-has-finished-a-present.patch`:
  the waitable object was released once a frame was on screen, which on KosmicKrisp comes late
  enough that a game at frame latency 1 got one frame every four refreshes (about 30 a
  second). A second thread now releases it when the GPU has finished the present, as Windows
  does at the flip. The figures are Mach9's; FineWine has not measured them.
- `0007-vkd3d-the-driver-id-of-the-api-below-is-taken-only-from-a-layer-on-vulkan.patch`: the
  driver ID of "the Vulkan driver below" was read also when the driver is layered on Metal and
  left it alone; under Wine it then came back as left-over memory, and the device was treated
  as an AMD driver. It is taken only when the layer below is Vulkan.
- `0008-vkd3d-objects-are-exported-only-when-the-win32-external-extensions-are-there.patch`: a
  shared committed resource or fence called an export function that is a null pointer without
  the Win32 external memory and semaphore extensions, which Wine's Mac driver does not offer
  (an Unreal Engine 5 game with an embedded browser crashed in `CreateCommittedResource`). The
  resource is now created as an ordinary one; only sharing it fails.
- `0009-vkd3d-the-vulkan-properties-of-the-api-below-are-asked-for-only-from-a-layer-on-vulkan.patch`:
  FineWine's. The query of patch 0007 crashed inside winevulkan before any of vkd3d-proton's
  checks ran (the bug runtime patch 0097 fixes). The first query now chains only the list; a
  second one asks for the Vulkan properties when the layer below is Vulkan. Kept so that
  vkd3d-proton does not depend on the runtime's fix.
- `0010-vkd3d-preprocess-buffers-on-kosmickrisp-come-from-a-pool-of-32-mb-blocks.patch`:
  FineWine's. An ExecuteIndirect's preprocess buffer is several MB on KosmicKrisp (it grows with
  maxSequenceCount), above the 1 MB blocks of vkd3d-proton's scratch pool, so nearly every call
  allocated memory of its own: a Metal heap made, made resident and freed per call (Control
  Resonant: 63,216 "larger than limit" lines in 3.5 minutes, about 1.7 GB a second). On
  KosmicKrisp the pool now has 32 MB blocks, at most 32 kept. `FW_VKD3D_KK_PREPROCESS_POOL=0`
  turns it off.
- `0011-vkd3d-kosmickrisp-reports-feature-level-12-0-without-tiled-resources.patch`:
  FineWine's. vkd3d-proton gives 12_0 only with tiled resources tier 2 (sparse), which
  KosmicKrisp lacks, so the level stopped at 11_1 and Unreal Engine 5 games that ship only SM6
  shaders refused to start ("DirectX 12 is not supported on your system", Metal Gear Solid
  Delta). On KosmicKrisp the level is now 12_0 when the rest of 12_0 is there; tiled resources
  stay at tier 0. `FW_VKD3D_KK_FEATURE_LEVEL_12_0=0` turns it off.
- `0012-vkd3d-the-instance-enables-swapchain-colorspace-so-hdr-swapchains-are-possible.patch`:
  the instance never enabled VK_EXT_swapchain_colorspace, so KosmicKrisp listed only sRGB and
  every HDR10/scRGB CheckColorSpaceSupport answered no. It is now an optional instance
  extension. Write-up: [`docs/project-information/46-hdr.md`](../docs/project-information/46-hdr.md).
- `0013-vkd3d-re-engine-keeps-transient-buffer-aliasing-off-without-tiled-resources.patch`:
  FineWine's. With 0011's feature level 12_0 but no tiled resources, RE Engine turned on its
  transient-buffer aliasing without registering the buffers, and PRAGMATA crashed 20 s in. For
  an RE Engine program (vkd3d-proton's application database, or `re_chunk_000.pak` beside it)
  on a device below tiled tier 2, the one conditional jump that sets the capability bit is
  found by its shape and made unconditional, once per process; the original byte goes back at
  the first Present, as the game checks its code. `FW_VKD3D_RE_ENGINE_ALIASING_FIX=0` turns it
  off. Write-up: [`docs/project-information/50-re-engine.md`](../docs/project-information/50-re-engine.md).
- `0014-vkd3d-without-tiled-resources-every-reserved-resource-is-a-committed-one.patch`:
  FineWine's. Reserved buffers and 3D textures always became sparse Vulkan resources, which
  KosmicKrisp cannot make (Monster Hunter Wilds creates them). With TiledResourcesTier 0 every
  reserved resource is now a committed, fully resident one (warned once); `CopyTileMappings` is
  ignored on them as `UpdateTileMappings` already was, and the non-sparse tiling description
  handles 3D textures. Checked with a test program; no game with reserved resources was tried.
- `0016`: use Windows Unicode paths for `VKD3D_SHADER_CACHE_PATH` and the program's name
  when creating, reading and merging disk caches. A prefix with Chinese characters in its
  name could otherwise have an empty cache directory. See `tests/runtime/vkd3d-shader-cache.sh`.
- `0017`: add `fw_pipeline_provenance` to `VKD3D_CONFIG` with `VKD3D_DEBUG=info`
  to log Vulkan graphics creation calls taking at least 100 ms. `phase=pso-create`
  is initial PSO setup (not necessarily game startup); `draw-variant` is a late
  fallback. Each phase logs at most 64 calls per process. `shaders=seen` means
  the same stage-tagged D3D12 bytecode hashes reached an earlier Vulkan request,
  not that it succeeded or the pipeline state matched. `unseen` is the first
  observation and `unknown` covers missing hashes or exhausted probes. The
  65,536-entry table is diagnostic only. No hashes or source are logged.
  Wine's QPC (`mono_us`) includes system sleep. For a nearby KosmicKrisp `0086`
  `clock_us=A/B/C` sample (uptime, continuous, uptime), subtract B and add
  the midpoint of A and C to compare against `uptime_us`. Allow for the A–C
  sampling interval and rounding; discard comparisons across sleep or where
  multiple calls fit. `python3 -I tests/vkd3d-proton/pipeline-provenance.py
  <patched-vkd3d-proton>` checks the wrappers with a fake clock and Vulkan call.

## `spike-32bit/` — not applied

The record of the 2026-11-20 experiment that first ran a 32-bit x86 program on FineWine's ARM64
runtime: two diffs (Wine and FEX) and two test programs. Superseded by `runtime/0043` and
`fex/0011`; no build script applies it. See [spike-32bit/README.md](spike-32bit/README.md).

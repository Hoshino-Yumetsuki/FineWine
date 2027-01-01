# Darwin FEX x64: native experience audit

Baseline: `e15faab`, 2026-12-31. Compare the source series with the **actual**
dual test bundle, not the union of all patches in the checkout. That bundle
ships the earlier complete ARM 3.5.2; ARM source up to 0291 was built separately.
FEX used Wine `42c95e67`, 140 selected shared patches (including partials and
adapters) and 14 platform patches in `licenses/wine/finewine-source.json`.
The 140 shared source hashes matched. Host patches ended at 0009. The signed
`bin/wsd`, native DXMT and FEX executable SHA-256 prefixes were respectively
`4fc11b5e50`, `0fcc8253c5` and `74827b9b69`. The rows below describe this
baseline; later fixes need their own acceptance evidence.

| Area | Baseline | Evidence / remaining work |
| --- | --- | --- |
| Execution and isolation | Tested | `runner.py`, `run-fex`, `verify-images.py` and the AMD64 probes exercise Wine, child processes, SCM and a test driver. One runner state per new UUID. Native ARM Mach/ARM64EC-specific patches, 32-bit Windows and the ARM loader are **not** parity targets for this ABI. |
| Display geometry | Tested on one screen | Shared `FineWineMacHost`, host 0005/0008. Retina, manual DPI, render percent, Space, borderless and desktop exclusive; the last two cover the full panel. This is not hardware display capture. Multi-monitor and automatic spatial upscaling are absent. |
| Window surfaces | Partial | Host 0001–0005, Wine bridge 0001–0006: child planes, alpha, shape, caption bounds, final GDI paints and Win32-owned popups. One D3D plane per root. No reason to group unrelated windows by title, dimensions or executable. |
| Application identity | Partial, user-visible defect | Host 0009 and `FineWineMacIdentity.h` set process name and runtime icon. `build.py:finish` and `run-fex:display_executable` still use one fixed `FineWine FEX Display` bundle. ARM 0024/0147 also supply a named bundle and ID. Check the OS-visible identity, not just the app menu. |
| Performance HUD | Wired, visibility unverified | `fex.metal-hud.v1`, `FWMacSetMetalHUD`, Window menu and Control-Command-H. The isolated game prefix had it **off**. WSD presents the frame; the DXMT renderer is another process. WSD's HUD is not a profile of all GPU work. |
| Shader activity | Missing | `ConfigurationTab` hides `ShaderOverlayCard` for runners. ARM 0098/0117/0173 read process-local counters; FEX `dxmt-source.json` only lists shared 0010/0011 and Darwin 0001–0006. Need real renderer events and a non-activating overlay, not a copied function pointer or a synthetic progress timer. |
| Shader cache and scheduling | Partial | `run-fex` sets `DXMT_SHADER_CACHE_PATH` per prefix; a populated database is not proof of pipeline archive hits. ARM DXMT 0022/0023 and the native compiler configuration are not selected by the x64 build. Do not present an archive control without an implementation. |
| Direct3D | Partial | Actual D3D11 and D3D12 device/readback probes; native D3D12 reports FL11_1/SM6.0 here. No claim of game-selected API based on DLL load or device queries. Do not inherit Vulkan, HDR, DLSS, frame generation or arbitrary native Wine backend controls. |
| Text and language | Partial | Shared 0029, 0129, 0285, system font preparation, locale and menu translations. File-backed CJK and RichEdit tests are not proof of an AppKit IME, native system dialogs or cross-application clipboard. |
| Input and menus | Partial | Shared editing chords, relative motion, cursor clipping and the AppKit Window menu. `wineobelisk.drv` uses a fixed key map. Full IME composition, programmable Option keys, menu mirroring, native panels, tray, Dock progress and notifications need separate bridges. |
| Audio and controllers | Partial | The Obelisk audio driver feeds WSD CoreAudio rings, not `winecoreaudio.drv`. Endpoint and playback probes do not verify device switching, matching device periods or DualSense-specific audio and trigger effects. |
| Synchronization and compiler | Different implementation | Shared PE synchronization portions of 0161/0174, timer and heap patches, Darwin FEX cache/decoder changes. ARM-only Mach MSync, 32-bit and mixed-page optimizations are not settings to forward blindly. |

## Built-in FEX interface

Native menus, menu-bar integration, configuration progress and built-in Wine
fonts are part of the FEX runtime, not user-selectable settings. The `hello`
features describe installed components, not toggles. The same profile may keep
its normal Wine troubleshooting preferences for use on the ARM runtime. The
classic window remains a technical fallback when presentation fails. The
older A/B tests below predate this change.

## Native UI checkpoint after fork integration through #33

The table above is historical. The updated AMD64 export selects 148 shared
patches and 23 platform patches. The source receipt also covers the four
projection scripts and four staged driver headers. The ARM and FEX builds
share the Wine front ends and AppKit renderers, not guest binaries.

- On fresh graphical prefixes the default wineboot progress UI and the
  shell progress probe each produced a visible Cocoa panel and a matching
  end event. No classic WSD window was shown. Opting out showed both Wine
  dialogs. Updating an isolated prefix created with the older 0295 runner
  also took the native path, without a repeated update on the next launch.
- The 0137 font test selected `System Font` for a built-in shell dialog and
  `MS Shell Dlg` with the feature disabled. The application's own template,
  selected face and measured dialog units were identical between the two.
  New FEX prefixes can use `MacStyle` colors; existing colors are not reset.
- The live menu probe returned commands 301 (File → New), 101 (context
  menu) and 303 (File → Exit). The native menu tests also exercise stale
  window generations, late fragments, reopening and disabled items.
- The 0020/0021 Metal replay preserved the static first pixel after
  occlusion and producer overwrite: seven submissions, eight draws, seven
  releases and seven reports. The first successful retry armed the pointer
  stall timer. Detach discarded the retry image without changing pointer
  scale. The cursor ownership harness used simulated capture, not a game.

See the [runner checks](../scripts/fex-x64/README.md#graphics-text-and-window-checks)
for reproduction. These results do not establish native alerts or file
pickers, complete input-method support, or game-specific frame rates.

## Frame evidence before changes

One earlier isolated session, main game surface `3024×1964`, display 120 Hz,
100% render size, VSync on, game limit 60. The launcher presented a different
`2560×1520` surface. Starting **after** the full-size `overlay at px` record,
select Neptune `window 1` records with `last 60` only. There were 4,436 complete
reports; a report is an average across 60 presents, not a single frame.

- Middle half (2,218 reports): median interval 30.458 ms, median host fence
  wait 23.669 ms, median pacing wait 6.702 ms. Neither wait is equivalent to
  Metal GPU execution time. The latter includes waiting for a display-link
  tick, WSD's GPU copy, release delivery and guest scheduling.
- Last 60 reports: 95th percentile of the **batch means** 319.301 ms. There
  were 17 explicit one-second fence timeouts across the game segment. The WSD
  trace also contains multi-second gaps. This session mixed loading, idle,
  focus changes and shutdown; it isn't a controlled gameplay benchmark.
- `npt_unix_wsi_wsd.c` sends after the fence, then waits for release on a
  synchronized present. `wsd.m` queues a ready plane until the display link;
  release follows Metal completion. A skipped mailbox frame may be released
  without a `PRESENTED` event; `presents − shown events` is not queue depth.

## Acceptance order

1. Verify a real named program via macOS, preserving the sealed runtime and
   separation between launches. Verify the HUD visually on its own layer.
2. Compare identical visibility, render size, producer work and vsync policy.
   Distinguish submit, queue, GPU completion, presentation and dropped frames.
   Do not remove fences or infer FPS improvements from lower resolution.
3. Connect actual compiler/cache activity to the existing overlay experience.
   Check cold/warm, off/compact/detailed, stale output and private sessions.
4. Exercise spatial scaling separately from the like-for-like timing test.
   Preserve source coordinates, full-height geometry, transparent windows and
   the native-size path. Keep settings gated on the shipped components.
5. Track the remaining adapter work by behavior. Never mark all ARM features
   available because a build succeeded or a configuration key decoded.

## Follow-up: dual development build `0dbf3fa`

The normal and isolated bundles passed strict signing checks, selected the
bundled runner and contained identical FEX payloads. The bundled ARM payload
is still the complete 3.5.2, not a partial upgrade. The 0293 Cocoa source was
separately compiled under MRC, linked into `winemac.so` and loaded, and the
same translation unit built into WSD under ARC. The 0283 callback fix was
checked with Clang 23.1.7 on i386, ARM64, ARM64EC and AMD64. Only the i386
calling convention changes.

- macOS identified the original launcher by its saved program label instead
  of the generic WSD template. That identity covers the launched tree. A
  child process does not get its own independent Dock tile.
- Native window tests captured the real Metal HUD over a white drawable
  (off/on/off: 0 / 56,642 / 0 non-white pixels) and read back MetalFX output
  at 1280×720 from 960×540 BGRA8, RGBA8 and RGB10A2 sources. The first row
  of the full-height native 3024×1964 plane still passed. These were test
  windows, not a capture of a live game's performance.
- Two runs of the same AMD64 D3D11 workload in a disposable prefix reported
  33 actual translations cold and 0 warm. Both saw 42,016 pipeline requests
  including 41,984 ready reuses. The separate UI checks covered off, compact,
  detailed, nonactivation, fade, HUD placement, and no compact burst on hits.
- The packaged AMD64 process, child, SCM, driver, window, CJK and D3D smoke
  probes passed. All seven D3D12 checks and the cross-process child-surface
  readback/presentation test passed. After the user updated the game, the
  original launcher reached the in-game patch assembly screen. The Metal HUD
  was visible on both surfaces. A 3024×1964 HUD sample read 33.49 FPS; this
  is neither gameplay nor evidence that the game selected D3D12.

During a 75-sample interval of patch assembly, system GPU utilization was at
least 95% in 72 samples (median 99%). The translation count stayed at 11.
Over the matching log interval, 43 batches of 60 presents had median batch
means of 26.595 ms between frames, 23.911 ms waiting on fences and 2.217 ms
in pacing. In 21 batches of 120 shown frames, WSD queue and acquire medians
were 0.368 and 0.629 ms. This identifies where the pipeline was waiting, not
which process used the GPU or how much frame time x64 translation cost.

The same run logged a missing `SeQueryInformationToken` implementation in
the driver host. Later, WSD received SIGTERM with a window still open and
signalled the supervisor back. The resulting status 143 was a separate
cleanup problem. Another launcher session showed a WebView access violation
without the driver error. None of these observations establishes a single
cause for all launcher or game errors.

### Performance evidence and limits

These are separate tests on one Apple M5; do not add the savings or extrapolate
from them to game FPS. Baseline NTSync vs kernel 0001 and shared watch vs kernel
0002 use the locked LKD source. DXMT compares Darwin 0007 with 0008. The frame
probe compares the prior packaged FEX runner against the new one.

| Test | Before | After | Scope |
| --- | ---: | ---: | --- |
| NTSync zero-time unsatisfied WaitAny | 56.70 ns | 44.42 ns | Native ioctl; ready and timed semantics still exercised |
| NTSync zero-time unsatisfied WaitAll | 112.94 ns | 64.21 ns | Native ioctl, not a cross-process event round trip |
| Map/check/unmap with 4,096 fragmented mappings | 138.87 µs | 4.88 µs | Median of 21 pairs; no comparable gain on tiny maps |
| D3D12 cold single compute + graphics pair | 16.81 ms | 20.36 ms | First-use overhead; 48 alternating pairs |
| D3D12 warm, 32 repeated pairs | 32.24 ms | 12.26 ms | AIR reuse, not a pipeline archive; 48 alternating pairs |
| D3D11 offscreen frame P50 | 5.688 ms | 5.976 ms | Two ABBA rounds, 360 frames per run, `--hitch --overlay off` |
| D3D11 offscreen frame P99 | 11.596 ms | 24.027 ms | Median of per-run P99s; long frames clustered in the second round |

The mixed frame workload did **not** establish a general improvement. It
includes dynamic constant updates, deferred shader use and synchronous GPU
readback rather than WSD presentation. Isolate its long frames independently
of the present queue. An extra RSS stress test also showed intermittent
failures on the baseline. Native IME, file panels, tray and notifications,
full pipeline archives, and the other partial items above remain distinct
work. Reproduction commands are in the [runner guide](../scripts/fex-x64/README.md).

## Checkpoint: shared token queries, 2026-12-31

`e9e52ee` separates orderly WSD shutdown from a user force quit. `f74ff3f`
adds runtime patch 0295 to both source series; the two replays produced the
same `SeQueryInformationToken` implementation. The updated kernel compiled
for i386, ARM64, ARM64EC and AMD64. Only the plain AMD64 kernel was linked
and exercised in this test. The Darwin candidate used 141 shared and 16
platform patches. This does not upgrade the bundled ARM 3.5.2 payload.

The same [self-built driver](../tests/runtime/driver-token.h) from `4bb4330`
ran in two fresh prefixes. The earlier runner aborted on the unimplemented
export and the service reported 1053. On 0295 the driver checked fixed and
variable records against Wine's own Zw query, independent allocation and
freeing, the session DWORD, and failure statuses. The service stopped, the
host exited with code 0 and the controller deleted the service. The work-item
control, AMD64 smoke tests and all seven standalone D3D12 checks passed.
These are compatibility tests, not validation of a third-party service.
`TokenSource` still depends on the underlying Wine query. `TokenIntegrityLevel`
returns `STATUS_NOT_SUPPORTED` rather than reporting a fixed high label.

### Deployment check: `68d3d49`

The standard and DualDev bundles passed strict deep ad hoc signature checks
and selected their own packaged FEX runner. Nine payload hashes matched
between the two bundles, including the kernel, Wine INF, supervisor, display,
FEX executable and DXMT. The isolated bundle's token fixture ran in a fresh
test prefix and its driver host exited with code 0.

For the existing isolated game prefix, the runner first reported no active
launch. Its registry files, owner, kernel and launcher matched the offline
backup. A headless `cmd.exe /d /c exit 0` through the new runner triggered
Wine's INF update. Exit status, readiness and the new timestamp were checked
separately from the actual installed kernel: the SHA-256 prefix changed from
`eb246b73620b` to `3a45298af5a4` and the bytes matched the bundled image.
The launcher executable was unchanged. This is not a clean bill of health
for all setup actions: the x64-only build still logged a missing SysWOW64
helper and headless window creation errors during bootstrap.

The original launcher displayed the existing game directory and an update
button on its 2560×1520 surface. That is not evidence of a running game,
an active third-party driver, or a D3D12 swapchain. Continue from the official
launcher and verify those outcomes separately after the update.

## DualDev x64 checkpoint: `532dd4f`

This checkpoint used the signed app’s own runner, not the sibling build path
in the standalone manifest. The bundled runtime lookup returned the path in
`Contents/Resources/Runners/fex-darwin-x64`. The Wine source receipt covered
153 shared patches (including projections), 39 platform patches and 24 helper
inputs. The bundled ARM runtime was not rebuilt. Source-level coverage and
remaining gaps are in the [settings inventory](fex-settings-parity.md).

- **Display and shell.** Explorer now passes notification icons to WSD status
  items. A separate, ordinary small window stayed visible throughout three
  shows and both deletion paths. One official-launcher run created one native
  root, displayed the Chinese update page, and removed its status item on
  Quit. An earlier build showed a WebView `STATUS_ACCESS_VIOLATION` on one
  short run; this is not a stability fix. No game update, login or third-party
  driver validation was part of this checkpoint.
- **Controls.** The 0103 and 0111 Wine clients use cached AppKit control parts.
  The classic and v6 AMD64 probes distinguished the default button from an
  ordinary one. Opting out restored the Wine fills. Re-enabling the preference
  reproduced the entire original themed bitmap. This is not the experimental
  live AppKit control overlay. The staged renderer passed the 20-part light
  and dark tests, including refusal, incomplete frames and disconnect.
- **Metal.** With two concurrent test prefixes, the Swift lookup agreed with
  `running`, live MetalFX commands changed only the selected display and old
  commands stopped working after restart. `fex-effects.m` separately exercised
  three 960×540 → 1280×720 formats and measured non-white HUD pixels of
  0 / 56,633 / 0. Both native shader-panel materials passed without focus
  changes. A separate D3D11 cache run recorded and built ten recipes, then
  saw an archive hit with capture off. These tests do not establish game FPS.
- **Swapchains.** On an Apple M5, the two-window 20-round D3D11 test checked
  109 readbacks. Median ResizeBuffers / final Release times were 102.10 /
  102.28 ms before paired Neptune 0007 + Wine 0026 and 0.85 / 0.84 ms with
  the new bundle. Both mixed pairs retained roughly 100 ms waits in a shorter
  control. The preflight now rejects mismatched clients and bridges. STOP
  cancels pacing, not the internal renderer fence: an unready fence can still
  cost a one-second timeout per queued frame. A single parallel VTEST run
  reported a lost context; 620 isolated live/closed reader pairs and the
  subsequent package checks passed. The cause of that one failure is open.
- **Game files.** The editor resolves six places on the stopped UUID-owned C:
  and uses the shared text and form codecs. Saves and restores validate the
  snapshot again and exchange files atomically. A backup is selectable only
  when its inode matches the previous file. This history cannot restore an
  entire prefix. For a manually copied test state, verify its ownership and
  private permissions: the state root and UUID folder require owner-only
  access, as does `runner.owner`. An affirmative runner `check` alone does
  not qualify that tree for trusted macOS file operations.

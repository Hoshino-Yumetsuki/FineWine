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

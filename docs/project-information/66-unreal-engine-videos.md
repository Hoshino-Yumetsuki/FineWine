# Unreal Engine video workaround

## Scope

FineWine has a per-prefix, opt-in setting named **Unreal Engine videos (experimental)**. It is off by default and emits `FINEWINE_UNREAL_ENGINE_VIDEOS=1` only for the selected prefix. Clearing the toggle removes the variable; no game files or other prefixes are changed.

## Existing coverage

The runtime already includes GStreamer/FFmpeg media support, macOS VideoToolbox/applemedia integration, Media Foundation source-reader fixes, 2D media-source buffers, VP9/WebM support, and several app-specific Proton H.264 cases. Those changes do not cover the generic Unreal Electra failure: the decoder must enumerate system-memory NV12 and return an `IMF2DBuffer`-capable sample. Existing H.264 game cases are keyed to other Steam IDs and do not include 4150720.

## Root cause and implementation

Unreal Engine 5 Electra asks the Media Foundation transform for NV12. On macOS, the old D3D-aware path hides NV12 when a D3D manager is present, so Electra can find no acceptable output type. The opt-in patch keeps NV12 enumerable, declines the D3D manager, disables D3D awareness for this decoder instance, and routes output through Wine's system-memory sample allocator. It also preserves the allocator's `IMF2DBuffer` flag for H.264 and VP9.

The change is source-level and is intended to be built into FineWine's native ARM64/FEX runtime. It does not copy CrossOver or x86_64 DLLs into a game directory.

## Attribution and licensing

This implementation was studied against [MacGameVideoFix](https://github.com/MathiasKowoll/MacGameVideoFix), [MacGameFix](https://github.com/MathiasKowoll/MacGameFix), and [Litehubs/pukey-crossover-video-fix](https://github.com/Litehubs/pukey-crossover-video-fix). Their repositories are GPL-3.0-or-later, so this project does not copy their binaries; the relevant project and author credits remain in those upstream repositories. The low-level `winegstreamer` approach is based on the `winevideo` changes carried by MacGameVideoFix; that code modifies Wine's LGPL-2.1-or-later code and is credited in the patch header and to [Jfishin/winevideo](https://github.com/Jfishin/winevideo).

## Validation boundary

The local 4150720 prefix already contained Litehubs' `version.dll` proxy workaround. Existing launch logs show repeated invalid `DXGI_FORMAT_NV12` texture errors, consistent with the decoder/output negotiation problem, but that is not a clean stock-baseline reproduction. The proxy was left untouched.

The `GST_PLUGIN_FEATURE_RANK="vtdec_hw:NONE,vtdec:NONE,avdec_h264:MAX"` workaround is not encoded as a global setting: it is a GStreamer selection hint, not a fix for Electra's missing NV12 output type. `NOTPROTON_UNREAL_VIDEO` is intentionally not used because it is NotProton-specific.

The UI/settings behavior is unit-tested and the runtime patch is source-scoped to the opt-in environment variable. Opening-cutscene playback, looping animations, and dialogue advancement still require a rebuilt runtime and a clean in-game run on the user's ARM64/FEX setup; they are not claimed as verified by this change alone.

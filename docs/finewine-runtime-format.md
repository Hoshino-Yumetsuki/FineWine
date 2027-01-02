# FineWine runtime descriptions (`runtime.json`)

FineWine (the standalone app) runs Windows programs with a *runtime*: a Wine build plus a small
file, `runtime.json`, that tells the app what the build is and how to start it. The runtime
inside FineWine.app has one, and you can write one for another Wine build so that FineWine can
create prefixes with it.

This page is the format. It is at version 3 (format 3 adds [runner runtimes](#runner-runtimes-format-3);
a Wine description is the same in formats 2 and 3), and a file without the version 2 fields means
what it always did. The app's reader is `RuntimeManifest` in
[`finewine-app/Sources/FineWineCore/Runtime/Runtime.swift`](../finewine-app/Sources/FineWineCore/Runtime/Runtime.swift).

## Contents

- [Two ways to lay a runtime out](#two-ways-to-lay-a-runtime-out)
- [Fields](#fields)
  - [Placeholders](#placeholders)
  - [What FineWine sets by itself](#what-finewine-sets-by-itself)
  - [Capabilities](#capabilities)
  - [Graphics backends](#graphics-backends)
- [Examples](#examples)
- [What the app checks](#what-the-app-checks)
- [CrossOver](#crossover)
- [Runner runtimes (format 3)](#runner-runtimes-format-3)
  - [Bundling Darwin FEX alongside Wine](#bundling-darwin-fex-alongside-wine)
- [Limits of the format](#limits-of-the-format)

## Two ways to lay a runtime out

**The build and its description together.** `runtime.json` is at the root of the Wine build,
beside `bin/` and `lib/`. This is how FineWine's own runtime is packaged. Adding such a folder
(Settings → Add Runtime…) copies the whole folder into FineWine's Runtimes folder.

**A description by itself.** A folder with nothing in it but `runtime.json`, whose `root` says
where the Wine build is. Adding it copies only the description; the build stays where it is and
is never changed. This is the way to describe a Wine build that belongs to another app.

A folder with no `runtime.json` at all can still be added if it has a loader (`bin/wine` or
`bin/wine64`), a server (`bin/wineserver` or `bin/wineserver-arm64`) and `lib/wine`. It is used
where it is and is taken to have no FineWine features (`capabilities: []`).

## Fields

| Field | Type | Default | Meaning |
|---|---|---|---|
| `id` | text | required | Unique name. Letters, digits, `.`, `-`, `_` only: it is used as a folder name. |
| `name` | text | the id | What the app shows. |
| `version` | text | empty | Your version of this runtime. |
| `wineVersion` | text | empty | The Wine release it is based on; shown as a label. |
| `architecture` | text | `arm64` | The Mac-side architecture of the build. |
| `graphics` | object | none | Direct3D backends and other graphics parts the build ships; see [Graphics backends](#graphics-backends). |
| `formatVersion` | number | 1 | The format the file is written in. Write `2` when you use any field below. A file with a higher number than the app knows is refused. Format 3 adds runner runtimes ([below](#runner-runtimes-format-3)); a Wine description in format 3 means what it means in format 2. |
| `root` | text | the file's folder | Where the Wine build is: an absolute path, or one starting with `~/`. |
| `loader` | text | `bin/wine`, then `bin/wine64` | The program that starts Wine, relative to the build. |
| `server` | text | `bin/wineserver`, then `bin/wineserver-arm64` | The Wine server, relative to the build. |
| `libraryPath` | list of text | `["lib"]` | Folders of Mac libraries, relative to the build. They go on `DYLD_FALLBACK_LIBRARY_PATH`. |
| `environment` | object | none | Variables every Wine process gets; see [Placeholders](#placeholders). |
| `capabilities` | list of text | every capability | The FineWine features the build has; see [Capabilities](#capabilities). |
| `prefixSetup` | list of text | `["wineboot", "--init"]` | The arguments the loader is given to set a new prefix up. Placeholders work here too. |
| `built` | text | when `runtime.json` was written | When the build was made, ISO 8601 in UTC (`2026-12-07T18:00:00Z`). FineWine's own build writes it. Of two FineWine runtimes (ids starting `finewine-`), the later one is the newer: a prefix on an older one is asked at a program's start whether to move to the runtime inside the app. |
| `source` | text | none | What the build was made from, for people reading log bundles: FineWine's build writes the commit and the newest runtime patch (`FineWine 1fce10b, runtime patches to 0145`, with `+changes` when patches or scripts had uncommitted changes). The id stays the same from one nightly build to the next, so this is how two builds are told apart. The app only shows it. |
| `components` | object | none | The upstream pieces in the build and their versions, which Settings › About shows. Each key (`wine`, `fex`, `dxmt`, `moltenvk`, `kosmickrisp`, `vkd3d-proton`, `dxvk`, `mtld3d`, `gldirect`, `wine-mono`, `steam-bridge`, `ffmpeg`, `gstreamer`, `sdl2`, `gnutls`, `llvm-mingw`, or any other) holds `name`, and `version` and `commit` when known. FineWine's build writes it from `finewine-sources.lock` (`scripts/lib/runtime-components.sh`), listing only what is in the runtime. A graphics key is matched to its component (`vulkan-kosmickrisp` → `kosmickrisp`, `vkd3d-proton-d3d12` → `vkd3d-proton`, `dxvk-d3d9` → `dxvk`, `mtld3d-d3d9` → `mtld3d`). Older runtimes have none; the app then shows only the other fields. Not read otherwise, so any format may carry it. |

`loader`, `server` and `libraryPath` must be relative paths that stay inside the build (no
leading `/` or `~`, no `..`).

### Placeholders

In `environment` values and `prefixSetup` arguments:

| Placeholder | Replaced with |
|---|---|
| `${root}` | the Wine build |
| `${folder}` | the folder `runtime.json` is in |
| `${prefix}` | the prefix the process runs in |
| `${home}` | the user's home folder |

### What FineWine sets by itself

For Wine builds launched directly, every process gets `WINEPREFIX` (the prefix), `WINESERVER`
(the server above), `PATH` (the loader's folder first), `DYLD_FALLBACK_LIBRARY_PATH`,
`WINEDLLOVERRIDES` and `WINEDEBUG`. From FineWine's own environment only `PATH`, `HOME`,
`USER`, `LOGNAME`, `TMPDIR`, `LANG`, `LC_ALL` and `SHELL` are passed on.

The order is: FineWine's variables, then the description's `environment`, then the prefix's
settings and the user's own variables for that prefix. A later one replaces an earlier one. A
description may not set `WINEPREFIX`: the app finds a prefix's processes by it.

### Capabilities

A capability is a FineWine feature that needs code inside the runtime. Leave `capabilities` out
only for a build made from this repository's patches; for any other Wine build, list what it
really has (often nothing: `[]`). For a capability a runtime lacks, the prefix setting is greyed
out and nothing is passed to the runtime for it.

| Capability | The setting it covers | What the runtime is given |
|---|---|---|
| `upscaling` | Automatic MetalFX upscaling, render size, the menu switch | `FINEWINE_METALFX_AUTO`, `FINEWINE_RENDER_SCALE` |
| `dlss` | DLSS through MetalFX | `FINEWINE_DLSS`, `DXMT_ENABLE_NVEXT` |
| `gpuIdentity` | Report an NVIDIA GPU | `FINEWINE_GPU_*`, `WINE_D3D_CONFIG`, `DXMT_CONFIG` |
| `fullScreenModes` | How programs go full screen | `FINEWINE_FULLSCREEN` |
| `roundedWindows` | Rounded window corners | `FINEWINE_ROUNDED_WINDOWS` |
| `gameMode` | Game Mode | `FINEWINE_LOADER`, `FINEWINE_GAME_MARKER`; needs `lib/wine/aarch64-unix/FineWine Game.app` |
| `steamStandIn` | Start HoYoverse games through the Steam stand-in | needs the stand-in file in the build |
| `metalHUD` | Metal's overlay, shown and hidden while running | `FINEWINE_METAL_HUD` |
| `msync` | MSync | `WINEMSYNC` |
| `emulator` | The FEX settings | `FEX_HIDEHYPERVISORBIT`, `FEX_COMPACTBLOCKRECORDS`, `FEX_X87REDUCEDPRECISION` |
| `zeroPages` | Zero pages | `FINEWINE_ZERO_PAGES` |
| `aceCallbacks` | Anti-cheat kernel callbacks (ACE) | `FINEWINE_ACE_CALLBACKS` (`0` when the setting is off) |
| `macIcons` | Mac-style icons | `FINEWINE_MAC_ICONS` |
| `macFileDialogs` | Mac open and save panels | `FINEWINE_NATIVE_FILE_DIALOGS` |
| `macControls` | Match macOS: controls drawn by AppKit | `FINEWINE_MAC_CONTROLS` |
| `macMessageBoxes` | Mac alerts for messages | `FINEWINE_NATIVE_MESSAGE_BOXES` |
| `macMenus` | Mac menus; Menus in the Mac menu bar | `FINEWINE_MAC_MENUS`, `FINEWINE_MAC_MENU_BAR` |
| `macShell` | Progress in the Dock and notifications | `FINEWINE_MAC_SHELL` |
| `macPickers` | Mac colour and font panels | `FINEWINE_NATIVE_PICKERS` |
| `liveControls` | Live Mac controls (experimental) | `FINEWINE_LIVE_CONTROLS` |
| `macProgress` | Mac progress panels | `FINEWINE_NATIVE_PROGRESS` |
| `macSystemFont` | Mac system font for Wine's own windows | `FINEWINE_MAC_FONT` |
| `starRailWorkarounds` | Start-up workarounds for Honkai: Star Rail | `FINEWINE_STARRAIL_WORKAROUNDS` |
| `compatSwitches` | Known fixes for games; Hide Wine from programs | Proton's `WINE_HEAP_*`, `WINE_CPU_TOPOLOGY`, …; `FINEWINE_HIDE_WINE_EXPORTS` |
| `rawMouse` | Raw mouse movement | `FINEWINE_RAW_MOUSE` |
| `audioDevicePeriod` | Match the audio device's buffer | `FINEWINE_AUDIO_DEVICE_PERIOD` |
| `restoreGamma` | Restore game brightness after switching apps | `FINEWINE_RESTORE_GAMMA` |
| `nativeDisplayMode` | Full screen at the display's own resolution | `FINEWINE_NATIVE_DISPLAY_MODE` |
| `dualSense` | DualSense controller settings | `FINEWINE_DS_*` |
| `trustFineWineNVNGX` | Let Streamline load FineWine's DLSS | `FINEWINE_TRUST_FINEWINE_NVNGX` |

Settings that are written to the prefix's registry (Windows version, Retina mode, DPI, virtual
desktop, DLL overrides, the Option keys) work with any Wine and need no capability.

**DualSense settings.** The `dualSense` settings (`FINEWINE_DS_*`) are read by two processes of the prefix, the
controller driver (winebus, in winedevice.exe) and the game (winecoreaudio), which must agree;
the app only sets them for the whole prefix. A program's own variables may not name
`FINEWINE_DS_*`: the program editor refuses them, and they are left out at launch (the launch
log says so).

### Graphics backends

`graphics` lists the Direct3D translation layers and other graphics parts the build ships, keyed
by name. Every entry has the same shape:

| Key | Type | Meaning |
|---|---|---|
| `dllPath` | text | A folder relative to the build. For a Direct3D backend it is a folder of Wine DLLs and is put on `WINEDLLPATH`. |
| `overrides` | object | DLL name → load order (`n,b`), added to `WINEDLLOVERRIDES`. |
| `shaderCacheLimits` | true/false | Set separately for `dxmt` and `vulkan-kosmickrisp` when the backend supports byte-only cache limits and explicit unlimited mode. Without it the app sends the last numeric size. |
| `metalfx` | true/false | Only for `vulkan-kosmickrisp`: whether the driver carries out FineWine's MetalFX request (DLSS). Missing means it does not. |

```json
"graphics": {
  "dxmt": { "dllPath": "lib/dxmt", "overrides": { "d3d11": "n,b" } }
}
```

| Key | What it is | Prefix setting |
|---|---|---|
| `dxmt`, `dxvk` | Direct3D backends: `dllPath` goes on `WINEDLLPATH`, `overrides` into `WINEDLLOVERRIDES` | The prefix's Direct3D backend (DXMT, DXVK or WineD3D). A prefix set to a backend the runtime does not list uses Wine's own Direct3D (`wined3d`, which needs no entry). FineWine's build writes `dxmt` with empty `overrides`. |
| `dxvk-d3d9` | DXVK's Direct3D 9 | "Direct3D 9 and older": DXVK (Vulkan) |
| `mtld3d-d3d9` | mtld3d, Direct3D 9 straight to Metal | "Direct3D 9 and older": mtld3d (Metal) |
| `gldirect` | GLDirect, OpenGL 1.x on Direct3D 9 | Per program: "OpenGL through Direct3D 9 (GLDirect)" |
| `vulkan-kosmickrisp` | KosmicKrisp, a second Vulkan driver | "Vulkan driver" |
| `vkd3d-proton-d3d12` | vkd3d-proton, a second Direct3D 12 | "Direct3D 12 backend" |

A runtime that lacks one of the last five keys has that choice greyed out, and a prefix set to it
uses the default. Each is described below.

#### Direct3D 9 and older: `dxvk-d3d9` and `mtld3d-d3d9`

These two keys are not choices of backend but of what draws Direct3D 9 and older, the prefix
setting "Direct3D 9 and older" (`direct3D9Backend`: WineD3D, the default, which needs no
key; DXVK; or mtld3d). A prefix set to a choice the runtime lacks uses WineD3D for Direct3D 9.

- `dxvk-d3d9`, DXVK's Direct3D 9 (`{ "dllPath": "lib/dxvk", "overrides": {} }`, with
  `i386-windows/d3d9.dll` and `aarch64-windows/d3d9.dll` in that folder, marked as Wine
  builtins; `scripts/build-dxvk.sh`). With "DXVK (Vulkan)" chosen, the folder goes on
  `WINEDLLPATH` ahead of the backend's, and `FINEWINE_DXVK_FEATURES=1`,
  `DXVK_LOG_LEVEL=none` and `DXVK_STATE_CACHE_PATH` (the prefix's `.finewine-dxvk-cache`) are
  set.
- `mtld3d-d3d9`, mtld3d, Direct3D 9 straight to Metal (`{ "dllPath": "lib/mtld3d",
  "overrides": {} }`, with `aarch64-windows/{d3d9,mtld3d}.dll`, `i386-windows/{d3d9,mtld3d}.dll`
  when 32-bit programs are served, and `aarch64-unix/mtld3d.so`, the DLLs marked as Wine
  builtins; `scripts/build-mtld3d.sh`). With "mtld3d (Metal)" chosen, the folder goes on
  `WINEDLLPATH` ahead of the backend's, and `MTLD3D_CONFIG=log.dir=<Windows path of the
  prefix's .finewine-mtld3d-logs>` is set; a `MTLD3D_CONFIG` of the program's own variables
  (or else the prefix's) is appended after it, so its keys win. mtld3d also writes its GPU
  traces (Ctrl+Shift+P) to that log folder. mtld3d keeps its shader cache,
  `mtld3d_shaders.bin`, beside the program's executable, where the app clears it.

#### OpenGL on Direct3D 9: `gldirect`

`gldirect` is not a choice of backend either: GLDirect, OpenGL 1.x on Direct3D 9 for 32-bit
programs (`{ "dllPath": "lib/gldirect/i386-windows", "overrides": {} }`, holding
`opengl32.dll` and `gldirect.ini`; `scripts/build-gldirect.sh`). Unlike the other entries, its
`dllPath` is never put on `WINEDLLPATH`: Wine loads a native `opengl32` only from beside the
program, so the app copies both files there. Its `overrides` stay empty, and the app sets
`opengl32=n,b` for that one program only; as a runtime-wide override it would send every OpenGL
program looking for a native `opengl32`. It is offered only with `dxvk-d3d9`, which must be on
in the same process.

The app offers it as a per-program choice, "OpenGL through Direct3D 9 (GLDirect)", for a
32-bit x86 executable (one that imports `opengl32.dll`, or any 32-bit one, as a game may load
OpenGL itself), and only when the runtime has both `gldirect` and `dxvk-d3d9`. With it on, at
each start:

- `opengl32.dll` and `gldirect.ini` are copied beside the program's `.exe` when they are
  missing or differ from the runtime's (never into `syswow64`). An `opengl32.dll` already there
  that is not one FineWine put there, or the runtime's, is never replaced: the start is refused
  with a message. A `gldirect.ini` the user changed is left as it is. What was placed is
  recorded in the prefix's `.finewine-gldirect.json`; when the choice is turned off (or the
  program removed) a file is removed only if it is still what was placed, or the runtime's, and
  no other program with the choice on uses it.
- For that program only: `opengl32=n,b` in `WINEDLLOVERRIDES` (unless the user names
  `opengl32` there), DXVK's Direct3D 9 as for "DXVK (Vulkan)" whatever the prefix's choice
  (`lib/dxvk` first on `WINEDLLPATH`, `FINEWINE_DXVK_FEATURES=1`, `DXVK_LOG_LEVEL=none`,
  `DXVK_STATE_CACHE_PATH`), `renderer=no3d` in `WINE_D3D_CONFIG`, and
  `GLD_SHADER_CACHE=<Windows path of the prefix's .finewine-gldirect-cache>`. The program's own
  variables keep the last word.
- That cache is cleared with the prefix's other shader caches, and whenever the runtime (id,
  version or Wine version) differs from the one it was filled with: GLDirect's compiled effect
  files are not named by Wine's version.

#### Vulkan driver and Direct3D 12: `vulkan-kosmickrisp` and `vkd3d-proton-d3d12`

These two keys are not Direct3D backends chosen by `overrides` either. They are what the prefix
settings "Vulkan driver" and "Direct3D 12 backend" need from the runtime
([doc 37](project-information/37-kosmickrisp-and-vkd3d-proton.md)). A prefix set to a choice the
runtime lacks uses the default: MoltenVK, and Wine's own vkd3d.

**`vulkan-kosmickrisp`**: KosmicKrisp, Mesa's Vulkan driver on Metal, as a second Vulkan driver
beside MoltenVK (`{ "dllPath": "lib/kosmickrisp", "overrides": {} }`, with
`libvulkan_kosmickrisp.dylib` in that folder; `scripts/build-kosmickrisp.sh`).

- The folder holds a Mac library, not Wine DLLs, and is never put on `WINEDLLPATH`: the entry
  has the shape of the others so that one reader serves them all. The library is built for
  macOS 26, like the rest of the runtime, and the app offers KosmicKrisp only when the entry and
  the library are both there.
- With "KosmicKrisp" chosen, every process of the prefix gets
  `FINEWINE_VULKAN_DRIVER=kosmickrisp`, and Wine opens
  `<runtime>/lib/kosmickrisp/libvulkan_kosmickrisp.dylib` in place of MoltenVK (runtime patch
  0095; where the library cannot be loaded, Wine says so in one line and uses MoltenVK). The
  driver must be the same for every program of a prefix. Nothing else in the runtime may be
  linked to the library (`scripts/lib/check-runtime-compat.sh` checks it).
- MetalFX upscaling of a picture smaller than its window works as on MoltenVK
  (patches/kosmickrisp 0020). There is no ray tracing.
- DLSS as MetalFX works only with a KosmicKrisp whose entry says `"metalfx": true`
  (patches/kosmickrisp 0019); on another one `FINEWINE_DLSS` is not set (the driver would
  misread the request).
- "Report an NVIDIA GPU" applies: KosmicKrisp reports the ids to Vulkan programs
  (patches/kosmickrisp 0021) except to vkd3d's own instance, and Direct3D 12 programs learn
  them from DXGI, NVAPI and D3DKMT.
- Games that use NVIDIA Streamline for DLSS (Control Resonant) need a signed `nvngx.dll`
  (`tests/runtime/streamline-gates.c`). FineWine's is signed with a throwaway key that counts
  only in a prefix with "Let Streamline load FineWine's DLSS" on (`trustFineWineNVNGX`, runtime
  patch 0099).
- Direct3D 10 and 11 through DXMT do not use Vulkan and are as before.

**`vkd3d-proton-d3d12`**: vkd3d-proton as the Direct3D 12 in place of Wine's vkd3d
(`{ "dllPath": "lib/vkd3d-proton", "overrides": {} }`, with `aarch64-windows/d3d12.dll` and
`aarch64-windows/d3d12core.dll`, built as ARM64X and marked as Wine builtins;
`scripts/build-vkd3d-proton.sh`).

- It needs KosmicKrisp (its device creation fails on MoltenVK), so the app offers it only when
  the Vulkan driver in use is KosmicKrisp.
- With "vkd3d-proton" chosen, the folder goes first on `WINEDLLPATH`, ahead of the backend's and
  of Wine's own; there are no overrides, since Wine has a `d3d12.dll` and a `d3d12core.dll` of
  its own and takes the first builtin it finds. Wine's DXGI, and DXMT's in front of it, present
  its swap chains (runtime patch 0096).
- `VKD3D_SHADER_CACHE_PATH` is set to the prefix's `.finewine-vkd3d-proton-cache`.
- There is no 32-bit build: 32-bit programs keep Wine's vkd3d.

## Examples

### FineWine's own runtime

`scripts/build-finewine-runtime.sh package` writes a format 1 file with no `capabilities`
(so every capability) and adds the `graphics` entries as each part is installed:

```json
{
  "id": "finewine-12.0-rc1-1",
  "name": "FineWine 12.0-rc1",
  "version": "1",
  "wineVersion": "12.0-rc1",
  "architecture": "arm64",
  "built": "2026-12-07T18:00:00Z",
  "source": "FineWine 1fce10b, runtime patches to 0145",
  "graphics": {}
}
```

At the end of `package`, and again before `archive` (when FEX, DXMT, DXVK, mtld3d, GLDirect,
KosmicKrisp and vkd3d-proton are in), `scripts/lib/runtime-components.sh` adds `components`:

```json
  "components": {
    "wine": { "name": "Wine", "version": "wine-12.0-rc1", "commit": "42c95e676ec8d00245af5839d39ba330dc6576d0" },
    "kosmickrisp": { "name": "KosmicKrisp (Mesa)", "version": "27.0.0-devel", "commit": "8212596db45d97ba2c330788d89d606408fe3e96" },
    "llvm-mingw": { "name": "llvm-mingw (Windows compiler)", "version": "20261202" }
  }
```

### A description by itself

```json
{
  "formatVersion": 2,
  "id": "example-wine-10",
  "name": "Example Wine 10",
  "wineVersion": "10.0",
  "architecture": "x86_64",
  "root": "/Applications/Example.app/Contents/Resources/wine",
  "loader": "bin/wine64",
  "server": "bin/wineserver",
  "libraryPath": ["lib", "lib/external"],
  "environment": {
    "EXAMPLE_DATA": "${root}/share/example"
  },
  "capabilities": []
}
```

Put it in a folder of its own, as `runtime.json`, and add that folder in FineWine's settings.

## What the app checks

A Wine build is offered for new prefixes only when all of this holds. [Runner runtimes](#runner-runtimes-format-3)
have separate checks.

- `formatVersion` is one the app knows.
- `root`, when given, is absolute (or `~/…`) and the folder exists.
- The loader and the server exist and are executable.
- `lib/wine` exists in the build.
- No path leads out of the build.
- Every name in `environment` is a valid variable name, and none is `WINEPREFIX`.
- When the folder is copied in, `id` can be used as a folder name.

## CrossOver

CrossOver's folder (`CrossOver.app/Contents/SharedSupport/CrossOver`) is refused when it is
added as it is. Its `bin/wine` is a script that works only with CrossOver's bottles: started
for a FineWine prefix it ignores the prefix and stops with "Unable to find the 'default'
bottle".

A description that names another `loader` in that folder is accepted, because it says how the
build is to be started instead. Writing one is up to you, and so is finding out which variables
that Wine needs; FineWine does not ship or test one. Keep in mind:

- It needs a CrossOver the user has installed and licensed. Nothing of it may be copied.
- Its capabilities are `[]`: none of FineWine's features are in it.
- A prefix made this way is a plain Wine prefix, not a CrossOver bottle.

## Runner runtimes (format 3)

A runner runtime is a program that owns execution for a prefix, rather than a Wine build
that FineWine launches directly. It can be local or use a Seemless virtual machine. FineWine and the runner talk through the
runner contract v1, pinned in Seemless's `docs/spikes/finewine-runner.md` §2A; that text is
normative and this section only says how FineWine applies it.

```json
{
  "formatVersion": 3,
  "kind": "runner",
  "id": "seemless",
  "name": "Seemless VM",
  "version": "0.1.0",
  "root": "/Applications/Seemless.app",
  "runner": "Contents/Helpers/seemless-finewine-runner",
  "runnerProtocol": 1
}
```

The [Darwin FEX x64 runner](../scripts/fex-x64/README.md) runs locally without a VM or
Rosetta. Its ID is `fex-darwin-x64`, its only target is `x64`, and `hello` advertises
`fex.darwin.v1`. It requires a new prefix. FineWineCore projects the supported settings
from prefix metadata; the app does not apply the normal Wine launch environment.
`fex.display.v1` enables Retina, DPI and fixed rendering scale for the primary display.
The app then checks `fex.locale.v1`, `fex.metal-hud.v1`, `fex.rounded-windows.v1`,
`fex.fullscreen.v1`, `fex.metalfx.v1`, `fex.shader-overlay.v1` and `fex.d3d12.v1` separately.
These are `hello` features, **not** entries in `runtime.json`'s Wine `capabilities` list.

For `fex.fullscreen.v1`, the packager writes the lowercase SHA-256 of the **signed**
`bin/wsd` to the `fullscreen` field of the runner's `backend.json`. `hello` requires
both `bin/wsd` and `FineWine FEX Display.app/Contents/MacOS/wsd` to match it. A missing
or mismatched digest withholds the feature. The digest is not a mode or a launch argument.
`presentation.plan` in `backend.json` also pins the `FineWineRunnerPlan` executable.
For matching WSD and plan digests, `presentation.metalFX: true` enables spatial
scaling and `presentation.shaderIPC` must match the native DXMT digest for the
shader overlay. When the current packager seals the same renderer for the pipeline
archive, `shaderIPC: "settings"` explicitly references the SHA-256 under the fixed
`presentation.settings["graphics/dxmt-native.framework/Versions/A/dxmt-native"]`
key. It is not a path. The executable must still match on each preflight. Older
packages use an inline digest. These flags identify implementations, not a device or
per-game support guarantee. Older packages without them keep their previous UI.

The independent `fex.activation-fixes.v1` receipt binds the plan, relay and WSD
for the fullscreen focus handoff. `FINEWINE_ACTIVATION_FIXES=0` opts out in WSD
only; `FINEWINE_FORCE_ACTIVATION=0` controls the startup retry separately.

The plan's `fullScreenMode` sets `FINEWINE_FULLSCREEN` for the display server (WSD) alone.
An older plan without the field leaves it unset. `space` (the prefix default) requests an AppKit
Space and is the only mode that reserves the camera-safe band. `borderless` and
`exclusive` both use the full display height on the desktop. The former auto-hides the
menu bar and Dock; the latter hides them and raises the active full-screen window above
the menu bar. It does **not** take hardware control of the display. See
[display and windows](../scripts/fex-x64/README.md#display-and-windows).

Seemless writes its own runner manifest to `Runtimes/seemless/runtime.json` in FineWine's data folder
when its FineWine option is turned on. FineWine offers it only when:

- `formatVersion` is 3 or later (and one the app knows), `kind` is `runner`;
- `root` is absolute (or `~/…`) and is a folder; `runner` is inside it, without `..`, and is an
  executable file;
- `runnerProtocol` is 1, and none of `loader`, `server`, `libraryPath`, `environment`,
  `graphics` or `prefixSetup` is there (`capabilities`, if there, is `[]`);
- `runner hello` exits 0 within 5 seconds with that protocol. The answer is kept for the same
  executable (path, size and date); a failure is asked again after 10 seconds.

A prefix on a runner:

- has a FineWine listing (`finewine.json`, logs, icons) rather than a Wine prefix at
  its root. The runner owns guest setup and any supported registry, tool or preparation
  requests. A [moved FEX guest](../scripts/fex-x64/README.md#use-in-finewine) can live
  below the listing while retaining a separate UUID anchor on this Mac.
- stores its execution target as `runnerTarget` (from `runner targets`),
  chosen when it is made or in its settings. Several prefixes may use the same one.
- can add entries from `runner programs`. Such a program keeps its `runnerKey` and
  starts with `--app-key`. On Darwin FEX this list contains probes, not a scan of the C: drive.
  **Add Program** browses the guest drive; **Find Installed → Executable (C:)**
  accepts a Windows path such as `C:\Program Files\Example\Example.exe`. It stores a
  program without a `runnerKey` and launches it with `--path` and `--cwd`. The optional
  name and working directory default to the file stem and containing folder. Enter
  the path alone, not a command line or Mac path. No files are imported.
- starts programs with `launch … --wait tree --result <log>.result.json`, files from the Mac
  with `run-file` (`.exe` or `.msi`, subject to runner support), and Wine's tools as the runner's `tool`s (Wine
  configuration opens Seemless's VM settings, Uninstaller the guest's Installed apps page).
- passes the runner only `PATH HOME USER LOGNAME TMPDIR LANG LC_ALL SHELL`, stdin `/dev/null`,
  and the prefix as working folder. Its stdout and stderr go into the launch log.
- shows a loading window while the runner says the VM is getting ready (`seemless: vm: …`
  lines other than `ready`), and an alert with the runner's reason when it could not run the
  program (exit 125, 126 or 127; the `--result` file tells a program's own exit code apart).
- counts as running while a runner process FineWine started for it runs. Shut Down calls
  `stop`; Force Shut Down ends those processes (SIGTERM) and calls `stop --force`. The VM
  itself is never stopped.
- never falls back to the built-in Wine runtime when its runner is uninstalled: it says so.

For a graphical FEX `launch --path`, the runner uses the valid saved name of a unique
matching installed entry, falling back to the executable stem when possible. The shared
[Mac host identity code](../runtime-extras/mac-host/FineWineMacIdentity.h) applies the
running name and styles Dock icons for both WSD and `winemac.drv`. WSD gets the label
from the runner and icon pixels from the window client, not from `runtime.json` or the
picker's icon cache. The sealed display app is a template. The runner assigns
its separately signed temporary copy a stable ID scoped to the prefix and
program; launcher and child processes share the same display host.

Not done yet: Steam games in a VM (the runner's `channel.v1` and `play.v1`), and keeping a
Wine program list aside when a prefix switches between Wine and a runner.

### Bundling Darwin FEX alongside Wine

**Local development only, on Apple Silicon.** The usual [build entry point](../scripts/build-finewine.sh)
does not include a second runtime by default. Set `FEX_RUNTIME_DIR` only with the `app`
target, not `all` or `runtime`. This runs the [app packaging step](../finewine-app/scripts/build-app.sh)
with an existing ARM64 Wine build and a trusted [Darwin FEX build](../scripts/fex-x64/README.md#build).
From the repository root, adjust the two input paths and choose a **new** output directory:

```sh
RUNTIME_DIR="$PWD/build/finewine-runtime" \
FEX_RUNTIME_DIR="$PWD/build/FineWine-FEX-x64" \
FINEWINE_BUILD_OUT="$PWD/build/dual-runtime-dev" \
FINEWINE_CHANNEL=dev CODESIGN_ID=- NOTARIZE=0 \
  scripts/build-finewine.sh app
```

This writes `build/dual-runtime-dev/FineWine.app`, not the usual `finewine-app/build/FineWine.app`.
`FINEWINE_BUILD_OUT` must be absolute, outside both inputs and any `.app`, with no symlinks
or `..`. Its parent must already exist, belong to you and not be writable by group or others.
The script refuses to reuse even an empty output directory. With `FEX_RUNTIME_DIR` set,
it also refuses `BUNDLE_RUNTIME=0`, a missing ARM64 runtime, non-dev channels, any signing
identity other than ad hoc (`-`), and notarization.

Choose the app identity **at build time**. The choice applies only to dual builds:

- **Isolated (default, `FINEWINE_ISOLATED_DEVELOPMENT=1`):** the app uses
  `io.github.stoicswe.FineWine.DualDev` and omits the normal URL and document handlers.
  Its default home is `~/Library/Application Support/FineWine-DualDev`, with metadata
  and registrations in `Support/`, generated shortcuts in `Shortcuts/` and the FEX
  runner's own C: drives under that home. It skips automatic mounted-volume discovery
  and startup migration of Documents folders. This is data separation, not a sandbox.
- **Normal identity (opt in with `FINEWINE_ISOLATED_DEVELOPMENT=0`):** add this setting
  to the command above and use another new output directory. The app shares the regular
  `io.github.stoicswe.FineWine` ID, URL and document handlers and default user data,
  including prefixes and registrations. A separate output directory does not isolate
  those data. Both modes have the same local signing and packaging restrictions.

An absolute `FINEWINE_HOME` supplied when starting the app executable overrides the
default data location, not the bundle identity or handlers. For CLI checks set `HOME`
to the same home FineWine passes to FEX. Use a dedicated test home for experiments.

The script checks both inputs and their copies, including the ARM64 executables, native
signatures, `verify-images.py --graphics` and `runner.py hello`. It then signs and verifies
the app. These checks run the supplied runner's `hello`; they do not start Wine or create
a prefix. The two descriptions have fixed locations under `FineWine.app/Contents/Resources/`:

| Description | Role |
|---|---|
| `Runtime/runtime.json` | The default Wine build. It comes first and wins over installed copies with the same ID. |
| `Runners/fex-darwin-x64/runtime.json` | An optional companion, never the default or a fallback for Wine. Its executable is `runner.py` in the same directory. |

A Wine prefix with no runtime ID or a missing Wine build still falls back to bundled Wine.
Only Wine is eligible for preservation when replacing the app or for Wine upgrade offers.

**Which FEX copy wins?** FineWine lists at most one runner with ID `fex-darwin-x64`:
first a managed runner, then the first explicitly registered external runner, then the
bundled copy. Merely mounting a volume containing this ID does not register it.

- If the registered manifest still identifies the runner but its executable is missing,
  the registration wins. FineWine reports the problem instead of switching copies.
- External registrations store paths, not IDs. If a drive is offline and its manifest
  cannot be read, that path no longer claims the FEX ID. The bundled copy can be used
  until the manifest is readable again. The registration itself is unchanged.

FineWine looks for the companion only beside a usable, self-contained `Runtime` in an
app bundle. It does not scan arbitrary `Runners` subfolders or follow symlinks in this
layout. The manifest must specify format 3, `kind: runner`, `runner: runner.py` and
`runnerProtocol: 1`, with no Wine-only fields or nonempty `capabilities`. For this copy
alone, FineWine sets `root` **in memory** to the runner's actual folder, even if the old
build path still exists. Moving the app does not require editing either manifest. Managed
and external runners still need their own valid `root`.

Listing the companion does not execute it. To be usable, its `hello` must report protocol 1,
runner `fex-darwin-x64` and feature `fex.darwin.v1`. Choose the runner when creating a **new**
prefix. FineWine assigns `x64` automatically after confirming that `runner.py targets`
returns exactly that one available target. No second picker is needed.
If the runner is missing or `runnerTarget` is absent or not `x64`, FineWine reports an
error instead of using Wine. Do not reuse a Wine prefix or copy its `drive_c` into a
runner prefix.

## Limits of the format

A description can only state things. It cannot run a script of its own before or after a
program, and it cannot change how FineWine lays a prefix out. A Wine build that needs either is
not something this format covers yet.

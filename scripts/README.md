# scripts/

The build, install, test and diagnostic scripts for both halves of this repository:

- **FineWine Patcher**, which patches a copy of CrossOver for Arknights: Endfield (capture → build → swap → test).
- **FineWine**, the standalone menu bar app with its own Wine runtime (Wine, FEX, DXMT, MoltenVK, KosmicKrisp, vkd3d-proton and the rest).

Every source the FineWine build downloads is pinned in [`../finewine-sources.lock`](../finewine-sources.lock); the scripts read it through `lib/sources-lock.sh`. How to use the scripts as a player: [../docs/installation.md](../docs/installation.md).

## Contents

- [Build everything](#build-everything)
- [FineWine Patcher (CrossOver)](#finewine-patcher-crossover)
- [FineWine runtime and app](#finewine-runtime-and-app)
- [Tests and benchmarks](#tests-and-benchmarks)
- [Diagnostics and playing](#diagnostics-and-playing)
- [Helpers in `lib/`](#helpers-in-lib)
- [The patcher debugging loop](#the-patcher-debugging-loop)

## Build everything

| Script | Purpose | Status |
|---|---|---|
| `build-all.sh` | Builds everything in order: `build-local.sh [all\|x64\|arm]` (both payloads and `FineWine Patcher.app`), then `finewine-app/scripts/build-app.sh` (`FineWine.app`). `SKIP_PATCHER=1` or `SKIP_FINEWINE=1` builds one half; `ARM_MODE` is passed on to `build-local.sh`. | Working |
| `build-local.sh` | One-stop local build of `FineWine Patcher.app`: `build-local.sh [all\|x64\|arm]` builds the x64 Wine modules and MoltenVK, the arm64 MoltenVK and the ARM payload (or just one side), assembles the app and verifies it. Stages whose output is up to date are skipped; `ARM_MODE=stock` copies CrossOver ARM's own modules instead. | Working |
| `build-finewine.sh` | One-stop build of FineWine only (see [below](#finewine-runtime-and-app)). | Working |

## FineWine Patcher (CrossOver)

| Script | Stage | Purpose | Status |
|---|---|---|---|
| `fetch-dwproton-patches.sh` | patches | Pulls the Endfield-relevant dw-proton patch set into `../patches/x64/stage2-dwproton/`. | Working |
| `build-wine.sh` | build | Builds a **64-bit-only** CrossOver 26.3 Wine from source (standard toolchain, no `win32on64`/`cx-llvm`). `deps\|fetch\|apply\|configure\|build\|all`. Its `build` step ends with `lib/check-macos-compat.sh` against macOS 15.0. | Working |
| `build-wine-arm.sh` | build | Builds the ARM (aarch64, no Rosetta) payload for the patcher into `build/wine-arm-payload/`: `ntoskrnl.exe`, `rundll32.exe`, `wdfldr.sys`, the ARM64X `nsi.dll`, `fwalpha.dylib` and the arm64 MoltenVK. Kept separate from the x64 pipeline. Source: `ARM_SRC_DIR`, `ARM_SRC_TARBALL`, `CX_ARM_VER` or `ARM_WINE_TAG` (default `wine-11.21`). `deps\|fetch\|apply\|configure\|build\|payload\|check\|all`. Experimental. | Working |
| `build-moltenvk.sh` | build | Builds a patched x86_64 **MoltenVK** (`libMoltenVK.dylib`) from source into `build/moltenvk-out`. `fetch\|apply\|deps\|build\|all`. `MVK_ARCH=aarch64` builds the arm64 one for the ARM payload; `MVK_FLAVOR=finewine` builds the FineWine runtime's (arm64, plus `patches/moltenvk` for ray tracing) into `build/moltenvk-out-finewine` from source directories of its own. | Working |
| `package.sh` | package | Bundles `build/wine-out` + `build/moltenvk-out` into `dist/endfield-wine-modules` (+ tarball/checksums) for `apply-modules.sh` and the Patcher app. | Working |
| `apply-modules.sh` | install | Installs the packaged Wine modules **and** MoltenVK into a copy of CrossOver (`CrossOver_Endfield_Patch.app`). `GPTK=` adds D3DMetal from Apple's Game Porting Toolkit; `FORCE=1` applies modules built for another CrossOver version. | Working |
| `swap-into-crossover.sh` | install | Builds `/Applications/CrossOver_Endfield_Patch.app` from `CrossOver.app` and `build/wine-build64`: swaps in the patched modules (+ optional GPTK4 D3DMetal from `GPTK_DIR`; MoltenVK is downloaded unless `SKIP_MVK=1`), re-seals and verifies. `--help` lists every option; `--mod-chain` points an EFMI mod setup at the patched app's D3D11 backend. | Working |
| `create-bottle.sh` | setup | Creates the `Arknights Endfield` bottle (Windows 11 64-bit, D3DMetal + DLSS + MSync), or re-applies those settings with `UPDATE=1`. | Working |
| `notproton-register.sh` | steam | Registers the FineWine-patched CrossOver as a NotProton runner for Steam Play on macOS. See [../docs/notproton.md](../docs/notproton.md). | Working |

## FineWine runtime and app

FineWine's runtime and app need macOS 26 or later (`MACOS_MIN="26.0"` in `build-finewine-runtime.sh` and `build-finewine-deps.sh`; `.macOS(.v26)` in `finewine-app/Package.swift`).

| Script | Purpose | Status |
|---|---|---|
| `build-finewine.sh` | One-stop build of FineWine only, in this order: the FineWine MoltenVK, llvm-mingw, the Wine runtime from a fresh source tree (with the Steam bridge), FEX, DXMT, DXVK's Direct3D 9, mtld3d, GLDirect, KosmicKrisp with vkd3d-proton, the runtime checks, the runtime archive, then `FineWine.app`. `build-finewine.sh [all\|runtime\|app]`; `SKIP_TESTS=1`, `SKIP_ARCHIVE=1`. KosmicKrisp and vkd3d-proton are built when the Mac can build them (macOS 26 or later, Homebrew's LLVM at the locked major version) and left out with a note otherwise; `KOSMICKRISP=1` makes that an error (CI's release, beta and nightly builds use it), `KOSMICKRISP=try` also turns a failed build into a note, `KOSMICKRISP=0` never builds them. Does not touch the patcher. | Working |
| `build-finewine-deps.sh` | Builds the libraries FineWine's runtime bundles for macOS 26, arm64, into `build/finewine-deps`: GnuTLS with Nettle and GMP, FreeType, SDL2 (controllers only), GLib and GStreamer (playback through macOS's own decoders), and FFmpeg 6.1 with GStreamer's libav plugin and ASF demuxer for what macOS cannot decode (Windows Media, VP8/VP9, Opus, MPEG-4 Part 2, Indeo and Cinepak). Sources: CrossOver's source archive, GNU's Nettle 3.10 release (CrossOver's copy lacks Nettle's `Makefile.in`), libsdl.org and ffmpeg.org, all pinned in `finewine-sources.lock`. Homebrew's copies are built for the Mac they're installed on and won't load on older macOS. Each part has a marker, so only what is missing is built. Licences of every library, with `SOURCES.txt` naming each source archive and checksum, go to `share/licenses` (the runtime carries them in `share/finewine/licenses`). Run by `build-finewine.sh` before the runtime. About 25 minutes. | Working |
| `build-finewine-runtime.sh` | Builds FineWine's own Wine runtime from upstream Wine (`WINE_TAG` in `finewine-sources.lock`, now `wine-12.0-rc1`) plus `patches/ARM` and `patches/runtime` into `build/finewine-runtime` (about 40 minutes from scratch). `deps\|fetch\|apply\|configure\|build\|package\|archive\|all`. `package` adds FEX and DXMT when their builds exist, KosmicKrisp and vkd3d-proton when theirs do (`KOSMICKRISP=0` leaves those two out), the Steam bridge (`STEAM_BRIDGE=0` leaves it out), the helpers in `lib/` and the dialog answerer, Paradox dowser stand-in and Wine Mono below. It strips the runtime (856 MB against 1.7 GB), keeping the debug symbols in `build/finewine-runtime-symbols` for local debugging only. `archive` makes the release `.tar.xz` (about 93 MB) from the stripped runtime alone and refuses if any file still carries debug information. `package` ends with `lib/check-runtime-compat.sh` (macOS 26). Both `package` and `archive` fail when a Mac-side file still names a library or search path in Homebrew or the build folder. Add the result in FineWine under Settings > Add Runtime. | Working (see [`docs/project-information/20-finewine-runtime-spike.md`](../docs/project-information/20-finewine-runtime-spike.md) and [`54-wine-12-rebase.md`](../docs/project-information/54-wine-12-rebase.md)) |
| `build-fex.sh` | Builds FEX, the x64 emulator, for Windows ARM64EC (x64 programs) and WOW64 (32-bit programs) and installs them in the runtime as `xtajit64.dll` and `xtajit.dll`. `toolchain\|fetch\|apply\|build\|install\|all`. `toolchain` downloads the llvm-mingw compiler into `build/llvm-mingw` (checksum-pinned); the other Windows-side scripts use it. | Working |
| `build-dxmt.sh` | Builds DXMT (Direct3D 10 and 11 on Metal) as ARM64X, with its DLSS-to-MetalFX (`nvngx.dll`) and NVAPI modules, and installs it in the runtime. `llvm\|fetch\|apply\|build\|install\|all`. Applies `patches/dxmt`. Registers `graphics.dxmt.shaderCacheLimits` when the installed bridge supports byte-only retention. Builds LLVM 15 from source once; needs an Xcode with the Metal toolchain. `install` signs `nvngx.dll` with a throwaway key (Homebrew osslsigncode) for Streamline; runtime patch 0099 lets the signature count only in a prefix that opts in. | Working |
| `build-dxvk.sh` | Builds DXVK's `d3d9.dll` (DXVK 1.10.3 from CrossOver's source archive, plus `patches/dxvk`) for 32-bit and 64-bit programs into `<runtime>/lib/dxvk`, and adds the `dxvk-d3d9` entry to `runtime.json`. Used by the prefix setting "Direct3D 9 and older on Vulkan". `fetch\|apply\|build\|install\|clean\|all`. Needs meson, ninja, glslangValidator and the llvm-mingw from `build-fex.sh toolchain`. | Working |
| `build-mtld3d.sh` | Installs **mtld3d** (Direct3D 9 straight to Metal) in the runtime: the release's DLLs, pinned in `finewine-sources.lock`, and `mtld3d.so` built from the release's commit with `patches/mtld3d` so 32-bit programs work too. `fetch\|build\|install\|clean\|all`. `build` needs Rust (Homebrew's, at least `MTLD3D_RUSTC_MIN`) and network access to github.com and crates.io; without a matching built `mtld3d.so`, `install` ships the release's, for 64-bit programs only. Run it after `build-finewine-runtime.sh`; `build-finewine.sh` calls it. | Working |
| `build-gldirect.sh` | Builds GLDirect 5 (OpenGL 1.x on Direct3D 9, 32-bit only) from the pinned commit plus `patches/gldirect` into `<runtime>/lib/gldirect`, and adds the `gldirect` entry to `runtime.json`. The app copies it beside a 32-bit OpenGL program when that program's GLDirect choice is on. `fetch\|source\|apply\|build\|install\|clean\|all`. | Working |
| `build-kosmickrisp.sh` | Builds **KosmicKrisp**, Mesa's Vulkan driver on Metal, as the runtime's second Vulkan driver (MoltenVK stays the default): Mesa at the commit pinned in `finewine-sources.lock` with `patches/kosmickrisp`, arm64, for macOS 26.0 and later, linked only to system libraries. `deps\|fetch\|apply\|configure\|build\|install\|runtime\|loadtest <dylib>\|host\|clean\|all`. Needs macOS 26 or later and Homebrew's llvm (the locked major version), zstd, meson, ninja, cmake and pkgconf; builds SPIRV-Tools and the SPIRV-LLVM-Translator from pinned sources itself. A full run takes about 3.5 minutes. `install` stages `build/kosmickrisp-script-out/lib/kosmickrisp`, checks it (libraries, minimum macOS, loads from another folder and creates a device; `KK_LOADTEST=light`, which `auto` picks when no GPU has Metal 4, stops after creating an instance) and, with `RUNTIME_DIR` set, copies it to `<runtime>/lib/kosmickrisp` and adds the `vulkan-kosmickrisp` entry to `runtime.json`; `runtime` does only that copy, from what was staged; `host` says whether this Mac can build it. A prefix uses it with `FINEWINE_VULKAN_DRIVER=kosmickrisp` (runtime patch 0095). | Working |
| `build-vkd3d-proton.sh` | Builds **vkd3d-proton** (Direct3D 12 on Vulkan, with Shader Model 6.5 and resource binding tier 3) as the runtime's second Direct3D 12, for prefixes on KosmicKrisp; it does not work on MoltenVK. The commit pinned in `finewine-sources.lock` with `patches/vkd3d-proton`, as ARM64X (one `d3d12.dll` and one `d3d12core.dll` for ARM64 and x64 programs; 32-bit programs keep Wine's vkd3d). `fetch\|apply\|build\|install\|clean\|all`. Needs meson, ninja, glslang, the llvm-mingw from `build-fex.sh toolchain`, and for `install` a Wine build tree and a packaged runtime (`RUNTIME_DIR`, default `build/finewine-runtime`). `install` puts the DLLs, marked as Wine builtins, in `<runtime>/lib/vkd3d-proton/aarch64-windows` and adds the `vkd3d-proton-d3d12` entry to `runtime.json`; a prefix uses them when that folder comes first on `WINEDLLPATH`. | Working |
| `build-steam-bridge.sh` | Builds the bridge between a Windows game and the Mac's Steam client: Valve's `lsteamclient` (from Proton, at the commit in `finewine-sources.lock`) and the `steam.exe` helper, into `<runtime>/lib/steam-bridge`. `fetch\|place\|build\|install\|all`. Built inside the runtime's Wine tree, so `build-finewine-runtime.sh` runs it for you. Sources and licences: [`../runtime-extras/steam-bridge/README.md`](../runtime-extras/steam-bridge/README.md). | Working |
| `build-dialog-answerer.sh` | `build-dialog-answerer.sh <runtime folder>`: builds `runtime-extras/dialog-answerer` for aarch64, x86_64 and i386 into `<runtime>/lib/finewine/dialog-answerer`. The app starts it beside games that GameFixes lists to answer their start-up questions. Needs llvm-mingw; left out without it. Run by `build-finewine-runtime.sh package`. | Working |
| `build-hang-snapshot.sh` | `build-hang-snapshot.sh <runtime folder>`: builds `runtime-extras/hang-snapshot` (x86_64) into `<runtime>/lib/finewine/hang-snapshot`. Needs llvm-mingw; left out without it. Run by `build-finewine-runtime.sh package`. | Working |
| `capture-hang.sh` | While a program is frozen: runs the hang snapshot in the prefix with a running Wine server (its runtime and sync mode) and saves a report on the Desktop naming the x64 code each thread is in. `--prefix`, `--process`, `--samples`, `--interval`, `--out`. See [58](../docs/project-information/58-hang-snapshot.md). | Working |
| `build-paradox-dowser.sh` | `build-paradox-dowser.sh <runtime folder>`: builds FineWine's ARM64 stand-in for a Paradox launcher's `dowser.exe` (`runtime-extras/paradox-dowser`), which cannot load on macOS ARM64. Needs llvm-mingw; left out without it. Run by `build-finewine-runtime.sh package`. | Working |
| `build-wine-mono.sh` | `build-wine-mono.sh <runtime folder>`: puts Wine Mono (Wine's .NET Framework; version and checksum in `finewine-sources.lock`) into `<runtime>/share/wine/mono`, so prefixes need no download. Run by `build-finewine-runtime.sh package`. | Working |
| `build-finewine-cabextract.sh` | Builds cabextract for Winetricks from the pinned source archive. Included in the runtime, or in the app when built without a runtime that provides it. | Working |

### Optional KMDF build and client check

`build-finewine-kmdf.sh` uses local Git checkouts of [Microsoft WDF](https://github.com/microsoft/Windows-Driver-Frameworks) and the MIT [TUR WDF support files](https://github.com/giorgiogiudice/TUR/tree/74a365c6410337aff7da4310439b94624e09af27/third-party/wdf) at the commits in `finewine-sources.lock`. It does not download, register or package a driver. Put Clang, `lld-link`, `llvm-dlltool`, `llvm-nm` and `llvm-readobj` on `PATH`. Both builds use a MinGW-w64 14 x86_64 sysroot for DDK headers and import names; the ARM64 build generates its own native import libraries.

```sh
export KMDF_MINGW_DIR=/path/to/x86_64-w64-mingw32
for arch in arm64 amd64; do
    out="$PWD/build/kmdf-$arch"
    KMDF_ARCH=$arch KMDF_JOBS=8 bash scripts/build-finewine-kmdf.sh "$WDF_SRC" "$TUR_SRC" "$out"
    bash tests/runtime/kmdf-checks.sh "$RT" "$SRC" "$OBJ" \
        "$WDF_SRC/src/publicinc/wdf/kmdf/1.15" "$out/Wdf01000.sys"
done
```

`KMDF_ARCH` defaults to `amd64`. The current client check requires standalone `0230` or later, matching Wine source and build trees, and the public KMDF 1.15 headers including `wdfcontrol.h` and `wdftimer.h`. AMD64 needs FEX and an x64 MinGW compiler. The host architecture must match the **driver**, not necessarily the application.

The check creates a disposable prefix and selects the client architecture from the framework PE header. Without a mapping, binding must fail before either the memory or timer marker appears. With the mapping, the client verifies a memory copy, creates a non-PnP control device and uses it as the parent of an ordinary timer. It replaces a pending deadline, checks one callback and its parent, stops the timer and deletes both objects. Each load needs fresh memory, timer and unbind markers. [Scope and results](../docs/project-information/65-driver-host-and-wdf.md#ordinary-executive-timers).

The observer opens the actual driver host process before STOP and requires a zero exit code. For each of two cycles it checks the client and provider with both service status APIs and checks that both modules disappear. Set `WINEDEBUG=-all,+timestamp,+pid,trace+wdfldr,trace+driverinit` before running `kmdf-checks.sh` to see the separate client and provider unload paths.

To [inventory the framework imports](../docs/project-information/65-driver-host-and-wdf.md#request-metadata-and-wmi-provider-ids) without starting Wine, run `python3 -I tests/runtime/kmdf-imports.py "$RT" "$SRC" "$PROVIDER"` with matching patched sources and an `llvm-readobj` that prints both ARM64X views. You may supply several self-built provider images. The report distinguishes absent names and `.spec` stubs; it does not certify the C implementations.

For the [first-install check](../docs/project-information/65-driver-host-and-wdf.md#first-install-controls-with-a-native-framework), append `--inf-install` instead. It needs an unprovisioned standalone runtime with `share/wine/wine.inf` and a temporary directory outside it. It clones the runtime into the temporary directory and lets `wineboot` copy the trusted self-built native PE, register a demand-start service and map KMDF major version 1. This replaces the manual provider setup and unmapped negative control for this mode only. The observer checks the installed file, configuration and never-started status before two cold client cycles. The copy and prefix are discarded. This does not add KMDF to the packaged runtime or test an upgrade of an existing prefix.

For [asynchronous request timeouts](../docs/project-information/65-driver-host-and-wdf.md#asynchronous-request-timeouts), append `--request-timeout` instead. Use `0235` or later and the 1.15 `wdfrequest.h` and `wdfiotarget.h` headers. Both cold cycles queue two requests on the client's stopped I/O target. One must time out and the other must complete by explicit cancellation, with neither reaching the device. Add `trace+ntoskrnl,warn+debugstr` to the debug channels above to see both timer arms and the completion counts.

With `0237` or later, use `--request-send` instead of `--request-timeout` to [exercise a running target](../docs/project-information/65-driver-host-and-wdf.md#running-target-and-irp-completion) first. The same device must receive one distinct IOCTL, complete it successfully and then receive neither queued request. Both modes use the same 1.15 headers and require two cold cycles.

To add a third, longer cycle to the manual-mapping check, append **one** of these options after the framework path:

- `--soak`: the driver handles buffered control requests in its WDM preprocessing callback. This tests the KMDF timer, not framework queue dispatch.
- `--queue-soak`: requires runtime `0232` or later plus `wdfrequest.h` and `wdfio.h` from the same 1.15 headers. KMDF dispatches the requests through a sequential default queue. The observer checks three rejected requests, then verifies the data and sequence number of each successful reply. See [control-device initialization](../docs/project-information/65-driver-host-and-wdf.md#control-device-initialization-and-io-queues).
- `--mixed-queue-soak`: AMD64 observers with ARM64 drivers. Pass an **ARM64** framework.
- `--amd64-queue-soak`: AMD64 observers, driver host, test driver and provider. Pass an **AMD64** framework.

Both explicit AMD64-observer modes require FEX and an x64 MinGW compiler
(`X64_CC` overrides the default). They check the PE images, use a disposable
C:-only prefix and wait for wineserver to exit before each of three cycles.
Before communicating with the device, the observer checks its own machine
and the active driver host's machine using `GetProcessInformation`.
The driver must find the framework through its persistent mapping. This is a
[self-built test](../docs/project-information/65-driver-host-and-wdf.md#cold-starts-with-an-amd64-application),
not a switch for the driver selected by an application.

All four modes build a separate client with a 250 ms periodic timer. The observer keeps the same host process and device handles while it checks both running services and reads the callback count for over a minute. The count must advance between samples, then stay fixed for one second after a synchronous stop. The observer closes the device before sending SCM STOP and checks the original process for exit. Only this cycle retries `ERROR_BUSY` after close, for up to one second and only while both services are still running without errors and the original host is alive. It logs each retry and requires STOP to succeed. Only this observer gets a 100-second timeout; other commands retain their 45-second limit.

### New KMDF developer prefix

Use [prepare-finewine-kmdf.py](prepare-finewine-kmdf.py) to keep a developer prefix after setup. It takes an unprovisioned standalone runtime, a **trusted local build** from the previous section, and a **nonexistent** output directory outside the runtime and any Wine prefix. The parent must already exist. Use Python 3.9 or later and `llvm-readobj` on `PATH`. Choose the driver architecture, not the user application's. Record the SHA-256 when building the provider; a checksum alone does not establish trust or the framework version.

```sh
# Immediately after the trusted ARM64 build:
provider="$PWD/build/kmdf-arm64/Wdf01000.sys"
digest=$(shasum -a 256 < "$provider")
workspace="$PWD/build/Orchard-KMDF-arm64"
python3 -I scripts/prepare-finewine-kmdf.py "$RT" "$provider" "$workspace" \
    --arch arm64 --sha256 "${digest%% *}"
```

The tool creates `pfx`, `home` and `tmp` under the output directory. It initializes C: without the default Z: mapping, copies one native framework to `system32/drivers`, creates a demand-start kernel service and maps KMDF major version 1. It neither starts the provider nor changes `wine.inf`. A new server must read back the configured, never-started service and the mapping before the tool writes `kmdf.json`. The version 1 record includes the runtime ID, driver architecture, provider digest and a SHA-256 inventory of the runtime manifest, loader, server, INF, driver-host modules and (for an AMD64 driver) FEX. A second read must match the first. A failed setup can leave an incomplete directory; use a new name rather than retrying in place. Keep using the matching loader and server, workspace `pfx` for `WINEPREFIX`, `home` for both `HOME` and `CFFIXED_USER_HOME`, and `tmp` for `TMPDIR`. These paths are not a security sandbox.

To [test provisioning and a forced update](../docs/project-information/65-driver-host-and-wdf.md#fresh-prefix-provisioning-and-update) without keeping the prefix, use `--fresh-install` with the same inputs as `--request-send` (`0237` or later). This separate mode uses the developer tool and never edits the runtime. It checks the service, request delivery, timeout, cancellation and unload before and after `wineboot --update`. Keep the manual mode for the missing-mapping control and `--inf-install` for the historical INF experiment.

For [file-target removal](../docs/project-information/65-driver-host-and-wdf.md#file-target-notifications), use `--named-target` instead of `--fresh-install` with standalone `0246` or later. Rebuild the developer provider with the current script first. It corrects the `IoFileObjectType` import in a temporary copy of the MinGW-w64 DDK for both architectures, without editing the installed headers. Use the same driver architecture for the framework and the test client.

```sh
bash tests/runtime/kmdf-checks.sh "$RT" "$SRC" "$OBJ" \
    "$WDF_SRC/src/publicinc/wdf/kmdf/1.15" "$out/Wdf01000.sys" --named-target
```

The client opens a root device by interface name. The test removes the registered node and requires one KMDF callback, a closed target and matching driver-side cleanup before it stops the client. It repeats after the prefix update. A successful open or a zero host exit code alone does not pass this test.

### Launch a prepared KMDF workspace from FineWine

Use the app executable built from this checkout. The menu bar's normal prefix
creation, updates and runtime fallback are **not** used. Do not import the
workspace as a CrossOver bottle. The caller must already trust the workspace,
the runtime, the locally built provider and the program it is about to run.
The receipt detects mismatched builds, not tampering by someone who can also
rewrite it. Older receipts without `runtimeFiles` require a fresh workspace.

```sh
swift build --package-path finewine-app --product FineWine
app="$(swift build --package-path finewine-app --show-bin-path)/FineWine"
"$app" --kmdf-run "$RT" "$workspace" 'C:\windows\system32\sc.exe' query Wdf01000
# To trace, start with an idle workspace. Pass a C: executable, not a shell line.
"$app" --kmdf-run --trace "$RT" "$workspace" 'C:\Example Folder\Launcher.exe' 2>driver.log
```

A newly provisioned provider is normally **stopped** until a driver requests
it. The app checks the installed images, service and major-version mapping
before executing the command. It uses the workspace home, C: and temporary
folder. It runs the specified executable directly; a launcher can exit before
its children. `--trace` enables `driverinit`, `wdfldr` and the server process
status trace. Use a private log file; raw traces can include service names.

With standalone `0251` or later, use `--trace --expect-service-code` **before
the runtime path** to compare a previously observed service notification.
Use only a **public, non-sensitive code**: it is visible in FineWine's `argv`
and may remain in shell history. The example uses the test probe's made-up
code, three hyphen-separated groups of 1–10 ASCII digits each:

```sh
"$app" --kmdf-run --trace --expect-service-code 12-345678-910 \
    "$RT" "$workspace" 'C:\Example Folder\Launcher.exe' 2>notification.log
```

This sets `FINEWINE_SERVICE_CODE` for Wine and adds `trace+servicenotify`.
`--trace` alone does neither. Arguments after the executable go to the
program. The [notification check](#service-notification-checks) reports a
comparison, not the message, caption or code. A `match` does not answer a
dialog, simulate success or explain why a process exited.

To include [driver I/O traces](#driver-io-traces) from a prepared workspace,
use `--trace --trace-driver-io` before the runtime. This adds `trace+driverio`
and sets `FINEWINE_DEVICE_OPEN=1` for the new server. Plain `--trace` does
neither. The two extra options can appear in either order after `--trace`;
each may be used only once. Start with an idle workspace: an existing
server cannot inherit new settings from a later client.

```sh
"$app" --kmdf-run --trace --trace-driver-io \
    "$RT" "$workspace" 'C:\Example Folder\Launcher.exe' 2>device-open.log
```

For repeated tests, use the **same runtime path and signed loaders**. The
command sets `FINEWINE_DOCK_NAMES=0`, turns off the presence helper and does
not select a different Game Mode loader. It does not generate one app per
program or test version. This reduces changes to the identity seen by macOS;
it does not grant network permission or prevent an initial system prompt.
Changing an ad-hoc signature or rebuilding a loader can prompt again. See
[Apple TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy).

The driver, multihost and KMDF probes and workspace setup also use the
selected runtime without creating a Dock app per test program. The suites
check their disposable prefix for an unexpected `.finewine-apps` entry.
This does not change the normal app's Dock or Game Mode defaults. See the
[before/after test](../docs/project-information/65-driver-host-and-wdf.md#0259-controls-and-test-identity).

Set `FINEWINE_TEST_KMDF_APP="$app"` in front of the `--fresh-install` or
`--named-target` command above to test service creation, client startup and
observation through the app. The setup tool and the explicit `wineboot`
update still use the runtime directly. The test creates its own workspace;
it does not use the one in the launch examples.

These CLI checks use self-built clients. The [separate launcher UI experiment](../docs/project-information/65-driver-host-and-wdf.md#0273-launcher-result)
used its own harness, not `--kmdf-run` or the menu bar app. Neither login
nor gameplay was observed in that experiment.

### Service configuration and multihost checks

```sh
bash tests/runtime/multihost-checks.sh "$RT" "$SRC" "$OBJ"
```

The standalone `0270` suite creates a new C:-only prefix and loads only
its own driver fixtures. It checks the last-host shutdown of a shared
provider, dependency updates and starts through old handles after deletion.
It does not change settings in the calling prefix.

### Service notification checks

`test-finewine-runtime.sh` runs [service-notification-checks.sh](../tests/runtime/service-notification-checks.sh)
in a disposable prefix with only C: mapped. To run it separately, use the
standalone runtime and its matching patched source and build directories:

```sh
bash tests/runtime/service-notification-checks.sh "$RT" "$SRC" "$OBJ"
```

The [probe](../tests/runtime/service-notification.c) uses synthetic English
and Chinese messages on ARM64 and, with an x64 MinGW compiler, x64. One
complete code gives `match` or `different`; no code gives `none` and more
than one gives `ambiguous`. The channel stays silent if the expectation is
missing or invalid, or tracing is off. Invalid lengths and unreadable ranges
get diagnostic labels without reading the invalid text buffer. Every call
must still return `STATUS_NOT_IMPLEMENTED` and leave the response unchanged.

### Driver I/O traces

Standalone `0253` adds `trace+driverio` to follow requests in the driver
host. [driver-checks.sh](../tests/runtime/driver-checks.sh) sets its own
`WINEDEBUG` and leaves tracing off by default. Pass `--trace-driver-io`
after the three paths, alone or with `--trace-wdf` for framework binding
and driver startup. Unlike the app, the test runner needs no `--trace` prefix:

```sh
bash tests/runtime/driver-checks.sh "$RT" "$SRC" "$OBJ" --trace-driver-io 2>driver-io.log
bash tests/runtime/driver-checks.sh "$RT" "$SRC" "$OBJ" --trace-wdf --trace-driver-io 2>drivers.log
python3 -B tests/runtime/driver-io-check.py <drivers.log
```

For a direct [KMDF client check](#optional-kmdf-build-and-client-check),
set `WINEDEBUG=-all,+timestamp,+pid,trace+driverio` before `kmdf-checks.sh`
starts the service manager. The driver host inherits its channels, not those
of a later `sc.exe`. Leave `FINEWINE_TEST_KMDF_APP` unset: `--kmdf-run --trace`
selects its own channels and does not enable `trace+driverio` by default.

Starting with `0255`, the runner's `--trace-driver-io` also starts wineserver
with `FINEWINE_DEVICE_OPEN=1`. The `device-open` record shows the caller PID,
last stage, host PID and initial server status. An unresolved `lookup` has
host zero; it cannot identify a target or even prove the object was a device.
`open` includes exclusive-open failures, `handle` includes access checks, and
`handoff` with `0x103` means pending, not a successful open. These are not
local kernel opens or ordinary Unix file opens. Neither trace prints file
names or payloads. Other enabled channels may print identifying details.
The verifier above expects a **complete successful self-built suite**, not
an application log. Use `--legacy` for older samples from `0254`–`0260`.

`0259` reports the parent of a missing leaf as `lookup-dos`, `lookup-device`
or `lookup-pipe` when it can identify one of those namespaces. From `0261`,
`lookup-drive` separates a missing ASCII drive letter followed by a colon
from other DOS names. The letter is not logged. All lookup failures have host
zero. They identify neither the missing name nor an intended service. Other failures remain `lookup`. The self-built
[security client](../tests/runtime/driver-security.c) checks all four
negative opens and verifies that aliases leave access checks intact.

Look for `Begin create` to see whether an open reached the host. `Return`
is the dispatch status, not necessarily the final `Complete` status. The
channel reports operation classes and statuses without object names,
addresses, IOCTL numbers, sizes or buffer data. `0254` adds device and link
status, including the **open** for link deletion, not confirmation of removal.
The driver checks cover [audit parameter construction](../tests/runtime/driver-audit.c)
(`0252`) and [duplicate links and the original target](../tests/runtime/driver-pointer.c)
(`0254`) without requiring tracing. `0258` and `0259` require protocol
1004, `0260`–`0264` require 1005, `0265` requires 1006, and `0266`–`0273` use **1007**.
Regenerate with `perl tools/make_requests`
in the patched source tree before building. Use the matching server, Unix
`ntdll.so` and driver hosts, not a mix of earlier binaries. The new CREATE
checks also exercise `kernelbase.dll` on all available client architectures.

The suite sets `FINEWINE_TEST_PRIVATE_PREFIX` to its own disposable prefix
only for the [DOS query probe](../tests/runtime/dos-device-queries.c). The
probe creates two non-permanent links and closes them after use. The
[open lifetime probe](../tests/runtime/driver-open-lifetime.c) controls only
its own test thread and child. The [handle-count test](../tests/runtime/process-handle-count.c)
queries only its own process. It checks both API layers, limited query rights,
denied access, duplicate handles and a hole below the last occupied slot.
The volume probe uses the same API to detect leaks on three open paths.
[The SystemRoot test](../tests/runtime/driver-system-root.c) compares the
native and WOW64 views and checks paths and attributes. The [file lock
test](../tests/runtime/file-lock-completion.c) expects completion packets
only on the applicable successful overlapped operations. These tests need
neither a game nor a user prefix. For `0267` and `0269`, also update the
native `wow64.dll` in the runtime and test prefix. For `0270`–`0273`, update
native `services.exe`, Unix `ntdll.so` and both `ntoskrnl.exe` images as
well. The [buffered request test](../tests/runtime/driver-buffered-ioctl.c)
checks ten cases per driver architecture, including a completion routine
that temporarily retains the request. The driver suite also requires a
WoW64-installed driver in `DriverStore` to select the native image while
`DriverStoreX` selects its redirected counterpart when both are present.

### Process exit status check

With standalone `0240` or later, set `FINEWINE_PROCESS_STATUS=1` **before the dedicated wineserver starts**. The server writes a timestamp, Windows PID and parent PID, stage and 32-bit status to stderr. `self-request` and `external-request` describe the target relative to the caller. Requests can repeat. Only `exit` records the final status; none of these fields identifies the cause. Match a process by lifetime as well as PID because Wine reuses IDs.

Build [the child-process probe](../tests/runtime/process-status.c) with `x86_64-w64-mingw32-gcc -O2 -Wall -Wextra -Werror -municode -o OrchardExit.exe tests/runtime/process-status.c`. Run it in a disposable prefix with the matching Wine loader and server, capturing probe stdout and server stderr separately. Wait for the server to exit before checking the files. Use a new server for each run:

```sh
python3 -I tests/runtime/process-status.py traced.stdout traced.stderr
# Repeat with the variable unset, or set to 0.
python3 -I tests/runtime/process-status.py --quiet quiet.stdout quiet.stderr
```

The probe waits for each original process handle before calling `GetExitCodeProcess`, including the child that exits with `259` (`STILL_ACTIVE`). A shell exit code cannot preserve all 32 bits. The checker is specific to these five children, not a general log parser.

### Swift driver trace integration

Use an unstripped standalone runtime (`RT`) with `0231` or later for the SCM assertions, its matching source (`SRC`) and object (`OBJ`) trees, and the pinned WDF checkout (`WDF_SRC`). Use absolute paths. The following builds only the private ARM64 test pair from this repository, not `Wdf01000`. Run from the repository root with the Wine build tools on `PATH`:

```bash
(
    set -euo pipefail
    out=$(mktemp -d "$PWD/build/orchard-ddi.XXXXXXXX")
    mkdir "$out/home" "$out/tmp"
    build_driver() {
        local image=$1; shift
        "$RT/bin/winegcc" -b aarch64-windows -O2 \
            -I"$SRC/include" -I"$SRC/include/msvcrt" -I"$OBJ/include" \
            -L"$RT/lib/wine/aarch64-windows" -nodefaultlibs -nostartfiles \
            -Wl,--subsystem,native -shared -o "$out/$image.dll" "$@" \
            -lwdfldr -lntoskrnl -lwinecrt0
        mv "$out/$image.dll" "$out/$image.sys"
    }
    build_driver OrchardDdiClient -DNTDDI_VERSION=0x0a000005 -DKMDF_VERSION_MINOR=25 \
        -DKMDF_MINIMUM_VERSION_REQUIRED=25 -isystem "$WDF_SRC/src/publicinc/wdf/kmdf/1.25" \
        tests/runtime/driver-wdf-ddi.c
    build_driver OrchardDdiProvider tests/runtime/driver-wdf-ddi-provider.c
    HOME="$out/home" CFFIXED_USER_HOME="$out/home" TMPDIR="$out/tmp/" \
        FINEWINE_TEST_RUNTIME="$RT" FINEWINE_TEST_DRIVER_DIR="$out" FINEWINE_TEST_HOME="$out/kept" \
        swift test --package-path finewine-app --scratch-path "$out/swift" --disable-automatic-resolution \
        --filter RuntimeIntegrationTests.testDriverLookupFailureAndRecoveryReachTheCollectedLog
)
```

Only point `FINEWINE_TEST_DRIVER_DIR` at trusted, self-built images. The test creates a disposable prefix, checks cold launches without and with the private mapping, then checks the earlier-log warning with a warm host. It compares the ordered driver records and warning against the collected copies, checks the SCM status of the failed and recovered client and its directly loaded provider, and verifies the sources of both missing-mapping warnings. `FINEWINE_TEST_HOME` keeps each test in a new `finewine-test-<UUID>` subdirectory; omit it to let the test discard the prefix. The retained `Support/Driver collection` folder can be passed to `triage-bundle.py`.

## Tests and benchmarks

| Script | Purpose | Status |
|---|---|---|
| `test-finewine-runtime.sh` | Smoke-tests a built runtime in throwaway prefixes. `tests/runtime/driver-checks.sh` uses a prefix of its own for self-built drivers: registration, driver object extensions, executive timers, [WDM timers and queued DPCs](../docs/project-information/65-driver-host-and-wdf.md#wdm-timers-and-coalescing-windows), [IRP completion and owner lifetime](../docs/project-information/65-driver-host-and-wdf.md#completion-selection-and-driver-lifetime), [activity IDs, wake marks and WMI provider IDs](../docs/project-information/65-driver-host-and-wdf.md#request-metadata-and-wmi-provider-ids), WDF loader interfaces, provider devices and binding, host shutdown, module queries, device stacks, [interface notifications, callback rundown and pending PnP starts](../docs/project-information/65-driver-host-and-wdf.md#device-interface-notifications), file lifetime and I/O cancellation. Set `FINEWINE_TEST_KMDF_125` to the local public KMDF 1.25 header directory for the optional non-PnP client check. To [trace framework selection and binding](../docs/project-information/65-driver-host-and-wdf.md), run the driver helper directly with `--trace-wdf` after its three paths. The other checks cover prefix creation, the Retina work area on cold start, console output and mixed Chinese/Latin text in a console window, generated code, x18 repair, x64 programs under FEX, physical footprint after `MEM_RESET` with zero pages on and off, the memory log's `reset-remapped` total, a Vulkan device and Direct3D 12 through MoltenVK (ARM64 and x64, with and without DXMT selected), Vulkan ray queries and ray tracing pipelines, DLSS for Direct3D 12 and Vulkan as MetalFX (super resolution and frame generation), the GPU ids each layer reports, WebView2 graphics switches, Direct3D 11 through DXMT (including alpha changes in local and cross-process layered windows, and remote child geometry), the DLSS entry points, MSync and threadpool timers. It also checks that programs are told about the Apple GPU. With FEX, Clang, `llvm-readobj`, `llvm-dlltool` and `lld-link`, the [x64 Microsoft C++ exception tests](../docs/project-information/65-driver-host-and-wdf.md#0234-x64-fh4-exception-handling) exercise FH3 and both built-in FH4 exports without a Windows SDK or native DLLs. Set `FINEWINE_TEST_VCRUNTIME140` to a trusted local Microsoft x64 or x64-compatible ARM64X `vcruntime140.dll` to test Wine's built-in `msvcp140` with it in a fresh prefix. With KosmicKrisp in the runtime, on macOS 26 or later: Vulkan memory budgets, Metal usage and Mach port references across repeated queries (`KK_VULKAN_INCLUDE` can point to the Vulkan include directory), native shader reuse, concurrent pipeline creation and eviction (`tests/moltenvk/shader-activity.c`); in a prefix of its own, a Vulkan device and a window through KosmicKrisp (also with a smaller render size), the fallback to MoltenVK when the driver cannot be loaded, and Direct3D 12 through Wine's vkd3d on it; with vkd3d-proton in the runtime as well: Shader Model 6.5 and resource binding tier 3 offered, the Direct3D 12 render and swap chain test behind Wine's DXGI and behind DXMT's, and Shader Model 6 shaders drawn and computed. Each check is skipped with a line that says why when the runtime lacks the part. Test programs are in `tests/runtime/`. Some checks show a small window for a few seconds. | Working |
| `test-moltenvk-raytracing.sh` | Runs three tests natively against a MoltenVK build (default `build/moltenvk-out-finewine`): `tests/moltenvk/raytracing.c` (acceleration structures, ray queries, host builds, serialization), `tests/moltenvk/rtpipeline.c` (a ray tracing pipeline with all six shader stages) and `tests/moltenvk/metalfx.c` (MetalFX upscaling and frame generation, and the reported GPU ids). No Wine involved. Needs `glslangValidator`. `lib/compile-rt-shaders.sh` compiles the pipeline test's shaders into one header. | Working |
| `bench-finewine-runtime.sh` | Measures where the time goes: builds `tests/runtime/bench.c` (CPU, memory, atomics, Windows system calls and synchronisation) natively, for Rosetta, and as ARM64 and x64 Windows programs, plus the Direct3D 11 and 12 draw-call benchmarks, and prints one table. `WINEMSYNC=0` measures without MSync. Results and what was done about them are in [`docs/project-information/22-performance.md`](../docs/project-information/22-performance.md). | Working |
| `bench-frames.sh` | A/B frame times, 1% lows, live shader hitches and anti-cheat-safe observation: runs `tests/runtime/bench-frames.c` (Direct3D 11, off-screen or real `--present` swap chain, optional mid-loop `--hitch` shaders and `--warm` cold-vs-warm cache pass) across two FineWine runtimes (`--baseline` / `--candidate`), two env configs (`--env-a` / `--env-b`), or CrossOver (`--crossover APP`), with `%` deltas and `--no-mem` for jitter-free 1% lows. `--observe PID [SECONDS]` samples a running process's memory footprint, swap/compressor growth, CPU % and Apple GPU utilization (`IOAccelerator` Device/Renderer/Tiler %) with an automatic bottleneck summary (safe with anti-cheats). | Working |

## Diagnostics and playing

| Script | Purpose | Status |
|---|---|---|
| `triage-bundle.py` | Offline analysis of a log, collected folder or ZIP without launching Wine. `--format json` includes sources, general findings and ordered `driver_events` from [WDF, driver and SCM traces](../docs/project-information/65-driver-host-and-wdf.md#reading-the-service-managers-side). For **one plain-text launch log**, `python3 -I scripts/triage-bundle.py run.log --format driver-json` exports only the timeline and coverage indicators, replacing service and component names with aliases. For an ordinary debug log, `--format loader-json` also includes a [separate timeline of image categories and selected loader errors](../docs/project-information/65-driver-host-and-wdf.md#reading-an-ordinary-debug-log), without module paths or addresses. Loading an image does not confirm driver initialization. Review timestamps, IDs and other remaining metadata before sharing. Each timeline keeps the first and last 1,024 events above 2,048 and reports the gap. General findings in the full report still consider failures in the omitted middle. | Working |
| `01-capture-failure.sh` | Launches Endfield via CrossOver with `CX_LOG` + `--wait-children`, collects logs + crash reports, and auto-classifies the failure (recognizes the stage-1 protector loop). `CX_APP=` picks the CrossOver app. | Working |
| `diagnose-vulkan.sh` | Runs Endfield through the patched CrossOver with the game's Vulkan renderer and MoltenVK logging, and captures the stderr CrossOver's GUI discards into `~/endfield-debug/diagnose-<timestamp>/`. `SHADER_DUMP=1` dumps SPIR-V and MSL per pipeline, `LOGLEVEL=4` turns on MoltenVK debug logging, `VALIDATION=1` adds Metal validation (very slow). | Working |
| `launch-endfield.sh` | Launches `Endfield.exe` directly through the patched app (adds `-force-d3d11`); optional Wine logging via `DEBUG=light` or `DEBUG=1`. Kept for reference: direct launches are not a supported way to use FineWine and can stop at a black window on recent game builds. | Unsupported |

## Helpers in `lib/`

| File | Purpose |
|---|---|
| `lib/sources-lock.sh` | Reads `finewine-sources.lock` (repository root), which pins every source the FineWine build downloads (Wine, FEX, DXMT and its LLVM 15, MoltenVK, mtld3d, Mesa for KosmicKrisp, vkd3d-proton, GLDirect, the Steam bridge, Wine Mono and the bundled libraries) to an exact commit or checksum, and the major versions of Homebrew's llvm, lld, bison and osslsigncode. The FineWine build scripts load it and stop when a fetch does not match; an environment variable overrides one entry, `FINEWINE_UNLOCKED=1` turns the checks into warnings. The patcher's builds do not use it. |
| `lib/check-exit-thunks.py` | Lists empty ARM64EC exit thunks for all imports in the Steam helper and selected Visual C++ imports across the packaged runtime. A read error or failed LLVM command fails the build. See [doc 61](../docs/project-information/61-steam-bridge-exit-thunks.md). |
| `lib/check-macos-compat.sh` | `check-macos-compat.sh <oldest macOS> [--skip <folder>]... <files or folders>`: fails when a Mac binary is built for a newer macOS than the one given, or imports a system function newer than it that is not in `lib/macos-gated-apis.txt`. Run at the end of `build-wine.sh build` (macOS 15.0) and, through `lib/check-runtime-compat.sh`, of `build-finewine-runtime.sh package` (macOS 26.0). |
| `lib/check-runtime-compat.sh` | `check-runtime-compat.sh <runtime folder> [oldest macOS, default 26.0]`: the macOS check for a packaged runtime. Everything in `bin` and `lib` must run on the oldest macOS; `lib/kosmickrisp` is checked separately against macOS 26.0, and nothing outside that folder may be linked to the driver. Run by `build-finewine-runtime.sh package` and by `build-finewine.sh` once every part is installed. |
| `lib/macos-gated-apis.txt` | The system functions newer than the oldest supported macOS, each with the check it is used behind. Read by `lib/check-macos-compat.sh`. |
| `lib/stamp-sdk-version.sh` | `stamp-sdk-version.sh <binary> <oldest macOS>`: writes the SDK the app was really built with into its binary. SwiftPM records the deployment target there instead, and macOS draws an app whose binary names an SDK older than 26 without Liquid Glass. Run by both apps' `build-app.sh` before signing: FineWine (macOS 26 and later) and FineWine Patcher (macOS 15 and later). |
| `lib/make-game-loader.sh` | Makes `FineWine Game.app` beside Wine's loader: a copy of the loader in an app bundle whose Info.plist says it is a game, which macOS needs before it will turn Game Mode on. Run by `build-finewine-runtime.sh package`. |
| `lib/build-steam-helper.sh` | Builds `runtime-extras/steam-helper`, FineWine's stand-in for the Steam client, into a runtime (`share/finewine/steam/steam.exe`, x64). HoYoverse's games are started through it. Needs llvm-mingw; skipped without it. Run by `build-finewine-runtime.sh package`. |
| `lib/build-presence-helper.sh` | Builds `runtime-extras/presence-helper` into `<runtime>/lib/wine/aarch64-unix/finewine-presence`, which lets Discord find a Windows game by its file name (runtime patch 0039). Run by `build-finewine-runtime.sh package`. |
| `lib/build-notification-helper.sh` | Builds `FineWine Notifications.app` (`runtime-extras/notification-helper`), which posts Windows programs' balloon messages as macOS notifications (runtime patch 0108). Run by `build-finewine-runtime.sh package`. |
| `lib/build-ui.sh` | The terminal dashboard the patcher's build scripts draw (sourced by `build-wine.sh`, `build-moltenvk.sh`, `build-local.sh`, `package.sh` and the patcher's `build-app.sh`). `NO_UI=1` or a pipe prints plain output. |
| `lib/compile-rt-shaders.sh` | `compile-rt-shaders.sh <shader folder> <output header>`: compiles the ray tracing pipeline test's shaders into one C header. Used by `test-moltenvk-raytracing.sh`. |
| `lib/menu-helper.sh` | Stands in for CrossOver's Menu Helper inside the patched CrossOver copy. Installed by `apply-modules.sh` and `swap-into-crossover.sh`. |
| `lib/fex-pkg_resources.py` | A minimal `pkg_resources` stand-in for FEX's build scripts, which newer Pythons no longer ship. Used by `build-fex.sh`. |
| `lib/glib-pyshim/` | A `distutils` stand-in for GLib's build on newer Pythons. Used by `build-finewine-deps.sh`. |

## The patcher debugging loop

This is how the patcher's Wine was first brought up, and how to debug it on another macOS or CrossOver version:

```bash
scripts/01-capture-failure.sh                 # 1. baseline: capture the 0x6CD268 fault
scripts/build-wine.sh all                     # 2. build 64-bit CrossOver Wine into build/wine-build64
scripts/swap-into-crossover.sh                # 3. -> /Applications/CrossOver_Endfield_Patch.app (re-signed)
CX_APP=/Applications/CrossOver_Endfield_Patch.app scripts/01-capture-failure.sh   # 4. confirm parity vs stock
# 5. apply a stage-1 experiment (docs/project-information/12-stage1-protector-fault.md),
#    rebuild, re-swap, re-capture, compare the 0x6CD268 behaviour
```

`build-wine.sh` and `swap-into-crossover.sh` are verified working on the reference setup (Apple M4 Pro, macOS 27.0, CrossOver 26.3.0). The full story is in [../docs/project-information/13-working-solution.md](../docs/project-information/13-working-solution.md). On other macOS or CrossOver versions expect some iteration; the loop above is how to debug it.

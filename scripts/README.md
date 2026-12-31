# scripts/

The build, install, test and diagnostic scripts for both halves of this repository:

- **FineWine Patcher**, which patches a copy of CrossOver for Arknights: Endfield (capture → build → swap → test).
- **FineWine**, the standalone menu bar app with its own Wine runtime (Wine, FEX, DXMT, MoltenVK, KosmicKrisp, vkd3d-proton and the rest).

Every source the standard FineWine build downloads is pinned in [`../finewine-sources.lock`](../finewine-sources.lock); the scripts read it through `lib/sources-lock.sh`. How to use the scripts as a player: [../docs/installation.md](../docs/installation.md).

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
| [`fex-x64/build.py`](fex-x64/README.md) | Optional native Apple Silicon runner for an independent AMD64 Wine prefix. Builds the same locked Wine source and portable patch series, with the native FEX and Metal bridges. No VM or Rosetta. | Experimental |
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

FineWine does not ship KMDF. Use trusted local checkouts of [Microsoft WDF](https://github.com/microsoft/Windows-Driver-Frameworks) and [TUR](https://github.com/giorgiogiudice/TUR/tree/74a365c6410337aff7da4310439b94624e09af27/third-party/wdf) at the commits in `finewine-sources.lock`.
The [builder](build-finewine-kmdf.sh) reads committed files and does not install or load a driver.
Put Clang, `lld-link`, `llvm-dlltool`, `llvm-nm` and `llvm-readobj` on `PATH`. Both targets use a MinGW-w64 14 x86_64 sysroot.

Set `RT` to the standalone runtime (`0230` or later), `SRC` to its patched Wine tree and `OBJ` to its build directory. Use absolute paths.
`KMDF_ARCH` defaults to `amd64`. Match the provider to the **driver**, not the application. AMD64 needs FEX and an x64 MinGW compiler (`X64_CC`).

```sh
export KMDF_MINGW_DIR=/path/to/x86_64-w64-mingw32
for arch in arm64 amd64; do
    out="$PWD/build/kmdf-$arch"
    KMDF_ARCH=$arch KMDF_JOBS=8 bash scripts/build-finewine-kmdf.sh "$WDF_SRC" "$TUR_SRC" "$out"
    bash tests/runtime/kmdf-checks.sh "$RT" "$SRC" "$OBJ" \
        "$WDF_SRC/src/publicinc/wdf/kmdf/1.15" "$out/Wdf01000.sys"
done
```

Without a mapping the client must fail to bind. With the mapping both cycles must pass the memory, timer, unbind and host-exit checks.
To trace startup and shutdown, set `WINEDEBUG=-all,+timestamp,+pid,trace+wdfldr,trace+driverinit` before the test starts.
To [inventory imports](../docs/project-information/65-driver-host-and-wdf.md#request-metadata-and-wmi-provider-ids) offline, run `python3 -I tests/runtime/kmdf-imports.py "$RT" "$SRC" "$PROVIDER"`.
You can pass several providers. Use an `llvm-readobj` that prints both ARM64X views.

For public WDK names instead of a provider, use the matching patched source tree and runtime:

```sh
python3 -IB tests/runtime/kmdf-imports.py "$RT" "$SRC" --wdk-names \
  KeQueryPerformanceCounter HalQueryRealTimeClock MmMapIoSpaceEx
```

For each ARM64X view, the lookup tries `ntoskrnl.exe` before `hal.dll` and follows named forwarders.
Both modes distinguish missing exports from `.spec` stubs. A hit does not prove that an application called the function or that its implementation works.

Append at most one option after `Wdf01000.sys`. Use the 1.15 headers for every mode.

| Option | Minimum runtime | What the test adds |
|---|---|---|
| `--inf-install` | `0230` | [First install](../docs/project-information/65-driver-host-and-wdf.md#first-install-controls-with-a-native-framework) through `wineboot` in a disposable copy. Requires an unprovisioned runtime, `share/wine/wine.inf` and an external temporary directory. Replaces manual mapping and its negative control. |
| `--request-timeout` | `0235` | [Timeout and cancellation](../docs/project-information/65-driver-host-and-wdf.md#asynchronous-request-timeouts) on a stopped target. Requires `wdfrequest.h` and `wdfiotarget.h`. |
| `--request-send` | `0237` | Also [deliver one IOCTL](../docs/project-information/65-driver-host-and-wdf.md#running-target-and-irp-completion) before stopping the target. |
| `--fresh-install` | `0237` | Run the request checks before and after `wineboot --update` in a [new developer workspace](#new-kmdf-developer-prefix). |
| `--named-target` | `0246` | Also [remove a device](../docs/project-information/65-driver-host-and-wdf.md#kmdf-named-target) opened by interface name. Rebuild the provider with the current builder for its `IoFileObjectType` fix. |
| `--soak` | `0230` | Add a third load with a 250 ms periodic timer and WDM control requests. |
| `--queue-soak` | `0232` | Use a [sequential KMDF queue](../docs/project-information/65-driver-host-and-wdf.md#control-device-initialization-and-io-queues) instead. Requires `wdfrequest.h` and `wdfio.h`. |
| `--mixed-queue-soak` | `0232` | Use AMD64 observers with an ARM64 driver and provider. |
| `--amd64-queue-soak` | `0232` | Use AMD64 observers, driver and provider. |

The last two modes verify the [live host machine](../docs/project-information/65-driver-host-and-wdf.md#cold-starts-with-an-amd64-application) after each server restart in a C:-only prefix.
Soak tests hold the original process and device handles for over a minute. The callback count must stop changing for one second after drain.
Only the long observer gets a 100-second timeout and up to one second to retry `ERROR_BUSY` after close, while both services and the host remain healthy.

### New KMDF developer prefix

Use Python 3.9 or later with `llvm-readobj` on `PATH`. Choose a new directory outside the unprovisioned runtime and any existing Wine prefix. Its parent must exist.
Record the digest when you build the trusted provider. A checksum cannot establish trust or version.

```sh
# Immediately after the trusted ARM64 build:
provider="$PWD/build/kmdf-arm64/Wdf01000.sys"
digest=$(shasum -a 256 < "$provider")
workspace="$PWD/build/Orchard-KMDF-arm64"
python3 -I scripts/prepare-finewine-kmdf.py "$RT" "$provider" "$workspace" \
    --arch arm64 --sha256 "${digest%% *}"
```

[The tool](prepare-finewine-kmdf.py) creates `pfx`, `home` and `tmp`, maps only C:, installs the native image under `system32/drivers` and maps KMDF major version 1 to a demand-start service.
It neither starts the provider nor edits `wine.inf`. A fresh server must read back the service and mapping before `kmdf.json` appears.
The receipt pins the runtime ID, driver architecture, provider digest and runtime files, including FEX for AMD64. Failed setups may leave an incomplete directory. Use a new name rather than retrying in place.

For direct Wine calls use the same loader and server. Set `WINEPREFIX` to `pfx`, `HOME` and `CFFIXED_USER_HOME` to `home`, and `TMPDIR` to `tmp` in that workspace. These paths are not a security sandbox.

### Launch a prepared KMDF workspace from FineWine

Use only a trusted runtime, workspace, provider and program. The receipt detects mismatches, not tampering. Recreate workspaces with receipts missing `runtimeFiles`.
Do not import these prefixes as CrossOver bottles. The command bypasses normal prefix maintenance and runtime fallback.

```sh
swift build --package-path finewine-app --product FineWine
app="$(swift build --package-path finewine-app --show-bin-path)/FineWine"
"$app" --kmdf-run "$RT" "$workspace" 'C:\windows\system32\sc.exe' query Wdf01000
# To trace, start with an idle workspace. Pass a C: executable, not a shell line.
"$app" --kmdf-run --trace "$RT" "$workspace" 'C:\Example Folder\Launcher.exe' 2>driver.log
```

The app checks the installed files, service and mapping, then runs the C: executable directly. Arguments after the executable go to the program. A launcher can exit before its children.
Start tracing with an idle workspace. An existing server cannot inherit new settings. Keep stderr private because traces may name services.

`--trace` enables `driverinit`, `wdfldr` and process status. Extra options may appear once each, in any order after `--trace` and before `RT`:

- `--expect-service-code 12-345678-910` (`0251` or later) adds `trace+servicenotify` and sets `FINEWINE_SERVICE_CODE`. Use three groups of 1 to 10 ASCII digits. Use only a public code: it appears in `argv` and may remain in shell history.
- `--trace-driver-io` adds `trace+driverio` and sets `FINEWINE_DEVICE_OPEN=1` for the new server.

```sh
"$app" --kmdf-run --trace --trace-driver-io --expect-service-code 12-345678-910 \
    "$RT" "$workspace" 'C:\Example Folder\Launcher.exe' 2>device-open.log
```

With the matching developer CLI and runtime `0281` or later, you can also combine these options:

| Flag | Additional information |
| --- | --- |
| `--trace-service-api` | `trace+serviceapi`: numeric SCM API outcomes and caller IDs, not service names |
| `--trace-driver-notify` | `trace+drivernotify`: registration, invocation and return classes, not subject paths or callback addresses |
| `--trace-driver-path` | `trace+driverpath`: submitted path class and delegated open result; combine with [`--trace-driver-io`](#driver-io-traces) for server stages |
| `--service-layout` | Requires `--expect-service-code <code>`; replaces comparison with a [header-only service notification diagnostic](#service-notification-checks) |

```sh
"$app" --kmdf-run --trace --trace-service-api --trace-driver-notify \
    --trace-driver-io --trace-driver-path --service-layout --expect-service-code 12-345678-910 \
    "$RT" "$workspace" 'C:\Example Folder\Launcher.exe' 2>workspace.log
```

`--service-layout` sets `FINEWINE_SERVICE_LAYOUT=1`. The planner clears the variable otherwise.

Keep the same runtime path and signed loaders across runs. The command disables per-program Dock names and presence, not [macOS privacy prompts](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy).
This policy applies to the [test workspaces](../docs/project-information/65-driver-host-and-wdf.md#0259-controls-and-test-identity), not the normal app.

Prefix `--fresh-install` or `--named-target` test commands with `FINEWINE_TEST_KMDF_APP="$app"` to use the app for the probes. Setup and forced updates still use Wine directly.
These tests create their own workspaces. The [launcher comparison](../docs/project-information/65-driver-host-and-wdf.md#0273-launcher-result) used a separate harness.

### Service configuration and multihost checks

```sh
bash tests/runtime/multihost-checks.sh "$RT" "$SRC" "$OBJ"
```

On `0270` or later this checks last-host shutdown, dependency updates and attempts to start a deleted service through an existing handle. The suite creates a C:-only prefix.

For `0276` or later append `--trace-service-api`. The configuration probe
runs with `WINEDEBUG=-all,+timestamp,+pid,trace+serviceapi` and checks the
completed `CreateServiceW`, `StartServiceW`, `ControlService`,
`QueryServiceStatus` and `QueryServiceStatusEx` calls on a single calling
thread. No service names, argument strings, pointers or handles are logged
by this channel. A successful outer status query includes its nested `Ex`
query, not two independent observations. The caller's PID/TID and numeric
results alone cannot establish which service an arbitrary call targeted.

For `0277` or later append `--notify-lifecycle` to test process and thread
notifications in two independent ARM64 hosts. Each host observes the same
child with and without a kernel lookup. The test also retains references
across exit, checks a real final status and exercises synchronous same-host
I/O from inside a callback. Combine both options to check SCM tracing too:

```sh
bash tests/runtime/multihost-checks.sh "$RT" "$SRC" "$OBJ" --trace-service-api --notify-lifecycle
```

For a separate diagnostic run, `trace+drivernotify` on the host reports
registration and removal results, callback class and entry/return. No
callback address, observed process identity, filename or command line is
included. Events are asynchronous observations; they cannot veto creation
or reproduce the original thread context. See the [lifetime checks](../docs/project-information/65-driver-host-and-wdf.md#0277-driver-lifecycle-notifications).

For `0278` or later, `--notify-image` adds a controlled ARM64 child and
DLL to the same disposable suite. One load of a non-executable image
must generate no callbacks. Repeated ordinary loads with two, one and zero
registrations must add two, one and zero callbacks respectively. The test
compares the subject, basename, base and image size without printing
addresses. See [image observations](../docs/project-information/65-driver-host-and-wdf.md#0278-user-image-notifications).

### Process snapshots

```sh
bash tests/runtime/process-snapshot-checks.sh "$RT" "$SRC" "$OBJ"
```

An ARM64 controller uses `NtQuerySystemInformation(SystemProcessInformation)`
to follow its own child and worker thread. The test compares IDs, session
and image basename, then verifies that each exited object disappears from
fresh snapshots while its original handle remains open. A separate
`GetProcessInformation(ProcessMachineTypeInfo)` query checks the machine;
the snapshot is not an architecture oracle. This test does not use a driver.

### Service notification checks

```sh
bash tests/runtime/service-notification-checks.sh "$RT" "$SRC" "$OBJ"
```

`test-finewine-runtime.sh` also runs this [synthetic probe](../tests/runtime/service-notification.c) in a private prefix.
It checks English and Chinese messages on ARM64 and, with MinGW, AMD64. Expected results are `match`, `different`, `none` or `ambiguous`.
Missing or invalid expectations and disabled tracing produce no comparison. Invalid buffers must not be read. Every call must return `STATUS_NOT_IMPLEMENTED` and leave the response unchanged.

With `0275`, set `FINEWINE_SERVICE_LAYOUT=1` in addition to the valid
`FINEWINE_SERVICE_CODE` and `trace+servicenotify` settings to **replace**
comparison with a header-only report. Only the four-slot service shape
with mask 3 qualifies. An accessible slot-zero `UNICODE_STRING` yields
`Length` and `MaximumLength` in bytes and whether `Buffer` is null, not its
address. Unreadable or absent headers are reported separately. The layout
mode does not read the title or message, so it cannot identify any text or
establish that a specific error was displayed.

### Driver I/O traces

[The driver suite](../tests/runtime/driver-checks.sh) sets its own `WINEDEBUG` and defaults to quiet. Pass `--trace-driver-io` alone or with `--trace-wdf`. Unlike the app, it needs no `--trace` prefix.

```sh
bash tests/runtime/driver-checks.sh "$RT" "$SRC" "$OBJ" --trace-driver-io 2>driver-io.log
bash tests/runtime/driver-checks.sh "$RT" "$SRC" "$OBJ" --trace-wdf --trace-driver-io 2>drivers.log
python3 -B tests/runtime/driver-io-check.py <drivers.log
```

Use the verifier only with a complete successful self-built suite, not an application log. Use `--legacy` for `0254` through `0260` samples.
For a direct `kmdf-checks.sh` run, set `WINEDEBUG=-all,+timestamp,+pid,trace+driverio` before the service manager starts. Leave `FINEWINE_TEST_KMDF_APP` unset.

| Trace | Interpretation |
|---|---|
| `driverio` (`0253`) | `Begin create` reached the host. `Return` is dispatch status. `Complete` is final status. |
| Device and link records (`0254`) | Opening a link for deletion does not prove removal. |
| `device-open` (`0255`) | `--trace-driver-io` sets `FINEWINE_DEVICE_OPEN=1` on the server. `open` includes exclusive failures, `handle` includes access checks and `handoff` with `0x103` means pending. |
| `lookup` (`0259`, `0261`) | `lookup-dos`, `lookup-device` and `lookup-pipe` distinguish missing leaves. `0261` separates `lookup-drive`. A zero host identifies no target. |
| `claim` (`0281`) | The original opener collected a managed device's CREATE result. An opener can exit after `handoff` without collecting the result. Counts alone cannot match requests. |
| `driverpath` (`0281`) | The namespace, first component class (`guid` means a braced, hyphenated GUID), suffix presence, delegated result and whether Unix ntdll returned a handle. |

The I/O and server open records omit names and payloads. Other channels may identify users or services.
Use the [matching server protocol and runtime files](../docs/project-information/65-driver-host-and-wdf.md#reproducing-the-checks). The [driver tests](../docs/project-information/65-driver-host-and-wdf.md#0260-and-0261-synthetic-checks) run in a disposable prefix without a game.

On `0281` or later, add `--trace-driver-path` to enable `trace+driverpath` without recording path names or identifiers.
It includes non-driver objects but skips successful Unix fast-path opens, invalid headers, unreadable prefixes and components beyond the 64-character window.

```sh
bash tests/runtime/driver-checks.sh "$RT" "$SRC" "$OBJ" \
  --trace-driver-io --trace-driver-path 2>paths.log
python3 -IB tests/runtime/driver-io-check.py --paths <paths.log
```

`--paths` requires successful and rejected claims, a successful DOS GUID open and the object-only drive child fallback from the self-built suite.
It is mutually exclusive with `--legacy`. All modes check the format and reject additional private fields when these records are present.

### Process exit status check

Build the AMD64 probe for standalone `0240` or later:

```sh
x86_64-w64-mingw32-gcc -O2 -Wall -Wextra -Werror -municode -o OrchardExit.exe tests/runtime/process-status.c
```

Set `FINEWINE_PROCESS_STATUS=1` before a dedicated server starts. Capture probe stdout and server stderr separately in a disposable prefix. Wait for the server to exit.
Repeat with a fresh server and the variable unset or `0`, then check both captures:

```sh
python3 -I tests/runtime/process-status.py traced.stdout traced.stderr
python3 -I tests/runtime/process-status.py --quiet quiet.stdout quiet.stderr
```

`self-request` and `external-request` can repeat. Only `exit` gives the final 32-bit status. Match lifetimes, not just reusable PIDs.
The checker expects the probe's five children. The probe waits for each process handle to signal, so 259 (`STILL_ACTIVE`) can be a real exit code.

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
| `test-finewine-runtime.sh` | Smoke-tests a built runtime in throwaway prefixes. [Driver checks](../docs/project-information/65-driver-host-and-wdf.md#reproducing-the-checks) use a separate prefix. Set `FINEWINE_TEST_KMDF_125` to the local public 1.25 headers for the optional non-PnP client. See [trace options](#driver-io-traces). The other checks cover prefix creation, the Retina work area on cold start, console output and mixed Chinese/Latin text in a console window, generated code, x18 repair, x64 programs under FEX, physical footprint after `MEM_RESET` with zero pages on and off, the memory log's `reset-remapped` total, a Vulkan device and Direct3D 12 through MoltenVK (ARM64 and x64, with and without DXMT selected), Vulkan ray queries and ray tracing pipelines, DLSS for Direct3D 12 and Vulkan as MetalFX (super resolution and frame generation), the GPU ids each layer reports, WebView2 graphics switches, Direct3D 11 through DXMT (including alpha changes in local and cross-process layered windows, and remote child geometry), the DLSS entry points, MSync and threadpool timers. It also checks that programs are told about the Apple GPU. With FEX, Clang, `llvm-readobj`, `llvm-dlltool` and `lld-link`, the [x64 Microsoft C++ exception tests](../docs/project-information/65-driver-host-and-wdf.md#0234-x64-fh4-exception-handling) exercise FH3 and both built-in FH4 exports without a Windows SDK or native DLLs. Set `FINEWINE_TEST_VCRUNTIME140` to a trusted local Microsoft x64 or x64-compatible ARM64X `vcruntime140.dll` to test Wine's built-in `msvcp140` with it in a fresh prefix. With KosmicKrisp in the runtime, on macOS 26 or later: Vulkan memory budgets, Metal usage and Mach port references across repeated queries (`KK_VULKAN_INCLUDE` can point to the Vulkan include directory), native shader reuse, concurrent pipeline creation and eviction (`tests/moltenvk/shader-activity.c`); in a prefix of its own, a Vulkan device and a window through KosmicKrisp (also with a smaller render size), the fallback to MoltenVK when the driver cannot be loaded, and Direct3D 12 through Wine's vkd3d on it; with vkd3d-proton in the runtime as well: Shader Model 6.5 and resource binding tier 3 offered, the Direct3D 12 render and swap chain test behind Wine's DXGI and behind DXMT's, and Shader Model 6 shaders drawn and computed. Each check is skipped with a line that says why when the runtime lacks the part. Test programs are in `tests/runtime/`. Some checks show a small window for a few seconds. | Working |
| `test-moltenvk-raytracing.sh` | Runs three tests natively against a MoltenVK build (default `build/moltenvk-out-finewine`): `tests/moltenvk/raytracing.c` (acceleration structures, ray queries, host builds, serialization), `tests/moltenvk/rtpipeline.c` (a ray tracing pipeline with all six shader stages) and `tests/moltenvk/metalfx.c` (MetalFX upscaling and frame generation, and the reported GPU ids). No Wine involved. Needs `glslangValidator`. `lib/compile-rt-shaders.sh` compiles the pipeline test's shaders into one header. | Working |
| `bench-finewine-runtime.sh` | Measures where the time goes: builds `tests/runtime/bench.c` (CPU, memory, atomics, Windows system calls and synchronisation) natively, for Rosetta, and as ARM64 and x64 Windows programs, plus the Direct3D 11 and 12 draw-call benchmarks, and prints one table. `WINEMSYNC=0` measures without MSync. Results and what was done about them are in [`docs/project-information/22-performance.md`](../docs/project-information/22-performance.md). | Working |
| `bench-frames.sh` | A/B frame times, 1% lows, live shader hitches and anti-cheat-safe observation: runs `tests/runtime/bench-frames.c` (Direct3D 11, off-screen or real `--present` swap chain, optional mid-loop `--hitch` shaders and `--warm` cold-vs-warm cache pass) across two FineWine runtimes (`--baseline` / `--candidate`), two env configs (`--env-a` / `--env-b`), or CrossOver (`--crossover APP`), with `%` deltas and `--no-mem` for jitter-free 1% lows. `--observe PID [SECONDS]` samples a running process's memory footprint, swap/compressor growth, CPU % and Apple GPU utilization (`IOAccelerator` Device/Renderer/Tiler %) with an automatic bottleneck summary (safe with anti-cheats). | Working |

`test-finewine-runtime.sh` checks that reads, frees and remaps invalidate
translated code on two threads. It runs on x64 and 32-bit Windows when the
matching FEX runtime and llvm-mingw compiler are available. To measure the
cost of data-only operations, run the Windows build of `tests/runtime/bench.c`
with `data-reads [threads]` (0–256 parked threads, default 0). Compare the same
architecture and thread count across runtimes. These timings do not measure
frame rate.

## Diagnostics and playing

| Script | Purpose | Status |
|---|---|---|
| `triage-bundle.py` | Analyze a log, folder or ZIP offline. `--format json` includes sources, findings and [driver events](../docs/project-information/65-driver-host-and-wdf.md#collecting-a-startup-trace). For one plain-text log, [driver-json](../docs/project-information/65-driver-host-and-wdf.md#exporting-just-the-driver-events) aliases service names and omits raw samples. [loader-json](../docs/project-information/65-driver-host-and-wdf.md#reading-an-ordinary-debug-log) also summarizes module and startup records. Review remaining metadata before sharing. | Working |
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

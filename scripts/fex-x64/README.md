# FineWine FEX x64 on Apple Silicon

This is an **opt-in runner for a new prefix**. The normal FineWine runtime is
still the default. Do not select the runner on an existing Wine prefix or copy
its registry, `drive_c` or `dosdevices` over a runner prefix.

## What runs where

The app uses FineWine's existing `PrefixService` and runner protocol v1. The
native arm64 `fexdarwin-run` translates x86-64 user code with FEXCore, including
the x86-64 ELF Wine loader, wineserver and Unix libraries. LKD implements the
Linux system-call ABI inside macOS processes. There is no booted Linux kernel,
virtual disk, VM, Hypervisor.framework, Rosetta fallback or ARM64EC PE runtime.
The Windows side is AMD64 only. Wine's `winedevice.exe` hosts drivers **in
user mode**, not in the macOS kernel. An x64 `.sys` mapping alone is not a
successful DriverEntry, a working Windows kernel or a protection guarantee.

Both builds use `WINE_COMMIT` in `finewine-sources.lock`, the original patch
queue in `scripts/lib/wine-series.sh`, the same protocol generator, and the
same icon and settings sources. `shared-wine.py` selects the portable files
in native order. Wine's loader, server, DLLs, drivers and Unix modules all
build together. The three platform bridges (display, audio and Neptune Unix
calls) are exported from the pinned Voile source, not its prebuilt Wine.
The build records the actual selection, SHA-256 and any file-scoped portions
in `licenses/wine/finewine-source.json`. An ARM64EC, Mach, WoW64 or
winemac-only change is not a working x64 feature just because it applies.

The verified archive in `packages.lock.json` supplies the Linux ABI libraries
and native graphics dependencies, **no Wine or Windows binaries**. See
`licenses/voile/source.json` for the upstream inventory (also includes files
not staged). No package scripts run. This is a local developer build, not a
redistribution package.

## Build

Use native Apple Silicon macOS, Apple command line tools + Swift, Python 3.9+
(3.12 for the Meson example), CMake, native Ninja, Bison 3, host FreeType and MinGW-w64
`x86_64-w64-mingw32-gcc` with its DDK headers. The FineWine UI targets macOS 26.
Run from the repository root:

```sh
# Point to a checkout containing FineWine's locked Wine commit. Its worktree
# may already be patched. Only committed objects are read. If missing, use
# a new directory, never reset a developer checkout:
export WINE_SRC_DIR="$PWD/build/finewine-runtime-src"
# git clone --branch "$(sed -n 's/^WINE_TAG=//p' finewine-sources.lock)" --depth 1 \
#   https://gitlab.winehq.org/wine/wine.git "$WINE_SRC_DIR"
# Install missing pinned bridge, Neptune, Zig and llvm-mingw inputs locally.
# Existing unrecognized inputs fail verification rather than being overwritten.
python3 -IB scripts/fex-x64/prepare-display.py --fetch
# Follow its --help for the local, native Python + Meson venv if missing.
python3 -IB scripts/fex-x64/prepare-display.py --check
RT="$PWD/build/FineWine-FEX-x64"
python3 -IB scripts/fex-x64/build.py --output "$RT"
```

Use a new directory and keep it at that absolute path. `FEX_DARWIN_SOURCE`
can point to the exact `voile-lkd` checkout with its pinned FEX submodules to
avoid the host source download. `LLVM_MINGW` can name a native UCRT toolchain.
Bison is taken from `build/fex-darwin/nt-build-lab/bison/bin/bison` if present,
otherwise `/opt/homebrew/opt/bison/bin/bison`. Override with `BISON_ROOT` and
`HOST_FREETYPE` for other native installations. The five pinned Debian
header packages are build-only, never installed. The release cache is
`build/fex-darwin/voile-cache` unless `--cache` selects a different directory.
No build step installs software into `/Applications` or changes a prefix.

For a native DXMT source build, add `--build-dxmt`. It uses the existing
`patches/dxmt/0010` and `0011` in order and records the inputs in
`licenses/dxmt-source.json`. See `build-dxmt-native.py --help` for the pinned
local DXMT/DirectX checkouts, LLVM 15, zstd and Metal tools. Missing or
changed inputs fail the build, never select another renderer. Without the
flag only this native graphics component comes prebuilt alongside its
support libraries. The Windows D3D11 and DXGI libraries are always compiled.

### Optional native Direct3D 12

`--d3d12` implies `--build-dxmt`. It uses the same arm64 DXMT framework,
D3D11 patches, Metal device, shader cache and window server. It additionally
builds the existing D3D12 module and uses the D3D12 header from the pinned
llvm-mingw toolchain. Neptune handles Win32 swap chains and latency events
in the x64 process. The native framework stays on the macOS side of the bridge. No
Vulkan driver, x86 macOS library or alternate Wine tree is involved.

```sh
RT="$PWD/build/FineWine-FEX-x64-D3D12"
python3 -IB scripts/fex-x64/build.py --output "$RT" --d3d12
```

The D3D12 client and host are matched by hash in `backend.json`. The build
checks the PE export names and pinned ordinals as well as both sets of native
exports. Other builds do not install or override the Neptune `d3d12.dll`. A D3D12 build
still supports a D3D11 launcher; it does not force a game's renderer.

### Optional developer KMDF image

The normal build does not bundle a provider. For a **new, dedicated** developer
runtime, use a trusted local AMD64 `Wdf01000.sys` built by
`../build-finewine-kmdf.sh`. Verify its digest independently and pass both
`--kmdf-provider FILE` and `--kmdf-sha256 EXPECTED_HEX` to `build.py`. The
packager uses `prepare-finewine-kmdf.py` to check the PE, architecture and
registration import. The native and AMD64 tests share `scripts/lib/kmdf-inf.py`.
Only the selected architecture receives a demand-start service and a major
version mapping on Wine setup. The original image is copied without editing.
Check `licenses/wine/kmdf.json` in that runtime. Selecting such a runtime
for a prefix will provision the framework at its next Wine setup/update.

## Use in FineWine

1. Add the runtime folder with **Add Runtime**. Alternatively place just its
   `runtime.json` in a new `Runtimes/fex-darwin-x64` folder under the selected
   FineWine data root. The manifest's `root` must still point to the build.
2. Create a new prefix using **FineWine FEX x64 · Darwin**, target **Darwin / FEX x64**.
   In its settings, **Add FEX Programs** offers architecture, driver, GDI and
   D3D11 probes, plus **Verify D3D12 on Metal** on a `--d3d12` build.
   These are real executables, not a scan of installed programs.
3. Use **Run File** for one standalone AMD64 `.exe`. Only that file is staged,
   not its siblings. For software with sidecar files, install in the isolated
   C: drive and launch the vendor's normal Windows entry point. No automatic
   scan or import of other prefixes, their applications or their credentials.

For an isolated development workspace launch the app executable with **both**
`FINEWINE_HOME` and `HOME` set to a private absolute directory. Its app data
root is then `$FINEWINE_HOME/Support`. The runner stores the actual C: at
`$HOME/Library/Application Support/FineWine-FEX-Darwin/<lowercase-prefix-uuid>/home/prefix/drive_c`.
The app passes the absolute `FINEWINE_HOME` override as `HOME` to this runner
only, even if Launch Services restored the account's original `HOME`. Use
that same `HOME` for CLI checks. The UUID is bound to one metadata path. Moving,
copying or deleting a metadata folder does not move, clone or erase Wine state.
Stop the prefix before making a backup. Never reuse a UUID in another directory.

```sh
# P is the FineWine metadata directory, not the WINEPREFIX or the C: drive.
P="$FINEWINE_HOME/Support/Prefixes/FEX x64"
"$RT/runner.py" check --prefix "$P" --target x64
"$RT/runner.py" launch --prefix "$P" --target x64 --app-key architecture --wait tree
"$RT/runner.py" launch --prefix "$P" --target x64 --app-key driver --wait tree
"$RT/runner.py" running --prefix "$P"
"$RT/runner.py" stop --prefix "$P" --target x64
```

One process tree at a time per UUID; different prefixes can run concurrently.
Use the runner, never launch the translation engine or helpers directly. Each
launch has a supervisor, private process group, temporary files, shared memory,
display and render sockets and a per-prefix DXMT cache. This limits accidental
cross-prefix interference; it is **not** a security sandbox for untrusted code.

## Reuse and limits

- The app and the runner's `FineWineRunnerPlan` link the same FineWineCore.
  On runners advertising `fex.display.v1`, the existing Retina, automatic or
  manual DPI and fixed render-size controls apply to the primary screen. The
  Cocoa presenter and FineWine's Mac driver share the 0025/0181 camera geometry
  via 0282. This does not enable multiple displays, automatic MetalFX or the
  native driver's full-screen Spaces.
- FineWine FEX patches 0008 (compact block records) and 0019 (instruction
  decode length) are applied directly to the Darwin build. `fastX87`,
  `checkRewrittenCode` and `translateSingleBlocks` come from the existing
  performance settings. The existing diagnostics panel also passes `debugLogging`
  or an explicit Wine channel list, e.g. `fixme-all,trace+service,trace+loaddll`.
  Keep logs private. Other Wine backend options do not automatically apply.
- Graphics uses AMD64 D3D11, optional D3D12 and DXGI → Neptune → native
  arm64 DXMT → Metal. No x86-32 or hybrid PE fallback. The experimental
  D3D12 path currently reports feature level 11_1 and shader model 6.0.
  A D3D12 device is not evidence of feature level 12_0, SM6.6 or ray tracing.
  CPU-visible buffers use Neptune's synchronised mapping fallback when native
  heap import is unavailable. Do not infer game support from a successful
  probe or from a launcher with its DX11 option unchecked.
  WebView2 uses the original FineWine 0015/0191 in kernelbase; the runner
  does not append a second set of switches. A child
  surface uses the Wine root's generation and the sender's buffers. One overlay
  per root is supported. A successful Present is not proof that a frame was shown.
  Layered windows reuse 0192's `win32u` source-alpha and position-only flags.
  WSD applies constant opacity once to the whole native window, preserves
  premultiplied per-pixel alpha only when requested, and uses Wine's shape
  mask for color-keyed GDI pixels. Normal D3D surfaces remain opaque.
- An owned popup is not a D3D child plane. The display driver sends the real
  `GW_OWNER` chain through the same generation-checked window identities.
  WSD groups visible owners and popups in AppKit, keeps the popup eligible
  for keyboard input, and lowers owned topmost dialogs with their fullscreen
  owner when switching apps. Window position, process and title never imply
  ownership. Unowned topmost windows retain their usual behavior.
- The same `CJKFonts.swift` and `RegistryFile` that FineWine uses generate
  aliases. Only public system fonts are linked from a read-only binding. This
  implements 0193's file-loader contract on the Linux ABI, where CoreText is
  unavailable. RichEdit (0285) reuses the GDI links from 0029 when a simple
  run would otherwise paint missing glyphs. It also honors the text host’s
  transparent background. No launcher text or fixed fallback face is matched.
  Tests check glyph coverage, not locale-perfect glyph selection. Initial and
  updated Wine setup excludes Mono/Gecko downloads only for the bootstrap;
  ordinary .NET apps retain Wine's `mscoree`.
- `ntoskrnl.exe` uses the same guarded mutex implementation (0218), not a
  separately maintained port. Passing a self-built
  WDM test is not evidence of third-party driver or game compatibility.

## Reproduce the checks

```sh
python3 -IB scripts/fex-x64/verify-images.py --graphics "$RT"
for test in tests/test-fex-x64-*.py tests/runtime/fex-x64-cross-test.py; do
    FEX_X64_TEST_ROOT="$RT" python3 -IB "$test" || exit 1
done
python3 -IB tests/runtime/fex-x64-smoke.py "$RT"
python3 -IB tests/runtime/fex-x64-cross.py "$RT"
python3 -IB tests/runtime/fex-x64-shared.py "$RT" --work "$(mktemp -d)/shared"
python3 -IB tests/runtime/fex-x64-shared.py "$RT" --work "$(mktemp -d)/text" --only-text
python3 -IB tests/runtime/fex-x64-shared.py "$RT" --work "$(mktemp -d)/windows" --only-windows
# With --build-dxmt and an available output device (silent WASAPI data):
python3 -IB tests/runtime/fex-x64-shared.py "$RT" --work "$(mktemp -d)/bridges" --only-bridges
# On a --d3d12 build, in addition to smoke's two visible swap chains:
python3 -IB tests/runtime/fex-x64-shared.py "$RT" --work "$(mktemp -d)/d3d12" --only-d3d12
python3 -IB tests/runtime/fex-x64-display.py "$RT"
FINEWINE_TEST_FEX_X64="$RT" FINEWINE_RUN_FEX_X64_TESTS=1 \
    swift test --package-path finewine-app --filter 'FEXRunnerTests|RunnerTests|RunnerPresentationTests'
# Include the visible D3D12 program through PrefixService on an unlocked desktop:
FINEWINE_TEST_FEX_X64="$RT" FINEWINE_RUN_FEX_X64_TESTS=1 FINEWINE_RUN_FEX_D3D12_TESTS=1 \
    swift test --package-path finewine-app --filter FEXRunnerTests
```

The graphical checks need a visible, unlocked desktop. Use `--work NEW_DIR` on
smoke/cross/display/shared to preserve only logs and result records. Smoke checks live images
of the main process, child, `services.exe`, `winedevice.exe` and FEX-hosted Unix
mappings. The SCM-loaded test driver must first acquire, contend for and release
a guarded mutex, then return an actual 20-byte buffered IOCTL reply and stop.
Smoke also tests GDI, D3D11 shader execution and pixel readback, real compositor
events, CJK, UTF-8 arguments, full DWORD exit codes and simultaneous isolated
prefixes. `--only-bridges` includes a D3D11 input-layout probe with seven GPU
readbacks. It distinguishes a present zero-element array for system IDs from
a null array, verifies validation-only calls, and expects real errors for
missing or mismatched semantics without losing the device. The D3D11 fence
probe requires an actual local GPU signal, rejects false shared-fence success,
and checks pixel readback and device health after each request. A host that
lacks shared sync objects must return failure without publishing a guest ID.
On D3D12 builds, smoke additionally checks GPU clear/readback, COM
device identity, rotation, resize, waitable handles and native presentation
on both windows. `--only-d3d12` runs capability, DXIL and indirect-command
checks. Inspect the DXIL output for skipped tests above the reported shader
model; a passing run requires actual SM6.0 texture, null, constant and
64-bit compute results. It also tests sparse feature-level lists, `OPTIONS9`
capability reporting and invalid structure sizes. SM6.0 integer arithmetic
does not imply 64-bit typed or group-shared atomics. The timestamp test checks
GPU timestamps at indices 4095, 4097 and 8191 across 40 simultaneous heaps.
The guards probe also checks a compute-minimum device, monitor and node
enumeration, and destruction callback registration, cancellation and firing
at final resource release in the guest.
The device must resolve a real counter-sampling probe before advertising
Direct/Compute timestamp frequency. Copy-queue timestamps and paired-clock
calibration are not provided. Cross deliberately collides two clients' window slots and requires
new visible frames after a move, followed by detach before host destruction.
Display changes the same disposable prefix repeatedly and compares the actual
Windows mode, work area, DPI and refresh rate with Cocoa's primary screen.


### Service dispatcher startup

`python3 -IB tests/runtime/fex-x64-scm.py "$RT" --work "$(mktemp -d)/scm"`
uses an APFS clone and two disposable prefixes. An AMD64 controller creates
its own demand-start service, observes the live service process, checks its
machine type and SCM-reported PID, and stops and deletes the service. The
12-second dispatcher delay deliberately exceeds the old Wine deadline. In
parallel the second prefix has a two-second limit; it must still time out.
The early-exit cases require a real, nonzero process exit, not just SCM 1053.

The Darwin FEX build allows 30 seconds for the initial dispatcher connection.
Its other service control operations keep their 10-second default. A finite,
positive `ServicesPipeTimeout` in the prefix's Windows Control key overrides
both (DWORD milliseconds or legacy decimal string). No registry value is
created by default. Use `-all,+timestamp,+pid,trace+serviceapi,trace+scmstart`
to distinguish dispatcher timeout, early process exit and later command
failure without emitting names or command lines. A connected dispatcher is
not proof that a service is running, nor that a driver has initialized.

### Executive work items, cross-host drivers and KMDF

Pass `--driver-fixtures` to `build.py` to keep the AMD64 test binaries in
`$RT/driver-fixtures/notify` and `$RT/driver-fixtures/work-items`. For KMDF, set `WDF_SRC` to a local checkout at
`KMDF_WDF_COMMIT` from `finewine-sources.lock` and pass the two provider flags
above. The build additionally produces `$RT/driver-fixtures/kmdf` against the
same Wine object tree. These folders are **not** mounted or installed on a
normal launch. Do not copy them to a game prefix.

```sh
python3 -IB tests/runtime/fex-x64-work-items.py "$RT" \
    --fixtures "$RT/driver-fixtures/work-items" \
    --work "$(mktemp -d)/work-items"
# Omit the --kmdf line when testing only notifications.
python3 -IB tests/runtime/fex-x64-drivers.py "$RT" \
    --notify "$RT/driver-fixtures/notify" \
    --kmdf "$RT/driver-fixtures/kmdf" \
    --work "$(mktemp -d)/drivers"
```

Use a work directory on the same APFS volume as `$RT`. Each case gets a
private runtime clone, HOME, UUID and C:-only prefix. The work-item driver
statically imports `ExQueueWorkItem` (0284). It queues from DISPATCH_LEVEL,
checks that the callback can wait on the submitter at PASSIVE_LEVEL, requeues
across delayed and critical queues, then frees the item from its last callback.
The controller requires a real unload request and a clean driver-host exit.
The notification tests
check process and thread lifetimes across two driver hosts, reentrancy, and
image loads/removal. The KMDF tests verify an installed provider by digest,
1.33 binding/unbinding, and 1.15 memory, timer, send, timeout and cancellation.
The harness checks both Windows results and actual callback/module evidence.

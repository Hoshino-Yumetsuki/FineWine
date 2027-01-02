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
The primary Windows program is AMD64. Wine's `winedevice.exe` hosts drivers **in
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

For a standalone runner, use a new directory and keep it at that absolute path.
`FEX_DARWIN_SOURCE` can point to the exact `voile-lkd` checkout with its pinned
FEX submodules to avoid the host source download. `LLVM_MINGW` can name a
native UCRT toolchain.
Bison is taken from `build/fex-darwin/nt-build-lab/bison/bin/bison` if present,
otherwise `/opt/homebrew/opt/bison/bin/bison`. Override with `BISON_ROOT` and
`HOST_FREETYPE` for other native installations. The build also needs native
GNU `msgfmt` (`/opt/homebrew/opt/gettext/bin/msgfmt`, or set `HOST_MSGFMT`
to the executable). The Mac tools compile Wine’s own PO catalogs into the
Windows resources. This does not add a gettext dependency to the guest.
The five pinned Debian header packages are build-only, never installed.
The release cache is
`build/fex-darwin/voile-cache` unless `--cache` selects a different directory.
No build step installs software into `/Applications` or changes a prefix.

For a native DXMT source build, add `--build-dxmt`. It uses the existing
`patches/dxmt/0010` and `0011` in order, then the Darwin adapters (including
`dxmt/0007` for native shader activity). It records the inputs in
`licenses/dxmt-source.json`. See `build-dxmt-native.py --help` for the pinned
local DXMT/DirectX checkouts, LLVM 15, zstd and Metal tools. Missing or
changed inputs fail the build, never select another renderer. Without the
flag or `--d3d12`, the runner uses the packaged DXMT framework. The Windows
D3D11 and DXGI libraries are always compiled.

### Optional 32-bit Windows children

Add `--wow64` when building a new runner for an x64 program that starts
32-bit Windows helpers. Use a fresh prefix so Wine installs the 32-bit
system DLLs. The default build remains AMD64-only. The option adds the
i386 Windows modules and uses Wine's WoW64 transitions in the same
x86-64 Unix process architecture. It does not add a 32-bit Unix loader,
32-bit Neptune graphics or a second launch target. Direct launches and
`run-file` still require AMD64 executables.

In graphical sessions, Neptune remains the first choice. A 32-bit helper
can import Wine's built-in D3D11 and DXGI libraries when it has no matching
native DLLs. The check below verifies imports, not 32-bit GPU acceleration.

To exercise both processes, install `i686-w64-mingw32-gcc` alongside the
x64 compiler and run:

```sh
RT="$PWD/build/FineWine-FEX-x64-WoW64"
python3 -IB scripts/fex-x64/build.py --output "$RT" --wow64
python3 -IB tests/runtime/fex-x64-wow64.py "$RT" --work "$(mktemp -d)/logs"
```

### Optional native Direct3D 12

`--d3d12` implies `--build-dxmt`. It uses the same arm64 DXMT framework,
D3D11 patches, Metal device, shader cache and window server. It additionally
builds the existing D3D12 module and uses the D3D12 header from the pinned
llvm-mingw toolchain. Neptune handles Win32 swap chains and latency events
in the x64 process. The native framework stays on the macOS side of the bridge. No
Vulkan driver, x86 macOS library or alternate Wine tree is involved.

With `--d3d12`, the build compiles both native arm64 servers from the same
patched Neptune source. The render worker (`graphics/libexec/virgl_render_server`)
can return `S_FALSE` for a device support query without allocating a device.
The VTEST server (`graphics/bin/virgl_test_server`) survives a `SIGPIPE` when
a client closes its fence pipe before the server signals it. This fix also
applies to D3D11 programs running on this runner.

Install native `pkg-config` alongside Ninja for `--d3d12`. The build caches
the SHA-256-pinned `libepoxy-1.5.10.tar.xz` in `--cache` and links epoxy and
virglrenderer statically. D3D11-only builds, including `--build-dxmt` alone,
still use both packaged servers. They do not require this extra build step
or include the VTEST fence fix.

```sh
RT="$PWD/build/FineWine-FEX-x64-D3D12"
python3 -IB scripts/fex-x64/build.py --output "$RT" --d3d12
```

The build checks PE exports and pinned ordinals as well as both sets of native
exports. `build-neptune.sh --receipt` records the exact client digests printed at
export verification, the pinned commit and the applied patches. The packager
moves that file to `licenses/neptune-source.json`. Graphics preflight requires
`backend.json` (at most 8192 bytes) to match the installed D3D11 and DXGI clients
and the `nptunix.dll` / `nptunix.so` pair from the Wine build. Older packages
without the pair receipt need to be rebuilt before bundling with this verifier.

`runner.py hello` advertises `fex.d3d12.v1` only when the graphics
preflight verifies both signed servers, native DXMT and AMD64 `d3d12.dll` hashes in `backend.json`
and the D3D12 probe image. This is a **package check**, not a GPU capability
query. FineWine shows an experimental DXMT status, not a renderer selector.
Other builds do not install or override the Neptune `d3d12.dll`. A D3D12 build
still supports a D3D11 launcher; it does not force a game's renderer.

**Min/max filtering** requires a Metal device that reports support for
`MTLGPUFamilyApple10`. macOS 26 alone is not sufficient. The D3D12-only DXMT
patch `0006-d3d12-sampler-reduction.patch` carries minimum and maximum
reduction through both static root-signature samplers and descriptor heaps.
If Metal cannot create the sampler, DXMT rejects the static root signature
with `DXGI_ERROR_UNSUPPORTED` or logs the error and clears the heap slot
(`CreateSampler` returns void). It does not silently substitute a weighted
average. This does not enable tiled resources, raise the feature level or
change D3D11 filtering.

### Optional local app bundle

Use the existing `scripts/build-finewine.sh app` entry point with two prebuilt
runtimes. `FEX_RUNTIME_DIR` opts into a dual build; the wrapper rejects it for
`all` and `runtime`. From the repository root, with `RT` set as above:

```sh
RUNTIME_DIR="$PWD/build/finewine-runtime" FEX_RUNTIME_DIR="${RT:?set RT to the FEX build}" \
FINEWINE_BUILD_OUT="$PWD/build/dual-runtime-dev" \
FINEWINE_CHANNEL=dev CODESIGN_ID=- NOTARIZE=0 \
  scripts/build-finewine.sh app
```

- **Isolated by default** (`FINEWINE_ISOLATED_DEVELOPMENT=1`): the `.DualDev`
  app uses `~/Library/Application Support/FineWine-DualDev` as its home,
  omits the normal URL and document handlers and skips automatic discovery
  of prefixes on mounted volumes.
- **Normal identity, explicit opt-in**: add `FINEWINE_ISOLATED_DEVELOPMENT=0`
  to the build environment. The resulting app shares FineWine's normal bundle
  ID, handlers and default user data, including existing prefix metadata and
  runner registrations. A separate build directory does **not** isolate data.

Both choices are local `dev` builds only, with ad-hoc signing and no notarization.
Use a **new absolute output directory** under an existing private parent outside
both inputs. The build verifies the runner and its copy in
`Contents/Resources/Runners/fex-darwin-x64`.
ARM64 Wine remains the default. See [dual build checks and runner selection](../../docs/finewine-runtime-format.md#bundling-darwin-fex-alongside-wine).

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

1. In the normal **New Prefix** sheet, choose **FineWine FEX x64 · Darwin**
   as the runtime. FineWine verifies and selects its only available target,
   `x64`. There is no extra environment picker or FEX settings page. If this
   runtime disappears, choose another explicitly. This does not convert an
   existing ARM Wine prefix into an x64 prefix or vice versa.
2. **Add Program** opens the existing file picker on this prefix's C: drive.
   **Find Installed** scans for AMD64 shortcuts on the guest desktop
   and in the Start Menu when the prefix is idle. Select the entries to save.
   Only the shortcut name and verified C: executable are used; add arguments
   in the usual editor if needed. Diagnostic probes have their own section.
3. To enter a path manually, use **Find Installed → Executable (C:)**.
   Enter an absolute Windows path such as `C:\Program Files\Example\Example.exe`
   without arguments. **Name** defaults to the executable stem and **Start in**
   to its containing folder. This records a guest path; it neither copies the
   files nor checks that the executable exists. An existing entry for the same
   path is not overwritten.
4. **Run File** stages one standalone AMD64 `.exe`, or a local `.msi` when
   the selected runner advertises `fex.msi.v1`. MSI accepts no additional
   commands or properties, only optional `/qn` or `/quiet`. No sibling files
   are staged. External CABs or an EXE that needs a directory of sidecars
   must not be assumed to work. Use the installed path in step 3 instead.
5. **Show C:** opens the real drive of an idle FEX prefix. Finder and
   **Run File** use an installed AMD64 program in place, preserving the
   containing folder and sibling files rather than staging just the EXE.
   Finder respects the open-file policy. An existing owner is never replaced
   by a new prefix if it is busy or unavailable. Automatic creation prefers
   a compatible Wine runtime; **Ask** can target a verified x64 prefix.
   Choosing an icon imports a private copy; it does not bind its folder.

**Run Command** (including saved commands) can also open a single existing
`.txt` or `.ini` on this prefix's private C: drive when the runner advertises
`fex.command-open.v1`. Enter the path directly or use `notepad "C:\Docs\Read me.txt"`.
Run, Edit and launch recheck the current private Downloads preference. The
private document request accepts no extra arguments, working
directory, host document, Downloads mount, URL or shell expansion.
The locked lookup rechecks the selected file and the packaged Notepad handler.
This does not make documents executable or change Finder file associations.
The same sheet dispatches `notepad`, `regedit`, `taskmgr`, `control`, `winecfg`
and `uninstaller` without arguments as existing tool requests. They are not
saved aliases and never resolve arbitrary executable names through PATH.

`fex.steam-app-id.v1` is a child environment contract, **not** Steam Play or a
replacement for the Steam client. A private launch of a unique saved program
must match a fully installed `appmanifest_<id>.acf` and an AMD64 file under
that library's `steamapps/common` on the private drive. An ordinary command,
tool, installer, probe, marker or environment row cannot assign this metadata.
The two numeric variables belong to the application's Unicode environment,
not to Wine setup or the native host. Children can inherit them as usual.

`fex.steam-options.v1` additionally lets a saved, verified installation use
FineWine's normal Steam setting words for a single launch. The private request
retains the **original** arguments. Under the UUID lock the runner matches
the saved list and installation, then `SteamGameSettings` normalizes supported
`FINEWINE_` words: `HUD`, `FULLSCREEN`, `RAW_MOUSE`, `METALFX`, `RENDER_SCALE`,
`GAME_MODE`, `SYNC` and `GRAPHICS`. The fast sync choice means NTSync here;
standard means the Wine server. Only DXMT and a verified WineD3D are eligible.
A legacy receipt, missing installation or changed saved list leaves argv intact.
Unknown, invalid or unavailable options and everything from `--` onward remain
literal arguments. Prefix and program environment rows cannot supply these
options. The app does not save the temporary settings or call Mac Steam Play.

The shared settings cards show only controls supported by the selected runtime.
DXMT is the default and the only D3D12 option. With `fex.mesa-graphics.v1`,
WineD3D is a **software** fallback for D3D9/11 (Mesa llvmpipe), not DXVK.
With `fex.d3d9-split.v1`, explicitly choosing WineD3D in the existing D3D9
picker keeps D3D11/12 on DXMT. Leave D3D9 at **Default** to avoid loading Mesa
for a DXMT-only game. Both paths reuse the shared cache controls. A verified
backend's budget can be edited before it is selected; only active backends use
it. The cache card counts the DXMT translation database, nested private Metal
caches, pipeline archives, local recordings and guest Mesa separately. Clearing
these does not touch a shared Metal cache or input-source recovery. Live
snapshots omit the regenerable Mesa cache.
The existing environment editor supports `MESA_SHADER_CACHE_MAX_SIZE` in M/G
or `unlimited`, plus `0` or `1` for `FINEWINE_MAC_DROPDOWNS`,
`FINEWINE_AUDIO_FOLLOW_OUTPUT` and `FINEWINE_FORCE_ACTIVATION` with an
`fex.guest-options.v1` runner. Empty program values restore defaults.
With `fex.game-input-source.v1`, the same input-source policy as winemac
(runtime 0142) temporarily selects an enabled ASCII layout for a focused game
with a presented D3D plane. `FINEWINE_GAME_INPUT_SOURCE=0` opts out. Plain
keyboard layouts, manual changes, launcher GDI windows, commands, tools and
probes are left alone. Recovery after a crash uses the same prefix's private
host cache, not the guest's `/tmp`. With `fex.display-resync.v1` WSD checks
for a missed display change on activation. `FINEWINE_DISPLAY_RESYNC=always`
also repeats the current screen information if unchanged.
With `fex.activation-fixes.v1`, WSD can restore Win32 focus to an already-key
fullscreen game after reactivation or a Space transition. Eligibility depends
on a presented game plane, not a window title. Dialogs, inactive Spaces and
retired planes are excluded; normal clicks and frame delivery are not repeated
focus requests. `FINEWINE_ACTIVATION_FIXES=0` disables that recovery separately
from `FINEWINE_FORCE_ACTIVATION=0` (startup activation).
WSD also preserves the Wine input view across AppKit frame changes when the
window itself replaced that responder. It does not take input from sheets or
native controls. `tests/winemac/run-fex-mouse-responder.sh` exercises ordinary
mouse movement on hidden windows without capturing the desktop pointer.
For local DXMT recipe import, enable background shader preparation, then
choose `.dxmtrecipe` descriptors on the existing preparation card. Review the
eligible count and confirm before anything is installed. This reads only
local selections, requires matching libraries already in the private cache,
and never imports a `.metallib` from the selection. The isolated build does
not consult iCloud or start a sharing service. Clearing that prefix's shader
cache also withdraws an outstanding local offer.

`FINEWINE_GAME_PRESENCE=0` suppresses FineWine's activity for the launch;
it neither launches a stand-in nor changes third-party detection settings.

**Unreal Engine launchers.** Direct games and same-name bootstraps are still
recognized automatically. For a separate launcher, use **Edit Program →
Unreal Engine game** to choose the packaged game EXE under the launcher's
installation. This is a settings link; the launcher and arguments do not
change. Only a matching saved launch, not a command or a neighboring EXE,
can use it. A linked game needs an existing, unambiguous package Engine.ini.
Only the common shader switches are managed, not storefront-specific game
fixes. Changing the launcher clears the link. Revert any managed settings by
launching with those options disabled before removing the link. This does not
force a game to include a shader library or perform an up-front compile.

**Start Wine ahead** prepares Wine and its registry on an idle, non-Steam
prefix. A completed upgrade or downgrade runs one INF installation. Repair
of an interrupted setup forces an update and drains queued file replacements
before marking the guest ready. No extra server stays resident.

**Winetricks** shows matching HKCU settings from the stopped guest in the
shared catalog. This is a registry snapshot, not an installation history.
It offers font smoothing and gamma, plus Windows light/dark preferences when
native controls and appearance are available. A verified guest WineD3D also
gets CSMT, float constants, three shader model limits, GLSL, renderer and
video memory. These options do not change DXMT. Fixed registry edits skip
already matching values and check the flushed result; a missing hive cannot
confirm a reset. No arbitrary verbs or downloads. Test with
`tests/runtime/fex-x64-winetricks.py ROOT --work NEW_DIRECTORY`.

**Import CrossOver Bottle** copies selected portable
AMD64 program directories, eligible save/settings folders and compatible
preferences into a new prefix. It does not transfer the donor's Windows
installation, registry, services or Mac permissions.

**Add Runtime** can install a managed local copy matching the running app's
signed FEX payload. **Regenerate** restores that copy from the bundle, not
from arbitrary downloads or a source build. An intact managed tree whose
manifest alone was lost can be verified and repaired via **Add Runtime**.
This does not replace an unrecognized directory or an external registration.
**Move Runtime** can relocate a verified copy between this Mac and a writable
drive already registered with FineWine, without moving any prefix. It is not
offered for the bundled original or arbitrary external registrations. The
isolated development build does not discover real drives.

**Run Command** can write an invocation-specific host log for an installed
C: executable or one local AMD64 EXE on a runner with `fex.launch-policy.v1`.
Extra channels append to the effective `WINEDEBUG` for that run only. A custom
log does not expose its directory to Wine. Existing targets must be ordinary,
owned `.log` or `.txt` files, not links, executables or runner state. Launch
results remain in the managed logs directory. Switching prefixes clears the
selection. MSI, app-key probes and general shell associations are not covered.

For a **custom test home**, launch the app executable with `FINEWINE_HOME`
set to a private absolute directory. The app stores metadata under
`$FINEWINE_HOME/Support` and passes the override as `HOME` to this runner only.
Without an override, DualDev passes its isolated home; the normal app uses the
account home. For CLI checks set `HOME` to the same effective home. The runner stores C: at
`$HOME/Library/Application Support/FineWine-FEX-Darwin/<lowercase-prefix-uuid>/home/prefix/drive_c`.
This is the default location, not a path to construct after a move. Use
**Show C:** to locate an installed program. **Move** transfers a stopped,
initialized prefix's guest, registry, metadata, icons and history to the selected
registered location. The local UUID anchor remains and identifies the new
placement. Moving back uses the same command. Host Downloads sharing needs
new permission. If interrupted, reconnect both volumes and reopen FineWine;
do not delete the move journal or force a new owner. Moving only the listing
in Finder is not a migration. Never reuse a UUID in another directory.

**Snapshots** in the prefix details use the same UUID lock as launch. An archive
contains `snapshot.json`, `Prefix/` (settings and icons, marked `.finewine-snapshot`)
and `FEX/` (versioned manifest, private `home/`, and any file-editor backups).
The guest includes C: and its registry. It does not include host Downloads,
per-machine sharing grants, local runtime sources, session files or DXMT caches.
FineWine verifies portable SHA-256 checksums when restoring, not when
listing snapshots. Verification reads the guest files, even for APFS clones.
This detects damaged copies; it does not authenticate an untrusted archive.
A metadata-only backup is *not* a restorable FEX snapshot. Use Restore as New
to get a separate owner, UUID and program IDs; do not launch the archived listing.

For in-place restoration, leave **Keep current** enabled to save an undo snapshot.
The existing UUID directory stays locked while the app stages both trees. If
restoration is interrupted, reconnect the original storage and reopen FineWine.
The app checks the journal and rolls back interrupted exchanges; a mismatched
file or volume blocks recovery rather than guessing which copy to discard.
Do not remove `.finewine-restore` or hidden staging directories by hand.

```sh
# Example for a custom test home. P is the metadata directory, not WINEPREFIX.
P="${FINEWINE_HOME:?set the absolute test home used by the app}/Support/Prefixes/FEX x64"
(
    export HOME="$FINEWINE_HOME"
    "$RT/runner.py" check --prefix "$P" --target x64
    "$RT/runner.py" launch --prefix "$P" --target x64 --app-key architecture --wait tree
    "$RT/runner.py" launch --prefix "$P" --target x64 --app-key driver --wait tree
    "$RT/runner.py" running --prefix "$P"
    "$RT/runner.py" stop --prefix "$P" --target x64
)
```

One process tree at a time per UUID; different prefixes can run concurrently.
Use the runner, never launch the translation engine or helpers directly. Each
launch has a supervisor, private process group, temporary files and shared
memory. Graphical launches also use private display and render sockets and a
per-prefix DXMT cache. This limits accidental cross-prefix interference; it is
**not** a security sandbox for untrusted code.

## Reuse and limits

### Settings and language

The app and `bin/FineWineRunnerPlan` link the same FineWineCore. Keep that
helper, `runner.py` and `run-fex` from the same build. Check `"$RT/runner.py" hello`
for the selected runner's features. After confirming `fex.darwin.v1` and
`fex.display.v1`, FineWine checks the language, full-screen, HUD, rounded-window,
MetalFX, shader-activity and D3D12 flags independently. These are not the ARM
Wine driver's capabilities.

- `fex.locale.v1` exposes **Windows → Language for non-Unicode programs**.
  Automatic respects inherited `LANG` and `LC_ALL`. With neither set, the
  Mac's current language and region select the system locale; the first
  preferred language selects the UI. A bare `UTF-8` or `LANG=C` without
  `LC_ALL` also falls back to the Mac's settings, even with a private `HOME`.
- A manual choice sets `LC_CTYPE` for Wine's ANSI code page and drops inherited
  `LC_ALL`, leaving the UI language independent. Explicit prefix variables
  `LANG`, `LC_CTYPE`, `LC_MESSAGES` and `LC_ALL` apply last; an explicit
  `LC_ALL` overrides the categories. Arbitrary shell variables are not forwarded.
- For an x64 application with companion Linux libraries that make system calls
  from a Windows callback, set `WINE_HACK_NATIVE_SYSCALLS=1` in the prefix and
  restart it. This reserves the upper part of the guest address space for those
  libraries, reducing the address range available to Windows. Calls still run
  inside the translated Linux guest, not on macOS. Leave it unset for ordinary
  applications. A shell variable alone does not enable it.
  With this setting, Linux helpers in a Windows child also receive the
  numeric `SteamAppId` and `SteamGameId` supplied by its parent. Clearing or
  omitting either field removes it for that child. This does not export the
  rest of the Windows environment.
- Before Wine starts, `run-fex` binds the Linux ABI's `C.utf8` data read-only
  under the selected UTF-8 names so glibc can load them. Wine uses `locale.nls`
  for Windows locale IDs and code pages. This does not install regional Linux
  locale databases. Stop the tree and relaunch the same FEX prefix to change
  language; no new prefix, forced `wineboot` or registry import is required.
  Existing Windows UI preferences can affect the result.
- With an input-method layout such as Simplified Chinese, a closed input
  context passes keys directly to the program. Games that read `WM_KEYDOWN`
  without `TranslateMessage` receive the original key, not `VK_PROCESSKEY`.
  This does not add host text composition to the display driver.
- The guest takes its time zone from the Mac's system setting at launch,
  independently of language and region. The runner shares the public system
  zone database read-only so Wine can look up the zone by name and Linux
  can apply historical daylight-saving rules. It ignores shell `TZ` and
  `TZDIR`. The Unix side keeps these settings, but does not copy the IANA
  name into the Windows environment: UCRT and MSVCRT expect a different
  `TZ` format. Explicit Windows child environment blocks are unchanged.
  `tests/runtime/fex-x64-clock.py RT --work NEW_DIR` compares both CRTs,
  Win32 and monotonic clocks with the Mac in a headless parent and child.
  Restart the prefix after changing the Mac's time zone. If the
  system zone is missing or unsafe, the guest keeps its default (UTC).

### Display and windows

Retina, automatic or manual DPI and fixed render size apply to the primary
screen. Fixed rendering and MetalFX can be enabled together. Lowering the
render percentage lowers the guest desktop dimensions; MetalFX alone **does
not** reduce the rendering workload. Neither provides multi-monitor support.

`fex.metalfx.v1` enables spatial upscaling of a smaller opaque Direct3D
plane to its physical window pixels (1.05× through 4× on both axes, like
DXMT 0004). WSD uses the same path for D3D11 and D3D12. Unsupported
formats and scales fall back to the original presenter. Alpha surfaces,
browser child planes, popups, GDI and native-sized content are not upscaled.
It doesn't change pointer coordinates, add frame generation or emulate DLSS.

With `fex.live-metalfx.v1`, the FineWine menu-bar list and the grid’s
program context menu can change the running display’s MetalFX policy.
The menu only shows a switch for an acknowledged launch. It reads the
current value back from WSD, never from the preference or an inferred PID.
Only WSD receives the runner-generated launch UUID. The Darwin notification
names are `finewine.metalfx.fex.<launch>` and its `.applied` counterpart.
A restart selects a fresh UUID and the saved startup preference. Changing
the live policy affects eligible new frames, not a texture already in flight.

To test, use `tests/runtime/fex-x64-live-metalfx.py "$RT"` after building
FineWineCore in debug mode. Two disposable sessions exercise independent
settings and a restart. `tests/winemac/run-fex-effects.sh /prepared/wsd`
checks actual output and the HUD independently of the notification values.

**Graphics → Full screen** uses the same `fullScreenMode` setting as native
Wine. On the next graphical launch, `run-fex` passes `FINEWINE_FULLSCREEN`
only to the Cocoa display server (WSD), not to the renderer or guest. An old
plan without the field leaves the variable unset.

| Mode | Presentation and display height |
|---|---|
| `space` (default) | An eligible main window enters a native AppKit Space. Only this mode reserves the camera-safe band on displays with a camera housing. |
| `borderless` | A desktop window uses the full display height. The menu bar and Dock auto-hide and can reappear at the edge. |
| `exclusive` | A desktop window uses the full display height, hides the Dock and menu bar and sits above the menu bar while active. This is window policy, **not** hardware display capture or exclusive GPU access. |

To avoid a top strip caused by the camera inset, choose a desktop mode. Both
use the full height for display metrics, presentation and pointer mapping.
The desktop work area can still exclude the menu bar and Dock. WSD allows
one primary Space window at a time; owned popups do not open their own Space.

The full-screen picker requires `fex.fullscreen.v1`. After signing the display
app, the packager records the lowercase SHA-256 of `bin/wsd` in `backend.json` as
`fullscreen`. `hello` advertises the feature only if both `bin/wsd` and
`FineWine FEX Display.app/Contents/MacOS/wsd` match that digest. Missing or
stale metadata hides the control; the digest does not select the mode.

Mode discovery uses the same desktop, Retina, render scale and camera-safe
height as presentation. The first WSD handshake stays compatible with old
peers. When both sides support the optional catalogue, a second HELLO adds
reachable 32-bit Quartz modes and refresh rates to Wine's current and virtual
modes. A display change replaces the whole snapshot. Old peers, missing or
malformed catalogues retain the existing fallback list. Enumeration and
`CDS_TEST` do not set the Mac display mode or trigger a Space transition.

Use `tests/winemac/fex-mode-catalogue.py PREPARED_WSD EXPORTED_WINE ARM_DISPLAY_C`
to compare against the actual winemac picker. For an x64 guest, run
`tests/runtime/run-fex-x64-modes.sh OLD_WSD NEW_WSD OLD_ROOT NEW_ROOT NEW_WORK_DIR`
with prepared WSD source directories and an unused short local path. This
checks both mixed-version pairs as well as scaled and emulated modes.

### Native identity and window behavior

- WSD and `winemac.drv` share the in-memory program name and Dock icon
  handling in `runtime-extras/mac-host/FineWineMacIdentity.h`. For a graphical
  `launch --path`, the runner prefers a unique, valid saved program name and
  otherwise tries the executable stem, not the window title. WSD uses the
  client's `APP_ICON` pixels for the key or eligible shown window. A windowless
  helper cannot take over the Dock icon. `display-identity.py` copies the
  verified ad-hoc display template into private runner storage, assigns a
  prefix/program-specific bundle ID and name, signs and verifies the copy,
  then removes it on normal exit. The signed template is never edited. One
  launch tree still shares one identity, even when a launcher starts a game.
- Both hosts use `FineWineMacKeys.h` for Command-C/V/X/A/Z editing shortcuts
  in the focused window. This is not a global remapping of Command to Control.
  In WSD, press Command-V to import plain text from the Mac into the focused
  Windows program. This places it on the Windows clipboard, shared with
  other programs in that Wine session. Control-V always pastes locally.
  After Command-C/X, Control-C/X or a successful import, Command-V pastes
  locally until the Mac clipboard changes. If Windows is busy, press
  Command-V again without recopying. WSD records the change count without
  reading the contents on copy or cut. It cannot tell whether the
  copy succeeded or detect copies made through Windows menus or applications.
  Only a focused Command-V reads Mac text. A single paste fits 2,035 UTF-16
  code units after Windows line conversion. Longer text is rejected rather
  than truncated. Set `FINEWINE_COMMAND_SHORTCUTS=0` for the prefix to
  disable Command editing shortcuts and text import.
- `fex.metal-hud.v1` exposes the initial HUD setting (off by default). In WSD,
  **Window → Metal HUD** or **Control-Command-H** toggles it for the current
  session, including newly created layers. WSD shows it on
  the frontmost visible child, otherwise on the root's D3D region or base
  layer. Only WSD gets the HUD settings.
  Its frame timings are presentation metrics, not the total GPU cost in the
  separate rendering server.
  Cocoa localizes the application and Window menus from Wine's menu resources
  and PO files packaged in the signed display bundle, independently of the ACP.
- `fex.rounded-windows.v1` controls rounding for eligible borderless windows
  (on by default). WSD leaves native title bars, small or screen-covering
  windows, owned popups and shaped or per-pixel-alpha windows alone. A
  resizable window with a client-drawn caption can keep its own frame.
- A D3D child surface uses the Wine root's generation and the sender's buffers.
  A root can display its own D3D region and up to 16 child surfaces at once.
  Children stay above that region in attachment order; the protocol does not
  carry Win32 sibling z-order. A successful Present is not proof that a frame
  was shown. Layered windows reuse 0192's `win32u` source-alpha and
  position-only flags. WSD applies constant opacity once to the whole native
  window, preserves premultiplied per-pixel alpha only when requested, and uses
  Wine's shape mask for color-keyed GDI pixels. Normal D3D surfaces remain opaque.
- Small opaque GDI repaints update only the changed parts of each shared
  buffer, even when one buffer stays busy for several frames. The driver
  still sends complete images. A new surface or crop starts with a full
  copy. Shaped, per-pixel alpha and color-keyed windows use full copies.
  If both buffers are busy, the next release triggers a full repaint.
- An owned popup is not a D3D child plane. The display driver sends the real
  `GW_OWNER` chain through generation-checked window identities, including
  across processes. WSD groups visible owners and popups in AppKit, detaches
  them on minimize and restores only previously visible popups. It lowers
  owned topmost dialogs with their fullscreen owner when switching apps.
  Window position, process and title never imply ownership. Unowned topmost
  windows retain their usual behavior.

### Wine menus, progress and dialog style

The FEX display host uses AppKit, not an extra Wine menu window. Native
menus, progress panels and system fonts are built into this runtime. They
are not FEX preferences. A shared profile can keep its standard Wine
troubleshooting choices without disabling these FEX features. The runner
advertises `fex.native-menus.v1`, `fex.native-progress.v1` and
`fex.native-font.v1` independently and only with the matching display, plan
and guest images. Rebuild both sides, not just the Swift app or `wsd`.

- The menu bar follows the active window or its Win32 owner. The guest
  supplies snapshots from shared patches 0107/0112; AppKit displays their
  titles, shortcuts and icons. Opening a menu asks the window thread to
  run `WM_INITMENUPOPUP`. The command comes from that thread's own snapshot.
  Popups and supported combo lists use the same renderer. An owner-drawn
  popup can fall back to Wine. Menu tracking releases cursor capture.
- Wineboot uses FineWine's icon and the localized text of its own wait
  dialog in a native progress panel. Shell `IProgressDialog` updates and
  cancellation use the same panel. The classic dialog is the fallback if
  the display host cannot confirm presentation.
  A missing capability, timeout or disconnect must not count as success.
  A normal graphical launch does **not** turn off wineboot's wait window.
- `fex.appearance.v1` controls the Windows system palette, not whether
  AppKit windows exist. FineWineCore uses the same Mac colors and theme as
  the ARM build. It imports changes at launch, including returning managed
  colors to Wine when disabled. A legacy untracked palette is not claimed
  until the user launches with the setting off, then on. Font and DPI
  repairs alone do not reapply a previously managed palette.
  With Mac appearance on, the runner asks guest GDI to keep standard gray
  smoothing on default-quality scalable fonts even when a small-size `gasp`
  range discourages it. This does not rewrite the prefix's smoothing values,
  select another face, or override disabled smoothing, ClearType or explicit
  font qualities. `fex-x64-settings.py` checks the actual 96-DPI DIB pixels.
  The 0137 projection selects the system font for Wine's own templates and
  builtins, not the game's private dialogs. `SFNS.ttf` is optional, read
  from the system binding, and never distributed in the bundle.
- `fex.native-controls.v1` adds the shared 0103/0111 AppKit drawing path to
  the same appearance preference. Classic and v6 Wine controls request only
  the part, state, dimensions and DPI on a cache miss. WSD draws offscreen;
  guest text, hit testing and focus stay in Wine. Oversize parts (>2 MiB),
  a missing capability and incomplete replies fall back to Wine drawing.
  This is independent of macOS window hosting and is not an interactive
  AppKit overlay. Check the renderer and both ends of the pixel transport
  with `tests/winemac/fex-controls.sh /prepared/wsd`, then exercise a real
  guest with `tests/runtime/fex-x64-native-ui.py "$RT" --controls --fonts`.
- Cursor hiding is client-local. A background window, title bar, covered
  view or inactive Space cannot own it. Relative capture additionally needs
  a real clip or fullscreen request; hiding alone is not confinement.

- `fex.native-alerts.v1` and `fex.native-files.v1` use shared Wine 0103
  and 0056 for supported messages and file requests. A matching Wine build
  also adapts 0132–0136 for shell operations, About, add-on requests, crash
  reports and shutdown. Decisions still come from the user. The AppKit file panel
  is confined to the active C: drive and any explicitly shared Downloads.
  It cannot authorize new host folders. Text and filters come from the
  application and Wine's translated resources, not title matching.
- `fex.native-color.v1` covers ordinary RGB selection, not every Win32 flag.
  Hook/template requests and custom palettes stay with Wine. A displayed
  panel that closes or loses its owner is cancelled, never auto-confirmed.
- `fex.native-font-picker.v1` is the ordinary `ChooseFontW`/`ChooseFontA`
  screen-font subset of Wine 0109, not the `fex.native-font.v1` substitution.
  The panel accepts an initial LOGFONT and point limits; unsupported effects,
  hooks and templates stay in Wine. After the panel is shown a cancellation or
  lost owner never reopens a second dialog. An invalid or lossy ANSI result is
  not committed. Add `--font-picker` to `fex-x64-native-ui.py` to exercise
  both orderings. Confirm 12 pt in the first run and 18 pt in the second,
  then cancel the owned panel each time. Require both WSD presentation records
  (`owned=0`, `owned=1`) and the probe’s PASS, not just an exit status.
- `fex.native-tray.v1` maps Explorer's standard `pNotifyIcon` and `pCleanupIcons`
  to macOS menu-bar status items. Reuses FineWine 0017's button and sizing;
  no matching by size, title or executable. Hidden items, separate owners,
  deletion, disconnect and legacy/version-4 callbacks are connection-local.
  The Win32 standalone tray is the fallback if initial presentation fails.
- `fex.native-dock-progress.v1` carries per-window `ITaskbarList3` progress.
  It is not a claim of tray notifications or arbitrary icon overlays.

These are independent, built-in bridges, not troubleshooting switches. They
do not imply that every older guest has the extended dialog call sites,
that custom controls are native or that every IME is supported.

The **Command Prompt** tool starts Wine's bundled x64 GUI console with
`C:\windows\system32\cmd.exe /d` in `C:\`. It accepts keyboard input in a
normal WSD window. Direct `launch --path` calls to cmd.exe still use the
redirected, non-graphical path. `run-file` is only for outside installers
or programs; it refuses files in any runner's private state tree.

`fex.compatibility-options.v1` exposes three existing settings in Advanced
and the program environment picker. Only `0` and `1` are accepted. Command
shortcut translation and retaining camera rows apply to WSD only; the
camera override is effective only for Space mode. Dual-stack IPv4 socket
handling applies to the guest Unix Wine layer. No generic `FINEWINE_*`
forwarding is enabled. Program overrides win over the prefix.

`fex.file-memory-options.v1` adds two Wine settings to the existing
Advanced, program and command editors. Both use the shared `0058` policy;
the AMD64 Wine guest reads them in Unix ntdll, not the native display host.
The runner verifies the plan, launch scripts, Unix ntdll and PE kernelbase
before advertising this capability. An older runtime keeps saved settings
without treating them as custom Windows environment variables.

- `WINE_DISABLE_SFN=1` stops Wine from generating and resolving synthetic
  8.3 aliases. Real 8.3 filenames and the original long names still work.
- `WINE_RAM_REPORTING_BIAS` subtracts an integer number of MiB from the
  reported physical memory. Valid values are `0`–`1048576` in decimal,
  without padding or a sign. This does not allocate or limit RAM. Wine
  reports at least one physical page; the load calculation uses page counts
  before rounding the percentage.

An explicit `0` or an empty value resets a prefix setting for one program.
To test both settings with AMD64 parent and child processes in a disposable
prefix, run `python3 -IB tests/runtime/fex-x64-file-memory.py ROOT --work NEW_DIRECTORY`.
The test compares Win32 and NT results and reuses the same file across launches.

For installed programs, **Browse** and **Show in Finder** use the verified
C: of the stopped guest, not a `drive_c` beside its metadata. A command may
also select a local EXE or supported MSI. Saving rechecks the original entry
and destination; selecting a file does not grant access to its parent folder.
An accessible complete snapshot of a prefix on a disconnected disk can be
restored as a new prefix from Settings. It cannot overwrite the offline original.

### Renderer activity and performance

`fex.shader-overlay.v1` requires matching WSD, launcher plan and instrumented
native DXMT. The stock graphics package is not sufficient. A private, per-run
48-byte file carries five atomic counters between the native processes. It is
outside the guest mounts. `finewine.shaderoverlay.DualDev` isolates live
changes from the regular app's `finewine.shaderoverlay`. The shared Cocoa
capsule uses the eligible front root, not a guessed title or HWND. Its counts
cover the launch session, not an individual window. Compact tracks real AIR
translation; detailed can also show pipeline work. These are not estimates
of Metal's private driver cache or the game's own progress UI.

`dxmt/0008` caches independent D3D12 CS/VS/PS translations in the prefix
shader database. It still validates shader parameters and creates the PSO.
Linked shaders take the original path. This is **not** an MTLBinaryArchive.
Cold creation of a single pipeline can cost more; measure repeated batches
separately. The compilation toggle controls Metal concurrency, not a game's
configuration files.

`fex.dxmt-recipes.v1` and `fex.pipeline-archive.v1` together support local
background preparation. Both the global background preference and the
prefix's archive must be enabled. The native renderer can capture eligible
compute/render descriptors and their binary libraries into the private UUID
state. The idle worker checks the driver, OS, GPU and prefix ownership, then
verifies Metal archive-only lookups before publishing. These are not portable
MSL lists. Enabling iCloud sharing alone does not record or upload them.

WSD can use one otherwise idle display tick to encode a late D3D frame. It
still waits for GPU reads to finish before releasing the buffer. Neptune
tracks each serial until it has been released and retired, including unshown
mailbox replacements. Compare `fence wait` with `pacing wait` and WSD's
`queue`, `acquire` and arrival gap records. None alone measures GPU duration.

```sh
# All runners receive the exact same AMD64 executable per task. No Rosetta.
python3 -IB tests/runtime/fex-x64-bench.py --arm "$ARM_RT" --fex "$BASE_RT" \
  --candidate "$RT" --tasks cost d3d11 d3d12 frames --frames 240 --hitch \
  --rounds 2 --overlay off --work "$(mktemp -d)/compare"
python3 -IB tests/test-lkd-ntsync.py --runs 12
python3 -IB tests/runtime/mm-watch.py --pairs 15
```

The first test uses offscreen readback, not game FPS. Keep the desktop
visible for [actual presentation checks](../../runtime-extras/mac-host/README.md).
See the [baseline and limitations](../../docs/fex-darwin-parity.md).

### Embedded WebView2 on Darwin FEX

`shared-wine.py` applies shared kernelbase patches 0015/0191, then
`abi12/0007-embedded-webview-compilers.patch` and `abi12/0011-webview-gpu-process.patch`
under `patches/fex-darwin`. The browser
must load `msedge_elf.dll` and have the exact `--embedded-browser-webview=1`
switch. A `--type=` child (including a renderer) is left alone. The runner
does not append another set of switches.

- The embedded browser keeps its dedicated GPU process unless the application
  explicitly supplies `--in-process-gpu`. Neptune passes the full child HWND
  to the driver; a worker may present to a child owned by its direct creator,
  not to a foreign top-level slot. WSD still verifies the root generation and
  keeps buffers, input and acknowledgements on their own connections. We merge
  `ForceSWDCompWhenDCompFallbackRequired` into the last `--disable-features=`
  list without duplicating the feature or dropping other entries.
- **Only the FEX embedded-browser defaults** add
  `--js-flags=--disable-optimizing-compilers`. An existing `--js-flags`
  switch, including a bare, empty or quoted value, is preserved without
  adding another. This asks V8 to disable optimizing compilers, not baseline
  compilation or WebAssembly. It is **not** `--jitless`, a general FEX JIT
  fix or a policy for native Wine, CEF or standalone browsers.
- In the Windows browser process, `FINEWINE_CHROMIUM_FLAGS=none` opts out of
  **all** defaults. A custom list replaces them, including the fallback feature,
  not the application's original arguments. An empty value uses the defaults;
  a value of 256 or more UTF-16 code units suppresses injection. The runner
  does not forward this variable or `WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS`
  from the host shell. With `fex.chromium-defaults.v1`, the prefix and program
  editors can select only `none` or an empty value (use defaults). The last
  explicit program value overrides the prefix. Arbitrary flag strings are
  rejected; the plan carries a Boolean, not a browser command line. WebView2, not FineWine, passes switches to renderers.

### Other shared behavior

- FineWine FEX patches 0008 (compact block records) and 0019 (instruction
  decode length) are applied directly to the Darwin build. `fastX87`,
  `checkRewrittenCode` and `translateSingleBlocks` come from the existing
  performance settings. The existing diagnostics panel also passes `debugLogging`
  or an explicit Wine channel list, e.g. `fixme-all,trace+service,trace+loaddll`.
  Keep logs private. Other Wine backend options do not automatically apply.
- The Darwin runner uses LKD syscalls, not FEX's Linux thunk ABI. The
  `patches/fex-darwin/core` series runs before compiling FEXCore. It treats
  `0F 3E` and `0F 3F` as invalid guest instructions, without fetching a
  private thunk payload or interpreting a guest address as a host pointer.
  The shared suite tests the Windows exception code, fault RIP and resumed
  arithmetic for both encodings and a standard `UD2` control.
- Graphics uses AMD64 D3D11, optional D3D12 and DXGI → Neptune → native
  arm64 DXMT → Metal. No x86-32 or hybrid PE fallback. The experimental
  D3D12 path currently reports feature level 11_1 and shader model 6.0.
  A D3D12 device is not evidence of feature level 12_0, SM6.6 or ray tracing.
  CPU-visible buffers use Neptune's synchronised mapping fallback when native
  heap import is unavailable. Do not infer game support from a successful
  probe or from a launcher with its DX11 option unchecked.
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

### Package, settings and browser arguments

```sh
"$RT/runner.py" hello
python3 -IB scripts/fex-x64/verify-images.py --graphics "$RT"
for test in tests/test-fex-x64-*.py tests/runtime/fex-x64-cross-test.py; do
    if [ "$test" = tests/test-fex-x64-vtest-fence.py ]; then
        python3 -IB "$test" "$RT/graphics/bin/virgl_test_server" \
            "$RT/graphics/libexec/virgl_render_server" || exit 1
        continue
    fi
    FEX_X64_TEST_ROOT="$RT" FINEWINE_RUNNER_PLAN="$RT/bin/FineWineRunnerPlan" \
        python3 -IB "$test" || exit 1
done
python3 -IB tests/runtime/fex-x64-webview-flags.py "$RT" --work "$(mktemp -d)/flags"
python3 -IB tests/runtime/fex-x64-settings.py "$RT" --work "$(mktemp -d)/settings"
python3 -IB tests/runtime/fex-x64-msi.py "$RT" --work "$(mktemp -d)/msi"
python3 -IB tests/runtime/fex-x64-tray.py "$RT" --work "$(mktemp -d)/tray"
python3 -IB tests/runtime/fex-x64-dock.py "$RT" --work "$(mktemp -d)/dock"
# Local Metal, after building the FineWineCore debug objects:
python3 -IB tests/runtime/fex-x64-shader-prep.py "$RT" --work "$(mktemp -d)/prep"
```

`FINEWINE_RUNNER_PLAN` enables the native locale-policy cases, including a
redirected `HOME`. The headless WebView2 probe builds its own AMD64
`msedge_elf.dll`, mock browser and controller in a disposable prefix. Expect
`fex-x64-webview-flags: PASS (29/29)` and exit code zero. It checks both
`GetCommandLineW` and `GetCommandLineA` after import or late loading, including
renderer/GPU and non-WebView controls, explicit GPU selection, quoting, feature-list
merging and overrides. It does **not** start WebView2, prove that a renderer
accepted a V8 flag, measure performance or verify presentation.

#### Optional offline WebView2 probe

To distinguish a page crash from a shutdown error, supply an x64 fixed-version
WebView2 Runtime and an SDK with `ICoreWebView2Environment8`. No Microsoft
binaries are distributed by this test. With `SDK` pointing to the SDK's
`build/native/include` and LLVM-MinGW on `PATH`, build the host:

```sh
x86_64-w64-mingw32-clang++ -std=c++17 -fms-extensions -municode -static \
    -isystem "$SDK" -O2 -Wall -Wextra -Werror tests/runtime/fex-x64-webview.cpp \
    -o fex-x64-webview.exe -lole32 -luuid -luser32
```

In a **network-isolated, disposable** x64 prefix, put this executable and the
SDK's x64 `WebView2Loader.dll` in `C:\OfflineWV`. Put the clean fixed-version
runtime there under `Runtime\` (directly containing `msedgewebview2.exe`).
Do not use a browser profile or an existing application directory. The probe
requires a fresh `Profile\` and creates it itself. With the same private `HOME`
and `P` naming that prefix's metadata directory:

```sh
"$RT/runner.py" launch --prefix "$P" --target x64 \
    --path 'C:\OfflineWV\fex-x64-webview.exe' --arg chart --arg 2 --arg 5 --wait tree
```

Modes are `plain`, `canvas`, `chart`, `list` and `soak`; the numbers select rounds
and seconds after the first heartbeat. Pages use `NavigateToString` without
external assets. A passing `page-loop` verifies navigation and JavaScript
progress, not pixels. Check `ProcessFailed`, `renderer_AV`, renderer exits
and `BrowserProcessExited` separately. A missing or abnormal browser exit
fails the final summary even when all pages progressed normally. A browser
`0x80000003` after `Close` is not a renderer `0xc0000005` during navigation.

For a single-document test use `--arg soak --arg 1 --arg 330`. This mode
accepts 2–90 seconds for a quick check or 300–900 for a longer run. Keep the
page visible. It requires exactly one observable renderer, a successful empty
WebAssembly-module validation and advancing animation frames. The host also
checks the navigation, the process handles and the close event. JS frame
counts are not proof of Metal presentation. Compare the WSD attach/detach
records separately. A clean exit by an overlapping GPU helper with the prior
worker still alive does not by itself prove a presenter restart.

For an existing complete capture, run
`python3 -IB tests/runtime/fex-x64-webview-lifecycle.py LOG --result RESULT.json`.
Exit 0 means a passing observed lifecycle, 1 a failure, 2 incomplete evidence
and 3 recovered presentation. A launcher without WebView process callbacks
can establish presentation only, not normal browser process exit.

#### Windows locale

To check Windows rather than just the launch plan, use a **new disposable**
FEX prefix (`$P` is its metadata directory, with the same private `HOME` as
above). Start with Automatic and no explicit locale overrides:

```sh
probe="$(mktemp -d)/fex-x64-locale.exe"
x86_64-w64-mingw32-gcc -O2 -Wall -Wextra -Werror tests/runtime/fex-x64-locale.c \
    -o "$probe" -ladvapi32
env -u LANG -u LC_ALL "$RT/runner.py" run-file --prefix "$P" --target x64 \
    --file "$probe" --wait tree
# Check actual resource selection, not only the language IDs:
env -u LC_ALL LANG=zh_CN.UTF-8 "$RT/runner.py" run-file --prefix "$P" --target x64 \
    --file "$probe" --arg --translations --wait tree
# After choosing Japanese for non-Unicode programs in that same test prefix:
LANG=fr_CA.UTF-8 LC_ALL=de_DE.UTF-8 "$RT/runner.py" run-file --prefix "$P" --target x64 \
    --file "$probe" --arg 0411 --arg 0411 --arg 0411 --arg 0c0c --arg 932 --wait tree
```

`--translations` checks that Windows picks the Simplified Chinese resource
blocks instead of English in six different installed Wine modules. When
updating a bundle keep the new install’s `wine.inf` timestamp, even if the
INF text did not change. Wine uses it to refresh builtins in existing prefixes.
Do not copy DLLs into a user’s drive to perform the check.

The five expected values are system and user LCIDs, system and user UI
language IDs (hex), then ACP (decimal). The last run checks that manual
selection beats inherited `LC_ALL` without changing the French Canadian UI.
The registry values are diagnostic only. On a Mac with Simplified Chinese
and region China, the corresponding automatic result is `0804 0804 0804 0804 936`.

### Graphics, text and window checks

```sh
python3 -IB tests/runtime/fex-x64-smoke.py "$RT"
# Two new graphical prefixes, including one with obsolete opt-outs.
python3 -IB tests/runtime/fex-x64-native-ui.py "$RT" --fonts --controls
# With a FineWineCore debug build and a display that supports MetalFX:
python3 -IB tests/runtime/fex-x64-live-metalfx.py "$RT"
# Optional: exercise a real wine.inf upgrade on the same temporary UUID.
# OLD_RT must be a trusted FEX build from before native progress support.
python3 -IB tests/runtime/fex-x64-native-ui.py "$RT" --fonts --upgrade-from "$OLD_RT"
python3 -IB tests/runtime/fex-x64-cross.py "$RT"
python3 -IB tests/runtime/fex-x64-display.py "$RT"
python3 -IB tests/runtime/fex-x64-shared.py "$RT" --work "$(mktemp -d)/shared"
python3 -IB tests/runtime/fex-x64-shared.py "$RT" --work "$(mktemp -d)/text" --only-text
python3 -IB tests/runtime/fex-x64-shared.py "$RT" --work "$(mktemp -d)/windows" --only-windows
# With --build-dxmt and an available output device (silent WASAPI data):
python3 -IB tests/runtime/fex-x64-shared.py "$RT" --work "$(mktemp -d)/bridges" --only-bridges
# Full D3D12 suite: --d3d12 build and Apple GPU family 10 support for MinMax.
python3 -IB tests/runtime/fex-x64-shared.py "$RT" --work "$(mktemp -d)/d3d12" --only-d3d12
FINEWINE_TEST_FEX_X64="$RT" FINEWINE_RUN_FEX_X64_TESTS=1 \
    swift test --package-path finewine-app --filter 'DarwinFEXPlanTests|FEXRunnerTests|RunnerTests|RunnerPresentationTests'
# On a --d3d12 build, include the visible D3D12 program through PrefixService:
FINEWINE_TEST_FEX_X64="$RT" FINEWINE_RUN_FEX_X64_TESTS=1 FINEWINE_RUN_FEX_D3D12_TESTS=1 \
    swift test --package-path finewine-app --filter FEXRunnerTests
```

The graphical checks need a visible, unlocked desktop. `--work NEW_DIR` keeps
logs and result records, not prefixes. It is required for shared and optional
for smoke, cross and display. Smoke checks live images of the main process,
child, `services.exe`, `winedevice.exe` and FEX-hosted Unix
mappings. The SCM-loaded test driver must first acquire, contend for and release
a guarded mutex, then return an actual 20-byte buffered IOCTL reply and stop.
Smoke also tests GDI, D3D11 shader execution and pixel readback, real compositor
events, CJK, UTF-8 arguments, full DWORD exit codes and simultaneous isolated
prefixes. Cross deliberately collides two clients' window slots and requires
new visible frames after a move, followed by detach before host destruction.
Display changes the same disposable prefix repeatedly and compares Windows
mode, work area, DPI, camera inset and refresh rate with Cocoa's primary screen.
Its three-mode checks require `fex.fullscreen.v1`; the reported geometry alone
does not prove a native Space transition.

`--only-text` checks GDI, DirectWrite, GDI+ and RichEdit, including offscreen
glyph comparisons and visible child repaints with changing backgrounds and
color keys. `--only-windows` checks layered and owned windows, cross-process
popup minimize/restore and window edges. The edge checks read Win32 client
DCs. WSD parent traces and DC pixels do not prove final on-screen composition.

`--only-bridges` includes a D3D11 input-layout probe with seven GPU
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
calibration are not provided.

For `d3d12-minmax`, `--only-d3d12` requires **nine GPU readback results**:
linear, MINIMUM and MAXIMUM on each of static DXIL (mips 0–3), heap DXBC
and static DXBC (both mip 0). A standalone `d3d12-minmax: ok` can hide a
skipped DXIL path. The suite does not count a skip or duplicate as a pass.

The DX12 suite also requests **FL11_1** explicitly for
`fex-x64-d3d12-resize`. It reuses one device across three windows, six
swapchains and six resizes, validating 42 frames, two opposite corner samples
per frame, completion fences and WSD buffer attachments at both sizes. This
is not a screen capture. Invoking the probe directly without `--fl11-1`
requires FL12_0; it will not silently downgrade an unsupported request.

For the separate, windowless event-order regression run:

```sh
python3 -IB tests/runtime/fex-x64-frame-order.py "$RT" --work "$(mktemp -d)/order"
```

An optional `--baseline` must be a pre-ordering runner. In an extended WSD
session the window server returns the most recent SET_FRAME sequence on each
native correction. Wine retains a newer move or size independently, including
while a correction is queued on a window thread. It still accepts subsequent
native edits. The sequence is not a frame counter for rendering, a timer or
an acknowledgement fence; a legacy peer keeps its original message layout.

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

### Executive work items, token queries, cross-host drivers and KMDF

Pass `--driver-fixtures` to `build.py` to keep the AMD64 test binaries in
`$RT/driver-fixtures/{notify,work-items,token}`. For KMDF, set `WDF_SRC` to a local checkout at
`KMDF_WDF_COMMIT` from `finewine-sources.lock` and pass the two provider flags
above. The build additionally produces `$RT/driver-fixtures/kmdf` against the
same Wine object tree. These folders are **not** mounted or installed on a
normal launch. Do not copy them to a game prefix.

```sh
python3 -IB tests/runtime/fex-x64-work-items.py "$RT" \
    --fixtures "$RT/driver-fixtures/work-items" \
    --work "$(mktemp -d)/work-items"
python3 -IB tests/runtime/fex-x64-work-items.py --token "$RT" \
    --fixtures "$RT/driver-fixtures/token" \
    --work "$(mktemp -d)/token"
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
The separate `--token` driver statically imports `SeQueryInformationToken`
(0295). It compares records for the host's own primary token with Wine's
`ZwQueryInformationToken`, checks distinct pool allocations and embedded
SIDs, and tests the session DWORD and error paths. No token contents leave
the driver. This is a Wine consistency check, not a native Windows oracle.
The notification tests
check process and thread lifetimes across two driver hosts, reentrancy, and
image loads/removal. The KMDF tests verify an installed provider by digest,
1.33 binding/unbinding, and 1.15 memory, timer, send, timeout and cancellation.
The harness checks both Windows results and actual callback/module evidence.

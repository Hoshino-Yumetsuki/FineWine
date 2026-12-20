# Steam bridge

The Steam bridge lets a Windows game that FineWine starts from the Mac Steam client use Steam: sign-in, ownership, achievements and the rest of the Steamworks API. It is built into FineWine's runtime by [`scripts/build-steam-bridge.sh`](../../scripts/build-steam-bridge.sh) and switched on only by FineWine's Steam tool.

## How it works

A game reaches Steam through `steam_api64.dll`, which loads Steam's client library for Windows,
`steamclient64.dll`, from the Steam folder in the prefix. On a Mac there is no Windows Steam
behind that library. These parts stand in for it:

| Part | What it does | Where it comes from |
|---|---|---|
| Loader change | When `steamclient64.dll` is loaded, its exports are pointed at `lsteamclient.dll` | [`patches/runtime/0042`](../../patches/runtime/0042-ntdll-point-steam-s-client-library-at-the-bridge-to-the-mac-s-steam.patch) |
| `lsteamclient` | Implements Steam's Windows interfaces on top of the Mac's own `steamclient.dylib`, which talks to the running Steam client. A Windows half (`lsteamclient.dll`) and a Mac half (`lsteamclient.so`) | Valve's, from Proton, with the files in [`lsteamclient/`](lsteamclient) over it |
| `steam.exe` | Starts the game: tells it where Steam's client library is (registry), then runs it | [`steam-helper/`](steam-helper), a port of Proton's helper |
| `overlay-shim.dylib` | Helps Steam's own overlay library, which the bridge loads into the game: starts its Metal hooks and keeps input from the game while the overlay is open | [`overlay-shim/`](overlay-shim), from NotProton |

Valve's own Windows client files (`steamclient64.dll`, `tier0_s64.dll`, `vstdlib_s64.dll`) are
needed in the prefix as well. They are Valve's, are not in this repository or in the runtime,
and are fetched from Valve on the user's Mac.

FineWine does not patch the Steam client. Steam only offers compatibility tools on a Mac when
[NotProton](https://github.com/NotProtonNot/NotProton) or
[Bridgeplay](https://github.com/raymondchins/Bridgeplay) has switched that on; FineWine's tool
sits beside theirs.

## What is in this folder

| Folder | Contents |
|---|---|
| `lsteamclient/` | Files laid over Valve's `lsteamclient` tree, which is downloaded at the commit [`finewine-sources.lock`](../../finewine-sources.lock) names (`STEAM_BRIDGE_PROTON_COMMIT`) and checked against a digest. See below. |
| `steam-helper/` | The sources of `steam.exe`, with JsonCpp. |
| `overlay-shim/` | The overlay helper, one Objective-C file. |

`lsteamclient/` holds:

- `steamclient_main.c`, `unixlib.cpp` and `unix_steam_input_manual.cpp`, which replace Valve's files of the same name: NotProton's Mac changes on top of Valve's code, merged forward when the lock moves to a newer Valve commit ([doc 52](../../docs/project-information/52-proton-11.0-3-update.md)).
- `serialized005.patch` and `steamworks_sdk_165x/isteamnetworkingsocketsserialized.h`, FineWine's `ISteamNetworkingSocketsSerialized005`.
- `window32.patch`, FineWine's own: for 32-bit games, the Mac half's one 32-bit pointer type adds the base of the game's memory window (Wine runtime patch 0043). The 32-bit Windows half is installed as `lib/steam-bridge/wine/i386-windows/lsteamclient.dll`, with a link to the Mac half in `aarch64-unix` beside it, where Wine looks for it.

The NotProton parts were taken from NotProton at commit `42c1a9174d2a742cfdfe7808d76d133417d441dc`, where they are the macOS ports of Valve's code. `overlay-shim/` is unchanged from there, and so is `steam-helper/` apart from `ec_exit_thunks.c`, FineWine's, which gives `steam.exe` the ARM64EC exit thunks clang leaves out ([doc 61](../../docs/project-information/61-steam-bridge-exit-thunks.md)).

## Building

```bash
./scripts/build-steam-bridge.sh          # all: fetch, place, build, install
./scripts/build-steam-bridge.sh <step>   # fetch | place | build | install
```

It needs the runtime's Wine tree (`scripts/build-finewine-runtime.sh` up to `build`, and `package` for the install step); `build-finewine-runtime.sh` runs it for you unless `STEAM_BRIDGE=0`. It builds:

- `lsteamclient.dll` for ARM64 and x64 programs, and for 32-bit programs when Wine has a 32-bit side;
- `lsteamclient.so` for the Mac side;
- `steam.exe` as an x64 program (it loads Steam's x64 library itself);
- the overlay helper;

and installs them into `build/finewine-runtime/lib/steam-bridge`.

## The bridge across a VM (`lib/steam-bridge/vm`)

For a game whose prefix runs on a runner (a Seemless VM), FineWine's Steam tool shows the game's
Mac folder to Windows with the runner's `play` and starts it through a guest helper, while a Mac
proxy makes its Steam calls over a runner channel (`SteamPlay+Runner.swift`, Seemless
`docs/spikes/finewine-runner.md` §2A.9 and §2A.11). Its sources are in [`vm/`](vm/) (rebuilt
2026-12-20; the first bridge's sources were lost, and its protocol is not this one).
`build-steam-bridge.sh build` builds it with `vm/build.sh` and llvm-mingw (pinned in
`finewine-sources.lock`, downloaded by `fetch`; `LLVM_MINGW=<folder>` uses another copy), and
`install` puts it in the runtime's `lib/steam-bridge/vm`:

- `fwsteam-proxy` + `ntdll.so` (`vm/proxy/`, Mac): loads the runtime's own `lsteamclient.so`
  (so both must come from the same build: the call table's hash is checked at both ends) with a
  small `ntdll.so` in place of Wine's, and makes each call the guest sends with it;
- `fwsteam-send` (`vm/send/`, Mac): sends `guest/` over the `files` channel;
- `fwsteam.exe` (`vm/helper/`, Windows on ARM): with no arguments it installs itself in
  `C:\FineWine\steam` and receives `guest/` (`fwsteam-copy.json` records it); with
  `--port … --appid … -- game.exe` it sets up Steam's registry keys (`ActiveProcess`: `pid`,
  `SteamClientDll64`, `SteamClientDll`, `SteamPath`, `Universe`), Steam's events and window,
  starts the game in a job that allows breakaway (`CREATE_BREAKAWAY_FROM_JOB`, which Ubisoft's
  starter uses), carries every game process's calls between its pipe and the channel, and exits
  with the game's code once the job is empty;
- `guest/steamclient64.dll` and `guest/steamclient.dll` (`vm/standin/`, x64 and 32-bit): Valve's
  lsteamclient Windows half, built with llvm-mingw, with its unix calls sent to the helper's pipe
  (`standin/main.patch`, `standin/fws_standin.c`). The 32-bit one is for programs such as
  Ubisoft's `UbisoftGameLauncher.exe`.

How a call travels (`vm/protocol.h`): the stand-in sends the call's params; the proxy makes the
call with them, and when the Mac half reads memory of the game it asks for that page (FETCH,
16 KiB, mapped in on the fault), then sends back the bytes the call changed (STORE) and the
result. A 64-bit game's pointers are moved into arenas in the proxy; a 32-bit game gets a 4 GB
window at a multiple of 4 GB, which `lsteamclient.so`'s wow64 thunks use (the `__wine_wow_window_base`
of runtime patch 0043). The guest is untrusted: the proxy takes only interface handles, buffers,
callback tokens and result pairs it gave out, params of the exact size, at most 20000 calls a
second, and refuses calls whose arguments it cannot carry across (server lists, networking
messages, `char **` lists: 125 of 6568, listed when the proxy ends).

Each game process gets a worker of its own in the proxy (`fwsteam-proxy --worker`, forked when
the guest opens a connection, ended when it closes): its own `lsteamclient.so` and Mac Steam
client library, as each Windows process has its own `steamclient64.dll`. Sharing one broke Rainbow
Six Siege: Ubisoft's starter holds pipe 1 and user 1, the game then got pipe 2, and it passes
pipe and user the wrong way round (`GetISteamUser(user, pipe)`), which only works while both are 1
("CreateFn failed for SteamUser020 User"). The proxy always logs each connection's first 300
calls and every failure with the start of their params (`--verbose`: every call).

Tests without a VM: `vm/test/run.sh build/steam-bridge/out/vm build/finewine-runtime/lib/steam-bridge/wine/lsteamclient.so`
(Steam running here): `fwsteam-send` against a fake receiver, and the proxy against the Mac's
Steam as a 64-bit and a 32-bit game (app 480): interfaces, SteamID, app id, a returned buffer,
made-up handles refused.

`finewine-app/scripts/build-app.sh` warns when the runtime it bundles has no `vm/`
(`REQUIRE_STEAM_VM_BRIDGE=1` makes that fatal). A new build changes the bridge's fingerprint, so
FineWine puts the guest files into the VM again on the next Play.

## Limits

- **Bridge across a VM:** checked in the VM with `vm/test/steamcheck.c` (2026-12-20: a 64-bit and
  a 32-bit program get SteamClient020, a pipe, the user, SteamID, app id and country through
  `fwsteam.exe` and the proxy), with a game's own `steam_api64.dll` (`vm/test/apicheck.c`:
  SteamAPI_Init, SteamUser020, SteamID) and with Rainbow Six Siege (Ubisoft's 32-bit starter and
  the game both start Steam and get the user). Siege itself still cannot run on Windows on ARM:
  its boot chain ends in `sen_launcher.exe`, which needs Ubisoft Anti-Cheat's service and kernel
  driver (`sen_driver.sys`), and both are x64 only; Windows on ARM cannot load x64 kernel drivers.
  Two lessons from the first VM run:
  the guest's channel reads must never be cancelled (bytes arriving then were lost, so the
  install failed with "nothing arrived"), and Proton's interface allocator, which borrows the
  real `steamclient64.dll`'s `.data`, must not run in a stand-in that *is* that DLL (it wrote
  over its own vtables; `standin/main.patch` gives it a pool of its own). The Steam overlay cannot draw into a game in a VM; the proxy turns it off.
  Calls listed as refused when the proxy ends return as failed in the game.

- 32-bit games: FineWine's Steam settings describe the tool as for 64-bit games. A 32-bit `lsteamclient.dll` is built and loads in a 32-bit program, but has not been tried with a real game started from Steam ([doc 52](../../docs/project-information/52-proton-11.0-3-update.md)).
- The Steam overlay is untested with this runtime. The helper for it is built and passed to the game, as NotProton does for CrossOver's ARM64 Wine.
- Valve Anti-Cheat does not work through this bridge, as on Proton.

## Licences

Most of these parts are **not** under this repository's GPL-3.0-or-later:

| Part | Licence |
|---|---|
| `lsteamclient/` and Valve's tree it is laid over | Steamworks SDK licence: [`lsteamclient/LICENSE`](lsteamclient/LICENSE) |
| `steam-helper/steam.cpp`, `posix_compat.h`, `dlfcn.h`, `Makefile.in` | BSD 3-Clause, Valve Corporation: [`steam-helper/LICENSE`](steam-helper/LICENSE) |
| `steam-helper/jsoncpp.cpp`, `steam-helper/json/` | JsonCpp: public domain or MIT, as their headers say |
| `overlay-shim/` | GPL-3.0, from NotProton (the same licence as this repository) |
| `vm/` | GPL-3.0-or-later; the stand-ins built from it contain Valve's lsteamclient (Steamworks SDK licence) and Wine headers (LGPL-2.1-or-later), whose texts go beside them (`lib/steam-bridge/vm/LICENSE.*`) |

`steam.exe` is compiled against Steamworks SDK headers (Steamworks SDK licence), OpenVR
headers (BSD 3-Clause) and Wine headers (LGPL-2.1-or-later). The built files carry both licence
texts beside them in the runtime (`lib/steam-bridge/LICENSE.*`).

## Credits

- **[Valve](https://github.com/ValveSoftware/Proton)** — `lsteamclient` and the Steam helper,
  from Proton.
- **[NotProton](https://github.com/NotProtonNot/NotProton)** by NotProtonNot and its
  contributors — the macOS ports used here, and the work of enabling Steam Play in the Mac
  client that this depends on.
- **[Bridgeplay](https://github.com/raymondchins/Bridgeplay)** by Raymond Chin — the fork that
  showed the same bridge on Wine builds other than CrossOver's.

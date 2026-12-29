# 65. Driver host lifetime and WDF binding

> **Status (2026-12-29):** Standalone Wine on Apple Silicon, macOS 27.2.
> [0273](#0273-launcher-result) reached shader compilation in Wuthering Waves
> but exited before login both with and without Wine debug channels.
> Both drivers initialized and stopped after about 30 seconds in the traced
> run. Sustained protection and gameplay remain unverified.
> The default runtime does not include KMDF. Self-built driver tests and the
> [development command](#running-a-prepared-workspace) use a separate local
> provider and runtime. The manual UI runs use their own isolated harness.

## What changed for a driver that imports `wdfldr.sys`?

Before runtime patch `0211`, a call to `WdfVersionBind` could succeed even if
there was no framework on the machine. The loader returned one global buffer
and the same array of unimplemented functions for every client. In the
ARM64 and i386 controls that happened in all eight negative cases, including
a missing component and a registry string with an embedded NUL. A trace with
one successful bind and no calls into the array is therefore inconclusive.

The standalone loader now looks for a `Service` value below
`HKLM\System\CurrentControlSet\Control\Wdf\Kmdf\<component>\Versions`.
It tries `major\minor\build`, `major\minor`, `major`, then the base key. A
missing key or value permits fallback; a malformed value does not. This is
the selection scheme used here, not a claim about all Windows releases.
**A prefix without a usable provider may now fail earlier.** Adding a key
alone is insufficient: the service must load, register a library and supply
working client callbacks. No change is made to the CrossOver patch sets.

In DWProton Wine `635747b5530b`, `loader/wine.inf.in` includes `ControlWdf`
in `BaseInstall` and maps `KmdfLibrary` major version 1 to `Wdf01000`.
The default service installation sections including ARM64 and AMD64 set
`StartType=3` (demand start). Separately, `AddService` passes `0x800`
(`SPSVCINST_STARTSERVICE`): SetupAPI attempts `StartServiceW` during
installation. That call is not a persistent auto-start setting, and its
return value is not checked by `add_service` in this Wine revision.
`dlls/wdfldr.sys/wdfldr_main.c` resolves the
service, calls `ZwLoadDriver` if needed, checks library registration and
calls `LibraryRegisterClient`. Its `WdfVersionBind` reports a component
load failure as `STATUS_DLL_INIT_FAILED`, whereas the standalone loader
preserves the lookup status. Compare the failing stage, not just the final
error number.

The provider in `dlls/wdf01000.sys/main.c` returns shared globals and a
placeholder table. The only explicitly populated slot (201) is a no-op.
A 1.15 client describing a 444-entry table does not necessarily call every
entry, but a successful bind does not establish usable framework services.
The standalone runtime contains the loader, not this provider or its default
mapping. The optional source-built framework used in tests is separate.

The DWProton `11.0-19` to `11.0-20` release comparison is distinct from
that older WDF work. The pinned Wine trees (`880eb110e0c4` to `635747b5530b`)
differ only in `dlls/kernel32/{kernel32.spec,thread.c}` and two headers.
Commit `55af83a` adds four thread-profiling exports returning
`ERROR_CALL_NOT_IMPLEMENTED`. The release's `proton` script changes its
prefix version, not the driver path. FineWine already covers these export
names in `0222`. The release note about 4.0 is not evidence of a new ACE
driver or KMDF implementation.

### Scope of the DWProton comparison

The `11.0-20` distribution (`7ded21b10521`) points its `wine` submodule at
`635747b5530b`. In `proton`, the two title-specific list entries at lines
1503 and 1630 select `noopwr` and `noxalia`. These affect a Vulkan option
and the default use of Xalia, not framework registration. `Makefile.in:1068`
also applies the distribution's sorted `patches/wine` overlays. The two at
this pin touch `ntdll/unix/env.c` (a title-specific Linux environment change)
and `win32u/d3dkmt.c` (graphics model selection), not the driver modules.
Against `11.0-19` (`6be1ef82b5e3`), the other distribution changes are a
changelog entry and a mirror workflow. The comparison used pinned objects,
not every historical release: the local Wine history was shallow (670 reachable
commits), and some blobs were unavailable for a distribution-wide search.

| Layer | Evidence at the Wine pin | Standalone decision |
|---|---|---|
| Service and module lifetime | `0092957` uses the service name in the driver extension; `0fd1c9d` reports loaded modules to the server. | Check the actual host and module list. The standalone series already has driver module tracking, open-file and completion lifetime work. |
| Device properties and buffers | `71a9518` handles `DevicePropertyContainerID`; `0550176` retains section views used by MDLs. | Both trees cover the same 18 property cases here. Standalone already keeps views alive and adds partial MDLs. This does not imply hardware DMA support. |
| Framework loader | `cd7d160` and `7242bc1` implement component lookup and library registration. `WdfVersionUnbind` is a success-only C stub, and class binding is stubbed. | Use the local registration, rollback and unbind paths. Class extensions remain unsupported. |
| Framework provider | `df96638` and `ecc81be` register the provider and fill slot 201 in a shared 1,024-slot array. | Do not treat the array as a KMDF implementation. Exercise the separately built WDF provider instead. |
| Declarations versus execution | `231a2fb` exports `MmCopyMemory` but reports zero bytes and `STATUS_NOT_IMPLEMENTED`. | A non-stub `.spec` line alone is not a behavioral test. |

The standalone selector takes a subset of `patches/ARM` followed by
`patches/runtime`. It does not apply the x64 CrossOver series. That series,
the Linux launcher's per-title options and Wine's public driver APIs are
not interchangeable. The [import comparison](#request-metadata-and-wmi-provider-ids)
below uses the standalone runtime and the two source-built provider images,
not a third-party application's private call graph.

In a separate fresh-prefix experiment on ARM64, i386 and AMD64, a self-built
1.25 client requested `KmdfLibrary`. Without a mapping it got
`STATUS_OBJECT_NAME_NOT_FOUND` (`0xc0000034`), `sc start` returned 2, and
neither the provider nor the client remained in the module list. With a
major-version mapping to the self-built provider in that disposable prefix,
the same client image (SHA-256 checked) bound, called the last table entry
and unbound successfully. This isolates a dependency of the test client.
The historical bind counter did not identify the component or version.

### First-install controls with a native framework

A fresh `0232` prefix and the same self-built ARM64 KMDF 1.15 client
produced three different results. These tests changed only private runtime
copies and used Wine's usual `wineboot --init` before any server keepalive.

| Runtime copy | Result on a cold client start |
| --- | --- |
| Unmodified, no provider or mapping | Lookup failed with `0xc0000034`; SCM reported Win32 2. |
| Major-version mapping and demand-start service, native provider placed among Wine builtins | Selection reached depth 1, but the image was absent in the prefix. Image load and bind returned `0xc0000142`; SCM reported 1114. |
| Same service and mapping, explicit `CopyFiles` to the drivers directory | The installed PE matched the input. Two cold starts each reached registration, bind, memory and timer checks, explicit unbind and host exit zero. |

`dlls/setupapi/fakedll.c:read_file` checks for Wine builtin or placeholder
signatures. The separate source-built framework is a native PE. An INF file
copy from the runtime data directory preserves those bytes. The AMD64
framework with its matching AMD64 client also passed two cold starts in a
separate prefix. One copy does **not** supply both architectures.

A fourth ARM64 copy added the upstream `0x800` flag. The framework registered
and reached `RUNNING` during installation without a client. After the private
server exited, the fresh SCM showed `STOPPED` with `ERROR_SERVICE_NEVER_STARTED`
(1077), as it did without that flag. Each of two cold client starts registered
the provider again. Installation-time startup was unnecessary for these
clients. These experiments do not test updates of existing prefixes or
justify replacing an existing service, mapping or driver.

To repeat the explicit-copy case, use the [optional KMDF build](../../scripts/README.md#optional-kmdf-build-and-client-check)
and append `--inf-install` to `kmdf-checks.sh`. The fixture uses the native
ARM64 install section of the standalone runtime even when the PE being
copied is AMD64. The extra section runs after `BaseInstall`. The script
only creates the **client** with `sc create`; the test would fail if
`wineboot` did not provision the provider.

### Fresh prefix provisioning and update

`DefaultInstall.ntarm64` is not a first-run hook. In this Wine tree,
`programs/wineboot/wineboot.c:update_wineprefix` also selects it on forced
updates. When `AddService` finds an existing service, `dlls/setupapi/install.c:add_service`
can change its type and binary path even with the `NOCLOBBER` flags for
other fields. The private INF experiment above is therefore not the default
installation recipe.

The [developer tool](../../scripts/README.md#new-kmdf-developer-prefix) creates
a new workspace instead. It checks the trusted build's digest, PE architecture,
native subsystem and loader registration import before starting Wine. After
ordinary initialization it checks the installed kernel, loader and `ntdll`,
rejects existing framework files, service or version keys, and creates the
file exclusively. Only this new prefix gets the service and major-version
mapping. Setup does not patch the provider or change any runtime files.

On private `0243`, the [fresh-install check](../../tests/runtime/kmdf-checks.sh)
used separate ARM64 and AMD64 builds of the 1.33 provider with matching 1.15
clients. Each started cold before and after a forced update. Both cycles
selected the service at depth 1, bound it, delivered one request, timed out
one and cancelled one. The observer checked the service configuration and
`STOPPED`/1077 in a fresh SCM, then held the client host handle through STOP
and checked exit zero. The installed provider still matched the input after
update. In the separate manual control, lookup without a mapping returned
`0xc0000034`; the later exact-version mapping selected depth 3.

A separate disposable prefix held a disabled, non-driver service with the
same name, a different binary path and mapping, and an unrelated file. A
forced update with the unmodified runtime preserved all three. The tool
refused the existing output and a directory inside that prefix. This is not
an upgrade or migration test for a different Wine build. Nothing here bundles
KMDF, establishes native kernel protection or explains the client exit on
`0240`.

## Wuthering Waves: which dependency was missing?

With `0221` and the launcher graphics and client libraries from the local
3.5.2 comparison build, the official Kuro launcher displayed the game page.
After **Enter Game**, the first `ACE-CORE` entry thread requested
`KmdfLibrary` 1.15.0, minimum minor 15, 444 functions. The service lookup
and `DriverEntry` both returned `STATUS_OBJECT_NAME_NOT_FOUND`. The SCM
reported the driver stopped with Win32 error 2. The short-lived user-mode
protection service had already reported running. This is evidence of a
missing framework dependency on this build, not an explanation of the
older `13-131078-288` dialog or proof that protection is active.

### Loading the open-source framework

The [optional build](../../scripts/README.md#optional-kmdf-build-and-client-check) compiles the Microsoft KMDF 1.33 sources with the MIT support files from TUR. This is a separate experimental build, not a Microsoft-distributed or signed Windows binary. In disposable prefixes, both AMD64 and ARM64 builds rejected the unmapped 1.15 client. After mapping the service, each client created a framework driver, verified allocated memory and a copy from an offset, ran its unload callback, unbound and repeated the cycle. These checks use the public 1.15 table, not the partial test provider described below.

The lifecycle check holds a handle to the group's running `winedevice` process **before** stopping the client. The kernel service's PID field is not the host PID. On each of two cycles per architecture, the same process handle signaled exit with code zero. Both `QueryServiceStatus` and `QueryServiceStatusEx` reported the client and provider running before STOP and stopped without errors afterwards. Both images disappeared from the module lists. Through `0229` this test covered a non-PnP memory client. The [timer extension](#ordinary-executive-timers) adds a control device and a child timer.

The game's AMD64 executable and its two ARM64 `ACE-CORE` drivers run in different architectures. With `0224` and an AMD64 framework, the service was found but the driver host could not load it (`0xc0000142`, Win32 1114). With the ARM64 framework, both registrations, binds and driver entry points returned success. The client displayed the Chinese agreement and reached shader compilation. In four observed launches both driver services stopped after 30.1–30.4 seconds with Win32 exit code zero. About 51 seconds after **Enter Game**, the ACE security dialog reported `13-131078-288` and the client exited before login. An entry-point return value and a transient running state do not establish sustained protection.

### Device security and execution levels

`0225` replaces the path that ignored device security. A protected empty DACL denies user data access. The caller's granted mask follows the CREATE request even when the caller asks for `MAXIMUM_ALLOWED`. Class configuration under `Control\Class\{GUID}` can override type, characteristics, exclusivity and the DACL. Unsupported descriptors fail rather than silently losing policy. This uses Wine's token model, not a host OS isolation boundary. See [device SDDL](https://learn.microsoft.com/en-us/windows-hardware/drivers/kernel/sddl-for-device-objects) and [class overrides](https://learn.microsoft.com/en-us/windows-hardware/drivers/kernel/setting-device-object-registry-properties-during-installation).

`0226` tracks [execution levels](https://learn.microsoft.com/en-us/windows-hardware/drivers/kernel/managing-hardware-priorities) on each driver-host thread, including while it services a different thread's IRP. `driver-scheduler.c` checks nested lock restoration, APC state, timer and queued callbacks and processor broadcasts. Logical levels do not mask physical interrupts. Neither compatibility gap alone identifies the cause of the game error.

With both changes installed, the game displayed its photosensitivity warning. The two services ran for 33.3 and 33.1 seconds respectively before stopping. The same `13-131078-288` dialog appeared before login.

`0227` corrects a separate unit mismatch: `KeQueryInterruptTime` returned milliseconds instead of 100 ns intervals. The independent clock test compares the driver's tick count and increment with the interrupt clock and compares `ExQueryTimerResolution` with Wine's NT timer intervals. On macOS the difference between the continuous and awake clocks supplies the shared sleep bias.

`0228` restricts [driver file creation](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/ntddk/nf-ntddk-iocreatefileex) to ordinary opens. An empty driver context is valid, including the pre-1607 layout. The host cannot route an open through a particular volume filter, associate it with a transaction or honor special I/O manager options. It now fails these requests before touching the file instead of silently opening a different target.

The first `0228` run reached the Kuro logo and shader compilation. Both drivers returned success from `DriverEntry`, then the SCM reported both stopped with exit code zero. Sampling was irregular and does not establish improved lifetime. The client again showed `13-131078-288` and returned to the launcher before login. The [ACE troubleshooting guide](https://gamesafe.qq.com/article/1178.shtml) lists other codes, not this one. The 30-second waits in Wine's service controller bound acquisition of the control mutex; they are not a lifetime limit on a running driver.

A stricter intermediate build also rejected `IO_NO_PARAMETER_CHECKING` (`0x100`) with `STATUS_NOT_SUPPORTED` in both hosts. This flag describes the [source of the parameters](https://learn.microsoft.com/en-us/windows-hardware/drivers/kernel/previousmode). The buffers are local to the driver host. The final file path accepts this flag without changing the caller's token, file permissions or sharing rules. The same self-built driver checks both an allowed read and a conflicting write with the flag set.

With that change the final `0228` run produced no driver file-create warnings. Both framework registrations, binds and `DriverEntry` calls returned zero. The read-only SCM observer measured 30.9 and 30.7 seconds from the first `RUNNING` sample to the first `STOPPED` sample, with Win32 and service-specific exit codes zero. The client displayed the Kuro logo and shader compilation, then `13-131078-288` and exited before login. The file-option regression is resolved, but the cause of the security dialog is not established. Wine runs these drivers in user-mode hosts; successful startup does not demonstrate Windows kernel protection.

### 0232: launcher only, before Enter Game

One launch of the official launcher used a disposable copy of the installed files, the `0232` runtime and the same self-built ARM64 provider with its exact 1.15.0 mapping. It used a fresh user profile, no previous launcher cache, no host drive mapping and restricted access to host files. Wine's optional Mono download was declined during offline preparation. The emulator's optional hypervisor-bit hiding was not requested for this launch. These differences make this **not** a controlled comparison with `0228`.

The launcher opened. Seven **host-window snapshots** between 22.0 and 121.2 seconds after invocation were byte-identical and white. No **Enter Game** control or error dialog appeared in those images, and the test did not click anything in the launcher. A [host snapshot can omit a cross-process browser layer](64-embedded-browser-presentation.md#how-to-distinguish-rendering-from-presentation). There was no independent measurement of that layer here, so the images do not establish that the page appeared blank on screen.

The test requested shutdown at 121.4 seconds; the private server exited. The trace contained 22 parsed events, no WDF events and no identified ACE driver entries. The single failed entry was Wine's `winebth` (`0xc00000e5`, Win32 1359), also seen in unrelated tests. The four SCM termination records followed the requested shutdown. This run neither tested the in-game driver lifecycle nor reproduced or ruled out `13-131078-288`.

### 0232: Enter Game with and without the framework

A later test used two fresh prefixes, each with its own copy of the runtime
from the installed 3.5.2 development build. Both copies matched all 44
pinned runtime files. Each had the same game distribution, without prior
accounts, launcher caches or saves. The copies included the 86 resource
packs and signatures listed under `Client/Saved/Resources` in the game
manifest. The launcher displayed the game page in both tests. Each used
the already installed resource tier and **Enter Game** twice, with no change
to the DX11 option. The second attempt reused that test's launcher.

| Prefix | Driver observations on both attempts | Dialog captured on repeat |
| --- | --- | --- |
| Packaged `0232` | The first ARM64 ACE-CORE driver requested `KmdfLibrary` 1.15.0 (444 entries). Lookup and `DriverEntry` returned `0xc0000034`; the SCM reported `STOPPED`, Win32 2. No provider was selected. | `1-1720-1000015145` — unable to load the driver. |
| `0232` plus the [first-install fixture](#first-install-controls-with-a-native-framework) | Both ARM64 drivers selected the major-version mapping. Framework registration, bind and both entry points returned zero. Both services reached `RUNNING` and then stopped. | `13-131078-288` — security component malfunction, about 49 seconds after **Enter Game**. |

The two runs with the framework also displayed a network error before the
client exited. No agreement or login was completed. These were sandboxed
runs; the network error's cause and any connection to the service stops
are unknown. The packaged runtime and the user's existing prefixes were
not provisioned with the experimental framework.

The `0231` control traces narrow the shutdown order. From `RUNNING` to
`STOP_PENDING` the two drivers took 30.043 and 30.040 seconds on the first
attempt, 30.033 and 30.038 on the repeat. All four `unload-call` events
reported `unload request`, not `host shutdown`. Both exit fields were zero
at `STOPPED`, 30.184–30.193 seconds after `RUNNING`. Only **after** each
driver stopped did the SCM request shutdown of its host. The provider's
unload reason was `host shutdown`. No `scm-stop-request` or `scm-stop-result`
was observed for the drivers. The trace distinguishes these paths, not
who requested the unload or why. Successful binding resolved the initial
lookup failure in this comparison, not the later security error.

### Network limits of the 0232 comparison

Both game prefixes ran under a test sandbox that denied outbound loopback
connections. This was a test restriction, not a default in the packaged
runtime. Separate ARM64 and AMD64 programs reproduced its effect on `0232`:

| Loopback policy for the probes | [Socket pair](../../tests/runtime/socketpair.c) | Local WinHTTP GET |
| --- | --- | --- |
| Deny, as in the game tests | `connect` failed with `WSAEACCES` (10013) | Cannot connect (12029) |
| Allow only the test servers' ports | Same failure on the ephemeral port | HTTP 200, expected body |
| Allow loopback | All 40 pairs passed per architecture | HTTP 200, expected body |

`localhost` resolved in every case. Reaching a fixed HTTP endpoint therefore
was not enough to verify that a process could open a socket pair to itself.
The denial happened before the peer-port check covered by `0021`.

With the test endpoints reachable, eight WinHTTP traces across both
architectures and two self-signed certificates (EC and RSA) showed a successful
Schannel handshake followed by `netconn_verify_cert` rejecting the untrusted
issuer (12045). The error path in `dlls/winhttp/net.c` returned the broader
secure channel error (12157) to the caller. Only the independent native
client with the matching certificate trusted in memory received HTTPS 200.
No system trust settings changed. These were localhost probes, not traces of
the game. They do not identify the game's network stack or explain the driver
stops or either security dialog.

### 0233: Enter Game with the same experimental framework

The [partial MDL change](#partial-io-buffers) did **not** resolve the startup
failure. A private `0233` runtime used the same self-built ARM64 provider,
major-version mapping and loopback restriction as the framework-enabled
`0232` test. Neither the installed `0232` app nor the base `0233` runtime
contains the provider. Of 44 pinned files, only the two kernel images and
their two import libraries differed between the base runtimes.

A fresh copy used the publisher's manifests, not the previous launcher's
cache. All 704 versioned launcher files matched their checksums. All 905
game resources matched their listed sizes; 260 binaries and signatures
also matched their checksums. The launcher recognized the installed resource
tier. Both attempts used **Enter Game** with DX11 unchecked. The second
used the same launcher and prefix as the first.

| Attempt | `RUNNING` → `STOP_PENDING` | `RUNNING` → `STOPPED` | Network / security dialogs captured after entry |
| --- | --- | --- | --- |
| First | 31.216 / 31.146 s | 31.368 / 31.296 s | ~34 / ~71 s |
| Repeat | 30.049 / 30.042 s | 30.205 / 30.191 s | ~14 / ~52 s |

Each pair is in driver entry order. All four native client image loads
matched ARM64 PE headers. On each load, registration, binding and
`DriverEntry` succeeded. Each client unloaded by `unload request` and
reported both exit fields as zero. The SCM requested host shutdown only
after `STOPPED`; the provider unloaded by `host shutdown`. No client SCM
STOP request or reply was recorded. The reduced log contained 118 driver
and 58 selected loader events with no gaps or unparsed records in those
channels. It does not identify the unload requester.

Both attempts showed the network warning and then `13-131078-288` before
login. The times above are window observations, not exact onset times.
The dialog captures succeeded, but the capture guard rejected the large
game windows. No agreement was observed or accepted, and no account was
used. The network restriction remains a confounder. These tests do not
show whether the client used either new MDL function, what caused the
security error, or whether kernel protection was active.

### Did the client encounter the loopback restriction?

Yes. A **separate** fresh `0233` test used the same sandbox and experimental
framework, with a temporary counter in the test copy of `wineserver`.
It counted only synchronous returns of `EPERM` or `EACCES` from the host
`connect()` path for loopback stream sockets, including IPv4-mapped IPv6.
It preserved the original error. The counter recorded a tick, Wine process
ID and sequence number, not addresses, ports or payloads. It was not added
to the runtime patches or the installed app.

An offline socket-pair control initially failed at `bind` (10013) and
produced no count: that profile also denied inbound traffic. With binding
permitted but outbound traffic still denied, the same ARM64 probe and an
AMD64 build each failed at `connect` (10013) and recorded exactly one
event. The game sandbox did not change.

In one official startup, all 23 records matched executable loads in the
distribution manifests. The counter did not reach its 512-event limit.

| Executable group | Refused loopback stream connections |
| --- | ---: |
| Four launcher processes before **Enter Game** | 8 |
| Main game process after **Enter Game** | 13 |
| One other game process after **Enter Game** | 2 |
| The two driver hosts | 0 |

The network warning and `13-131078-288` recurred. Both drivers again reached
`RUNNING` and entered `STOP_PENDING` about 30 seconds later. The count
establishes that the restriction affected the game process, not what it
was trying to reach. It does not count asynchronous completion errors or
prove that the denied calls caused either dialog or the driver stops.
A useful next comparison needs loopback **isolated from host services**;
removing the blanket denial on a shared host would expose unrelated services.

### 0233 with isolated loopback

**The security error still occurred.** A fresh private `0233` test reached
shader compilation twice after the startup agreement. Both times UE4 reported
a fatal error. On the last attempt, `13-131078-288` appeared while the UE4
crash dialog was still open. Its message and code matched the earlier
restricted test pixel for pixel, excluding the identifier.

The launcher used the same installed resource tier, unchanged DX11 option
and experimental ARM64 framework as the preceding comparison. Times below
are observations after **Enter Game**, not timestamps of the underlying faults.

| Attempt | What the client displayed |
| --- | --- |
| First | The required agreement appeared. The client returned to the launcher before confirmation. |
| Second | Confirmed that agreement once at 19.15 s. Shader compilation was visible at 24.10 s and the UE4 crash dialog at 33.70 s. The launcher reappeared at 40.13 s. |
| Third | No further agreement. Shader compilation at 15.90 s, the same UE4 crash dialog at 23.73 s and the security error at 49.21 s. Both dialogs were present at the same time. The launcher reappeared at 53.83 s. |

The last two attempts each generated a new `CrashContext.runtime-xml`.
Both recorded `Unhandled Exception`, `0xe06d7363` (Microsoft C++ exception),
`D3D11`, and neither an assert nor an ensure. The reports did not identify
the throwing component. The `Compiling shaders… 24` indicator was FineWine's
pipeline activity overlay, not a UE4 error or a count of failed shaders.
The order of the dialogs does not establish whether either failure caused
the other. No account was used and none of the attempts reached login or
demonstrated protection.

#### What the network comparison allowed

Only a disposable foreground Wine server could connect to an exclusive
pool of 128 reserved IPv4 loopback endpoints. A connection required a live
listener owned by the same Wine process, including its creation time. The
client sandbox retained its general loopback denial. The controller held
each reservation through server exit, without recycling it. This changes
bind, reuse and listener lifetime semantics; it is **not** a runtime patch.

With the pool disabled the [socket-pair probe](../../tests/runtime/socketpair.c)
failed at `connect` (10013) on ARM64 and AMD64. With it enabled, 40 pairs
per architecture exchanged data. Five negative attempts were refused,
including an unrelated test listener, an unstarted listener, a different
process and a closed listener. Exhaustion did not fall back to another
port. The unrelated test listener received no connections.

The official session recorded 70 same-process attempts returning pending,
including 12, 11 and 11 from the main client. These are **not** confirmed
data transfers. Two other attempts were blocked, one from the main client
on each post-agreement run. Both occurred in the log between `RUNNING` and
`STOP_PENDING`; none of the socket events came from the driver hosts. The
282 records were contiguous, with no pool exhaustion or immediate connection
failure for a matched listener. These counts and the earlier passive denial
counter measure different events. They do not identify the purpose of the
blocked requests or connect them to either error.

#### Driver lifetime with the test listeners

These intervals start at each driver's own `RUNNING` event, **not** at the
launcher click. Pairs are in driver entry order.

| Attempt | `RUNNING` → `STOP_PENDING` | `RUNNING` → `STOPPED` |
| --- | --- | --- |
| First | 74.529 / 68.446 s | 74.684 / 68.600 s |
| Second | 30.052 / 30.056 s | 30.205 / 30.208 s |
| Third | 30.045 / 30.043 s | 30.200 / 30.198 s |

All six ARM64 client loads requested KMDF 1.15.0 (444 functions) and
selected the major-version mapping. Registration, binding and `DriverEntry`
succeeded. Each client unloaded by `unload request` and reached `STOPPED`
with both exit codes zero before the SCM requested host shutdown. All six
provider unloads reported `host shutdown`. No client SCM STOP request or
result was recorded. The four termination records at final session shutdown
concerned other services. The reduced trace contained 166 driver and 80
selected loader events with no omitted or unmatched records. These traces
show the shutdown path, not who initiated the unload or why.

#### Independent controls for the UE4 error

Two x64 controls used a separate offline prefix on the unmodified private
`0233` runtime, without the experimental framework or listener pool.

* The [Microsoft ABI test](../../tests/runtime/msvc-exceptions.cpp) ran on
  the main thread and a worker. Each caught 64 typed throws, including 32
  rethrows, checked destructor order and caught a derived exception from
  built-in `msvcp140` by base reference. Both `what()` calls returned the
  expected text. The trace recorded 97 C++ dispatches per thread, all
  handled. A first-chance `0xe06d7363` alone is therefore not a crash.
  This first control used only `__CxxFrameHandler3` (FH3), verified in the
  compiler's unwind records. It did not exercise FH4 or identify which
  handler the client used.
* The [offscreen D3D11 test](../../tests/runtime/bench-frames.c) compiled
  one vertex shader and 32 pixel shader variants, created the shaders and
  drew and read back 100 frames through DXMT. The sandbox prevented opening
  DXMT's on-disk shader cache. This was a rendering check, not a cache or
  game performance measurement.

Neither control reproduced the unhandled exception. They do not cover the
client's specific shaders, exception paths or interaction with other modules.

### 0234: x64 FH4 exception handling

Wine rejected the basic block transformation (BBT) bit in an FH4 function
header before reaching the code that reads the optional field. This made
`__CxxFrameHandler4` skip a matching catch. The pinned DWProton Wine tree
(`635747b5530b`) had the same check. [Patch 0234](../../patches/runtime/0234-msvcrt-fh4-bbt.patch)
is a FineWine fix in `dlls/msvcrt/handler4.c`, shared by `vcruntime140_1.dll`
and `ucrtbase.dll`. It also decodes the five-byte compact integer instead
of advancing five bytes and returning zero.

In a separate offline prefix, we compared matching builds of both DLLs
before and after the change. Each [x64 caller](../../tests/runtime/msvc-fh4.cpp)
ran the same four [assembly frames](../../tests/runtime/msvc-fh4.S) on the
main thread and a worker. Each frame surrounded a compiler-generated
`throw int` with a typed catch. A second, outer FH3 catch detected misses
and checked the payload. The executable bytes stayed the same across the
comparison. The results were identical for both DLL exports:

| FH4 function header | Before | After |
|---|---|---|
| Plain (`0x38`) | FH4 caught it | FH4 caught it |
| BBT (`0x3c`), one-byte field | Fell through to FH3 | FH4 caught it, decoded `0x1` |
| BBT (`0x3c`), five-byte field | Fell through to FH3 | FH4 caught it, decoded `0x92345678` |
| Reserved bit (`0xb8`) | Rejected, FH3 caught it | Rejected, FH3 caught it |

Both FH4 probes went from exit code `6` (the two BBT cases failed) to `0`.
The SEH trace confirmed the field values, which do not themselves affect
catch selection. A separate UBSan check of the integer reader used 19
values at eight alignments and checked cursor movement. The original reader
failed 48 of 152 cases, all five-byte values; the new one passed all 152.
The original FH3 test handled all 194 dispatches in both builds.

The [test builder](../../tests/runtime/build-msvc-exceptions.sh) uses Wine
headers and the x64 Microsoft ABI. With FEX, Clang, `llvm-readobj`,
`llvm-dlltool` and `lld-link`, the runtime smoke test runs all three probes
against the built-in DLLs. No customer code or experimental driver framework
is needed. **These tests do not identify the client's exception handler or
establish a cause for either the UE4 crash or the security error.**

### 0237 and 0233: launcher waiting before game entry

**Neither runtime reached Enter Game in this comparison.** Both displayed the
publisher's game page, with **高清** (HD) selected and **等待中** (Waiting) on
the main button. The installed resource descriptors listed common and UHD
packs at version 4.0.0. The displayed package sizes were blank. No resource
download, update, agreement or account action was taken.

| Runtime and setup | Last observed waiting, seconds after launcher start | Wine module load records |
| --- | ---: | ---: |
| `0237`, first normal launch in the test prefix | 260.15 | 1,064 |
| `0237`, same prefix with installer version and paths restored | 390.24 | 922 |
| `0233`, separate fresh control | 271.32 | 1,036 |

The second run added only `DisplayVersion`, `InstallPath` and `LauncherPath`
from the isolated installer record. It reused the first launcher profile, so
this was not a single-variable test of registry lookup. Both runtime copies
used the same experimental ARM64 framework, DXMT, loopback restriction and
inbound IP denial. Each had a separate copy of the same 1,621 distribution
and installation files. All 704 launcher checksums, 905 game file sizes and
260 game binary and signature checksums matched. No profile, login data or
launcher cache was imported. The earlier listener experiment was not used.

All three traces contained 22 driver events and 14 selected loader events
with matching counts by stage and outcome. None showed a game executable,
`Wdf01000.sys` load or WDF request. Each session ended by a scoped shutdown.
The waiting state also occurs without `0234`–`0237`. These runs did not test
whether the earlier crash or security error would recur. The [next comparison
with system networking](#0237-with-system-networking-and-installed-uhd) reached
the game.

One earlier launcher-only setup attempt incorrectly retained the `wineboot`
DLL overrides for `mscoree` and `mshtml`. Wine could not load the managed
`System.Runtime.dll` and reported `0xe0434352`. Restoring the normal application
settings let the launcher load. That setup error is excluded from the table
and is distinct from the earlier UE4 exception `0xe06d7363`.

### 0237 with system networking and installed UHD

**The launcher recognized the installed game. Both attempts loaded the client
and returned to the launcher.** No login or gameplay was observed.

The pack descriptors and resource lists are under the game directory, not
beside the launcher executable. The 905 entries in `LocalGameResources.json`
matched the union of 795 common and 110 UHD entries by path, size and listed
digest. This compares the lists, not the contents of every game file.

Three fresh private `0237` prefixes used the same 1,621 files, DXMT and
experimental ARM64 framework. None imported a launcher profile. With the
test network restrictions, both the game shortcut and the no-argument
launcher still displayed **等待中** at 149.24 and 259.20 seconds respectively.
In the latter run Wine resolved the bundle configuration path and returned
a valid file handle, but the launcher still showed no package sizes.

The next no-argument run kept file access scoped but used system networking,
including loopback, with no test-specific network rules or listener helpers.
At 34.14 seconds the launcher showed **极致 · 已安装** (UHD, installed) and
sizes for the other tiers. It initially selected **高清** (HD) and offered
a download. Selecting the installed UHD row changed the action to **进入游戏**
(Enter Game). No download, repair or update was selected. After both attempts,
all 905 installed files retained their inode, size and modification time;
none of the 110 HD-only payload paths existed. The network change restored
resource discovery in this comparison. It does not isolate a particular
network rule or explain the subsequent client exits.

Both attempts used the same launcher session, leaving the DX11 option
unchecked. The trace recorded two game and two client image loads. Each
attempt had two KMDF 1.15.0 requests for 444 entries. All four framework
registrations, binds and client `DriverEntry` calls returned zero.

| Attempt | `RUNNING` → `STOP_PENDING` (s) | `RUNNING` → `STOPPED` (s) |
| --- | --- | --- |
| First | 30.079 / 30.042 | 30.231 / 30.194 |
| Repeat | 30.069 / 30.062 | 30.221 / 30.213 |

Each pair is in driver entry order. All four client unloads were recorded as
`unload request`, with no SCM STOP request and both exit fields zero. The
trace had 118 driver events, 58 selected loader events and 1,888 module records,
with no reported gaps or unparsed records in those channels. The repeat
captured a single black game-window frame before the launcher returned. No
new UE4 crash directory was found in the test game copy. The observations
neither identify the exit cause nor rule out a missed dialog. Successful
binding is not evidence of Windows kernel protection.

### 0240 with process-status tracing

[0240](../../patches/runtime/0240-server-process-status.patch) adds an opt-in
server stderr trace. Only `FINEWINE_PROCESS_STATUS=1` in the server environment
enables it. The trace records a tick count, Windows process and parent IDs, a
stage and a full 32-bit status, without process names, arguments, paths or
handles. `self-request` and `external-request` describe the requested status;
a request can repeat or differ from the final result. The `exit` record is
emitted after the last thread has supplied the process exit code. The patch
changes neither the server protocol nor termination behavior.

The private `0240` run kept system networking and the installed UHD tier.
All 905 installed files retained their inode, size and modification time.
No HD-only payload was present.
The first attempt left the DX11 option unchecked; the second checked it. Both
loaded `dxgi` and `d3d11`. This compares a launcher option, not two confirmed
rendering backends.

| Attempt | Game image load to exit (s) | Client image load to exit (s) | Last driver host exit to client exit (s) | On-screen result |
| --- | ---: | ---: | ---: | --- |
| DX11 option unchecked | 58.748 | 58.557 | 19.851 | Four black-frame samples, then a visible return to the launcher |
| DX11 option checked | 51.178 | 50.940 | 16.442 | Six black-frame samples; no return to the launcher was observed |

The application trace contained 115 process-status records, including 48
exits. In each attempt the client requested its own termination with status
`0xDEADC0DE` and exited with that status. Its parent wrapper then did the same.
A self-request identifies the target and caller as the same process, not the
component that made the request. PIDs were reused on the second attempt, so
the comparison uses the image lifetime and parent as well as the PID.
Two driver hosts per attempt had successful framework binds and driver
entry, passed through
`STOP_PENDING` and `STOPPED`, and exited with status zero. The first recorded
client termination request followed the last driver host exit by 19.765 s in
the first attempt and 16.377 s in the second. The ordering and exit codes do
not establish why either process exited or whether driver shutdown contributed.
No login or gameplay was observed, and the traces do not establish application
acceptance or Windows kernel protection.

### 0250 launcher comparison

The official launcher recognized the installed UHD tier. Selecting it changed
**Download** to **Enter Game**. We left the DX11 option unchecked. The two
attempts used the same launcher, private prefix, ARM64 provider, application
bundles and `0250` runtime. The test harness gave the launcher and client
separate macOS window identities. This was not a test of the stock menu
bar app. The game and protection binaries were not patched. All 905 listed
resources retained their original file identity, size and modification time
in the copy after both attempts.

| Attempt | Client image to exit | Client image to first driver RUNNING | RUNNING to STOPPED, in entry order | Last STOPPED to client exit |
| --- | ---: | ---: | ---: | ---: |
| First | 208.250 s | 51.512 s | 74.349 / 70.797 s | 82.389 s |
| Same launcher and client app | 56.588 s | 4.733 s | 30.216 / 30.209 s | 21.594 s |

The first launch had a macOS Local Network prompt and long waits. These are
elapsed times, **not** a speed comparison. In each attempt both ARM64 driver
hosts bound `KmdfLibrary` 1.15 (444 functions), completed `DriverEntry`, then
unloaded the clients by `unload request`, not SCM STOP. Both driver exit
fields were zero. The game client and wrapper requested their own termination
and exited with `0xDEADC0DE`. Neither a successful login nor gameplay was
observed. No new UE4 crash directory appeared. A separate helper, not the
game client, exited with `0xC0000005` between attempts.

The unresolved routine log from `0246` included `PsGetProcessWow64Process`,
`ExAcquirePushLockSharedEx` and `ExReleasePushLockSharedEx`. None of those
three lookup failures occurred on `0250`. The logs still include missing
hardware and memory routines, and Wine reported an unimplemented
`NtRaiseHardError(0x50000018, …)` about four to five seconds before the end
of each client run. These observations do not identify the failing check,
the contents of a notification or the reason for termination. No success
value was substituted for missing hardware, firmware or security features.
The two framework images still have 14 absent and 11 spec-stub imports each;
these are static counts, not evidence that a particular path ran.

A separate direct launch of the game wrapper on `0246` was rejected by the
client with a request to use the launcher. Its exit code was 3. In that run
both drivers remained active **after** the client's exit before unloading.
The driver lifetime alone is not an indication of whether a game started.

### 0253 and 0254 launcher comparison

Both isolated manual runs used the same UI bundle with unchanged signatures.
We saw no macOS Local Network prompt this time. On `0254` we saw the
Wuthering Waves title screen with **公告**, **修复** and **登入**. We did not
select **登入**. This does not establish gameplay or normal anti-cheat operation.

| Runtime | Client image to exit | Image to first driver RUNNING | RUNNING to STOPPED, in entry order | Last STOPPED to client exit | Notification to client exit |
| --- | ---: | ---: | ---: | ---: | ---: |
| `0253` | 51.113 s | 3.869 s | 30.208 / 30.206 s | 17.003 s | 5.141 s |
| `0254` | 50.996 s | 3.806 s | 30.210 / 30.185 s | 16.968 s | 5.136 s |

In both runs the two `ACE-CORE` drivers bound KMDF 1.15, returned zero from
`DriverEntry` and unloaded on request. Each host logged one successful local lookup
but no `Begin create` or `Begin control`. Other hosts logged both operations.
On `0254` both hosts published a link successfully. The second host's earlier
`0xc0000035` was a **device name** collision, not a link collision.
Publication does not prove a client opened the device.

In each run the `servicenotify` event and the `NtRaiseHardError(0x50000018, …)`
summary entry agree on time, PID and thread. In both runs `servicenotify`
reported `over-capacity`: `Length` exceeded a nonzero `MaximumLength`, so the
diagnostic refused to read the text. **No code was compared.** The client and
wrapper each requested their own termination and exited with `0xDEADC0DE`.
The timing does not explain the exits.

After each run the `518_1` UHD video `.sig` and `.pak` were missing from the
private copy. The originals passed verification. After shutdown we restored
only those two files in the private copy and verified all 905 entries.
`0254` also left a new `CrashReportClient.ini` but no `Crashes` directory.

### 0255 device open stages

[0255](../../patches/runtime/0255-server-device-open-diagnostics.patch) adds a
read-only `device-open` trace to the server's `open_file_object`. With
`FINEWINE_DEVICE_OPEN=1` at server startup it reports the last stage and
status, not names or data. It leaves access checks, dispatch and driver-local
`open_kernel_device` calls unchanged. A pending `handoff` is not a completed open.

In DWProton Wine `635747b5530b`, `device_open_file` in `server/device.c` queues
CREATE before `server/fd.c` calls `alloc_handle`. FineWine allocates the
handle first, then issues CREATE. [0260](#0260-and-0261-synthetic-checks)
keeps that order but withholds the handle until CREATE succeeds.

**Synthetic checks.** The driver suite passed with tracing on and off.
`device-open` and `driverio` were silent by default. With tracing there were
five unresolved lookups, four access denials at `open`, five at `handle` and
418 pending handoffs. Of 418 CREATE completions, 412 succeeded, four returned
access denied and two returned name not found.

We tested `--kmdf-run --trace --trace-driver-io` only with self-built KMDF
drivers. ARM64 and AMD64 each passed two cold cycles and logged 414 `driverio`
records and four server handoffs.

**Isolated UI.** The same signed app showed the title screen again without a
new privacy prompt. The client exited automatically before login. From the
`04d0` client image to its exit (51.477 s), all processes together logged:

- 73 pending handoffs to hosts `004c` (19) and `00b0` (54), and 73 successful
  CREATE completions. Neither `ACE-CORE` host appeared as a resolved target.
- 60 failed lookups (`0xc0000034`, `host=0000`). Their targets are unknown.
  The client itself accounted for 71 of the handoffs and 35 of the failures.

The `ACE-CORE` RUNNING-to-STOPPED intervals were 30.213 and 30.204 s. The
client exited with `0xDEADC0DE` 17.007 s after the last driver stopped and
5.164 s after the `over-capacity` notification. The diagnostic read no text.
These observations do not explain the exit.

After shutdown we restored the missing `518_1` UHD video `.sig` and `.pak`
only in the private copy. The recheck found 0 changes in 905 entries.

### 0258 launcher result

The isolated manual run used the same signed app. The client started without
a new privacy prompt. **Screen capture failed**, so we cannot tell whether
it reached the title screen. No login or gameplay was verified.

During the 51.023 s from client `04c8` image load to exit, the trace recorded
75 pending handoffs (`004c`: 19, `00b4`: 56), 75 successful CREATE completions
and 60 failed lookups (`0xc0000034`) across all processes. The client itself
accounted for 73 handoffs and 35 failed lookups. Neither `ACE-CORE` host was
a resolved target. The failed lookups do not identify a target.

Both drivers bound KMDF and completed `DriverEntry`. Their RUNNING-to-STOPPED
intervals were 30.217 and 30.198 s. The client requested its own termination
and exited with `0xDEADC0DE` 16.949 s after the last driver stopped and
5.141 s after the `over-capacity` notification. The diagnostic refused to
read the text. These observations do not explain the exit.

After shutdown we restored the two missing `518_1` UHD video files (`.sig`
and `.pak`) only in the private copy. All 905 entries passed verification.

### 0259 launcher result

The official launcher started the installed UHD tier with the DX11 option
unchecked. The same two signed launcher and client apps were reused. No
new Local Network alert was observed. The title screen showed **公告**,
**修复** and **登入**. We did not select **登入** or enter credentials.

- The client ran for **51.136 s** from image load to exit. It requested
  its own termination with `0xDEADC0DE` and exited with that code. The
  `over-capacity` notification preceded exit by 5.147 s. No message text
  was read and no code was matched.
- Both `ACE-CORE` hosts bound the provider, registered a named secure
  device and published a link. The services were RUNNING for 30.233 and
  30.225 s before STOPPED. Both unloaded on request and the hosts exited
  with status zero. The last STOPPED preceded client exit by 17.007 s.
- [0259](../../patches/runtime/0259-server-unresolved-file-namespaces.patch)
  classified a failed lookup by its resolved parent, not by inspecting the
  missing name. The client had 34 missing DOS names and one missing pipe.
  Three DOS misses preceded the first driver start; the other 31 occurred
  about a second apart. No target identity is recorded. These could be
  different names and cannot be attributed to either driver.
- Across all processes during that client lifetime, the server recorded
  77 pending handoffs to two **other** hosts and the trace recorded 77
  successful CREATE completions. Neither `ACE-CORE` host was the target of
  a resolved open, and neither logged a dispatched CREATE or CONTROL.
  This does not exclude other forms of communication or explain the exit.

After shutdown we verified both app signatures and restored the test
runtime. Only the two previously noted video files needed restoring in the
private copy. All 905 entries then matched. No `Crashes` directory appeared.

### 0261 launcher result

We ran the official launcher in the isolated harness. Both app signatures
were unchanged. We saw no new macOS Local Network prompt. Capturing the
launcher window failed (`-3811`). By the next check the client had exited,
so **we could not confirm the title screen**. We did not log in.

- The client requested its own termination and exited with `0xDEADC0DE`
  **50.898 s** after image load, 16.906 s after the last driver stopped and
  5.150 s after the `over-capacity` notification. The diagnostic read no
  message text and compared no code.
- Both `ACE-CORE` drivers bound KMDF, published a link and returned zero
  from `DriverEntry`. Their RUNNING-to-STOPPED intervals were **30.197 s**
  and **30.211 s**, in entry order. Both unloaded on request.
- All 25 `lookup-drive` misses during the client's lifetime came from the
  **first driver host**, just before it reported RUNNING. The client had
  34 `lookup-dos` failures (not drive letters) and one `lookup-pipe`
  failure. All 60 had `host=0000 status=c0000034`.
- Across all processes, 73 pending handoffs went to two other hosts and
  73 CREATE completions succeeded. Neither `ACE-CORE` host was a resolved
  target or logged a dispatched CREATE. The misses do not identify their
  intended targets, and the trace does not explain the exit.

After shutdown we restored only the two `518_1` UHD video files (`.sig`
and `.pak`) in the private game copy. The recheck found 0 changes in 905
entries and no remaining server socket (`socket False`).

### 0264 launcher result

We repeated the isolated launcher test on `0264`, with the installed UHD
assets and the DX11 option unchecked. The two test apps retained the same
paths and signed executables. We observed no new Local Network alert.
Although the launcher could no longer be captured after starting the client,
the **client** showed the title screen, including 公告, 修复 and 登入. We did
not select 登入.

| Client image to exit | RUNNING to STOPPED, in entry order | Last STOPPED to exit | Notification to exit |
| ---: | ---: | ---: | ---: |
| 50.785 s | 30.194 / 30.187 s | 16.782 s | 5.126 s |

Both `ACE-CORE` hosts bound the provider, registered a secure device,
published a link and returned zero from `DriverEntry`. Both unloaded on
request and exited with status zero. The client requested its own exit with
`0xDEADC0DE`. The notification was again `over-capacity`, so the diagnostic
neither read the message text nor compared a code.

The client accounted for 73 of the 75 server handoffs in this interval.
All 75 were to other hosts. As on [0261](#0261-launcher-result), the first
driver host had 25 drive-letter misses, and the client had 34 other DOS
misses and one pipe miss. Neither driver host recorded a CREATE or CONTROL
dispatch. These categories do not identify the missing names or the cause
of termination. The [synthetic fixes](#0262-to-0264-synthetic-checks)
did not eliminate this exit.

After stopping only the private server, we verified both signatures,
restored the original test runtime and checked the installed Wine modules.
We restored the two missing `518_1` video resources only in the private copy.
All 905 entries matched and there was no new `Crashes` directory.

### 0265 launcher result

The final sample with the same signed apps, installed UHD tier and unchecked
DX11 option showed **Compiling shaders**. It did not establish whether the
client later displayed the title screen. There was no new Local Network
alert and no login attempt. The client requested its own termination and
exited with `0xDEADC0DE` **50.808 s** after image load. A service notification
5.138 s before exit again failed the capacity check; no text was read.

Both drivers bound KMDF, completed entry and published links. They unloaded
on request after **30.212 s** and **30.227 s** in RUNNING. Both hosts exited
with status zero. The last STOPPED preceded client exit by 16.689 s. All 73
resolved handoffs went to other hosts. The client had the same 34 non-drive
DOS misses and one pipe miss; the first driver host had 25 drive-letter
misses. The trace cannot tie these misses to an intended target.

After shutdown both signatures and the original private runtime files were
verified. The two video resources were restored only in the private copy;
all 905 entries matched and the private server socket was absent.

### 0266 launcher result

The same signed launcher and client reached the title artwork (announcement
and repair controls visible). No new local network prompt was observed.
The client requested its own exit with `0xDEADC0DE` **51.578 seconds** after
image load. This was not a successful login. Both hosts bound KMDF, published
a link and completed driver entry. They stopped after **30.219 / 30.193 s**.
All 69 driver CREATEs in the client lifetime went to other hosts. The client
again had three early non-drive DOS misses and 31 more at 5.983–36.177 s.
The notification 5.140 s before exit failed the same capacity check.

The isolated log filter compared COM errors only to 704 public class IDs
from Wine headers. None matched the four failed client activations. It
retained no unknown identifiers. The single client `NtLockFile` warning
was the one about a completion context; this is **not** evidence of a
lock conflict or a pending request. The private Wine files were restored.
The same two missing video assets were restored only in the disposable
copy, then all 905 entries and the stopped server were checked.

In a separate offline ARM64 control on `0265`, 22 runs across three fresh
prefixes sampled idling, XInput, WinMM, Raw Input and DirectInput8. During
336.198 s of combined sampling and 1,118 calls there were 284 application
handoffs but no `lookup-dos` misses. Each prefix did have one such miss at
`wineboot` initialization. This rules out reproducing the pattern with
these inputs in this setup; timing alone cannot identify a missing object.

### 0269 launcher result

The unchanged signed launcher and client showed the title artwork, with
announcement and repair controls. No new local network prompt was observed.
The client requested its own exit with `0xDEADC0DE` **51.653 s** after image
load, before login. Both drivers initialized, bound their provider and
published links. They received unload requests, reached STOPPED after
**30.208 / 30.220 s** and their hosts exited zero. There were 67 completed
CREATE requests to other hosts. Neither of those two hosts logged a CREATE
or CONTROL dispatch. The 31 roughly one-second DOS misses following the
three early ones spanned 6.023–36.159 s. The service notification was again
`over-capacity` and its text was not read. The file lock warning disappeared;
this does not show that a completion port was used, nor explain termination.
The signed app identities and Wine files were checked after shutdown and
both missing video resources were restored to the isolated copy only.

### 0273 launcher result

**Not playable in this test.** Both the traced and reduced-logging launches
used the official launcher, installed UHD resources, DX11 unchecked, the
same signed app identities and the same isolated ARM64 provider. Both showed
shader compilation and returned to the launcher without a successful login.
Neither run required another local network permission decision. The private
server was stopped after each observed game exit. The original runtime
files and signed app identities were verified, the two missing UHD video
files were restored only to the private copy, and all 905 resources checked.

On the traced launch, both drivers registered their devices and links,
bound KMDF and finished entry. They unloaded by request after **30.196 and
30.194 s** from RUNNING to STOPPED. Both hosts exited zero. The client
requested its own termination with `0xDEADC0DE`, exiting **50.740 s** after
image load and 16.756 s after the last driver stopped. Of the 73 completed
CREATEs, none was handed to those two hosts. The 31 periodic DOS misses ran
from 5.223 to 35.331 s after image load. The notification 5.139 s before
exit again failed the capacity check, so its text was not read. This is not
a new confirmation of the historical dialog code `13-131078-288`.

In the control run, `WINEDEBUG=-all` disabled Wine channels, device-open
tracing and message comparison were unset, and only the server's process
status counter remained enabled. A child and its parent each requested
and exited with `0xDEADC0DE`, 10 ms apart. With no image names, this run
cannot identify the pair by name or measure driver lifetimes. It confirms
that disabling the extra trace channels did not resolve the visible exit.

**What would change this conclusion?** A successful entry and a running
Wine service describe user-mode host behavior, not Windows kernel protection.
DWProton `11.0-20` adds kernel32 exports; the release note is not evidence
that this particular build, region and architecture are supported. The
[ACE troubleshooting guide](https://gamesafe.qq.com/article/1178.shtml)
has other ARM-related codes, not the historical code above. [Valve's Proton
guidance](https://partner.steamgames.com/doc/steamhardware/proton) distinguishes
user-space support from kernel-space anti-cheat. Neither source diagnoses
this exit. The next useful evidence would be a vendor-supported configuration,
an explanation of the displayed code from the publisher, or a known-good
same-version reference with normal startup and shutdown timings. Do not use
a forced running state as the success criterion.

## 0247 to 0250 driver controls

- [0247](../../patches/runtime/0247-ntoskrnl-process-properties.patch) follows
  DWProton Wine `6ae6052` and `7bd73c1` but queries a referenced process on
  demand, rather than caching its first debug-port state. The Wine return
  value denotes the presence of a debug port; it is not a dereferenceable
  debugger object. The [process fixture](../../tests/runtime/driver-process.c)
  compares its own process and a child created with a debug port against NT
  queries. Each of three client architectures ran against each of three
  driver hosts. Only the 64-bit hosts export the WOW64 query. An ARM64 parent
  also checks the full value for an i386 child.
- [0248](../../patches/runtime/0248-services-track-nested-driver-instances.patch)
  preserves the status of a running nested driver in a second host. Previously
  the first host's STOPPED report overwrote it. The [two-host test](../../tests/runtime/multihost-checks.sh)
  failed three times on `0246` and passed three times on `0248` and once on
  `0250`. It waits for the original host handle to signal exit and verifies
  each instance's unload event independently. A report in `driverinit` is
  still an individual report, not the aggregate returned by the two status
  APIs. No host is kept alive. The change does not merge groups or solve a
  simultaneous managed and nested start of the same service.
- [0249](../../patches/runtime/0249-ntoskrnl-bugcheck-reason-records.patch)
  replaces two always-successful stubs also present in the DWProton pin.
  The [reason record test](../../tests/runtime/driver-bugcheck.c) checks
  registration, duplicate and copied records, racing callers and reuse.
  The driver owns its record. There is no crash dispatch or dump generation.
- [0250](../../patches/runtime/0250-ntoskrnl-executive-push-locks.patch)
  uses Wine SRW locks for ordinary default-flag push locks. The
  [contention test](../../tests/runtime/driver-pushlock.c) checks all four
  reader/writer pairs, try-acquire, wakeup, reuse and the caller's APC state.
  This does not support the private wait-block ABI or an inline native lock
  representation. Both new registration and push-lock tests passed in ARM64,
  i386 and AMD64 hosts on `0250`, with and without driver tracing.

## 0251 to 0254 synthetic checks

- [0251](../../patches/runtime/0251-ntdll-service-notification-diagnostics.patch):
  the [notification probe](../../tests/runtime/service-notification-checks.sh)
  passed 23 calls × 8 modes × 2 architectures (ARM64 and AMD64). Only
  `trace+servicenotify` with a valid `FINEWINE_SERVICE_CODE` enables the
  comparison for service notifications with four parameters and mask 3.
  It logs only a result and rejects unreadable text, invalid lengths and
  messages over 1,024 UTF-16 units. `NtRaiseHardError` still returns
  `STATUS_NOT_IMPLEMENTED` without changing the response.
- [0252](../../patches/runtime/0252-ntoskrnl-audit-parameters.patch): the
  [audit fixture](../../tests/runtime/driver-audit.c) passed 19 parameter tags
  on ARM64, i386 and AMD64. `SeSetAuditParameter` updates one of 32 absolute
  slots, copying fixed values but borrowing GUIDs and valid SIDs. Failure
  preserves the slot. It neither supports self-relative arrays nor emits events.
- [0253](../../patches/runtime/0253-ntoskrnl-driver-io-diagnostics.patch):
  `trace+driverio` separates lookups, request `Begin`, dispatch `Return` and
  IRP `Complete` without logging names, addresses, control codes or payloads.
  A pending return is not a final status. The original suite passed. Running
  the [pointer fixture](../../tests/runtime/driver-pointer.c) with the new
  duplicate-link check on `0253` returned `0xc0000420` from `DriverEntry`:
  the second publication incorrectly reported success.
- [0254](../../patches/runtime/0254-ntoskrnl-device-publication.patch): both
  `IoCreateSymbolicLink` and `IoCreateUnprotectedSymbolicLink` now return
  `STATUS_OBJECT_NAME_COLLISION` on duplicates without changing access checks.
  The fixture reopened the original target and the full driver suite passed.
  The new link deletion trace reports the open for deletion, not removal.

Separately, the `0254` [KMDF CLI checks](../../tests/runtime/kmdf-checks.sh)
passed on ARM64 and AMD64 with self-built clients, including named-target I/O,
timeout and cancellation before and after a `wineboot` update. These were
not the manual launcher runs.

## 0256 to 0258 synthetic checks

- [0256](../../patches/runtime/0256-server-global-dos-device-directory.patch):
  the [security fixture](../../tests/runtime/driver-security.c) could not open
  `\GLOBAL??` on `0255` (`0xc0000034`). The same test passed on `0256`:
  `\GLOBAL??`, `\??`, `\DosDevices` and `\DosDevices\Global` reached the same
  directory and link. Relative writes were denied, and using another alias
  did not bypass an exclusive open.
  This is one DOS device map per prefix, not a per-logon or Unix drive map.
- [0257](../../patches/runtime/0257-ntoskrnl-file-synchronous-flags.patch):
  the [query fixture](../../tests/runtime/driver-query.c) saw five CREATE
  assertion failures (`0xc0000420`) on `0256`. All nine client/host pairs
  passed on `0257`. The host sets `FILE_OBJECT.Flags` from the CREATE options:
  both synchronous modes set `FO_SYNCHRONOUS_IO`, and alertable opens also
  set `FO_ALERTABLE_IO`. Asynchronous opens set neither, even with `SYNCHRONIZE`
  access. The fixture checks the flags at CREATE and on a later query. For an
  existing handle, the host uses `FileModeInformation` if available. A failed
  mode query does not block the reference. Wait and sharing rules are unchanged.
- [0258](../../patches/runtime/0258-server-resolve-device-link-suffixes.patch):
  the extended security fixture got Win32 error 3 opening `OrchardFixed` on
  `0256`. On `0257` the [pointer fixture](../../tests/runtime/driver-pointer.c)
  got `0xc000003a` on a same-host open through a link to a child. Both passed
  on `0258`. CREATE now receives the path from the innermost link outward,
  followed by the caller's suffix. For example, `\MiXeD\Ω` plus `\Leaf`
  reaches the driver as `\MiXeD\Ω\Leaf`. The driver still rejects `\leaf`;
  writes remain denied. Only live managed devices accept these suffixes.
  Non-file lookups remain exact and local opens cannot cross hosts.

**Protocol 1004** returns the resolved UTF-16 name in `open_kernel_device`,
not just a length: the name need not occur in the caller's input. The pointer
fixture forces a retry with a name longer than 256 bytes. The short reply
allocates no handle and dispatches no CREATE; the retry delivers one CREATE.
Queued opens still copy the name into the asynchronous request.

On `0258` the full driver suite passed with tracing on and off (274 lines
per `runner.log`). Both runs covered ARM64, i386 and AMD64: nine query pairs
and three pointer hosts. The traced run logged 499 pending handoffs and 499
CREATE completions; `device-open` and `driverio` were silent by default.
Separately, `--kmdf-run --trace --trace-driver-io` passed two cold KMDF cycles
each on ARM64 and AMD64 with self-built drivers, not the game.

## 0259 controls and test identity

The [security fixture](../../tests/runtime/driver-security.c) requested three
nonexistent names. Each failed with `ERROR_FILE_NOT_FOUND` before and after
`0259`. The [trace check](../../tests/runtime/driver-io-check.py) then required
`lookup-dos`, `lookup-device` and `lookup-pipe` with `host=0000` and
`0xc0000034`, separate from the ordinary `lookup` failure, denied `open`
and `handle` stages, and pending `handoff`.

The two full `0259` runs originally created **24** program bundles each in
their disposable prefixes. With the loader pinned and per-program Dock names
and the presence helper disabled, both runs created **zero**. Both finished
all three driver architectures. The traced run passed the format and event
checks (9,422 `driverio` and 523 `device-open` records); the default run
emitted neither. The ARM64 and AMD64 named-target tests also passed both
cold cycles through the app, including the forced update. These checks cover
the test launch policy, not macOS's permission database or the ordinary app's
Dock behavior. A new code signature may still require a first decision.

## 0260 and 0261 synthetic checks

On `0259` the first [CREATE checks](../../tests/runtime/driver-query.c)
reported **10 failures** for the ARM64 pair: eight `NtCreateFile` checks
and both `OPEN_ALWAYS` checks.
[0260](../../patches/runtime/0260-server-device-create-results.patch) passes
the caller's disposition, 16-bit file attributes and full create options to
the driver. The server checks disposition and sharing flags before narrowing
them. Driver-local opens still use `FILE_OPEN`. Access and sharing policy
are unchanged. Extended attributes and allocation sizes remain unsupported.

The client gets the driver's `IoStatus.Information`, not a fixed `FILE_OPENED`
or a byte count. Two `FILE_OPEN_IF` requests succeed, one with `FILE_CREATED`
and one with `FILE_OPENED`. Only the second `OPEN_ALWAYS` call sets
`ERROR_ALREADY_EXISTS`. The fixture also checks zero (`FILE_SUPERSEDED`),
inline and pending completions, rejection and 32/64-bit result widths.

Only the opening thread can collect a successful CREATE result, once, via
`get_device_create_result`. If it abandons the wait, the server closes the
unclaimed handle only if it still refers to the original file. The ARM64
[open-lifetime test](../../tests/runtime/driver-open-lifetime.c) failed on
`0259` and passed on `0261`. It ends the opening thread, observes cancellation
and lets the driver complete successfully. The late success produces one
CLEANUP and one CLOSE without changing the thread's outputs. A rejected
open produces neither, and the exclusive device can be reopened.

[0261](../../patches/runtime/0261-server-dos-drive-lookup-diagnostics.patch)
reports `lookup-drive` instead of `lookup-dos` only when the entire missing
leaf in the resolved DOS directory matches `[A-Za-z]:`. The trace records
neither the letter nor the name. The security fixture first confirms a
missing link with `NtOpenSymbolicLinkObject`, then calls `NtOpenFile` on
`\GLOBAL??\<letter>:` with `OBJ_OPENLINK` and `SYNCHRONIZE`. It does not
follow a drive mapping or read a volume. Both lookup categories must appear
with `host=0000 status=c0000034`.

On `0261` the full suite passed with tracing on and off (276 lines per
`runner.log`). Both runs covered all nine ARM64, i386 and AMD64 query pairs.
Separately, the KMDF CLI checks passed two cold cycles each on ARM64 and
AMD64 with self-built drivers.

## 0262 to 0264 synthetic checks

- [0262](../../patches/runtime/0262-ntdll-native-volume-paths.patch): DWProton
  Wine `635747b5530b` looks up a DOS drive for native volume paths in
  `nt_to_dos_device`. The [volume probe](../../tests/runtime/driver-volume.c)
  reproduced a missing-file error on `0261` for an existing ordinary file
  under `\Device\HarddiskVolumeN`. `0262` requires an exact MountMgr record,
  a matching drive link and an existing local volume mapping. It checks the
  bare volume and walks the path from that root. A first build used a Unix
  heap reply buffer and failed the Wine write check (`0xc00000e8`); the
  tested build uses Wine-visible storage. The test distinguishes sharing
  violations, missing files and missing directories, rejects dot and slash
  components, checks volume boundaries and preserves bare and trailing opens.
  This handles regular file opens, not creation, arbitrary device aliases,
  symlinks or mounting new drives.
- [0263](../../patches/runtime/0263-kernelbase-dos-device-queries.patch):
  on `0261` the [DOS query probe](../../tests/runtime/dos-device-queries.c)
  got error 122 for buffers of 32,769 and 65,537 UTF-16 code units; enumeration
  silently omitted a long name. The fix bounds the NT byte count and retries
  the short directory entry. Both temporary links must be found once and
  disappear on close. ARM64, i386 and AMD64 callers passed.
- [0264](../../patches/runtime/0264-server-claim-device-open-handles.patch):
  the extended [lifetime fixture](../../tests/runtime/driver-open-lifetime.c)
  keeps a child alive while the opening thread exits. On `0261` the child
  inherited a provisional handle: CLEANUP and CLOSE were delayed, and
  exclusive reopen failed with `0xc0000022`. On `0264` inheritance starts
  only at a successful claim. The test checks both inheritance settings
  after reopen. The server reserves the cleanup IRP without keeping a file
  reference. The [query fixture](../../tests/runtime/driver-query.c) also
  covers `STATUS_OBJECT_NAME_EXISTS` with `FILE_OPENED`: `0261` lost the
  handle and returned Win32 error 698, while `0264` delivered the handle,
  result and `ERROR_ALREADY_EXISTS` for `OPEN_ALWAYS`.

The two `0264` driver runs passed all nine query pairs, with and without
tracing. Neither left a `.finewine-apps` directory. The traced run had
10,943 host I/O records and 690 server open records, including 662 pending
handoffs; 18 CREATE completions carried the informational success above.
Neither channel emitted records on the default run. ARM64 and AMD64 KMDF
named targets each completed both cold cycles, including removal callback,
close, unload, delivery, timeout and cancellation across a forced update.
The multihost and service-notification suites passed separately.

We also ran the [KMDF queue tests](../../tests/runtime/kmdf-checks.sh) with
an AMD64 observer and ARM64 drivers (`--mixed-queue-soak`), and with
the complementary ARM64 observer and AMD64 driver configuration
(`--queue-soak`). Both samples advanced from 0 to 80, 160 and 244 ticks
at about 0, 20, 40 and 61 seconds. The counts stayed at 244 after draining,
including the final observations at 62.033 and 62.028 seconds respectively.
Both hosts exited with status zero. These controls show that the tested
KMDF queues can stay active beyond 30 seconds. They do not explain the
separate application shutdown or establish protection during play.

## 0265 volume handles and regression checks

[0265](../../patches/runtime/0265-ntdll-temporary-volume-handles.patch)
keeps internal MountMgr and disk handles attached to the opening thread's
private wait. It delays the directory open until after the volume access
check and rechecks the directory identity. The [volume probe](../../tests/runtime/driver-volume.c)
reproduced `STATUS_NOT_A_DIRECTORY` on `0264` for `sample.txt\child`.
`0265` reports `STATUS_OBJECT_PATH_NOT_FOUND` for that missing intermediate
path. This test did not interrupt a live MountMgr query.

The quiet and traced suites each passed nine driver/client query pairs, three
DOS-device callers, the exclusive reopen and the updated volume probe. The
traced suite logged 10,964 host I/O and 692 server open records; the default
suite logged neither. Neither created per-program bundles. Both named-target
architectures passed before and after the update. The service-notification
and multihost checks passed separately. The two queue tests again recorded
0, 80, 160 and 244 ticks, then 244 at drain and at the final sample after
62 seconds. Both hosts exited with status zero. This is a self-built driver
control, not an observation of a game driver running for 62 seconds.

## 0266 process handle counts

[0266](../../patches/runtime/0266-server-process-handle-count.patch) implements
`ProcessHandleCount`. On `0265`, both API layers returned zero throughout
[the self-query test](../../tests/runtime/process-handle-count.c), and even
accepted a synchronization-only process handle. The old server helper
reported the table capacity for process snapshots. The server now counts
live slots, including inherited handles and duplicates, without listing
objects. It checks `PROCESS_QUERY_LIMITED_INFORMATION` for the new request.

With tracing on and off, the ARM64, i386 and AMD64 clients observed +1
for an event, +32 more for its duplicates, −1 when the original was closed
and a return to baseline after closing the copies. Synchronization alone
was denied. The [volume test](../../tests/runtime/driver-volume.c) checked
for leaks over successful opens, sharing violations and missing parents.
Both suites passed all nine query pairs and created no app bundles. The
trace checker accepted 11,468 `driverio` and 740 `device-open` records;
the default run emitted neither. The two cold-start named-target cycles on
each architecture, both 62-second queue checks, service notifications and
multihost checks passed. These are ordinary Wine API checks, not proof of
sustained game protection.

## 0267 to 0269 native paths and lock completion

- On `0266`, the [native path test](../../tests/runtime/driver-system-root.c)
  got `STATUS_OBJECT_NAME_NOT_FOUND` for `\SystemRoot` and
  `STATUS_OBJECT_PATH_NOT_FOUND` for existing system files. Like DWProton
  Wine `635747b5530b`, [0267](../../patches/runtime/0267-ntdll-system-root-opens.patch)
  recognizes that prefix. It checks Wineboot's system root and the actual
  drive identity before opening existing files. The test compares volume and
  file identity with the DOS views and exercises counted names, both kinds of
  attribute query, directory handles, failure cases and WOW64 redirection.
- On `0267`, [the lock test](../../tests/runtime/file-lock-completion.c)
  acquired all three locks on each architecture, but no matching packets
  were delivered. The same port received the one-byte write. With
  [0268](../../patches/runtime/0268-ntdll-immediate-lock-completion.patch),
  all nine packets arrived with their original keys and contexts. The
  low-bit event, immediate conflict and skip-on-success cases remained silent.
- On `0268`, i386 could not open the existing `DriverStore` or its
  `FileRepository` through `System32`. The exception list had an extra
  letter. [0269](../../patches/runtime/0269-wow64-driver-store-redirection.patch)
  corrects both redirectors for the [native directory exception](https://learn.microsoft.com/en-us/windows/win32/winprog64/file-system-redirector).

On `0269`, the complete suites with tracing on and off passed (300 lines
per run, all nine query pairs, zero generated app bundles). The trace check
accepted 24,188 `driverio` and 1,840 `device-open` records, both silent by
default. Each framework architecture passed the two cold named-target
starts and a 62-second queue test, including timer drain. The service
notification test also passed. The 280-patch replay (14 ARM and 266 runtime)
matched all 83 changed source paths since `0197`, both passes of protocol
1007 generation and rollback/reapplication from `0247`.

## 0270 service configuration and deletion

[0270](../../patches/runtime/0270-services-configuration-lifetime.patch)
keeps the existing service and group dependencies when an unrelated setting
changes. Explicitly empty lists still clear both. The [configuration probe](../../tests/runtime/service-configuration.c)
checks the complete `REG_MULTI_SZ` values of its own test services, including
a rejected configuration update. It checks that a previously opened start
handle cannot start a service marked for deletion, but a temporary internal
`winedevice` can still start, load its driver and stop. The probe requires a
private, C:-only FineWine prefix. It failed 11 of 68 checks on `0269` and
passed all 68 on `0270`; the original multihost lifecycle test also passed.
`QueryServiceConfigW` dependency reporting and automatic dependency ordering
are separate issues, not tested or implemented by this patch.

## 0271 to 0273 host selection and buffered requests

- The SCM still checked `DriversStore` after the two file-system redirectors
  were fixed. The [driver suite](../../tests/runtime/driver-checks.sh) now
  uses 32-bit `sc.exe` and two pairs of same-named private drivers. The
  `DriverStore` image failed to load on `0270` (`0xc0000142`), while
  `DriverStoreX` worked. [0271](../../patches/runtime/0271-services-native-driver-store.patch)
  passed both the native and redirected cases, including unload.
- On `0271`, an exclusive open of a parent directory caused spurious
  `STATUS_SHARING_VIOLATION` on children of `\SystemRoot` and native volumes.
  [0272](../../patches/runtime/0272-ntdll-mapped-parent-sharing.patch) uses
  metadata access for the intermediate directory handles. Opening the held
  directory itself with conflicting access still fails, as does an actual
  sharing violation on a leaf file. Child access and attribute queries pass.
- [0273](../../patches/runtime/0273-ntoskrnl-buffered-control-requests.patch)
  separates an IOCTL built by `IoBuildDeviceIoControlRequest` from the
  already-buffered server path. A driver-built `METHOD_BUFFERED` request
  snapshots the input, uses the larger of the two lengths, and copies only
  valid output before publishing the status block and signaling the event.
  A retaining completion callback can resume without losing the buffer.
  The [test](../../tests/runtime/driver-buffered-ioctl.c) uses an unnamed
  device and checks short, full, warning, error and oversized replies. With
  `0272`, nine of ten cases failed on each of ARM64, i386 and AMD64; on
  `0273`, all 30 passed. No external device or application is involved.

The two full `0273` runs passed (315 output lines each, no generated app
bundles). The trace check accepted 25,251 `driverio` and 1,928 `device-open`
records; both were silent in the default run. Both framework architectures
passed two cold named-target cycles and the 62-second queue checks. Each
queue stopped at 244 ticks and handled nine dispatches. The multihost,
68 service checks and service-notification suites passed. Replaying all
284 patches against the pinned source reproduced 83 changed files since
`0197`, all three protocol headers (1007) twice, and the source bytes after
reverse and forward replay of `0247`–`0273`.

## Running a prepared workspace

The [FineWine developer command](../../scripts/README.md#launch-a-prepared-kmdf-workspace-from-finewine)
accepts only an explicitly selected runtime and a workspace created by the
[preparation tool](../../scripts/prepare-finewine-kmdf.py). It does not add
anything to the normal prefix list or update existing configurations. The
app checks the receipt, the installed driver-host files and provider, and
the persisted service and mapping before starting a C: executable. This is
a consistency check for trusted local inputs, not a security boundary.

The app test on `0250` used [the named-target fixture](../../tests/runtime/kmdf-checks.sh)
with separate ARM64 and AMD64 providers. Both architectures completed two
cold cycles including a forced prefix update, request delivery, timeout,
cancellation, a removal callback, close, unbind and host exit. These tests
use self-built drivers, not a game or an online account.

In a separate `0247` workspace the developer command started the official
launcher and its WebView processes, but the two captured launcher windows
were white. A host snapshot can [omit a browser layer](64-embedded-browser-presentation.md#how-to-distinguish-rendering-from-presentation).
We did not select a game in that test. The `0250` game attempts above used
the harness directly, not the development command. The final launcher policy
was exercised with self-built clients on `0250`: two cold cycles per driver
architecture completed without creating a `.finewine-apps` directory.

For manual UI experiments, keep the same app paths and signed executables
across retries. The development command uses the runtime loader directly
instead of creating a new macOS bundle for every program. It does not grant
local network access, click a privacy alert, or block loopback. A newly
signed application may still need a first privacy decision.

## Ordinary executive timers

In the pinned framework, [FxTimer](https://github.com/microsoft/Windows-Driver-Frameworks/blob/b6191d9543441329154da32f7ab9bdd97228dd3c/src/framework/shared/core/fxtimer.cpp#L153-L175) selects `InitializeEx` for clients targeting 1.13 and later. The [kernel wrapper](https://github.com/microsoft/Windows-Driver-Frameworks/blob/b6191d9543441329154da32f7ab9bdd97228dd3c/src/framework/shared/inc/primitives/km/mxtimerkm.h#L108-L230) calls `ExAllocateTimer` even with zero tolerance and no high-resolution request. `0229` lacked all four executive timer exports. `0230` adds allocation, setting, cancellation and deletion without moving existing export ordinals.

The host uses a persistent event for waits and the existing DPC queue for callbacks. A callback published before a stop is still covered by `KeFlushQueuedDpcs`. A new setting gets a separate queue slot if the earlier callback has not run yet. The host skips missed ticks of the same periodic setting rather than accumulating an unbounded queue. [Deletion](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/wdm/nf-wdm-exdeletetimer) either waits for outstanding callbacks or leaves the object alive until they finish. The optional delete callback runs at logical `DISPATCH_LEVEL`.

`driver-scheduler.c` resolves the four functions dynamically. For each of ARM64, i386 and AMD64, the same PE image returned `STATUS_PROCEDURE_NOT_FOUND` on `0229` and completed three start/stop cycles on `0230`. The checks cover mixed `WaitAny`/`WaitAll` waits, synchronization versus notification signals, replacing and cancelling a deadline, periodic callbacks, rearming from a callback, self-deletion and synchronous deletion. An earlier candidate signaled twice but lost the second callback when the first was still queued. A separate DPC between the expirations makes the order observable. The original failing images passed five cycles each after the fix. A separate disposable probe also checked non-cancelling asynchronous deletion of one-shot and periodic timers: one final expiration, then one delete callback, 24 times per architecture.

The [optional 1.15 client](../../tests/runtime/driver-kmdf-client.c) now creates a named non-PnP control device and parents a `WDFTIMER` to it. It replaces a one-minute deadline with a 10 ms one-shot and checks a single callback with the expected parent. It stops the timer, deletes both objects, then records the result. The ARM64 and AMD64 builds each passed two client/provider lifecycle checks with fresh markers, explicit unbind and host exit code zero. Replacing the long deadline does **not** measure one minute of operation.

The optional `--soak` mode of `kmdf-checks.sh` adds a third load with a 250 ms periodic timer. The observer holds the original host process handle and a single control-device handle. At each sample it checks both service status APIs and reads an atomic callback count through a buffered request. It waits on the process handle between samples, so premature host exit fails the test. A second request stops the timer at `PASSIVE_LEVEL` and waits for in-flight callbacks. The observer checks that the count stays fixed for another second before closing the device and requesting SCM STOP. The client only writes its unbind marker after an observed drain, device cleanup, framework unload callback and successful unbind.

On `0230` the ARM64 observer read 0, 80, 161 and 245 callbacks at roughly 0, 20, 40 and 61 seconds. The AMD64 client under FEX reported 1, 81, 161 and 245. Both stayed at 245 after the drain and the final one-second wait. The client entry return to forwarded STOP intervals were 62.278 s and 62.342 s respectively. Both original host handles signaled exit with code zero, and both images disappeared in each prefix. These samples check progress and shutdown, not exact timer precision. They rule out an unconditional 30-second lifetime limit for these test hosts, not a client-specific stop.

On `0231` the first AMD64 soak reached 245 callbacks and drained, but STOP failed. The [SCM trace](#reading-the-service-managers-side) showed a forwarded request, a host refusal (`STATUS_DEVICE_BUSY`, `0x80000011`) and a reply with Win32 `ERROR_BUSY` (170). Closing the last handle can return before the host processes CLEANUP and final CLOSE. The refusal is consistent with that timing; the trace does not identify the outstanding reference or exclude other reasons for a busy driver.

Only the [soak observer](../../tests/runtime/driver-wdf-host.c) changed its STOP policy. It requires `CloseHandle` to succeed. After a busy reply it waits 10 ms, checks both services with both APIs and checks the original process handle. It logs and retries only while the services remain `RUNNING` without errors, that process is alive and less than one second has elapsed. A busy reply never counts as success. The short tests and runtime unload conditions are unchanged.

In the final runs both clients reported 1, 81, 161 and 245 callbacks, then 245 at drain and a second later. From successful client entry return to the first SCM STOP request took 62.325 s on ARM64 and 62.318 s on AMD64. ARM64 received 0 on its first attempt. On AMD64 the observer sent a second request 13 ms after the 170 reply (14 ms between requests). That request succeeded on the same host. Both clients unbound, both original processes exited with code zero and the images disappeared. In six additional **shortened** cycles per architecture, three AMD64 cycles and no ARM64 cycles needed one retry. Those cycles tested close timing, not minute-long operation.

This covers ordinary executive timers only. High-resolution and no-wake requests are rejected. The older `KeSetCoalescableTimer` path was missing through `0234`. Comparing named kernel imports of the two self-built frameworks against the ARM64X export list reduced the missing count from 26 to 22 for each build. An exported name is not a functional test. No game or protection component was run for `0229`–`0231`; these results do not explain the earlier service stops or establish game compatibility.

## WDM timers and coalescing windows

The [request timer](https://github.com/microsoft/Windows-Driver-Frameworks/blob/b6191d9543441329154da32f7ab9bdd97228dd3c/src/framework/shared/core/fxrequestbase.cpp#L709-L760)
used for some [I/O target timeouts](https://github.com/microsoft/Windows-Driver-Frameworks/blob/b6191d9543441329154da32f7ab9bdd97228dd3c/src/framework/shared/targets/general/fxiotarget.cpp#L1595-L1607)
takes a different path from the 1.15 `WDFTIMER` above. It uses `MxTimer::Initialize`
and [starts a KTIMER](https://github.com/microsoft/Windows-Driver-Frameworks/blob/b6191d9543441329154da32f7ab9bdd97228dd3c/src/framework/shared/inc/primitives/km/mxtimerkm.h#L236-L252)
through [`KeSetCoalescableTimer`](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/wdm/nf-wdm-kesetcoalescabletimer).

[0235](../../patches/runtime/0235-ntoskrnl-coalescable-timers.patch) appends that
export, implements `KeReadStateTimer` in its existing slot and puts `Period` at
byte 60 in a 64-bit `KTIMER` (byte 36 on i386). A new setting retires the old
registration. A pool callback must match both the timer address and that
setting's pool object before it can access driver storage. An already elapsed
absolute deadline signals immediately. A synchronization wait consumes one
signal; a notification wait does not. Cancellation removes future ticks but
leaves an expired signal and an already queued DPC alone. Stop producers,
cancel and flush queued DPCs before freeing their context.

[0236](../../patches/runtime/0236-ntdll-threadpool-timer-windows.patch) fixes a
separate threadpool bug. Set a strict timer for 5 seconds, then a 100 ms timer
with a 6 second tolerance. The pool can schedule both for the 5 second wakeup.
Inserting a strict 200 ms timer **behind** the 100 ms timer used to leave that
wakeup unchanged. The pool now rechecks the deadline when an insertion falls
inside the first timer's window. A zero-window head keeps the old fast path.

We ran the following controls on ARM64, i386 and AMD64 under FEX where needed.
The comparison used the same executable bytes per architecture on `0234` and
on the private build with both changes:

- [Scheduler driver](../../tests/runtime/driver-scheduler.c): `0234` returned
  `STATUS_PROCEDURE_NOT_FOUND` (`0xc000007a`). The new build passed three
  starts and unloads per architecture, including replacement, self-rearm,
  periodic self-cancellation, signal consumption and a queued DPC surviving
  cancellation without a duplicate. Per-host threadpool traces showed
  period/window pairs of 0/32 and 50/10 ms. Due times remain in 100 ns units.
- A separate direct-import driver passed three cycles per architecture. Each
  cycle reused the same timer address 256 times and checked that reinitializing
  a pending one-shot with no waiters preserved its DPC. The public layouts
  measured 64 bytes on ARM64 and AMD64 and 40 bytes on i386.
- [Threadpool test](../../tests/runtime/threadpool-timers.c): the old build
  timed out after 2 seconds with no middle callback in the relative case.
  The new build delivered that callback once in both relative and absolute
  cases. With `--bench 13`, both builds issued 13 relative timer requests
  after warm-up, retaining the idle absolute-timer optimization from `0179`.

With `0235` and `0236`, both self-built framework images went from 22 missing
kernel imports to 21; 12 more were declared as stubs. The 1.15 queue tests ran
for over 62 seconds on both architectures, verified nine dispatches each and
stayed at 244 callbacks after draining. They exercise the executive timer, not the
I/O-target timeout path. These checks do not measure exact wakeup latency,
per-CPU DPC delivery, power management or behavior under allocation failure.
No game was launched with either change. Neither result explains the client
exception or the security error.

### Asynchronous request timeouts

The [1.15 client](../../tests/runtime/driver-kmdf-client.c) has a separate
`--request-timeout` mode in [kmdf-checks.sh](../../tests/runtime/kmdf-checks.sh).
It opens its own control device as an existing-device I/O target, checks that
it started, then stops it. `WdfRequestSend` accepts asynchronous IOCTLs in
this state but holds them in the target queue. The synchronous helper would
[remove the timeout flag before submission](https://github.com/microsoft/Windows-Driver-Frameworks/blob/b6191d9543441329154da32f7ab9bdd97228dd3c/src/framework/shared/targets/general/fxiotarget.cpp#L1702-L1743).

On private `0236`, ARM64 and AMD64 each rejected an unmapped bind and passed
both cold cycles with the matching self-built provider. In each cycle:

- `KeSetCoalescableTimer` armed two different one-shots. The client explicitly
  cancelled the request with a preallocated timer and a 30 s deadline. Its
  completion returned `STATUS_CANCELLED` (`0xc0000120`).
- The other request allocated its timer on send. After its 200 ms deadline,
  KMDF cancelled the IRP and reported `STATUS_IO_TIMEOUT` (`0xc00000b5`).
  Both completions ran exactly once, reported zero bytes and matched their
  request, target, context and IOCTL. No IOCTL reached the device.
- The observer checked both services, the original host's zero exit status
  and the disappearance of both modules. Each cycle required fresh markers.

A separate negative control changed the 200 ms deadline to 60 s. On both
architectures the 5 s observer wait returned `STATUS_TIMEOUT` (`0x102`).
Purging then completed the queued request with `STATUS_WDF_DEVICE_REMOVED_NOT_SENT`
(`0xc0200206`). The client unbound, failed startup and left no request success
marker. A completion during teardown cannot satisfy the timeout check.

The stopped queue does not call `IoSetCompletionRoutineEx`. The same
`--request-timeout` mode still passed on `0236` after adding the separate
running-target check below.

### Running target and IRP completion

Use `--request-send` with `0237` or later and the same 1.15 headers:

```sh
bash tests/runtime/kmdf-checks.sh "$RT" "$SRC" "$OBJ" \
    "$WDF_SRC/src/publicinc/wdf/kmdf/1.15" "$out/Wdf01000.sys" --request-send
```

Before stopping the target, the client sends a separate zero-buffer IOCTL
with a 15 s deadline. The control device completes it inline. Each ARM64 and
AMD64 cold cycle recorded one delivery and one successful completion, followed
by the two stopped requests above. Neither queued IOCTL reached the device.
The unmapped bind still failed, and both original hosts exited with status zero
on each architecture.

The framework can [fall back to ordinary registration](https://github.com/microsoft/Windows-Driver-Frameworks/blob/b6191d9543441329154da32f7ab9bdd97228dd3c/src/framework/shared/inc/private/km/fxirpkm.hpp#L135-L164)
if extended registration fails. To distinguish these paths, the trace check
matched the IRP from `IoSetCompletionRoutineEx` to `IoCompleteRequest` and
verified a different callback and context from the framework's originals.
The wrapper called into KMDF, which cancelled the matching timer and returned
`STATUS_MORE_PROCESSING_REQUIRED` (`0xc0000016`) to retain the IRP.

A private negative control changed only the device's reply to
`STATUS_ACCESS_DENIED`. Both clients saw the real error once, failed startup
with `STATUS_ASSERTION_FAILURE`, unbound and wrote no success marker. Neither
started the queued probes.

A separate private variant kept the target running. The test device marked
both subsequent IRPs pending and installed a WDM cancel routine under the
cancel spin lock. That routine released the lock before completing each IRP
with `STATUS_CANCELLED`. On both architectures, each of two cold cycles
showed three extended registrations, two lower cancel callbacks on different
threads and three returns of `STATUS_MORE_PROCESSING_REQUIRED`. The framework
reported cancellation for the explicit request and timeout for the other.
This variant was not part of `--request-send`. None of these tests used a
commercial driver or established why the game stopped.

### Completion selection and driver lifetime

[0237](../../patches/runtime/0237-ntoskrnl-irp-completion.patch) implements
[`IoSetCompletionRoutineEx`](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/wdm/nf-wdm-iosetcompletionroutineex)
in the existing export slot. The pinned DWProton Wine 11.0-20 tree has a
stub there. The implementation and the ordinary completion fixes are local.

The [three-device test](../../tests/runtime/driver-completion.c) sends a
driver-created IRP down a stack and completes it after dispatch returns.
On ARM64, i386 and AMD64, the same ordinary-only binaries failed 7 of 13
cases on `0236` and passed all 13 on `0237` in three cycles per architecture.
The direct-import binaries passed the same 13 cases with both ordinary and
extended registration in each of three further cycles per architecture.

- Each stack location selects success or error using `NT_SUCCESS` on the
  **current** status. A lower callback can change it. Cancel-only selection
  depends on `Irp->Cancel`, not a `STATUS_CANCELLED` value by itself.
- The I/O manager forwards pending across a missing or filtered callback.
  An invoked intermediate callback decides whether to mark pending itself.
- The extended wrapper keeps the owner and device referenced through the
  callback and releases both even when the driver's callback is filtered.
  It does not touch the IRP after calling the driver.

The [nested test](../../tests/runtime/driver-nested.c) waits for a child
service to finish initialization before testing unload. The child owns the
registration; a different driver object handles the lower request. On ARM64
and i386, `ZwUnloadDriver` returned `STATUS_DEVICE_BUSY` while each of two
IRPs was pending and inside the first callback. That callback freed its own
IRP before returning `STATUS_MORE_PROCESSING_REQUIRED`. The second callback
was filtered; the I/O manager published the status, signaled the event and
freed the IRP. The child then unloaded normally. The services share a test
image: this verifies service lifetime, not independent image unmapping.
It does not test an allocation failure, a failing entry point with outstanding
I/O, or draining all completions at host shutdown.

The ARM64 and AMD64 framework images import 196 and 191 symbols respectively.
Counting forwarded HAL exports, each had 21 absent kernel imports on `0237`.
The number of imported names declared as stubs fell from 12 to 11, with
`IoSetCompletionRoutineEx` the only change. This is an import inventory,
not a test of every other entry point.

## Request metadata and WMI provider IDs

`0238` and `0239` implement six public functions missing from **both** the
`0237` kernel and DWProton Wine `635747b5530b`. They are local implementations,
not cherry-picks. The consumer here is the optional source-built KMDF 1.33
provider, not the 1.15 client's 444-entry function table. An import does not
show whether a particular driver used that function.

| Provider | Runtime | Imports | Named, not `.spec` stubs | Absent | `.spec` stubs |
|---|---|---:|---:|---:|---:|
| ARM64 | `0237` | 196 | 164 | 21 | 11 |
| ARM64 | `0239`–`0242` | 196 | 170 | 15 | 11 |
| ARM64 | `0243`–`0246` | 196 | 171 | 14 | 11 |
| AMD64 | `0237` | 191 | 159 | 21 | 11 |
| AMD64 | `0239`–`0242` | 191 | 165 | 15 | 11 |
| AMD64 | `0243`–`0246` | 191 | 166 | 14 | 11 |

To list the names, use [kmdf-imports.py](../../tests/runtime/kmdf-imports.py)
with matching source and runtime trees. It reads PE files with `llvm-readobj`,
selects the ARM64 or ARM64EC view and follows HAL forwarders. It does not
load the drivers. Exit 0 means the inventory was read, not that it is empty.

```sh
python3 -I tests/runtime/kmdf-imports.py "$RT" "$SRC" \
  "$ARM64_OUT/Wdf01000.sys" "$AMD64_OUT/Wdf01000.sys"
```

At `0239` both providers had the **same** 26 gaps. The pinned DWProton
kernel has the same 15 absent names and 11 `.spec` stubs among these 26.
[0243](#device-interface-notifications) supplies one of the missing names.
Conversely, of the 192 ARM64 imports from `ntoskrnl.exe`, 14 are named here
but absent in DWProton, and another eight are named here but `.spec` stubs
there. Neither count detects placeholders in C. For example, DWProton at
this pin and FineWine through `0240` both export `IoGetDeviceInterfaces`
but return `STATUS_NOT_IMPLEMENTED`. [0242](#device-interface-lists) replaces
that implementation without changing the provider import count.

- [0238](../../patches/runtime/0238-ntoskrnl-request-metadata.patch) implements
  the five [activity control operations](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/wdm/nf-wdm-etwactivityidcontrol)
  on the logical kernel thread. `CREATE_SET_ID` returns the previous ID.
  [IoSetActivityIdIrp](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/ntddk/nf-ntddk-iosetactivityidirp)
  copies explicit GUIDs, including zero. A null pointer instead requests the
  original issuing thread's current nonzero ID; an absent or different thread
  or unavailable ID gives `STATUS_NOT_SUPPORTED` without clearing a prior ID.
  [IoGetActivityIdIrp](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/ntddk/nf-ntddk-iogetactivityidirp)
  reports `STATUS_NOT_FOUND` for an unassociated request. WDF's
  `shared/enhancedverif/km/vfprivkm.hpp:111–114` uses this distinction on a
  tracing path. There is no ETW session or provider-enable model here.
- `PoSetSystemWake` marks one system-allocated IRP; `PoGetSystemWake` reads it.
  The activity and wake fields share a private allocation with the request,
  outside its advertised size. A bucketed index avoids reading past callers'
  own IRP buffers. The mark requires no second allocation, survives retained
  completions and is cleared on reuse. Caller-supplied storage is not a
  supported mark target. Nothing wakes the host or provides PoFx transitions.
- [0239](../../patches/runtime/0239-ntoskrnl-wmi-provider-id.patch) implements
  [IoWMIDeviceObjectToProviderId](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/wdm/nf-wdm-iowmideviceobjecttoproviderid).
  A 64-bit device receives a stable host-local `ULONG` on first use. The i386
  export also supports dynamic lookup and returns the same value as the DDK
  cast. In `kmdf/src/irphandlers/wmi/fxwmiinstance.cpp:91–110`, populating the
  header and delivering an event are separate calls. WMI delivery is still missing.

The unchanged lookup probes returned `0xc000007a` (six missing) on `0237` on
ARM64, i386 and AMD64. On `0239` those images and the separate
[behavioral driver](../../tests/runtime/driver-metadata.c) each passed three
start/stop cycles per architecture. Wine-built drivers directly imported all
six functions. The AMD64 MinGW driver looked up the two IRP activity functions
at runtime. Omitting both wake marks in a private negative control produced
`STATUS_ASSERTION_FAILURE` (`0xc0000420`) on all three architectures. Further
private probes checked two-device wake forwarding, marking during completion,
independent worker GUID batches and replacement of a deleted device. The
1,696 ARM64, 1,698 ARM64EC and 1,716 i386 prior kernel ordinals stayed fixed.

### Remaining provider imports on 0239

| Count | Public consumer or prerequisite | Missing behavior |
|---:|---|---|
| 11 | `shared/irphandlers/pnp/km/poxinterfacekm.cpp` | All imported `PoFx*` functions: device registration, component activity, idle and directed power callbacks, completion and rundown. |
| 2 | File objects and remote targets | `IoGetInitiatorProcess` needs file creation provenance, not the current process. The public file-object API is index 446 in 1.21, outside 1.15. `IoUnregisterPlugPlayNotificationEx` must drain callbacks; the existing registration stub cannot do that. |
| 2 | Verifier policy | `VfCheckNxPoolType` and `VfIsRuleClassEnabled` require actual policy and checks. |
| 4 | DMA and interrupt objects | `IoGetDmaAdapter`, `KeAcquireInterruptSpinLock`, `KeReleaseInterruptSpinLock`, `KeSynchronizeExecution`. Raising emulated IRQL alone cannot serialize an ISR. |
| 3 | Device and shutdown lifecycle | `IoInvalidateDeviceState`, `IoRequestDeviceEject`, `IoRegisterLastChanceShutdownNotification`. Host STOP is not the last-chance shutdown phase. |
| 3 | Event sinks | `IoWMIWriteEvent`, `WmiTraceMessageVa`, `IoWriteErrorLogEntry`. A provider ID alone is not a sink. |
| 1 | Image section lifetime | `MmLockPagableDataSection` also needs working by-handle relock and unlock. Those two already have names but are C stubs. |

These measurements do not identify the cause of the two `0237` returns to
the launcher. No commercial client or native Windows comparison was run for
`0239`, and no framework was added to the installed app.

### File creation on behalf of another process

[`IoGetInitiatorProcess`](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/ntddk/nf-ntddk-iogetinitiatorprocess)
reports a distinct process on whose behalf a component issued the create.
It returns `NULL` without that association. The corresponding
[framework getter](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/wdffileobject/nf-wdffileobject-wdffileobjectgetinitiatorprocessid)
returns zero in that case. A normal open followed by handle duplication is
not evidence of a delegated create. Neither the request thread in the server's
create dispatch nor the local device open records that association. Returning
the current process, saving every opener or looking up a later holder's PID
would misattribute ordinary opens. The export remains absent.

## Device interface lists

[0241](../../patches/runtime/0241-cfgmgr32-interface-lists.patch) fixes
ConfigMgr's interface-list size and final terminator. In a disposable prefix
with code page 936, two registered interfaces including a Unicode reference
needed 146 UTF-16 code units. The `0240` W size query returned 148, the ACP
byte count. A 145-unit buffer held both strings and their individual NULs,
but not the final list NUL. `0240` reported success. The corrected W API
reports 146 and returns `CR_BUFFER_SMALL` for 145. The A API converts each
string and the final NUL, not the unused capacity of a wide buffer.
[The device setup probe](../../tests/runtime/interface-nodes.c) checks exact
and short buffers with guards and registers two fictional device nodes.

[0242](../../patches/runtime/0242-ntoskrnl-device-interfaces.patch) implements
`IoGetDeviceInterfaces` using these lists. A caller may filter by physical
device object (PDO) and include registered but inactive interfaces. The
caller owns the returned paged-pool `MULTI_SZ` and frees it with `ExFreePool`,
even for an empty class. The lookup uses the registered object's identity
rather than assuming ConfigMgr preserves the original path capitalization.

At `0242`, [the driver](../../tests/runtime/driver-interfaces.c) answered PnP
ID queries, registered two default links and a reference-string link, and
enabled only the default links. It disabled them by their enumerated paths.
A first candidate could list those paths but failed to find the mixed-case
registered names. On `0242`, the same ARM64, i386 and AMD64 images that
returned `STATUS_NOT_IMPLEMENTED` on `0240` each passed three start/stop
cycles. That test did not enable a reference-string link or check delivery
and rundown of PnP notifications. Both framework images then had 15 absent
imports and 11 `.spec` stubs. Neither patch was tested with the commercial
client.

## Device interface notifications

[0243](../../patches/runtime/0243-ntoskrnl-interface-notifications.patch)
replaces two success-only stubs and appends `IoUnregisterPlugPlayNotificationEx`
without renumbering old exports. Rebuild both `ntoskrnl.exe` images and their
import libraries. The loader and server protocol are unchanged.

- [Registration](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/wdm/nf-wdm-ioregisterplugplaynotification)
  copies the interface class GUID. `INCLUDE_EXISTING` replays active paths
  from ConfigMgr. A worker delivers arrivals and removals with private copies
  of the names, outside the interface lock. The queue serializes delivery in
  this host. The tests use that ordering; it is not a Windows guarantee.
- Both unregister calls discard queued events. The legacy call may return
  while a callback is running, so the caller must keep its context alive.
  [Ex](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/wdm/nf-wdm-iounregisterplugplaynotificationex)
  waits for an active callback on another thread. Self-cancellation defers
  release until the callback returns. An idle subscription also blocks
  ordinary driver unload. On failed initialization, the host cancels the
  driver's subscriptions. If a service callback fails to drain in five
  seconds, the loader retains the image. That timeout was not exercised.
- The PnP manager now supplies the completion event it waits on for pending
  requests. A pending enable publishes neither a link nor an arrival until
  `IRP_MN_START_DEVICE` succeeds. A failed start drops the request. Deleting
  an active PDO withdraws its interfaces and prevents late registration on
  that object. A stored registration may outlive the PDO.
- The default interface and each counted reference string keep separate
  `Linked` values. The first enable creates one NT symbolic link per PDO and
  class; the last disable removes it. [The interface test](../../tests/runtime/driver-interfaces.c)
  compares the actual link target with the PDO name in both disable orders,
  then checks that the link is gone. This does not test opening a file with a
  reference suffix or forwarding that suffix in `FILE_OBJECT.FileName`.

The same ARM64, i386 and AMD64 test images returned `0xc000007a` on `0242`
(missing Ex) and passed three load/unload cycles each on `0243`. They cover
replay, class filtering, self-cancellation, queued cancellation, a held
callback, a failed child initializer and removal with a surviving second
PDO. The held-callback timing check alone cannot prove when the second thread
entered Ex. [The nested driver](../../tests/runtime/driver-nested.c) separately
checks that an idle subscription prevents unload. [The root PnP test](../../tests/runtime/driver-pnp-start.c)
completes two START requests on workers, one failing and one succeeding. It
requires one visible interface and checks arrival and removal before the
unload routine can write a fresh result marker. Both ARM64 and i386 passed,
reusing the same node IDs in one prefix.

**Scope at `0243`:** live events do not cross driver hosts. Hardware-profile
and file-target subscriptions return `STATUS_NOT_SUPPORTED` at this revision.
[0246](#file-target-notifications) adds file-target notifications within one host.
The public KMDF
[remote target](https://github.com/microsoft/Windows-Driver-Frameworks/blob/b6191d9543441329154da32f7ab9bdd97228dd3c/src/framework/shared/targets/general/km/fxiotargetremotekm.cpp#L142-L169)
registers `EventCategoryTargetDeviceChange` with a `FILE_OBJECT`, not a
class GUID. It still needs query-remove, cancellation and removal completion.
KMDF [only attempts registration with a target file object](https://github.com/microsoft/Windows-Driver-Frameworks/blob/b6191d9543441329154da32f7ab9bdd97228dd3c/src/framework/shared/inc/private/common/fxiotargetremote.hpp#L215-L232).
If registration fails, [the open path](https://github.com/microsoft/Windows-Driver-Frameworks/blob/b6191d9543441329154da32f7ab9bdd97228dd3c/src/framework/shared/targets/general/fxiotargetremote.cpp#L411-L440)
clears all three callbacks and still returns success. An open alone therefore
cannot verify notification delivery.

The new Ex export reduces each provider's static gaps to 14 absent names and
11 `.spec` stubs. This does not establish remote-target support, explain the
`0240` client exits or verify a commercial application on `0243`.

## Device file names at CREATE

[0244](../../patches/runtime/0244-server-device-file-names.patch) separates
object lookup from the driver's file namespace. Once the directory and link
resolve to a live managed device, the driver receives the remaining counted
UTF-16 name, including its leading separator. An exact open has an empty
name. The queued request carries only this suffix. Through `0257`, a same-host
`IoGetDeviceObjectPointer` used the suffix length returned by the server.
Each `wine_file` owns its copy through pending completion, CLEANUP and CLOSE.
The driver can still reject the open. Ordinary named objects, Unix-backed
devices and provider control opens do not acquire a child namespace.

On `0243`, the same ARM64 and i386 driver images opened the base device but
returned Win32 error 2 for the enumerated `\Branch` path before the driver
saw a second CREATE. On `0244`, both opens succeeded. CREATE, CLEANUP and
CLOSE saw the same file object for each open and the expected name lengths
(0 and 14 bytes). The [PnP fixture](../../tests/runtime/driver-pnp-start.c)
now holds three handles at once, including a mixed-case, multi-component
Unicode name. It checks a fourth CREATE rejected by the driver, closes in a
different order and requires the old path to fail after device removal.
The [stack fixture](../../tests/runtime/driver-pointer.c) checks the alias
suffix at dispatch, on a worker and after a pending local open returns.
The [access fixture](../../tests/runtime/driver-security.c) checks denied
child writes, exclusivity across names and reopen after CLOSE.

Two boundaries matter when forwarding names:

- A [framework control open](../../tests/runtime/driver-wdf-split.c) uses
  the ordinary object lookup. A child fails before CREATE. A single trailing
  separator still reaches the provider with an empty name. The test driver
  deliberately denies that CREATE. On the initial build it never saw it;
  with the fix, the same image returned `STATUS_ACCESS_DENIED` as intended.
- The disk and mount manager drivers do not interpret child names. The
  [volume test](../../tests/runtime/driver-volume.c) uses `SYNCHRONIZE` only
  and never reads or writes volume data. On the initial build, opening a
  nonexistent child of either the test prefix's C: volume or the mount
  manager succeeded. With the corrected `mountmgr.sys`, the same binary
  received `STATUS_OBJECT_NAME_NOT_FOUND` for both children. Both bare names
  and both names with a single trailing separator still opened.

`0244` covers the name passed **to** the driver. It does not implement a
user-mode `FileNameInformation` query or establish what name a driver will
return. Through `0257` the link had to resolve to the device itself, not to
a child. [0258](#0256-to-0258-synthetic-checks) also accepts a device-relative
path in the link target. Through `0259` the host always passed `FILE_OPEN`.
[0260](#0260-and-0261-synthetic-checks) preserves the caller's disposition
on queued opens. These name tests do not cover relative opens rooted at a
device file handle or reparsing. They do not explain the earlier `0240` exits.

## Querying an open device file name

[0245](../../patches/runtime/0245-server-device-name-queries.patch) asks the
owning driver for `FileNameInformation` through `IRP_MJ_QUERY_INFORMATION`.
The name can differ from the CREATE suffix. In the [query test](../../tests/runtime/driver-query.c),
opening either `\Alias` or `\Pending` returns `\RePlY\Ω` when queried. One
request completes inline and the other on a system thread. A successful
reply can also contain an empty name.

- `NtQueryInformationFile` returns the driver's counted name, without adding
  a terminator. On `STATUS_BUFFER_OVERFLOW` the length describes the full
  name, while `IoStatus.Information` counts only the bytes returned, including
  the length field. A completion claiming more bytes than the allocated
  buffer fails even if the driver changed the stack length.
- `NtQueryObject(ObjectNameInformation)` combines the device name and the
  driver's relative name from the same open file. The required size includes
  the caller's header and a trailing NUL. A partial string uses whole UTF-16
  code units. WoW64 rebuilds the pointer inside the 32-bit caller's buffer.
  Only this object query falls back to the device name for
  `STATUS_INVALID_DEVICE_REQUEST`, `STATUS_NOT_IMPLEMENTED` or
  `STATUS_INVALID_PARAMETER`. Access denial, type mismatch and a worker's
  unsuccessful completion still reach the caller.

Both calls wait for completion even on an overlapped handle. The server
holds the result for the requesting thread, not a callback into a caller's
stack. The host pins the target driver while the IRP is outstanding. It
cannot safely queue a synchronous request to its own pump: the pump may be
waiting for the calling worker. Within that host, `ObQueryNameString` keeps
the existing device name and sizing behavior, without a driver suffix.
A queued same-host file-name request returns `STATUS_NOT_SUPPORTED`;
`IoQueryFileInformation` still dispatches locally.

With identical ARM64 and i386 test binaries, all four driver/client pairs
went from 68 failed assertions each on `0244` to zero. An additional
same-host check exposed a regression in the first `0245` candidate: the
ARM64 pair returned `STATUS_NOT_SUPPORTED` from `ObQueryNameString`.
The same two binaries passed after correcting the server. The expanded
checks passed for all nine pairs of ARM64, i386 and AMD64 drivers and
clients, including both the pump and worker calls.

A separate comparison ran the same client binaries on `0244` and `0245`.
For each architecture, 74 queries on regular files, named and unnamed
events and anonymous pipes produced identical output at both revisions.
This checks for regressions against Wine, not conformance against native
Windows. The results do not establish the cause of the earlier client exits
or verify native kernel protection.

## File-target notifications

[0246](../../patches/runtime/0246-ntoskrnl-target-notifications.patch) adds
`EventCategoryTargetDeviceChange` within one driver host. Registration sends
`IRP_MN_QUERY_DEVICE_RELATIONS` with `TargetDeviceRelation` and the open
`FILE_OBJECT` to the top of the stack. It requires one referenced physical
device object (PDO) from the bus. A failed or empty reply does not subscribe
to a guessed device. The subscription holds the callback driver and the PDO,
[not the file](https://learn.microsoft.com/en-us/windows-hardware/drivers/kernel/registering-for-target-device-change-notification).
After CLOSE, the file pointer in the notification is an identifier, not
permission to dereference the old object.

A pending relation query or a synchronous report can block the host's only
request thread. A callback may itself need a second device in that host.
While the outer request waits, the server keeps its dispatch state and
allows one nested level of same-host I/O. Resuming retires the nested call,
restores ordinary queue signaling and returns to the original caller. This
does not enable unrestricted recursion or change ordinary file waits.

The host copies custom reports and delivers them in order per PDO. During
an outstanding surprise-removal IRP, only asynchronous reports may join the
queue, including reports submitted by a completion worker during shutdown.
The host drains them after the IRP unwinds. `REMOVE_COMPLETE` follows the
last report and precedes `IRP_MN_REMOVE_DEVICE`. A later report fails with
`STATUS_DELETE_PENDING`. The [root test](../../tests/runtime/driver-pnp-start.c)
checks these phases, callback cancellation, dispatch identity and two
nested CREATE/CLEANUP/CLOSE sequences. It resolves the thread and IRQL
exports explicitly rather than executing MinGW's native x64 kernel intrinsics.

Removal reserves one reusable IRP before taking ownership of a tree. A
separate test build forced the first root reservation to fail on ARM64,
i386 and AMD64. No terminal event was sent. The next rescan removed both
still-live roots. With the same fault at host shutdown, the host loop
returned `STATUS_INSUFFICIENT_RESOURCES` (`0xc000009a`) without calling
`DriverUnload` or writing the success marker. The process still exited with
code zero. This tests the root failure branch, not global memory exhaustion
or an allocation failure while enumerating bus children. The shipped patch
contains no fault injection.

### KMDF named target

The [developer builder](../../scripts/build-finewine-kmdf.sh) corrects the
`IoFileObjectType` declaration in its scratch copy of MinGW-w64's DDK.
The import already follows the address table. An extra dereference made
`ObReferenceObjectByHandle` compare against the type name rather than the
file type, returning `STATUS_OBJECT_TYPE_MISMATCH` after CREATE. Rebuilding
the two providers fixed this on the same test kernel without changing Wine's
object type checks. The runtime does not include a framework binary.

Run [the named-target check](../../scripts/README.md#optional-kmdf-build-and-client-check)
with a matching provider. The [client](../../tests/runtime/driver-kmdf-client.c)
opens the interface by name. The [root driver](../../tests/runtime/driver-kmdf-pear.c)
checks a relation query without a file from KMDF and a second with the
actual open file from PnP. Removing the node must trigger exactly one
`EvtIoTargetRemoveComplete`. The callback closes the target and verifies
its state. The test also requires CLEANUP, CLOSE, removal and unbind before
and after a forced prefix update.

This covers surprise removal in one host. It does not implement graceful
query-remove vetoes, removal cancellation, hardware-profile events or
cross-host notifications. Neither the tests nor the static import counts
establish native kernel protection or explain the earlier client exits.

## Partial I/O buffers

Both self-built framework images import [`MmSizeOfMdl`](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/wdm/nf-wdm-mmsizeofmdl)
and [`IoBuildPartialMdl`](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/wdm/nf-wdm-iobuildpartialmdl).
KMDF compares the required size with the space in a reusable descriptor,
then builds a partial descriptor for a [referenced buffer with an offset](https://github.com/microsoft/Windows-Driver-Frameworks/blob/b6191d9543441329154da32f7ab9bdd97228dd3c/src/framework/shared/support/km/fxrequestbufferkm.cpp#L191-L242).
Both names already existed as stubs. `0233` implements them without changing
export ordinals or the server protocol. On `0233`, each framework still had
22 absent kernel imports. The number declared `stub` in the kernel spec fell
from 14 to 12. Neither count measures how many functions an application
actually calls.

The same allocation-only probe ran three times per architecture on each
runtime. Its three-byte buffer straddled a 4 KiB page boundary. The MDL
needs a header and two pointer-sized page frame entries:

| Driver | Header | `IoAllocateMdl` size on `0232` | Size on `0233` |
| --- | ---: | ---: | ---: |
| ARM64 or AMD64 | 48 | 56 | 64 |
| i386 | 28 | 36 | 36 |

[`driver-mdl.c`](../../tests/runtime/driver-mdl.c) checks the page slice with
synthetic entries, the zero-length remainder, nested slices, nonpaged
buffers and reuse after a short transfer. It also checks a 64 KiB page
array, larger than `MDL.Size` can represent. The host tracks the full
capacity of such `IoAllocateMdl` allocations until `IoFreeMdl`.

[`mdl-view-lifetime.c`](../../tests/runtime/mdl-view-lifetime.c) checks that
freeing or preparing a child for reuse leaves its parent's mapping intact.
If the parent had no mapping, the child acquires its own reference to the
section view. Reuse or free releases that reference and allows a pending
unmap to finish. The parent must outlive a borrowed mapping. As in `0199`,
this models a Wine virtual-address alias, not physical page locking. These
self-built drivers do not establish that the game used either interface.

## Control-device initialization and I/O queues

The timer test with `--soak` completes control requests in a WDM preprocessing callback. It does not exercise the KMDF request queue. Use `--queue-soak` instead to run the same clock test through `EvtIoDeviceControl` on a sequential, non-power-managed default queue. Neither mode replaces the two short checks. For example, with the [self-built framework and 1.15 headers](../../scripts/README.md):

```sh
bash tests/runtime/kmdf-checks.sh "$RT" "$SRC" "$OBJ" \
    "$WDF_SRC/src/publicinc/wdf/kmdf/1.15" "$out/Wdf01000.sys" --queue-soak
```

On `0231`, the provider registered and the client bound, but `WdfIoQueueCreate` returned `STATUS_INVALID_DEVICE_STATE` (`0xc0000184`). SCM reported `STOPPED`, Win32 22. The [framework check](https://github.com/microsoft/Windows-Driver-Frameworks/blob/b6191d9543441329154da32f7ab9bdd97228dd3c/src/framework/shared/irphandlers/io/fxioqueueapi.cpp#L160-L185) saw an already initialized device even though the client had not yet called `WdfControlFinishInitializing`. Changing the execution level did not resolve the error.

The [I/O manager sets `DO_DEVICE_INITIALIZING` when creating a device](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/wdm/ns-wdm-_device_object). `0232` sets that bit before publishing ordinary and secure devices. For this [KMDF control device](https://github.com/microsoft/Windows-Driver-Frameworks/blob/b6191d9543441329154da32f7ab9bdd97228dd3c/src/framework/shared/core/km/fxdevicekm.cpp#L425-L431), the framework clears it when the client finishes initialization. No framework validation, DACL, exclusive-open rule or unload condition changed. The patch does not add an open gate or walk a driver's devices on return from `DriverEntry`.

In an isolated comparison, each architecture used byte-identical client images, framework and observers on the unmodified and patched kernels. Both `0231` runs failed at queue creation after two successful short cycles. With only the initial flag changed, the native ARM64 client and the AMD64 client under FEX each reached nine dispatches. Both read 0, 80, 160 and 244 callbacks over 61 seconds and still read 244 one second after draining. The original hosts exited with code zero and the client and provider images disappeared.

The final queue test also reads the underlying WDM flag after queue creation (set) and during dispatch (clear). A short input and a short DRAIN output must each return `ERROR_INSUFFICIENT_BUFFER`; an unknown control code must return `ERROR_INVALID_FUNCTION`. Each returns zero bytes. The next successful reply must carry sequence number four. The driver checks the requestor mode, queue, device, parameters and the shared `METHOD_BUFFERED` buffer, then echoes a cookie with each sample. The unload marker additionally requires queue cleanup. The final runs reproduced the counts above. From successful client entry return to first SCM STOP took 62.190 s on ARM64 and 62.230 s on AMD64. Both first requests succeeded. The original WDM path passed on both architectures as well.

`driver-pointer.c` checks named and unnamed devices on ARM64, i386 and AMD64. `driver-security.c` checks autogenerated and named secure devices, including the class override for exclusive access. Full and reduced driver checks produced 1,650 and 1,415 events respectively, with the same counts per event and outcome as `0231` after excluding timestamps and thread and process IDs. The default run produced no driver traces. These tests do not identify why the previously observed game services stopped.

A separate, disposable **shortened** probe tested cancellation of a request still owned by KMDF. A worker held the first request while the observer submitted an overlapped DRAIN and QUERY. The worker signaled readiness only when `WdfIoQueueGetState` showed two queued requests and one driver-owned request. After `CancelIoEx` targeted just DRAIN, those counts were one and one, with still only one driver callback. DRAIN completed with `STATUS_CANCELLED`, `ERROR_OPERATION_ABORTED` and zero bytes. Once the worker completed the first request, QUERY reached the driver as callback two and the timer continued ticking. This passed once and then four more times with same-name reuse in one prefix per architecture. Each original host exited with code zero. This probe is not part of `--queue-soak` and does not test cancelling a request already owned by the driver. The queue checks also do not establish WMI support: `IoWMIRegistrationControl` remains a stub.

### Cold starts with an AMD64 application

The default observer is ARM64 even when it controls an AMD64 driver. The
following two checks instead use AMD64 observers under FEX. Each selects a
matching pair of **self-built** driver and provider images. Neither mode
changes a third-party application's choice of driver or the system architecture.

```sh
headers="$WDF_SRC/src/publicinc/wdf/kmdf/1.15"
bash tests/runtime/kmdf-checks.sh "$RT" "$SRC" "$OBJ" "$headers" "$KMDF_AMD64_SYS" --amd64-queue-soak
bash tests/runtime/kmdf-checks.sh "$RT" "$SRC" "$OBJ" "$headers" "$KMDF_ARM64_SYS" --mixed-queue-soak
```

Each check verifies the PE types of the provider, both drivers and both
observers, uses only the private C: drive and starts a fresh wineserver
between setup and each cycle. The driver must find the provider via the
persisted mapping. The observer opens the one active host in the test
service group and checks `GetProcessInformation(ProcessMachineTypeInfo)`
on that live process and itself. In this Wine build the legacy
`IsWow64Process2` view cannot distinguish the two 64-bit machines reliably.
An ARM64X host's file header is not evidence of its running machine.

| Runtime 0273 | Observer machine | Host machine on all three starts | Final sample | Queue dispatches |
|---|---|---|---:|---:|
| AMD64 driver and provider | AMD64 (`0x8664`) | AMD64 (`0x8664`) | 62.036 s | 9 |
| ARM64 driver and provider | AMD64 (`0x8664`) | ARM64 (`0xaa64`) | 62.033 s | 9 |

Both runs recorded 0, 80, 160 and 244 callbacks. The count remained 244
through drain and the final sample. All six original hosts exited zero.
Either mode rejected the other provider architecture before creating a
prefix. A separate negative control compiled only the observer with an
incorrect expected machine. It rejected an actual AMD64 host on the first
cycle. These checks establish the Wine user-mode host path, not native
Windows kernel execution or compatibility of a particular protected game.

An independent comparison kept both ARM64 driver images and the ARM64 provider byte-identical and changed only the user-mode observers. Each private prefix went through setup, a short cycle, a queue cycle and a final module check, separated by `wineserver -w`. After setup, each new instance read the saved 1.15.0 mapping. Both observers verified nine dispatches, counts of 0, 80, 160 and 244 through 61 seconds, then 244 at drain and a second later. Time to first STOP was 62.132 s with the ARM64 observer and 62.143 s with the AMD64 observer. The original hosts exited with code zero. The provider and mapping lived in the disposable test prefixes only. These are self-built client results, not a new game launch.

The repeatable mixed mode runs **two** short cycles before the long one. On `0232` it verified 20 module queries and captured 203 driver events. All three loads selected the exact version (depth 3), bound, unbound and stopped successfully. The long cycle took 62.150 s from the client entry return to the first SCM STOP. The first two processes both had Wine PID 296 after restarting the server: the observer verified each original process handle, not PID uniqueness. Separately, the ordinary AMD64-driver queue rerun needed one busy retry after close; the first STOP returned 170 and the second returned zero.

## Distinguishing lookup and bind failures

With `0212`, set `WINEDEBUG=-all,trace+wdfldr` **before the service manager
and driver host start**. Capture stderr from the start of the test, not just
from `sc start`: the host can inherit stderr from an earlier command. For
the self-built probes below, use `--trace-wdf`. The default run is quiet.

`Component` shows the target, minimum minor version and function count
**before** negotiation. For v1 the minimum is the target minor. `Selected
service` reports a validated mapping, not a loaded driver. The depth is 3
for an exact build, 2 for a minor version, 1 for a major version and 0 for
the unversioned `Versions` key. Component and service names are escaped;
the new traces omit registry paths and pointers.

In a fresh-prefix control, the same 1.25 client produced these results on
ARM64, i386 and AMD64:

| Test condition | Loader trace | Result |
| --- | --- | --- |
| No mapping | `Service lookup failed, status 0xc0000034` | No provider load attempted. |
| Service mapped, provider image withheld | `Selected service` then `Provider bind status 0xc0000142` | The host could not initialize the provider. |
| Provider image restored | `Library registration status 0` then `Provider bind status 0` | The client called the negotiated entry and explicitly unbound. |

`Provider bind status` covers the whole operation after lookup. It does not
prove a callback ran. For example, the same provider registered successfully
but a minimum of 1.26 produced `0xc0000059` before client registration. Nor
does `0xc0000142` alone identify a missing file: the host uses this status
for other image load failures too. `Client unbind status` covers explicit
calls, not the host's automatic cleanup after `DriverUnload`.

## Collecting a startup trace

Use a standalone runtime with `0215` or later. Finish any runtime upgrade
first. Close programs in the test prefix normally and let Wine exit. In
**Run Command**, enable logging for this run and enter these extra channels:

```text
+timestamp,+pid,trace+wdfldr,trace+driverinit
```

Run the command, rather than saving it. The driver host inherits the service
manager's log and channels. A later command cannot redirect a running host.
An explicit driver trace skips optional prewarming. If the log says Wine
was already running, check the first launch log; FineWine does not stop the
host to collect a trace. A custom output path is not automatically included
in the prefix's log bundle. Pass that file directly to the offline tool:

```sh
python3 -I scripts/triage-bundle.py run.log --format json
```

`driver_events` preserves observations in file order, with the source and
line in the supplied file, not the original position before clipping. It
keeps up to 2,048 events across all files. On overflow, `driver_events_truncated`
is true. The first and last 1,024 observations remain, `driver_events_gap_after`
is the number of observations before the gap and `driver_events_omitted` is
its length. Otherwise these fields are null and zero respectively. Text and
Markdown show up to 30 events, splitting longer previews between the first
and last 15. Driver failures in the omitted middle are still considered
for the warning summary past the generic 20,000-line scan limit. Within a
log, service-specific failures take priority over WDF retries in the capped
summary. The event list keeps the original order.
The collected launch log may contain only excerpts. Inspect it for omission
markers before drawing conclusions from a missing event. Check paths and
account information before sharing any raw log.

- `0216` reports `Invalid bind request` for an invalid component or ABI
  before registry access, without printing the rejected input. Invalid
  registration data in the registry still gives `Service lookup failed`.
- `image load failed` and `entry setup failed` precede `DriverEntry`.
  `no entry point` does not mean the entry routine ran. `calling DriverEntry`
  without a matching return is inconclusive in a partial log.
- Compare PID, TID and service name. A client can start a provider on the
  same thread, and failed registrations can be retried. A provider's entry
  result is not the client's. A successful client return establishes neither
  continued operation nor the status of a protection service in a game.

## Reading a shutdown trace

`0229` adds the following observations to `trace+driverinit`. Rebuild both
`winedevice.exe` and `ntoskrnl.exe`. No trace is enabled by default.

- `stop` means the service handler forwarded STOP for the named driver.
  A driver can also call `ZwUnloadDriver` directly. `unload-rejected` means
  the host refused the request before calling the driver. `unload-setup`
  reports a failure preparing the callback, including a failed decommission.
- `unload-call` distinguishes an unload request from host shutdown.
  `unload-return` carries **no status**: `DriverUnload` returns void.
  `unload-cleanup` records the subsequent framework cleanup result. The
  negative tests include a callback that returned normally before cleanup
  failed with `0xc0000120`. `retained` means shutdown kept the image mapped.
- `host-control` records a STOP or SHUTDOWN for the whole host. `host-loop`
  reports the main loop's NTSTATUS, not an individual service result or a
  process exit code. Neither event identifies the original requester.

With the optional 1.33 provider, a STOP for the self-built 1.15 client
led to client unload, explicit unbind and successful cleanup. The host then
received STOP and unloaded the provider on its shutdown path. The same PID
appeared on different threads. The independent process-handle check above
verified actual exit. These results do not explain the earlier `0228` game run.

Before `0231`, on a complete self-built driver matrix the offline parser recognized 1,137
observations. Matching nested calls by PID, TID and service in the raw test
log gave 140 `DriverEntry` pairs and 92 `DriverUnload` pairs, each unload
with a cleanup result. Of the latter, 77 were unload requests and 15 were
host shutdowns. The reduced runtime produced 979 observations (120 entry
pairs and 80 unload pairs). The default run produced no records on these
two channels. The parser does not pair events in arbitrary collected logs.

The [Swift integration test](../../scripts/README.md#swift-driver-trace-integration)
uses a private 1.25 client, not the 1.33 library. The unmapped run reports
`0xc0000034` at lookup and client entry. After mapping, the provider rejects
two deliberate unload attempts while busy (`0x80000011`), then unbind and
cleanup succeed. Those warnings do not mean the second launch failed.

## Reading the service manager's side

`0231` adds seven observations from `services.exe` on the same opt-in
`trace+driverinit` channel. Use a matching build and [capture from the first
command](#collecting-a-startup-trace) in a fresh test prefix. No control,
timeout or unload policy changes. The following names are the offline
parser's event types:

| Event | What the SCM observed |
| --- | --- |
| `scm-stop-request` | `ControlService(STOP)` passed handle and access checks. The target is a driver or an SCM-created host, not a guess from its name. The service can still refuse the control. |
| `scm-stop-result` | Win32 result returned by the SCM. `not sent` means it stopped before forwarding. `exchange failed` does not establish whether the request arrived. A `reply` can carry a driver unload failure. |
| `scm-status` | A driver reported `RUNNING`, `STOP_PENDING` or `STOPPED` via `SetServiceStatus`. The SCM records both exit fields before detaching the process. |
| `scm-shutdown` | After a driver reported `STOPPED`, the SCM requested shutdown of the shared host with no other associated driver left. |
| `scm-host-stop` | The shutdown callback acquired the control mutex and is attempting to send STOP. Look for `host-control` to confirm receipt. |
| `scm-host-exit` | The process monitor saw the associated host exit while the service was still `RUNNING` and set `STOPPED` with Win32 `ERROR_PROCESS_ABORTED` (1067). This is not the process exit code. |
| `scm-terminate` | The SCM termination path set an associated service to `STOPPED`. That update alone does not prove that the process exited. |

For SCM events, `pid` and `tid` identify the emitting service manager and
thread. `host_pid` is its process association in hexadecimal. `0000` means
no association: a provider loaded directly by another driver can still be
executing. Neither PID identifies the RPC caller. Wine's service RPC uses
a named pipe, not the local RPC transport that supports querying a client
PID here. The `win32` and `specific` fields are decimal strings, separate
from the host's hexadecimal NTSTATUS. The parser does not turn them into
NTSTATUS warnings or infer who requested a stop.

The full matrix produced 1,650 events (1,137 previous observations plus
513 SCM records); the reduced build produced 1,415 (979 plus 436). The
entry and unload counts above were unchanged. There were 48 and 41 matching
STOP requests and results, respectively, and 41 and 32 shared shutdown
requests with callback attempts. Both runs included four `scm-terminate`
updates. The default run produced no events on either channel. The six
original host handles checked by the observer in each run all exited with
code zero.

Three cases illustrate why a `STOPPED` sample alone is insufficient:

- In `driver-unload.c` the first four STOP replies were 1, 1, 170 and 0.
  A further request for the inactive driver returned 1062 **without** being
  sent. A separate WDF test unloaded a provider directly without an SCM
  STOP request for that provider.
- A dedicated test sent STOP to the generated host, not its driver. The
  host unloaded the driver during shutdown. The driver's subsequent
  `STOPPED` report prompted the SCM's own shared-host STOP attempt. On
  `0230` and `0231` both service APIs reported `STOPPED` with both codes
  zero and the original process exited with code zero.
- In another isolated control the sole driver in a dedicated test host
  triggered its own process exit without sending STOP. The driver and
  observer PE files were byte-identical across `0230` and `0231`. Both
  service APIs showed `RUNNING` before the trigger, and the device's PID
  matched the original live process handle. The trigger I/O itself returned
  error 5 on both runs; it was not used as proof of exit. The original
  handle signaled with process exit code `0x230` and both APIs then showed
  `STOPPED`, Win32 1067, specific 0. Only `0231` recorded `scm-host-exit`
  for that PID, with no driver or host STOP. This was a separate experiment,
  not a step in the default matrix.

The Swift integration check now compares the ordered driver lines and
existing-host warning in each launch log with the collected copy. On
`0231` the unmapped run preserved 27 events (9 SCM), including the client's
`STOPPED` report with Win32 2. The mapped run preserved 36 (10 SCM),
including `RUNNING` with a nonzero host ID for the client and `0000` for
its directly loaded provider. The warm launch preserved the earlier-log
warning and had no events. The reduced JSON exports matched between each
original and its copy.

The earlier game logs predate these SCM observations. Neither event
adjacency nor absence establishes the cause of a service stop, especially
in clipped logs or with an existing host.

### Exporting just the driver events

For one local plain-text launch log, not a ZIP or collected folder:

```sh
python3 -I scripts/triage-bundle.py run.log --format driver-json
```

This reads the file offline without starting Wine. Unlike `--format json`,
it omits source paths, general findings, environment and free-form lines.
Service and component names become aliases within this report only;
`[redacted]` stays redacted. The same event limit and gap fields apply.
Check `existing_host_note`, `clipping_note` and `unmatched_trace_lines`
(the number of lines with a narrow trace marker that did not parse).
Clear indicators do not guarantee a complete capture. Timestamps, line
numbers, IDs, versions and status values remain. Review before sharing.

### Reading an ordinary debug log

The default debug channels include `+loaddll` and errors, but not the
`driverinit` and `wdfldr` traces. To inspect a launch log already collected
with those defaults, use the same single-file, offline reader:

```sh
python3 -I scripts/triage-bundle.py run.log --format loader-json
```

This keeps the `driver-json` fields and adds an independent `loader_events`
timeline. `loaddll_records` counts all recognized image loads and unloads.
The timeline keeps only the service manager, driver host, kernel, WDF loader,
Wdf01000 and other `.sys` images as categories, with `native` or `builtin`.
It also records selected import, process initialization, driver registry key
and service startup errors. `scm-create` means `wineboot` could not start
`services.exe` itself, not that an individual driver returned an error.
A hexadecimal `status` or decimal `win32` appears
only when Wine printed that code. Raw names, paths, addresses and error text
are not exported. Review the remaining metadata before sharing.

`unmatched_loader_lines` counts recognized channel/function headers with an
unsupported or malformed record. Above 2,048 selected events the reader
keeps the first and last 1,024, reporting `loader_events_gap_after` and
`loader_events_omitted` separately from any driver trace gap. Use `line` to
compare the two timelines within this file. An image load does not establish
which service requested it, whether `DriverEntry` succeeded or whether WDF
bound a client. An unload does not explain why a service stopped. An empty
timeline is inconclusive, especially for an existing host or a clipped log.

In two `0232` self-built KMDF checks, each client first hit a missing mapping
and then completed two cycles with the mapping installed. The ARM64 log
with ordinary debug channels contained 55 selected image records and zero
driver traces. The AMD64 log with both sets of channels had the same 45 loads
and 10 unloads, plus 109 driver traces showing the failed lookup
(`0xc0000034`) and both successful binds. In a separate self-built console
app, a missing DLL produced `import-missing` without a code, followed by
`process-import` with `0xc0000135`. Both errors disappeared when the DLL
was present. These counts describe those runs, not a startup requirement.

## Why a stopped driver could show exit code zero

Through `0212`, `StartServiceW` failed as expected, but both
`QueryServiceStatus` and `QueryServiceStatusEx` reported `STOPPED` with
`dwWin32ExitCode` **zero**. The host sent the SCM a failure code only for
irreversible cleanup errors. The same discrepancy appeared without WDF:
Wine's `driver3` returned `STATUS_NOT_IMPLEMENTED`, which this runtime maps
to `ERROR_INVALID_FUNCTION` (1).

`0213` passes the initialization error to the status update without storing
it as a permanent teardown failure. The service can start again after its
dependency is installed. In the missing-image test, both the client and its
directly loaded provider now report 1114. After retry the running client and
normally unloaded provider both report zero. This covers failures during
initialization, not every SCM error before the host receives a start request.

If initialization **and** automatic cleanup fail, `ZwLoadDriver` still returns
the original failure to its caller. The service record retains the cleanup
error because that is what prevents reuse. The fault injection uses
`STATUS_ACCESS_DENIED` for entry and `STATUS_CANCELLED` for cleanup. Both
status APIs must show 995 for the affected client, not 5 or zero.

## Why binding alone does not create a framework driver

Microsoft's KMDF code stores a framework object pointer in an extension of
its WDM `DRIVER_OBJECT`. The loader does not allocate this storage for it.
Through `0213`, `IoAllocateDriverObjectExtension` and
`IoGetDriverObjectExtension` were stubs. In an isolated control on ARM64,
i386 and AMD64, a self-built driver using the public KMDF 1.25 inline
functions bound successfully, then failed during `WdfDriverCreate` when
the test provider tried to allocate that extension. The bind and unbind
traces both reported success. Changing only the kernel to `0214` let the
same two PE images complete creation, lookups, retirement and unbind.

`0214` keys each allocation by driver object and opaque client identifier,
not by driver name, module or service. `driver-extension.c` checks that one
of eight contenders wins, the other seven receive a collision and a null
output, and all find the same allocation. It retains references across
deletion, failed initialization and reuse of the same name. Each object
keeps its own storage until its final release. The 32-bit test also checks
that an overflowing allocation cannot publish an extension.

## What the host owns

A service name, an image and a framework binding have different lifetimes.
`winedevice.exe` hosts Windows driver code in a user process. Several
services in that process can use the same image, and a driver can load a
second service directly from its entry point. Looking up an image cannot
tell the loader which service is registering a library.

- `0198` counts loaded image views. `0202` chooses a host from the driver
  image machine, independently of the client. `0207` balances failed loads
  and reports refused stops. `0208` and `0209` distinguish open handles from
  references to a file or device. `0210` reserves driver names during entry
  and unload and closes registration admission on shutdown.
- `0211` associates registration with the current service on the entry
  thread and restores that context across nested loads. It copies the
  callback descriptor. The provider receives the actual client driver and
  registry path, and supplies its own globals and functions. Calls into
  drivers run outside the registration lock.
- A dependency counts from before registration through the return from
  unregistration. A normal provider stop while bound returns busy. The
  provider can refuse decommissioning before `DriverUnload` and accept a
  retry. A failed final client release **after** `DriverUnload` is different:
  calling that entry point twice is unsafe. The host keeps the client's
  name, provider dependency and code until exit and rejects another load.

## What happens when the provider supplies a device name?

The [Microsoft KMDF provider](https://github.com/microsoft/Windows-Driver-Frameworks/blob/b6191d9543441329154da32f7ab9bdd97228dd3c/src/framework/kmdf/src/dynamic/version/version.cpp#L349-L405)
queries `DbgPrintOn`, creates a control device and passes its name to
`WdfRegisterLibrary`. Through `0219`, the loader had no DWORD query export
and discarded the device name. A test library that passed NULL exercised
neither operation.

`0220` supplies the standard and diagnostic interfaces through
`WdfLdrQueryInterface`. `WdfLdrDiagnosticsValueByNameAsULONG` reads the
[KMDF Diagnostics key](https://learn.microsoft.com/en-us/windows-hardware/drivers/wdf/registry-values-for-debugging-kmdf-drivers#dbgprinton)
on each call. It returns a failure for absent or malformed data. It does
not install a framework or create registry values.

`0221` opens a named provider device with `FILE_READ_DATA` and sends a
kernel-mode CREATE. The host closes the temporary handle and completes
CLEANUP before commissioning. It holds the file through decommissioning.
The host can be inside a nested load or shutting down, so it completes
CLOSE itself, including a pending CLOSE, before calling `DriverUnload`.
The server still owns final storage reclamation but does not queue a second
pair of notifications. Ordinary driver opens still use the request pump.

The named-device path supports a provider's own unfiltered control device,
not another driver's stack. A refused CREATE never reaches commission; a
failed commission closes the file and permits retry. An additional file
reference blocks unload. A refused decommission keeps the file open. The
separate-image probe checks these cases and verifies CLOSE and unload from
client-owned storage before loading the same provider again. NULL device
registrations remain covered by the shared-image test.

## Why waiting for STOP was insufficient

The SCM detaches the controller and schedules shutdown of its shared host.
The controller's STOP can return while the host is still executing. In four
i386 fault-injection runs the process exited 53–54 ms later. Checking for an
absent image immediately after STOP sometimes saw a legitimate retained
mapping. The regression now opens the Win32 host in the fixture's own service
group **before** STOP, waits for that process handle with a deadline and
checks its exit code, then queries both module information classes (11 and 77).

That wait exposed a separate defect. A provider loaded by `ZwLoadDriver`
did not have its own SCM process association. When it could not be released,
its state was still `RUNNING` even after the host had exited. The host now
reports `STOPPED` with `ERROR_BUSY` (170) on this path without unloading
code still in use. The fixture also checks `ERROR_OPERATION_ABORTED` (995)
for the failed client and zero for its independently stopped sibling. In the
normal case an unload marker proves that the provider saw both unbinds and
ran its final callback; process exit alone cannot satisfy that check.

## Processor and synchronization checks

The standalone build does not consume the x64 patcher's import patch.
`0217`–`0219` address missing WDM calls from the historical import list in
[note 14](14-ace-core-regression.md), not a demonstrated cause of that
incident. `driver-scheduler.c` reads back Wine's thread affinity, exercises
nested masks and invalid groups, then initiates broadcasts from the first
and last logical processors. The caller checks its own return value and a
separate counter for every processor. A second system thread attempts to
acquire an occupied guarded mutex; failure must not change that thread's
APC state. A critical region alone does not disable special APCs.

The server keeps the most recent user-mode affinity separate from the
kernel override (protocol 998). With `0221`, regenerate protocol 999 and
rebuild both sides together. A 998 server does not know when the host
handles a file's close notifications itself.
From `0225` through `0243` use protocol **1000**: the create-device request
carries object attributes and CREATE reports both requested and granted
access. `0244` requires **1001**: protocol 1000 sends a full object path
where the new host expects a device-relative name. Regenerate the headers
and rebuild `wineserver`, Unix `ntdll.so`, and both the ARM64X and i386
builds of `ntoskrnl.exe` and `mountmgr.sys`. The protocol check alone
cannot detect a stale disk driver. Verify the native `mountmgr.sys` under
`system32\drivers` in the test prefix.

For `0245`, regenerate protocol **1002** and build `wineserver`, Unix
`ntdll.so`, native ARM64 `wow64.dll` and both ARM64X and i386 versions of
`ntoskrnl.exe` together. The query replies carry a wait handle, and the
caller collects the result in a separate request. Keep the `0244` mount
manager changes. Check the installed copies in a fresh prefix; replacing
runtime files alone does not verify the copies in an existing prefix.

For `0246` through `0257`, regenerate protocol **1003** and rebuild
`wineserver`, Unix `ntdll.so`, and ARM64X and i386 `ntoskrnl.exe` together.
The new flags occupy former padding in `get_next_device_request`; the unchanged
request size does not imply compatibility. Keep the `0245` WoW64 query changes.

For `0258` and `0259`, regenerate protocol **1004** and rebuild `wineserver`, Unix
`ntdll.so` and both ARM64X and i386 `ntoskrnl.exe` together. A 1003 server
returns only the length of the [resolved name](#0256-to-0258-synthetic-checks).

For `0260` through `0264`, regenerate protocol **1005** and rebuild `wineserver`,
Unix `ntdll.so` and both ARM64X and i386 `ntoskrnl.exe` together. The IRP
union is still 32 bytes, but the CREATE fields, completion result width and
private result request are incompatible with 1004.

The processor group follows Wine's single-group model. The host uses a
worker barrier, not a hardware IPI or a macOS scheduling guarantee. The
`KeAreAllApcsDisabled` query also accounts for IRQL at or above APC level from `0226` onward. The
file lifetime test also retains a file across handle cleanup, drops an
extra reference and defers the final release before checking CLOSE.

## Reproducing the checks

Through `0239`, the standalone build applies 14 selected ARM patches and 236
runtime patches in the existing order. A clean replay of all 250 against the
pinned Wine tree matched the test tree in all 63 source files touched by the
43 additions from `0197` through `0239`. Generating the three server headers
twice produced identical bytes matching the test tree and kept protocol 1000.
Reversing `0239` then `0238` recovered the `0237` source bytes. Reapplying
both recovered the tested tree. `git patch-id --stable` found no duplicate
within the ARM (17), x64 (56) or standalone (250) series. The 12 pairs with matching IDs at different
paths belong to different build targets. This checks identical diffs, not
semantic overlap between different implementations.

A clean replay through `0240` applied 251 patches (14 ARM and 237 runtime).
The 44 additions from `0197` through `0240` touched 64 paths, all matching
the tested source tree. Regenerating the three server headers twice produced
identical bytes and kept protocol 1000. Reversing `0240` recovered the `0239`
source; reapplying it recovered the tested `0240` source.

Through `0242`, the standalone replay applied 253 patches (14 ARM and 239
runtime). The 46 additions since `0196` matched the tested tree across 65
paths. Reversing `0242` and `0241` matched `0240` and reapplying them restored
the tested sources. Regenerating the headers twice kept protocol 1000 and
identical bytes. No target contained a duplicate stable patch ID.

Through `0243` the selection is 254 patches (14 ARM and 240 runtime).
All 65 paths touched by the 47 additions since `0196` matched the tested
sources. Two generations of the three protocol headers agreed, still at
version 1000. Reversing `0243` recovered `0242`; applying it again recovered
the tested tree. The ARM (17), x64 (56) and standalone (254) selections had
no repeated stable patch ID within a target. Twelve IDs are shared across
targets. This comparison does not detect different diffs with similar effects.

Through `0244`, all 255 selected patches (14 ARM and 241 runtime) applied
to the pinned tree. All 68 paths changed by `0197`–`0244` matched the test
sources. Reversing `0244` recovered `0243`; reapplying it restored the test
sources. The three generated headers matched on two passes at protocol
1001. No stable ID repeated within ARM (17), x64 (56) or standalone (255);
12 IDs matched across targets.

Through `0245`, the clean replay applied 256 patches (14 ARM and 242
runtime). The 49 additions from `0197` through `0245` matched the tested
sources across 71 paths. Both generations of all three protocol headers
matched at version 1002. Reversing `0245` restored the `0244` sources and
reapplying it restored the tested tree. No stable patch ID repeated within
ARM (17), x64 (56) or standalone (256). Twelve IDs matched across targets.

The `0246` build selected 257 patches (14 ARM and 243 runtime). Replaying
that selection against the pinned source reproduced all 71 paths changed by
`0197`–`0246`. Two passes generated the same three protocol headers at
version 1003. Reversing `0246` recovered the `0245` sources, and reapplying
it recovered the tested tree. No stable ID repeated within ARM (17), x64
(56) or standalone (257). The 12 shared IDs are across targets. This checks
identical diffs, not semantic overlap.

The `0258` replay applied 269 patches (14 ARM and 255 runtime) to the pinned
tree. All 75 source paths changed by `0197`–`0258` matched the tested tree.
Both runs of the protocol generator reproduced all three headers at version
1004. Removing patches from `0258` back through `0247` restored the `0246` sources;
all twelve patches then reapplied cleanly.

On `0259` the same check covered **270 patches** (14 ARM and 256 runtime)
and 76 source paths. Both generator passes matched protocol 1004; reversing
and reapplying `0247`–`0259` also passed.

The `0261` replay applied **272 patches** (14 ARM and 258 runtime). All 76
source paths matched the tested tree. Both generator passes reproduced the
three protocol headers at version 1005. Reverse replay also passed.

The `0264` replay applied **275 patches** (14 ARM and 261 runtime) and
matched all 79 source paths changed since `0197`. Both generator passes
reproduced protocol 1005. Reversing `0247`–`0264` restored the `0246`
source files; reapplying the series restored the tested source bytes.
The `0263` and `0264` changes also require rebuilding both `kernelbase.dll`
images, not just updating the server and driver hosts.

`0265` requires **protocol 1006**. Regenerate the headers and rebuild the
matching `wineserver` and Unix `ntdll.so`. Replaying all **276 patches**
(14 ARM and 262 runtime) matched all 79 paths and both passes of the
protocol generator. Reverse and forward replay of `0247`–`0265` also passed.

`0266` requires **protocol 1007** for `get_process_handle_count`. Rebuild
`wineserver` and Unix `ntdll.so` together. A clean replay of **277 patches**
(14 ARM and 263 runtime) matched 82 paths, both generator passes and the
reverse/forward replay of `0247`–`0266`.

Use the matching patched Wine tree, build directory and standalone runtime
(including its import libraries). From the repository root:

```sh
bash tests/runtime/driver-checks.sh "$RT" "$SRC" "$OBJ"
WINEMSYNC=1 bash tests/runtime/driver-checks.sh "$RT" "$SRC" "$OBJ"
# Optional: capture loader decisions from all hosts in the disposable prefix.
bash tests/runtime/driver-checks.sh "$RT" "$SRC" "$OBJ" --trace-wdf 2>wdf.log
# Optional: verify both the driver and server I/O diagnostics on 0261 or later.
bash tests/runtime/driver-checks.sh "$RT" "$SRC" "$OBJ" --trace-driver-io 2>driver-io.log
python3 -B tests/runtime/driver-io-check.py <driver-io.log
```

Use `--legacy` on the verifier for complete `0254`–`0260` logs. `0259` and
`0260` grouped drive letters under `lookup-dos`. The
[offline tests](../../tests/test-driver-io.py) check the older formats and
require separate `lookup-drive` evidence by default.

On private `0245`, both the traced and default suites passed all nine
name-query pairs. With the public 1.25 header clients enabled, the traced
run recorded 1,909 driver events, with none unmatched or omitted. All 157
entry calls, 109 unloads and 65 SCM STOP requests had matching results.
Two negative tests returned `STATUS_CANCELLED` at cleanup. STOP had 61 zero
replies, two replies of 1, one of 170 and one request not sent (1062).
All 54 host loops returned zero. Separately the server recorded 2,968 process
events (1,965 self-requests, 5 external requests and 998 exits). The default
run emitted none of those traces.

The separately built ARM64 and AMD64 frameworks passed `--fresh-install`
with tracing on and off. Each run checked delivery, timeout, cancellation
and unbind before and after `wineboot --update`. These tests use the
existing-device target, not file-target PnP notifications. No framework
binary was bundled with the runtime.

On the corrected private `0244`, both the traced and default suites passed.
The traced run included the public 1.25 header tests and 1,864 driver events
with none unmatched or omitted. It paired 154 entry calls with returns,
106 unloads with returns and cleanup results, and 62 SCM STOP requests with
results. Two negative tests returned `STATUS_CANCELLED` at cleanup. STOP
had 58 zero replies, two replies of 1, one of 170 and one request not sent
(1062). All 51 host loops returned zero. The server separately recorded
2,833 process events (1,875 self-requests, 5 external requests and 953
exits). The default run emitted none of these traces.

With the separately built framework, both ARM64 and AMD64 passed the
`--fresh-install` tests with tracing on and off. Each run checked delivery,
timeout and cancellation before and after `wineboot --update`, using a new
prefix and verifying the installed framework and native mount driver bytes.

On private `0243`, the repository driver tests passed with and without
tracing. The traced run included the optional 1.25 header clients and
recorded 1,852 driver events, with none unmatched or omitted: 154 paired
entries, 106 unloads with returns and cleanup results, 62 paired SCM STOP
requests and 51 host loops returning zero. Separately, the server recorded
2,830 process-status events (1,873 self-requests, 5 external requests and
952 exits). The default run emitted none of those traces.

With the separately built framework, the 1.15 `--request-send` client on
ARM64 and AMD64 first failed without a mapping (`0xc0000034`). Each of two
cold starts per architecture then delivered one request, timed out one and
cancelled one. This client opens an existing device, not a named file target.
The queue runs used AMD64 observers for ARM64 drivers and ARM64 observers
for AMD64 drivers. Both recorded 244 ticks before drain, no further ticks
through the final sample at 62 seconds, and nine dispatches including three
rejections. The AMD64 driver needed one bounded STOP retry after device close.

On private `0242`, the traced run recorded 1,820 driver events with no
unmatched or omitted records. All 152 entry calls had returns, all 104
unloads had returns and cleanup results, and all 60 SCM STOP requests had
results. All 49 host loops exited with status zero. The server recorded
2,764 process-status events separately: 1,829 self-requests, 5 external
requests and 930 exits. The default run emitted no driver, loader or
process-status traces. Both runs passed the device interface checks on
ARM64, i386 and AMD64.

On private `0240`, the full driver run recorded 1,779 driver events: 149
paired entries, 101 complete unload sequences (call, return and cleanup),
57 paired STOP requests and 47 host loops, all ending with status zero.
The same run captured 2,665 separate process-status records: 1,763 self-requests,
5 external requests and 897 exits. The default run emitted no driver, loader
or process-status traces.

A separate AMD64 check used a private diagnostic server freshly rebuilt from
the production source. [The C probe](../../tests/runtime/process-status.c)
waits for each original child process handle to signal before calling
`GetExitCodeProcess`, so a result of 259 is a real exit code in this test.
The five cases cover zero, 259, a high-bit value, all bits set and immediate
exit. [The Python checker](../../tests/runtime/process-status.py) verifies
matching self-requests and final exits with the trace enabled, and no
process-status records when the setting is unset or `0`. All three modes
passed with both tested Python versions.

On private `0239`, the traced run with the optional 1.25 clients produced
1,779 records with no parser omissions: 149 paired entries, 101 matched
unload sequences, 57 paired STOP requests and 47 host loops exiting with
status zero. The default run again emitted no driver or loader traces. Both
passed the metadata driver on three architectures. The separate 1.15
`--request-send` runs produced 153 records each on ARM64 and AMD64, rejected
the unmapped component, then completed two cold cycles with one live delivery,
one queued cancellation and one timeout per cycle. All four hosts exited zero.

The mixed AMD64-observer/ARM64-driver queue check ran for 62,031 ms; the
AMD64-only check ran for 62,034 ms. Each verified nine dispatches including
three rejected requests. Both stopped at 244 timer ticks and stayed there
during the one-second drain check. AMD64 needed one permitted `ERROR_BUSY`
retry after close. The original hosts exited zero. These are synthetic queue
and timer observations, not application frame-time measurements.

On private `0237`, the traced run with the optional 1.25 clients produced
1,738 driver events. All 146 entry calls had matching returns, all 98 unload
calls had returns and cleanup results, and all 54 SCM STOP requests had
results. All 45 host loops exited with status zero. Compared with the same
build using the previous nested test, the only change in event counts by
service and status was six more `STATUS_DEVICE_BUSY` unload rejections:
three per child after startup. The default run passed without emitting any
`driverinit` or `wdfldr` traces. Both runs exercised the completion, scheduler
and partial MDL drivers on ARM64, i386 and AMD64, and each ran two 50,000-operation
AVL checks.

The runner makes a new prefix and builds the probes from source. The shared
image calls the last entry of a 438-entry inline table and a 444-entry table
returned through a pointer slot. It also exercises rollback, a gated
cross-thread unload and three host shutdowns: normal, failed final unbind
after unload, and failed cleanup after failed entry.
The separate-image test uses a private component, `OrchardSplit`. It calls
`StartServiceW` to check errors 2 (unmapped) and 1114 (mapped, provider
image absent), rather than relying on the shell's 8-bit exit status, which
would show 90 for 1114. Both failures must leave the client stopped and both
images absent. It then installs the provider and starts the same client.

The separate client and provider images exercise the v2 ABI. The test
provider supports 1.25; a client targeting 1.31 with a minimum of 1.25 can
use the 453 negotiated entries rather than the 458 in its headers. The test
checks both count fields, a pointer to an array of pointer-sized structure
sizes and a call through the last available entry. The fixtures implement
only the functions and sizes under test, not a usable KMDF library.
The AMD64 case requires FEX, a MinGW DDK and an import-library tool. The
i386 cases require the 32-bit runtime and translator.

### Optional check with the public KMDF 1.25 headers

Point `FINEWINE_TEST_KMDF_125` at a trusted local copy of the public header
directory, not the root of the Microsoft repository. The runner does not
download a WDK or require one for the other checks.

```sh
FINEWINE_TEST_KMDF_125="$WDF_SRC/src/publicinc/wdf/kmdf/1.25" \
  bash tests/runtime/driver-checks.sh "$RT" "$SRC" "$OBJ"
```

`driver-wdf-ddi.c` includes the public driver and miniport inline functions
with Wine's DDK types. It supplies its own binding glue, explicitly selects
`__stdcall` for the i386 table and uses Clang for the AMD64 client object.
It does not link Microsoft's driver entry library. The private test component
`OrchardDdi` accepts only a 1.25.0 request with a pointer slot. Its provider
uses driver object extensions to associate a WDM object with a framework
driver. It rejects the mode that would require replacing WDM dispatch, then
accepts a non-PnP client that retains its own dispatch and unload handlers.
The test checks the owned registry path, both lookup directions, duplicate
creation and provider lifetime. Retiring the driver object does not release
the binding. A provider unload must still fail until explicit unbind.

`WdfGetDriver` reads the public globals directly. `WdfDriverMiniportUnload`
calls `WdfDriverMiniportUnloadOverride`; **the test client** sets that pointer
to entry 201. This is not evidence about the Windows stub's initialization.
The test provider implements only entries 116, 117, 118, 120 and 201. The
1.25 headers treat the first 453 functions as available, so such a table
would be unsafe for arbitrary clients. The test neither registers a system
`KmdfLibrary` mapping nor installs `Wdf01000`.

The host supports one client or provider role per service. It does not bind
class extensions or pass pointers across hosts. The checks do not establish
a complete driver API, arbitrary worker rundown, kernel privileges on macOS,
or a resolution of the historical game error `13-131078-288`. The earlier
CrossOver investigation in [note 14](14-ace-core-regression.md) concerns a
different build.

## References

- [Runtime patch index](../../patches/README.md) and [driver checks](../../tests/runtime/driver-checks.sh).
- DWProton Wine `635747b5530b`, in particular `cd7d160` and `7242bc1` for
  the component loader and library registration. The standalone patch does
  not import the placeholder framework provider.
- Microsoft Windows Driver Frameworks: [binding structures and callbacks](https://github.com/microsoft/Windows-Driver-Frameworks/blob/b6191d9543441329154da32f7ab9bdd97228dd3c/src/framework/shared/inc/private/common/fxldr.h),
  [provider registration](https://github.com/microsoft/Windows-Driver-Frameworks/blob/b6191d9543441329154da32f7ab9bdd97228dd3c/src/framework/kmdf/src/dynamic/version/version.cpp)
  and [table counts and layout](https://github.com/microsoft/Windows-Driver-Frameworks/blob/b6191d9543441329154da32f7ab9bdd97228dd3c/src/framework/kmdf/src/librarycommon/fxlibrarycommon.cpp).
- Microsoft WDF [driver object extension storage](https://github.com/microsoft/Windows-Driver-Frameworks/blob/b6191d9543441329154da32f7ab9bdd97228dd3c/src/framework/shared/core/km/fxdriverkm.cpp#L128-L169),
  [driver creation](https://github.com/microsoft/Windows-Driver-Frameworks/blob/b6191d9543441329154da32f7ab9bdd97228dd3c/src/framework/shared/core/fxdriverapi.cpp#L177-L326),
  [1.25 function availability](https://github.com/microsoft/Windows-Driver-Frameworks/blob/b6191d9543441329154da32f7ab9bdd97228dd3c/src/publicinc/wdf/kmdf/1.25/wdffuncenum.h#L126-L133)
  and [miniport unload wrapper](https://github.com/microsoft/Windows-Driver-Frameworks/blob/b6191d9543441329154da32f7ab9bdd97228dd3c/src/publicinc/wdf/kmdf/1.25/wdfminiport.h#L100-L120).

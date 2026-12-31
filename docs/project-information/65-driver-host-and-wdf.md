# 65. Driver host lifetime and WDF binding

> **2026-12-29, standalone Wine on Apple Silicon, macOS 27.2.**
> [Wuthering Waves on 0273](#0273-launcher-result) reached shader compilation but exited before login with Wine debug channels on and off.
> [Later runs through 0281](#0281-open-results-and-launcher-control) also exited before login. The driver tests do not establish the cause.
> FineWine does not bundle KMDF. The tests use self-built drivers in user-mode hosts, not Windows kernel protection.

See the [setup and test commands](../../scripts/README.md#optional-kmdf-build-and-client-check),
[trace formats](#collecting-a-startup-trace) and [build requirements](#reproducing-the-checks).
The [runtime patch index](../../patches/README.md#runtime-patch-details) lists the individual changes.

## What changed for a driver that imports `wdfldr.sys`?

Before `0211`, `WdfVersionBind` returned shared globals and an unimplemented table even for all eight negative tests on ARM64 and i386.
The standalone loader now reads `Service` under `HKLM\System\CurrentControlSet\Control\Wdf\Kmdf\<component>\Versions`.
It tries `major\minor\build`, `major\minor`, `major`, then the base key. Only missing keys or values allow fallback.
A malformed mapping fails. The selected service must load, register its library and supply client callbacks.

### Scope of the DWProton comparison

DWProton `11.0-20` (`7ded21b10521`) pins Wine `635747b5530b`. Its INF maps `KmdfLibrary` major version 1 to the demand-start `Wdf01000` service.
`AddService` flag `0x800` requests a start during installation, not persistent automatic startup.
Its loader maps component-load failures to `STATUS_DLL_INIT_FAILED`. FineWine preserves the lookup status.
The distribution's title options and Wine overlays do not implement KMDF. The change from `11.0-19` adds thread-profiling exports, not a new provider.

| Layer | Evidence at the Wine pin | Standalone decision |
|---|---|---|
| Service and module lifetime | `0092957` uses the service name in the driver extension; `0fd1c9d` reports loaded modules to the server. | Check the actual host and module list. The standalone series already has driver module tracking, open-file and completion lifetime work. |
| Device properties and buffers | `71a9518` handles `DevicePropertyContainerID`; `0550176` retains section views used by MDLs. | Both trees cover the same 18 property cases here. Standalone already keeps views alive and adds partial MDLs. This does not imply hardware DMA support. |
| Framework loader | `cd7d160` and `7242bc1` implement component lookup and library registration. `WdfVersionUnbind` is a success-only C stub, and class binding is stubbed. | Use the local registration, rollback and unbind paths. Class extensions remain unsupported. |
| Framework provider | `df96638` and `ecc81be` register the provider and fill slot 201 in a shared 1,024-slot array. | Do not treat the array as a KMDF implementation. Exercise the separately built WDF provider instead. |
| Declarations versus execution | `231a2fb` exports `MmCopyMemory` but reports zero bytes and `STATUS_NOT_IMPLEMENTED`. | A non-stub `.spec` line alone is not a behavioral test. |

This comparison covers the pinned sources. The standalone build uses selected ARM patches followed by `patches/runtime`, not the x64 CrossOver series.

### First-install controls with a native framework

A fresh `0232` prefix and a self-built ARM64 1.15 client gave these results after `wineboot --init`:

| Runtime copy | Result on a cold client start |
| --- | --- |
| Unmodified, no provider or mapping | Lookup failed with `0xc0000034`; SCM reported Win32 2. |
| Major-version mapping and demand-start service, native provider placed among Wine builtins | Selection reached depth 1, but the image was absent in the prefix. Image load and bind returned `0xc0000142`; SCM reported 1114. |
| Same service and mapping, explicit `CopyFiles` to the drivers directory | The installed PE matched the input. Two cold starts each reached registration, bind, memory and timer checks, explicit unbind and host exit zero. |

Wine's builtin installer checks signatures in `dlls/setupapi/fakedll.c`. A native PE needs an explicit file copy.
The AMD64 provider also passed with its matching client. Adding `0x800` started the ARM64 provider during installation, but the next SCM still reported `STOPPED` with `ERROR_SERVICE_NEVER_STARTED` (1077).
The `--inf-install` fixture uses a disposable runtime copy, never an existing prefix.

### Fresh prefix provisioning and update

A forced update also runs `DefaultInstall.ntarm64`. SetupAPI can replace an existing service's type and binary path even when `NOCLOBBER` protects other fields.
The [preparation tool](../../scripts/README.md#new-kmdf-developer-prefix) therefore creates a new prefix without editing `wine.inf`.
It requires a trusted, matching PE, rejects existing framework files or mappings and publishes the receipt only after a cold readback.

On `0243`, `--fresh-install` passed before and after `wineboot --update` with ARM64 and AMD64 providers.
Each client delivered one request, timed out one and cancelled one. The provider bytes did not change.
An unmodified runtime preserved an unrelated disabled service, mapping and file in a separate prefix. This does not test migration to a different Wine build.

## Running a prepared workspace

The [developer command](../../scripts/README.md#launch-a-prepared-kmdf-workspace-from-finewine) checks a trusted workspace, runtime inventory, installed files, service and mapping before a direct C: launch.
It neither manages the prefix nor chooses a fallback runtime. These checks detect build mismatches, not tampering.

On `0250`, both architectures passed the named-target test through FineWine before and after an update without creating `.finewine-apps`.
A separate `0247` test launched WebView processes, but two white [host snapshots](64-embedded-browser-presentation.md#how-to-distinguish-rendering-from-presentation) cannot establish what the browser displayed. The game comparisons below used a separate UI harness.

## Wuthering Waves: which dependency was missing?

On `0221`, the first ARM64 driver requested `KmdfLibrary` 1.15.0, minimum minor 15, with 444 functions.
Lookup and `DriverEntry` failed with `STATUS_OBJECT_NAME_NOT_FOUND`. The SCM reported Win32 error 2.
The AMD64 game executable did not determine the driver architecture: on `0224` an AMD64 provider failed to load (`0xc0000142`, Win32 1114), while an ARM64 provider let both drivers initialize.

### 0232: Enter Game with and without the framework

Two private prefixes used the same installed resources and launcher settings. Each ran **Enter Game** twice. The tests used a separate build of the Microsoft KMDF 1.33 sources with TUR support files.

| Prefix | Driver observations on both attempts | Dialog captured on repeat |
| --- | --- | --- |
| Packaged `0232` | The first ARM64 ACE-CORE driver requested `KmdfLibrary` 1.15.0 (444 entries). Lookup and `DriverEntry` returned `0xc0000034`; the SCM reported `STOPPED`, Win32 2. No provider was selected. | `1-1720-1000015145`: unable to load the driver. |
| `0232` plus the [first-install fixture](#first-install-controls-with-a-native-framework) | Both ARM64 drivers selected the major-version mapping. Framework registration, bind and both entry points returned zero. Both services reached `RUNNING` and then stopped. | `13-131078-288`: security component malfunction, about 49 seconds after **Enter Game**. |

Both mapped attempts also showed a network error. Driver unload requests preceded host shutdown. The provider unloaded during shutdown.
The traces did not identify who requested the unload. The first missing dependency and the later security error are distinct.

### 0233 with isolated loopback

The initial sandbox denied outbound loopback. A separate `0233` run allowed isolated test listeners without exposing host services.
The security error recurred alongside a UE4 fatal error. Neither the network comparison nor the partial MDL fix established a cause.
With system networking and installed UHD resources, `0237` got past the launcher's waiting screen but still returned before login.

### 0234: x64 FH4 exception handling

[0234](../../patches/runtime/0234-msvcrt-fh4-bbt.patch) accepts the basic block transformation (BBT) bit and decodes the five-byte compact integer.
An [x64 caller](../../tests/runtime/msvc-fh4.cpp) ran the same [assembly frames](../../tests/runtime/msvc-fh4.S) on two threads through `vcruntime140_1.dll` and `ucrtbase.dll`.

| FH4 function header | Before | After |
|---|---|---|
| Plain (`0x38`) | FH4 caught it | FH4 caught it |
| BBT (`0x3c`), one-byte field | Fell through to FH3 | FH4 caught it, decoded `0x1` |
| BBT (`0x3c`), five-byte field | Fell through to FH3 | FH4 caught it, decoded `0x92345678` |
| Reserved bit (`0xb8`) | Rejected, FH3 caught it | Rejected, FH3 caught it |

The integer reader passed all 152 value and alignment cases after the fix. The [offline tests](../../tests/runtime/build-msvc-exceptions.sh) do not identify the game's exception handler.

### 0240 with process-status tracing

With the DX11 option checked and unchecked, the client requested its own termination and exited with `0xDEADC0DE`, followed by its parent.
Both attempts loaded `dxgi` and `d3d11`. The checkbox does not establish different graphics backends.
A [process-status trace](../../scripts/README.md#process-exit-status-check) identifies the requesting process, not which module made the request or why.

### 0250 launcher comparison

The first attempt on `0250` lasted much longer than the repeat. Both used the same launcher, private prefix, installed UHD tier and ARM64 provider.
Do not infer a fixed service lifetime from a single run.

| Attempt | Client image to exit | Client image to first driver RUNNING | RUNNING to STOPPED, in entry order | Last STOPPED to client exit |
| --- | ---: | ---: | ---: | ---: |
| First | 208.250 s | 51.512 s | 74.349 / 70.797 s | 82.389 s |
| Same launcher and client app | 56.588 s | 4.733 s | 30.216 / 30.209 s | 21.594 s |

### Launcher results through 0273

Times are seconds from client image load to exit and from each driver's `RUNNING` to `STOPPED`, in entry order.

| Runtime | Client | Driver 1 | Driver 2 | Observation |
|---|---:|---:|---:|---|
| `0253` | 51.113 | 30.208 | 30.206 | The notification exceeded the buffer capacity. |
| `0254` | 50.996 | 30.210 | 30.185 | Device registration and link publication did not establish a successful open. |
| `0258` | 51.023 | 30.217 | 30.198 | Screen capture failed. The last visible screen is unknown. |
| `0259` | 51.136 | 30.233 | 30.225 | Both hosts exited zero. The client still exited. |
| `0261` | 50.898 | 30.197 | 30.211 | The first driver host, not the client, made the 25 failed drive lookups. |
| `0264` | 50.785 | 30.194 | 30.187 | The notification still exceeded capacity. |
| `0265` | 50.808 | 30.212 | 30.227 | Both drivers unloaded on request. |
| `0266` | 51.578 | 30.219 | 30.193 | None of the 69 CREATEs went to those hosts. |
| `0269` | 51.653 | 30.208 | 30.220 | The file lock warning disappeared, but the client exited. |
| `0273` | 50.740 | 30.196 | 30.194 | Neither host received any of the 73 completed CREATEs. |

### 0273 launcher result

Both runs used the official launcher, installed UHD resources, DX11 unchecked and the same isolated ARM64 provider.
Both reached shader compilation and returned to the launcher before login. The private copy passed all 905 resource checks after restoring two missing video files.

- **Traced:** Both drivers bound KMDF, published devices and links, returned from entry and unloaded on request. Both hosts exited zero.
  The client requested its own exit with `0xDEADC0DE` 16.756 seconds after the last driver stopped. The 31 periodic DOS lookup failures identify no target.
  The notification exceeded capacity, so its text was not read. This run did not confirm the earlier `13-131078-288` code.
- **Reduced logging:** With `WINEDEBUG=-all`, no device-open or notification comparison and only process-status tracing, a child and parent exited with the same code 10 ms apart.
  Without image names this run cannot identify the processes or measure driver lifetimes.

Neither the [ACE troubleshooting guide](https://gamesafe.qq.com/article/1178.shtml) nor [Valve's Proton guidance](https://partner.steamgames.com/doc/steamhardware/proton) diagnoses this exit.
A publisher explanation or a known-good comparison on the same version and architecture would be more informative than a running service status.

## Driver host and service lifetime

### What the host owns

A service name, a mapped image and a binding have separate lifetimes. `winedevice.exe` can host several services from one image.
The host reserves each name through entry and unload. The PE machine of the driver selects the host, independently of the application.
Module classes 11 and 77 count image views, not services.

`0211` associates library registration with the current service on the entry thread and restores that context after a nested load.
It copies the callback descriptor and calls the provider outside the registration lock with the actual client object and registry path.
The dependency spans registration through the return from unregistration. A bound provider returns busy on normal STOP.
It may refuse decommissioning and accept a retry. If release fails after `DriverUnload`, the host retains the name, code and dependency until exit instead of calling unload twice.

### Why a stopped driver could show exit code zero

Before `0213`, `StartServiceW` could fail while both service status APIs reported `STOPPED` with exit code zero.
The host now reports the initialization error and permits a retry. If automatic cleanup also fails, `ZwLoadDriver` preserves the entry error while the service records the cleanup error that prevents reuse.
The fault test expects 995 for failed cleanup, not 5 for entry or zero.

### Why binding alone does not create a framework driver

`WdfDriverCreate` needs driver object extensions even after a successful bind.
With `0214`, one of eight racing allocators succeeds, the others report collisions and all find the same allocation.
The extension lives with the object, not the service name. Failed initialization, deletion and name reuse must not transfer storage.

### What happens when the provider supplies a device name?

The [KMDF provider](https://github.com/microsoft/Windows-Driver-Frameworks/blob/b6191d9543441329154da32f7ab9bdd97228dd3c/src/framework/kmdf/src/dynamic/version/version.cpp#L349-L405) queries `DbgPrintOn` and registers a control device.
`0220` supplies the query interfaces and reads the [diagnostics key](https://learn.microsoft.com/en-us/windows-hardware/drivers/wdf/registry-values-for-debugging-kmdf-drivers#dbgprinton) on each call.
`0221` opens the provider's own unfiltered device with `FILE_READ_DATA`. The host completes CLEANUP before commissioning, holds the file through decommissioning, then completes CLOSE before unload, even if CLOSE pends.
A refused CREATE prevents commissioning. A refused decommission keeps the file open. An extra reference blocks unload. This path does not support another driver's stack.

### Why waiting for STOP was insufficient

The SCM can return from STOP before the host exits. The [observer](../../tests/runtime/driver-wdf-host.c) opens the original process before STOP, waits for that handle and checks the exit code before querying both module lists.
A nested provider can lack an SCM process association. If the host cannot release it, it reports `STOPPED` with `ERROR_BUSY` (170) and retains the code until exit.
On a normal shutdown the unload marker must also confirm both unbinds.

## 0247 to 0250 driver controls

| Patch | Regression check | Limit |
|---|---|---|
| `0247` | [The process test](../../tests/runtime/driver-process.c) compares referenced processes with NT queries across nine client and host pairs. | Debug-port presence is not a debugger object. Only 64-bit hosts export the WOW64 query. |
| `0248` | [The two-host test](../../tests/runtime/multihost-checks.sh) verifies that one instance stopping cannot overwrite another's running state. | Individual trace reports differ from aggregate service status. |
| `0249` | [The bugcheck test](../../tests/runtime/driver-bugcheck.c) checks collisions, copies, races and reuse. | No crash dispatch or dump generation. |
| `0250` | [The push-lock test](../../tests/runtime/driver-pushlock.c) checks reader and writer contention, wakeups and APC state. | Default flags only, no private wait-block ABI. |

## 0270 service configuration and deletion

The [configuration probe](../../tests/runtime/service-configuration.c) failed 11 of 68 checks on `0269` and passed all 68 on `0270`.
An unrelated update preserves both dependency lists. Explicitly empty lists clear them. A previously opened handle cannot start a deleted service, but the SCM can still start a temporary driver host.
Dependency ordering and `QueryServiceConfigW` reporting are outside this change.

## Processor and synchronization checks

[The scheduler checks](../../tests/runtime/driver-scheduler.c) cover nested affinity masks, invalid groups, per-processor broadcasts, guarded mutex contention and APC state.
Wine models one group and uses a worker barrier, not hardware interrupts. Since `0226`, `KeAreAllApcsDisabled` also accounts for logical IRQL at or above APC level.
The [file lifetime check](../../tests/runtime/driver-lifetime.c) defers the last reference after handle cleanup and checks CLOSE.

## Ordinary executive timers

The pinned [timer wrapper](https://github.com/microsoft/Windows-Driver-Frameworks/blob/b6191d9543441329154da32f7ab9bdd97228dd3c/src/framework/shared/inc/primitives/km/mxtimerkm.h#L108-L230) calls `ExAllocateTimer` even without tolerance or high resolution.
`0230` adds allocation, setting, cancellation and deletion. A new setting cannot lose its callback behind an older queued callback. Missed ticks of the same setting do not accumulate.
Deletion waits for callbacks or keeps storage alive until they finish.

On ARM64, i386 and AMD64, the same scheduler probes failed lookup on `0229` and passed on `0230`.
The 1.15 client replaces a one-minute deadline with a 10 ms one-shot and verifies the callback's parent. Only the separate soak modes test sustained operation.

## WDM timers and coalescing windows

`0235` ties each pool callback to both the timer and its current setting. Synchronization waits consume a signal. Notification waits do not.
Cancelling future ticks leaves an expired signal and queued DPCs intact. Stop producers, cancel and flush DPCs before freeing their context.

`0236` fixes a [threadpool wakeup](../../tests/runtime/threadpool-timers.c): a 100 ms timer with 6 seconds of tolerance could share a 5 second deadline.
Inserting a strict 200 ms timer behind it must bring the wakeup forward. The pool now rechecks insertions inside the first timer's window.

### Asynchronous request timeouts

In `--request-timeout`, a stopped target queues two requests. One must time out, the other must complete by explicit cancellation, and neither may reach the device.
This case does not exercise `IoSetCompletionRoutineEx`.

### Running target and IRP completion

`--request-send` first sends a separate zero-buffer IOCTL to the running target. Each ARM64 and AMD64 cold cycle delivered and completed it once before the two stopped requests.
KMDF can [fall back to ordinary registration](https://github.com/microsoft/Windows-Driver-Frameworks/blob/b6191d9543441329154da32f7ab9bdd97228dd3c/src/framework/shared/inc/private/km/fxirpkm.hpp#L135-L164), so successful delivery alone does not prove it used extended registration.

### Completion selection and driver lifetime

The [three-device test](../../tests/runtime/driver-completion.c) failed 7 of 13 ordinary cases on `0236`. All 13 passed on `0237` with ordinary and extended registration on ARM64, i386 and AMD64.

- Each stack location tests the current status, which a lower callback can change. Cancel-only selection checks `Irp->Cancel`, not just `STATUS_CANCELLED`.
- A missing or filtered callback propagates pending. An invoked callback decides whether to mark it again.
- Extended registration holds the owner and device through the callback, releases them even when filtered and never touches the IRP after invoking the driver.
  The [nested test](../../tests/runtime/driver-nested.c) checks that a pending registration blocks owner unload.

## Partial I/O buffers

`0233` implements `MmSizeOfMdl` and `IoBuildPartialMdl`. A three-byte buffer across a 4 KiB boundary requires two pointer-sized page entries.

| Driver | Header | `IoAllocateMdl` size on `0232` | Size on `0233` |
| --- | ---: | ---: | ---: |
| ARM64 or AMD64 | 48 | 56 | 64 |
| i386 | 28 | 36 | 36 |

[The MDL probe](../../tests/runtime/driver-mdl.c) checks offsets, nesting, zero-length remainders, nonpaged buffers and reuse.
The host tracks full allocation capacity when the array exceeds `MDL.Size`. [View lifetime](../../tests/runtime/mdl-view-lifetime.c) protects Wine aliases, not physical pages or hardware DMA.

## Control-device initialization and I/O queues

`--soak` handles control requests in a WDM callback. `--queue-soak` uses a sequential KMDF queue.
On `0231` the queue failed to initialize. `0232` sets `DO_DEVICE_INITIALIZING` before publishing a device. KMDF clears it when initialization finishes.
The same ARM64 and AMD64 clients then dispatched nine requests. Two short buffers and an unknown code returned no bytes. The first successful reply had sequence number four.

A separate cancellation test held the first request, queued DRAIN and QUERY, then cancelled DRAIN alone.
DRAIN returned `ERROR_OPERATION_ABORTED` without reaching the driver. QUERY was the second callback. This does not test cancellation after the driver takes ownership.

### Cold starts with an AMD64 application

The default observer is ARM64. The two explicit AMD64 observer modes use FEX, a private C: drive and a new server for each cycle.
They verify `GetProcessInformation(ProcessMachineTypeInfo)` on the observer and the live host. An ARM64X file header or `IsWow64Process2` alone cannot distinguish both running machines here.

```sh
headers="$WDF_SRC/src/publicinc/wdf/kmdf/1.15"
bash tests/runtime/kmdf-checks.sh "$RT" "$SRC" "$OBJ" "$headers" "$KMDF_AMD64_SYS" --amd64-queue-soak
bash tests/runtime/kmdf-checks.sh "$RT" "$SRC" "$OBJ" "$headers" "$KMDF_ARM64_SYS" --mixed-queue-soak
```

| Runtime 0273 | Observer machine | Host machine on all three starts | Final sample | Queue dispatches |
|---|---|---|---:|---:|
| AMD64 driver and provider | AMD64 (`0x8664`) | AMD64 (`0x8664`) | 62.036 s | 9 |
| ARM64 driver and provider | AMD64 (`0x8664`) | ARM64 (`0xaa64`) | 62.033 s | 9 |

Each run recorded 0, 80, 160 and 244 callbacks, then 244 at drain and one second later. All six original hosts exited zero.
Both modes rejected a mismatched provider before creating a prefix. An observer built with the wrong expected host machine failed on the first cycle.

## Request metadata and WMI provider IDs

These counts describe imports of the optional KMDF 1.33 provider, not the 1.15 client's table.
[The inventory tool](../../tests/runtime/kmdf-imports.py) selects the matching ARM64X view and follows HAL forwarders. A named export can still be a C stub. Exit zero means the inventory was read.

| Provider | Runtime | Imports | Named, not `.spec` stubs | Absent | `.spec` stubs |
|---|---|---:|---:|---:|---:|
| ARM64 | `0237` | 196 | 164 | 21 | 11 |
| ARM64 | `0239`–`0242` | 196 | 170 | 15 | 11 |
| ARM64 | `0243`–`0246` | 196 | 171 | 14 | 11 |
| AMD64 | `0237` | 191 | 159 | 21 | 11 |
| AMD64 | `0239`–`0242` | 191 | 165 | 15 | 11 |
| AMD64 | `0243`–`0246` | 191 | 166 | 14 | 11 |

- `0238` tracks activity IDs on the logical thread and IRP. An explicit zero GUID differs from a null pointer, which requests the original issuing thread's nonzero ID. Missing associations return `STATUS_NOT_FOUND`.
- System-allocated IRPs keep wake marks through retained completion and clear them on reuse. This does not wake hardware or implement PoFx.
- `0239` provides stable host-local WMI device identifiers, not event delivery. The [metadata test](../../tests/runtime/driver-metadata.c) passed three cycles per architecture. Omitting the wake marks made all three fail.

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

`0243` later implemented `IoUnregisterPlugPlayNotificationEx`. The table describes `0239`, not every later build.

### File creation on behalf of another process

`IoGetInitiatorProcess` needs the process on whose behalf a file was created. The thread querying it later need not be the initiator. A current-process substitute would return incorrect results.

## Device interface lists

`0241` counts UTF-16 units in the W API and converted bytes in the A API, including the final list NUL.
On code page 936, [two interfaces](../../tests/runtime/interface-nodes.c) needed 146 UTF-16 units. The W API had returned the encoded byte count, 148. A buffer of 145 units must return `CR_BUFFER_SMALL`.
`0242` supports filtering by physical device object (PDO) and including inactive registrations in `IoGetDeviceInterfaces`.

## Device interface notifications

`0243` copies the class GUID, replays active interfaces on `INCLUDE_EXISTING` and queues private name copies for delivery outside the lock.
The queue serializes callbacks in this host. That order is not a Windows guarantee.

- Both unregister calls drop queued events. Legacy unregister can return during a callback. [Ex](https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/wdm/nf-wdm-iounregisterplugplaynotificationex) waits for a callback on another thread. Self-cancellation defers release until return.
- An idle subscription blocks ordinary unload. Failed initialization cancels subscriptions. The host retains the image if callbacks fail to drain within five seconds. The timeout itself was not exercised.
- A pending start publishes nothing until `IRP_MN_START_DEVICE` succeeds. A failed start drops the request. Deletion withdraws active interfaces and rejects late registrations.
- [The interface test](../../tests/runtime/driver-interfaces.c) checks separate `Linked` values for reference strings sharing one link per PDO and class. The first enable creates it and the last disable removes it.

## Device file names at CREATE

`0244` passes the counted UTF-16 suffix after resolving the device, including its leading separator. An exact open has an empty name.
The file owns the suffix through pending CREATE, CLEANUP and CLOSE. On `0243`, the enumerated `\Branch` path failed before a second CREATE. On `0244`, both base and child opened on ARM64 and i386.
Ordinary named objects, Unix devices and provider control opens do not gain a child namespace.

## Querying an open device file name

With `0245`, the owner answers `IRP_MJ_QUERY_INFORMATION`. In the [query test](../../tests/runtime/driver-query.c), both `\Alias` and `\Pending` return `\RePlY\Ω`, one inline and one asynchronously.

- `NtQueryInformationFile` returns a counted string without a terminator. On overflow the length describes the full name, but `IoStatus.Information` counts only bytes returned. A completion beyond the allocation fails.
- `NtQueryObject` combines the device and relative names. The required size includes the caller's header and a trailing NUL. WoW64 rebuilds the pointer in the 32-bit buffer.

## File-target notifications

`0246` supports `EventCategoryTargetDeviceChange` within one host. Registration queries `TargetDeviceRelation` with the open file and requires one referenced PDO.
The subscription holds the driver and PDO, [not the file](https://learn.microsoft.com/en-us/windows-hardware/drivers/kernel/registering-for-target-device-change-notification). After CLOSE, the old pointer is an identifier only.
The server permits one nested level of same-host I/O while a relation query or synchronous report blocks the request thread.

### KMDF named target

The [builder](../../scripts/build-finewine-kmdf.sh) corrects `IoFileObjectType` in its scratch DDK. An extra dereference previously caused `STATUS_OBJECT_TYPE_MISMATCH` after CREATE.
The [root driver](../../tests/runtime/driver-kmdf-pear.c) checks relation queries without and with the open file. Node removal must trigger exactly one `EvtIoTargetRemoveComplete`, target close, CLEANUP, CLOSE and unbind before and after an update.
The test covers surprise removal, not query-remove vetoes, cancellation, hardware-profile events or cross-host delivery.

## 0251 to 0254 synthetic checks

- `0251`: [Service notification checks](../../scripts/README.md#service-notification-checks) use synthetic messages. A valid expectation and `trace+servicenotify` are both required. The diagnostic rejects unreadable ranges, invalid lengths and over 1,024 UTF-16 units. It does not answer the dialog.
- `0252`: [Audit parameters](../../tests/runtime/driver-audit.c) test record construction, not delivery to a security log.
- `0253` and `0254`: [Driver I/O traces](../../scripts/README.md#driver-io-traces) distinguish dispatch, completion, device creation and link publication. Opening a link for deletion does not confirm removal.
- `0255`: Server-side `device-open` reports the last stage. A pending handoff is not a successful CREATE. A missing name with `host=0000` identifies no service.

## 0256 to 0258 synthetic checks

- `0256` aliases `\GLOBAL??`, `\??`, `\DosDevices` and `\DosDevices\Global` within one prefix. [The security probe](../../tests/runtime/driver-security.c) verifies access checks and exclusive opens through aliases.
- `0257` sets `FO_SYNCHRONOUS_IO` for either synchronous mode and `FO_ALERTABLE_IO` only for alertable opens. `SYNCHRONIZE` alone sets neither. All nine client and host pairs passed.
- `0258` preserves link suffixes from the innermost link outward, then appends the caller's suffix. The [local open test](../../tests/runtime/driver-pointer.c) checks that a linked child reaches the driver.

## 0259 controls and test identity

The three missing-name probes still report `ERROR_FILE_NOT_FOUND`. The trace now separates `lookup-dos`, `lookup-device` and `lookup-pipe` from generic lookup failures.
Pinning the loader and disabling Dock names and presence in the fixture reduced generated bundles from 24 to zero per run.
This does not change normal app defaults or guarantee that macOS will reuse a privacy decision after a signature change.

## 0260 and 0261 synthetic checks

`0260` passes disposition, file attributes and create options through to the driver and returns `IoStatus.Information` at final completion.
The [CREATE checks](../../tests/runtime/driver-query.c) distinguish `FILE_CREATED`, `FILE_OPENED` and zero (`FILE_SUPERSEDED`) for inline and pending requests. Only reopening with `OPEN_ALWAYS` sets `ERROR_ALREADY_EXISTS`.
Driver-local opens still use `FILE_OPEN`. Extended attributes and allocation sizes remain unsupported.

`0261` separates missing drive letters (`lookup-drive`) from other DOS names without logging the letter.
The [trace verifier](../../tests/runtime/driver-io-check.py) requires all four namespace misses in a complete current suite.

## 0262 to 0264 synthetic checks

- `0262` resolves an existing `\Device\HarddiskVolumeN` file only with an exact MountMgr record, matching drive link and local volume. The [volume probe](../../tests/runtime/driver-volume.c) covers path boundaries and sharing errors. This is not a create or mount path.
- `0263` bounds NT byte counts and retries short directory entries. [The DOS probe](../../tests/runtime/dos-device-queries.c) checks long names and large buffers on all three client architectures.
- `0264` makes a provisional handle inheritable only after a successful claim. [The lifetime probe](../../tests/runtime/driver-open-lifetime.c) keeps a child alive while the opening thread exits and checks exclusive reopen. `STATUS_OBJECT_NAME_EXISTS` now preserves the handle and `FILE_OPENED` result.

## 0265 volume handles and regression checks

The opening thread owns the temporary MountMgr and disk handles until its private wait completes.
The directory open follows the volume access check and rechecks directory identity. `sample.txt\child` now yields `STATUS_OBJECT_PATH_NOT_FOUND` rather than `STATUS_NOT_A_DIRECTORY`.
The probe does not interrupt an active MountMgr query.

## 0266 process handle counts

`ProcessHandleCount` now counts live slots, not capacity. [The process probe](../../tests/runtime/process-handle-count.c) saw one extra event, 32 duplicates, one fewer handle after closing the original and a return to baseline after closing the copies.
`PROCESS_QUERY_LIMITED_INFORMATION` suffices. Synchronization alone does not. The volume probe checks for leaks after successful opens, sharing violations and missing parents.

## 0267 to 0269 native paths and lock completion

- `0267` checks Wineboot's system root and the actual drive identity before opening existing `\SystemRoot` files. [The path test](../../tests/runtime/driver-system-root.c) compares native and redirected views.
- `0268` delivered all nine missing packets for successful inline overlapped [file locks](../../tests/runtime/file-lock-completion.c). Low-bit events, immediate conflicts and skip-on-success remained silent.
- `0269` corrects `DriverStore` in both WOW64 redirectors. The service manager needed a separate fix in `0271`.

## 0271 to 0273 host selection and buffered requests

- `0271`: A 32-bit service installer must select the native `DriverStore` image and the redirected `DriverStoreX` image. Both load and unload checks passed.
- `0272`: Intermediate directory handles use metadata access. An exclusive parent no longer prevents child opens. Conflicts on the requested directory or leaf still fail.
- `0273`: `IoBuildDeviceIoControlRequest` snapshots `METHOD_BUFFERED` input, allocates the larger length and copies valid output only at final completion, before publishing status and signaling the event. A retaining callback can resume without losing the buffer.

The [buffered IOCTL test](../../tests/runtime/driver-buffered-ioctl.c) failed nine of ten cases per architecture on `0272`. All 30 passed on `0273`.
The traced suite accepted 25,251 `driverio` and 1,928 `device-open` records. Neither appeared in the default run. Both named-target and queue architectures, multihost, service configuration and notification checks passed.

## 0277 driver lifecycle notifications

In the [two-host test](../../tests/runtime/driver-notify-lifecycle.c), a
controller and child synchronize with events. Neither the child nor its
worker opens a device. On `0276` both hosts missed all three creations
and exits in the passive round. Explicit lookup in the next round produced
only creation callbacks. The referenced process's exit status already went
from `0x103` to `0x59`; status alone did not establish event delivery.

[0277](../../patches/runtime/0277-ntoskrnl-driver-lifecycle-notifications.patch)
uses successful server initialization and actual thread removal. A manager
subscribes only for the registered classes. Its FIFO holds a thread and hence
its process, not a recycled numeric ID, until the next exchange or teardown.
A registration epoch excludes older queued events. The driver host uses its
own checked query handle for the Ex object. An unqueryable process is not
replaced by another object. An unresponsive host can lose observations at
4,096 queued notifications or on allocation failure; delivery does not gate
process startup or termination.

Both hosts observed one creation and exit per subject with Ex, legacy and
thread callbacks. Repeated lookups produced no additional events. The Ex
creation record identified the creator, and the exit record was null.
Original thread references retained their IDs and process association after
exit. After the controller closed the original handles, each host could
reopen the same process object and read its final status, including after
the other host stopped. The separate [reentry probe](../../tests/runtime/driver-notify-reentry.c)
requires CREATE, CLEANUP and CLOSE on a second device during the callback.
The host pump services local requests while a serial worker executes the
callback. Unregister waits for outstanding calls, and the driver loader
retires registrations by service instance rather than by shared image.

These callbacks are asynchronous, not a synchronous creation veto or a
switch into the creator's or terminating thread's context. The Ex payload
is partial: the image name is queried when available, not a guarantee of
an exact open name, file object or command line. None of these tests
establishes the health or compatibility of a third-party driver.

## 0278 user image notifications

The earlier host only called image callbacks from its own driver loader.
[0278](../../patches/runtime/0278-ntoskrnl-image-mapping-notifications.patch)
queues the live image views at successful startup, then each later mapped
user PE. The server checks the receiving host's process query and memory-read
access before sending cross-process image metadata. The name is counted and
copied at enqueue time when available. A debugger attach does not replay
startup. The host preserves synchronous local driver loads and tracks
concurrent invocations, including while unregistering. User notifications
are asynchronous: an address is in the subject process, may no longer be
mapped when observed, and is never dereferenced by the receiving test driver.
This does not model signature policy or cross-host kernel image delivery.

On `0277` the [ARM64 probe](../../tests/runtime/driver-image-notify.c)
received neither the child EXE nor the [test DLL](../../tests/runtime/driver-image-library.c).
On `0278` the EXE arrived once, with matching identity, base, size and mode.
A held `SEC_IMAGE_NO_EXECUTE` view of the DLL generated no notification.
Two registrations of the same function produced two calls for a new load,
then one after a single removal, then none after both removals. Each reload
required the DLL to have left memory. A third removal failed as expected.

## 0279 object-only drive children

The [security probe](../../tests/runtime/driver-security.c) publishes a
temporary `R:` link in a private prefix only after checking the drive is
unused. An already-open observer counts real CREATE dispatches. On `0278`,
the bare drive and a `\GLOBAL??\R:\…` child reached the same device, but
`\??\R:\…` and `\DosDevices\R:\…` failed with `STATUS_OBJECT_PATH_NOT_FOUND`
before CREATE. Win32 extended, Global, GLOBALROOT, directory-relative and
multi-link paths already delivered the expected UTF-16 suffix.

[0279](../../patches/runtime/0279-ntdll-managed-drive-children.patch) keeps
the Unix fast path. Only an ordinary absolute child open with a missing path
and **no** Unix drive entry can use the additional server lookup. An existing
or dangling Unix symlink excludes this fallback. Only a live managed device
can consume the suffix. A mounted directory, other object, write denial or
failed CREATE does not authorize another attempt. The two spellings now
produce a single successful CREATE each; the test also distinguishes a
permission failure (zero CREATEs), wrong suffix (one rejected CREATE) and
missing link after close (zero CREATEs). The volume probe and system-root
checks on ARM64, i386 and AMD64 passed separately.

## 0280 object handle creation

The [self-query fixture](../../tests/runtime/driver-object-notify.c) creates
two read-only handles to the test host's own process and references them.
On `0279` the two opens produced no callback pairs, but referencing the
handles produced two. [0280](../../patches/runtime/0280-ntoskrnl-handle-create-callbacks.patch)
reports a pair for each actual `ObOpenObjectByPointer` call, including the
kernel-handle flag and the registration's own `CallContext`. The server
classifies a live pointer before allocation without dereferencing an
untyped pointer in the host. It reports the actual granted access on
success. A reference lookup and the open after unregister produced no
callbacks. The fixture does not modify the requested permissions.

This covers local driver-host process and thread pointer opens. It is **not**
a system-wide filter for user opens or handle duplication; cross-host
pre-operation authorization and altitude sorting are not implemented.

## 0281 open results and launcher control

[0281](../../patches/runtime/0281-ntdll-device-path-diagnostics.patch)
distinguishes a server handoff from a collected CREATE result. The private
[driver suite](../../scripts/README.md#driver-io-traces) emitted 1,892
handoffs but 1,891 claims, including five `STATUS_OBJECT_NAME_NOT_FOUND`
results from actual CREATEs. A client may exit before collection. The
classifier reported 1,601 opens; these include non-driver objects and
exclude paths whose header or first component cannot be bounded. The quiet
run emitted neither channel. Both runs passed, as did `--paths` validation.
A clean replay of 292 patches matched 85 source paths, both generations of
the three protocol headers (1011) and a reverse/forward replay from `0275`.

The same two test loaders and isolated 4.0 installation were used for the
following launcher controls, starting from the official launcher with the
installed high-quality assets and DX11 unchecked. The loaders retained
their original signatures. The runtime used private development modules,
including an independently built ARM64 KMDF 1.33 provider. The 0274 Unreal
video option was not enabled. Times are in seconds: client image load to
exit and SCM RUNNING to STOPPED, **not** time to the first unload request.

| Runtime | Client | First CORE | Second CORE | Observation |
| --- | ---: | ---: | ---: | --- |
| `0278` | 53.710 | 30.405 | 30.355 | Title screen, then exit |
| `0280` | 52.623 | 30.298 | 30.320 | Title screen, then exit |
| `0281` | 52.501 | 30.224 | 30.248 | Shader compilation visible, then exit |

On `0281`, `ACE-Base64.dll` appeared in the client loader events. There was
no corresponding observation of `ACE-BASE.sys`. These are different images;
neither a dependency on an AMD64 base driver nor its absence as the cause
has been established. The service executable made two create calls returning
1073 and two successful start calls, then exited with status zero after
0.423 seconds. The API channel identifies the caller, not the service name.
Both CORE drivers bound, published a link and returned success from entry.
Their hosts executed process notifications; the first also ran 121 user
image callbacks, 256 thread creations, 90 thread exits and two pre/post
open pairs. Invocations had matching returns. Registration windows differ
from process lifetimes; creation and exit counts need not match.

During the client lifetime the server recorded 65 handoffs and 65 successful
claims, all on other hosts. The client itself accounted for 63 of each.
There were 34 unresolved non-drive DOS lookups by the client. Between 6.694
and 36.844 seconds, 31 delegated calls were classified as single DOS names,
neither a drive nor a braced GUID, with `STATUS_OBJECT_NAME_NOT_FOUND` and
no returned handle. No names were logged. The records neither identify a
particular target nor exclude other attempted opens or transports. Do not
infer that these failures caused the unload.

Both hosts received unload requests and exited normally. The client's
service notification reported `Length=144`, `MaximumLength=8` bytes and
a non-null buffer. This explains the earlier capacity diagnostic, not the
message text. No data past that header was examined in layout mode. The
client requested its own exit with `0xDEADC0DE` and exited 17.058 seconds
after the last STOPPED report. No working login flow or resolution of the
previously displayed error has been established.

For comparison the self-built AMD64 observer's three cold starts per
architecture verified the actual host machine each time. Its ARM64 and
AMD64 queue cycles ran for 62,036 and 62,039 ms, each with nine dispatches
including three rejected requests and a stable 244 ticks after drain. The
AMD64 STOP needed one permitted busy retry. The separate named-target
checks also passed two cycles for each architecture. These are not tests
of an alternate driver selected by the game.

## Collecting a startup trace

Finish any runtime update and let Wine exit normally. In **Run Command**, enable logging for this run, add `+timestamp,+pid,trace+wdfldr,trace+driverinit` and run the command.
The first client supplies the service manager's stderr and channels. Explicit driver tracing skips prewarming. If Wine was already running, check the earlier launch log.
Pass custom log paths directly to the [offline reader](../../scripts/triage-bundle.py).

```sh
python3 -I scripts/triage-bundle.py run.log --format json
```

`driver_events` uses file order and line numbers in the supplied log, not positions before clipping. Text and Markdown show up to 30 events, split between the first and last 15.
Above 2,048 events, JSON keeps the first and last 1,024. `driver_events_truncated`, `driver_events_gap_after` and `driver_events_omitted` describe the gap.
Driver warnings can still come from that gap or beyond the 20,000-line general scan. Within one log, named service failures take priority over repeated WDF retries.

Inspect clipping markers before interpreting missing records. Match PID, TID and service, not adjacent lines: a thread can load nested providers and retry registration.
Image and setup failures precede `DriverEntry`. A missing entry point is not a successful call. A call without a return is inconclusive in an excerpt.

## Distinguishing lookup and bind failures

`Component` gives the target, minimum minor and count before negotiation. `Selected service` identifies a valid mapping, not a loaded driver.
Depth 3 means exact build, 2 minor, 1 major and 0 the unversioned key. `Invalid bind request` precedes registry access.
The same 1.25 client produced these results on ARM64, i386 and AMD64:

| Test condition | Loader trace | Result |
| --- | --- | --- |
| No mapping | `Service lookup failed, status 0xc0000034` | No provider load attempted. |
| Service mapped, provider image withheld | `Selected service` then `Provider bind status 0xc0000142` | The host could not initialize the provider. |
| Provider image restored | `Library registration status 0` then `Provider bind status 0` | The client called the negotiated entry and explicitly unbound. |

`Provider bind status` covers all stages after lookup. `0xc0000142` is not specific to missing files. A minimum of 1.26 against this 1.25 provider returned `0xc0000059` before client registration.
`Client unbind status` covers explicit calls only.

## Reading a shutdown trace

| Event | Meaning |
|---|---|
| `stop` | The host forwarded STOP. A direct `ZwUnloadDriver` request can arrive separately. |
| `unload-rejected`, `unload-setup` | Refusal or setup failure before the callback, including failed decommission. |
| `unload-call`, `unload-return` | The call distinguishes an unload request from host shutdown. `DriverUnload` returns no status. |
| `unload-cleanup`, `retained` | Cleanup can fail after the callback returns. Shutdown can retain the image. |
| `host-control`, `host-loop` | Whole-host control and loop NTSTATUS, not a service result or process exit code. |

The [Swift integration test](../../scripts/README.md#swift-driver-trace-integration) preserves ordered records and the existing-host warning in collected copies.
Its private provider rejects two deliberate unload attempts with `0x80000011` while busy. Unbind and cleanup then succeed.

## Reading the service manager's side

Since `0231`, `services.exe` emits these records on `trace+driverinit`. PID and TID identify the SCM, not the RPC caller. `host_pid=0000` means no process association. A directly loaded provider can still be running.

| Event | What the SCM observed |
| --- | --- |
| `scm-stop-request` | `ControlService(STOP)` passed handle and access checks. The target is a driver or an SCM-created host, not a guess from its name. The service can still refuse the control. |
| `scm-stop-result` | Win32 result returned by the SCM. `not sent` means it stopped before forwarding. `exchange failed` does not establish whether the request arrived. A `reply` can carry a driver unload failure. |
| `scm-status` | A driver reported `RUNNING`, `STOP_PENDING` or `STOPPED` via `SetServiceStatus`. The SCM records both exit fields before detaching the process. |
| `scm-shutdown` | After a driver reported `STOPPED`, the SCM requested shutdown of the shared host with no other associated driver left. |
| `scm-host-stop` | The shutdown callback acquired the control mutex and is attempting to send STOP. Look for `host-control` to confirm receipt. |
| `scm-host-exit` | The process monitor saw the associated host exit while the service was still `RUNNING` and set `STOPPED` with Win32 `ERROR_PROCESS_ABORTED` (1067). This is not the process exit code. |
| `scm-terminate` | The SCM termination path set an associated service to `STOPPED`. That update alone does not prove that the process exited. |

### Exporting just the driver events

For one plain-text launch log, not a ZIP or folder:

```sh
python3 -I scripts/triage-bundle.py run.log --format driver-json
```

This omits source paths, environment, findings and free-form samples. Service and component names become report-local aliases. `[redacted]` stays redacted.
Check `existing_host_note`, `clipping_note` and `unmatched_trace_lines`. Review timestamps, IDs, lines, versions and status codes before sharing.

### Reading an ordinary debug log

```sh
python3 -I scripts/triage-bundle.py run.log --format loader-json
```

Default debug logs include `+loaddll` and errors, but not dedicated driver traces. `loader-json` adds an independent `loader_events` timeline with the same cap and gap fields.
`loaddll_records` counts all recognized image loads and unloads. The timeline keeps only service manager, host, kernel, WDF and other driver categories plus selected import, initialization, registry and startup failures.
`scm-create` means Wineboot could not start `services.exe`. `unmatched_loader_lines` counts recognized headers with unsupported bodies.

Compare `line` within the same file. A module load does not prove entry or binding, and an unload does not explain a stop.
In the `0232` controls, both providers produced 45 selected loads and 10 unloads. Only the run with dedicated channels showed the missing mapping and later successful binds.

## Reproducing the checks

Use matching patched Wine sources (`SRC`), build output (`OBJ`) and standalone runtime (`RT`) with import libraries.
Regenerate headers with `perl tools/make_requests` in the patched Wine tree. Rebuild the server, Unix `ntdll.so`, both kernel images and affected clients together.
Verify installed copies in a fresh prefix. Matching protocol numbers alone cannot detect stale drivers.

| Runtime | Server protocol | Change to check |
|---|---:|---|
| `0198` to `0207` | 995 | Loaded driver image list |
| `0208` | 996 | Device file lifetime |
| `0209` to `0216` | 997 | Local device opens |
| `0217` to `0220` | 998 | Kernel affinity override |
| `0221` to `0224` | 999 | Host-owned close notifications |
| `0225` to `0243` | 1000 | Requested and granted access |
| `0244` | 1001 | Device-relative names. Rebuild `mountmgr.sys` too. |
| `0245` | 1002 | Waitable query results. Update native `wow64.dll`. |
| `0246` to `0257` | 1003 | Target notification flags in former padding |
| `0258` to `0259` | 1004 | Resolved link suffixes |
| `0260` to `0264` | 1005 | CREATE fields and result widths. Rebuild `kernelbase.dll` for `0263` and `0264`. |
| `0265` | 1006 | Temporary volume handles |
| `0266` to `0276` | 1007 | Process handle count. Refresh `wow64.dll` and `services.exe` for later path and SCM changes. |
| `0277` | 1008 | Process and thread lifetime notifications |
| `0278` | 1009 | User image mappings |
| `0279` | 1010 | Child opens on object-only drives |
| `0280` to `0281` | 1011 | Kernel handle creation |
| `0297` | 1012 | File read completion hints. Rebuild wineserver and Unix ntdll together. |

The recorded `0273` replay applied 284 patches to the pinned sources. It matched the 83 paths changed since `0197` and all three generated headers on both passes.
Reversing and reapplying `0247` through `0273` reproduced the source bytes. These counts refer to that build, not the current branch.

The `0280` replay applied 291 patches and matched 85 paths, both protocol generation passes and the reverse/forward replay of `0275` through `0280`.
Both driver suite modes passed. The traced run yielded 25,698 driver I/O and 1,976 device open records, the quiet run none.
Both AMD64-observer KMDF queue runs passed three cold starts and a 62-second soak with actual ARM64 and AMD64 hosts respectively.

Run from the repository root:

```sh
bash tests/runtime/driver-checks.sh "$RT" "$SRC" "$OBJ"
WINEMSYNC=1 bash tests/runtime/driver-checks.sh "$RT" "$SRC" "$OBJ"
# Optional: capture loader decisions from all hosts in the disposable prefix.
bash tests/runtime/driver-checks.sh "$RT" "$SRC" "$OBJ" --trace-wdf 2>wdf.log
# Optional: verify both the driver and server I/O diagnostics on 0261 or later.
bash tests/runtime/driver-checks.sh "$RT" "$SRC" "$OBJ" --trace-driver-io 2>driver-io.log
python3 -B tests/runtime/driver-io-check.py <driver-io.log
```

Use `--legacy` only for complete `0254` through `0260` traces. See [I/O trace checks](../../scripts/README.md#driver-io-traces) and the [KMDF build and test modes](../../scripts/README.md#optional-kmdf-build-and-client-check).
The i386 cases require a 32-bit runtime and translator. AMD64 requires FEX, a MinGW DDK and an import-library tool.

The shared fixture calls the last entries of a 438-entry inline table and a 444-entry pointer table. It tests rollback, cross-thread unload and cleanup failure.
`OrchardSplit` checks Win32 errors 2 and 1114 with `StartServiceW`, since a shell would truncate 1114 to 90.
With the provider installed, a 1.31 client accepting 1.25 must use the 453 negotiated functions, not all 458 in its headers.

### Optional check with the public KMDF 1.25 headers

```sh
FINEWINE_TEST_KMDF_125="$WDF_SRC/src/publicinc/wdf/kmdf/1.25" \
  bash tests/runtime/driver-checks.sh "$RT" "$SRC" "$OBJ"
```

Point `FINEWINE_TEST_KMDF_125` at trusted local headers. The [private client](../../tests/runtime/driver-wdf-ddi.c) uses Wine DDK types and its own binding glue.
The provider implements only entries 116, 117, 118, 120 and 201. The client explicitly sets its miniport unload override to entry 201. This table is unsafe for arbitrary clients.
The test checks object lookup, duplicate creation and provider lifetime through explicit unbind. It does not install `Wdf01000`, support class extensions or pass pointers between hosts.
The [earlier CrossOver investigation](14-ace-core-regression.md) concerns a different build.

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

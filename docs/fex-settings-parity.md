# FineWine settings: current Darwin FEX x64 inventory

Integration base: `240af1ec215b3b7a97bbd8655ba537bd3a2a7fcb`

**The [current table](#current-inventory-by-scope) is for the worktree on top of `240af1e`, not that commit alone.** It combines the current evidence below with [the integration checks](fex-settings-sidecars.md). The [frozen comparison](#historical-baseline-af9bea0) describes `af9bea0` only. A source path is not a guarantee about an installed bundle: verify the selected runtime’s `hello` and its matching payload, not another runner or the standard Wine capability list.

**Runtime selection:** Choose the runtime in the existing prefix workflow. The shared configuration categories, settings model, profile editor and maintenance actions remain the entry points. Runtime capabilities determine which controls appear and which adapter consumes their values; they are not a second settings page. A previously created prefix cannot be relabeled across the Wine/FEX storage boundary.

**Other integrated features:** Installed EXEs are selected and revealed on the owned guest drive. A matching guest can disable synthetic 8.3 aliases and adjust reported physical memory. Local snapshots of disconnected prefixes are available for recovery as a new prefix. Finder uses the selected open policy for verified x64 destinations. Local MSI dispatch and the built-in guest file panel are separate capabilities. The program editor stores an opaque icon key. Launch-log limits apply per file; bounded FEX summaries do not replace full Wine diagnostics. Background preparation now reaches the local DXMT archive, not iCloud. `macAppearance` now controls both the managed palette and shared AppKit control drawing when the matching guest and display are installed.

- **supported** — the named option reaches a consumer in the stated scope. **builtin** — behavior or migration exists, but the corresponding option is not a working switch. **missing** — absent or incomplete, including partial implementations. **unrelated** — another product or a strictly backend-specific option, including the legacy ARM-only callback setting. A hidden switch alone never qualifies as unrelated.
- The scope is part of the key. For example, `prefix.metalHUD` and `steam.FINEWINE_HUD` have different launch paths. `panel` and `category` grade navigation, not every setting on the page. `app` includes preference bookkeeping. Do not sum categories, backing fields, menu actions and nested options into a single parity percentage.
- `prefix.keepFEXDownloadsInPrefix` is **not a portable consent field**. Profiles remain a bundle of settings, not a backup of Windows files or a grant of access to Mac folders. Matching the displayed profile name is not evidence of guest application.

**What the new switches prove:** `fex.sync-mode.v1` selects a wait policy; it does not establish that a process actually used the fast backend. `fex.game-mode.v1` requests eligibility, not OS activation. `fex.unreal-settings.v1` carries an INI policy for eligible installed programs. `fex.unreal-videos.v1` selects a Media Foundation decoder policy, **not successful video playback**. `fex.native-alerts.v1` advertises an integrated implementation, **not a profile switch**. Discord automatic selection uses the saved executable of an unambiguous launch, **not a guest process monitor**.

## Re-audit

```sh
python3 -B tests/test-fex-settings-inventory.py                 # current worktree, including new source files
python3 -B tests/test-fex-settings-inventory.py --baseline      # frozen af9bea0, local Git objects only
python3 -B tests/test-fex-settings-inventory.py --ref 240af1e   # pre-integration source and its published review
python3 -B tests/test-fex-settings-inventory.py --json          # expanded rows: ARM, FEX, acceptance, choices
python3 -B tests/test-fex-settings-inventory.py --summary       # reproduce the Markdown status table
```

The default and `--worktree` are equivalent. `--ref af9bea0` selects the frozen baseline. The exact `240af1e` revision reads its own pre-integration table from local Git; its historical labels are not today’s assessment. Other refs use the merged current expectations. A ref cannot include uncommitted files. Python 3.9+, no GUI, Swift build, prefix, live process queries, personal data or network. Output modes write to stdout only; check the test exit status. The checker reads declarations, control catalogs, feature names and consumer references. It does not prove runtime behavior. New UI-only actions or a changed meaning behind an unchanged key still need human review.

For a change, inspect the UI, persistence, effective launch policy, final reader and negative control. Update the **current evidence** row in one of the two documents, never the historical status. Duplicate current keys are errors. Add new action witnesses in the test where needed. After reviewing changes, replace only the marked table with `--summary` output and rerun both checks; a table mismatch until then is intentional. Neither output mode silently promotes an unreviewed setting.

## Current inventory by scope

<!-- current-inventory -->
| Scope | Status | Count | Keys |
|---|---|---:|---|
| app | supported | 28 | `DiscordApplicationID` `DiscordAutoApplicationID` `DiscordPresence` `FineWineAccentPalette` `FineWineSettingsIconStyle` `FineWineSidebarLayout` `HideSteamPrefixes` `LaunchLogLimitMiB` `LaunchLogsUnlimited` `MenuPanelLayout` `MenuPanelListHeight` `OpenedFilePolicy` `PrefixTags` `PrefixTagsDeleted` `PrepareShadersInBackground` `PreviousExecutableHandlers` `ShaderCacheLimitsPerPrefix` `ShaderOverlayDetail` `ShaderOverlayLastShownDetail` `ShowPrefixesOnDisconnectedDrives` `ShowStatusWindow` `SidebarCollapsedGroups` `SidebarHiddenGroups` `UpdateChannel` `UpdateChecksAutomatically` `UpdateLastChecked` `UpdateSkippedTag` `finewine_language` |
| app | missing | 2 | `ShaderListOffersShown` `SyncShaderListsWithICloud` |
| app | unrelated | 2 | `MacFolderRefusalsIgnored` `MacFoldersExplained` |
| prefix | supported | 58 | `automaticDPI` `checkRewrittenCode` `compactBlockRecords` `debugChannels` `debugLogging` `dllOverrides` `dpi` `dualSenseAsDualShock4` `dualSenseBluetoothAsWired` `dualSenseEdgeAsDualSense` `dualSenseImprovedRumble` `dualSenseTriggerL2` `dualSenseTriggerL2Strength` `dualSenseTriggerR2` `dualSenseTriggerR2Strength` `dualSenseTriggerReplace` `dualSenseXInput` `environment` `fastX87` `foldersKeptInPrefix` `fullScreenMode` `gameFixChanges` `gameFixes` `gameMode` `keepFEXDownloadsInPrefix` `leftOptionIsAlt` `liveMacControls` `macAppearance` `macDockAndNotifications` `macStyleIcons` `matchAudioDevicePeriod` `mesaShaderLimit` `metalFXUpscaling` `metalHUD` `metalPipelineArchive` `nativeDisplayMode` `nonUnicodeLanguage` `pipelineArchiveLimit` `rawMouse` `renderScale` `renderSizeEnabled` `restoreGamma` `retinaMode` `rightOptionIsAlt` `roundedWindows` `skipUnrealShaderSetup` `streamlineLog` `syncMode` `translateSingleBlocks` `tuneShaderCompilation` `unrealEngineVideos` `useDefaultD3D9` `useGlobalMesaShaderLimit` `useGlobalPipelineArchiveLimit` `virtualDesktop` `windowsBuild` `windowsVersion` `zeroPages` |
| prefix | builtin | 9 | `legacyDirect3DOnVulkan` `macColorFontPanels` `macFileDialogs` `macMenuBar` `macMenus` `macMessageBoxes` `macProgressPanels` `macSystemFont` `nativeMacUIVersion` |
| prefix | missing | 12 | `direct3D12Backend` `direct3D9Backend` `dlssThroughMetalFX` `graphicsBackend` `hideHypervisor` `hideWineExports` `reportNvidiaGPU` `starRailWorkarounds` `startWineAhead` `steamForHoYoverse` `trustFineWineNVNGX` `vulkanDriver` |
| prefix | unrelated | 1 | `aceKernelCallbacks` |
| program | supported | 10 | `arguments` `environment` `iconPath` `id` `name` `runnerKey` `shortcutPath` `unrealGamePath` `windowsPath` `workingDirectory` |
| program | missing | 2 | `isCommand` `openGLThroughDirect3D9` |
| profile | supported | 3 | `id` `name` `settings` |
| action | supported | 31 | `associations` `clearCache` `command` `discoverPrograms` `duplicate` `gameFiles` `hang` `health` `installer` `liveUpscale` `login` `movePrefix` `newWithProfile` `profileChoose` `profileDetach` `profileImportTarget` `profileKeep` `profileManage` `profilePreview` `profileSave` `profileShare` `profileUpdate` `report` `runtimeInstall` `runtimeMove` `runtimeRegenerate` `runtimeRemove` `snapshots` `steamChoice` `steamPage` `steamTool` |
| action | missing | 2 | `importBottle` `winetricks` |
| bottle | unrelated | 5 | `backend` `fpsCap` `metalHUD` `msync` `upscaling` |
| budget | supported | 2 | `input` `unlimited` |
| category | supported | 8 | `advanced` `appearance` `diagnostics` `folders` `general` `graphics` `input` `performance` |
| command | supported | 2 | `extraChannels` `file` |
| desktop | supported | 2 | `height` `width` |
| dll | supported | 3 | `id` `name` `order` |
| draft | supported | 3 | `executable` `name` `workingDirectory` |
| drives | supported | 3 | `customFolders` `defaultDrive` `drives` |
| fix | supported | 3 | `added` `off` `processorLimit` |
| kind | supported | 9 | `dllOverrides` `heapDelayFree` `heapTopDown` `heapZeroMemory` `ignoreStartupShowWindow` `launchArguments` `noSHAInOpenSSL` `processorLimit` `unrealEngine` |
| kind | missing | 2 | `kosmicKrispFakeDepthBounds` `startupDialogs` |
| known | supported | 19 | `FINEWINE_ACTIVATION_FIXES` `FINEWINE_AUDIO_FOLLOW_OUTPUT` `FINEWINE_CHROMIUM_FLAGS` `FINEWINE_COMMAND_SHORTCUTS` `FINEWINE_DISPLAY_RESYNC` `FINEWINE_DUALSTACK_IPV4_OPTIONS` `FINEWINE_FORCE_ACTIVATION` `FINEWINE_GAME_INPUT_SOURCE` `FINEWINE_GAME_PRESENCE` `FINEWINE_KEEP_CAMERA_ROWS` `FINEWINE_MAC_DROPDOWNS` `MESA_SHADER_CACHE_MAX_SIZE` `WINE_CPU_TOPOLOGY` `WINE_DISABLE_SFN` `WINE_HEAP_DELAY_FREE` `WINE_HEAP_TOP_DOWN` `WINE_HEAP_ZERO_MEMORY` `WINE_IGNORE_STARTUP_SHOW_WINDOW` `WINE_RAM_REPORTING_BIAS` |
| known | missing | 6 | `FEX_SMCGRANULE` `FINEWINE_BREAK_JOIN_DEADLOCK` `FINEWINE_EAGER_CODE_MAP` `FINEWINE_EMULATE_MODES` `FINEWINE_NO_REDIST_STANDIN` `FINEWINE_PRECISE_PAGES` |
| limits | supported | 2 | `archive` `mesa` |
| metadata | supported | 9 | `createdAt` `id` `name` `profileID` `programs` `runnerTarget` `runtimeID` `settings` `tagIDs` |
| metadata | missing | 1 | `steamAppID` |
| metadata | unrelated | 3 | `appliedAppearance` `appliedSettings` `neverAskToUpgradeRuntime` |
| panel | supported | 10 | `about` `appearance` `discord` `general` `runtimes` `shaders` `steam` `storage` `support` `updates` |
| share | supported | 3 | `kind` `profile` `version` |
| steam | missing | 12 | `FINEWINE_D3D12` `FINEWINE_DLSS` `FINEWINE_FULLSCREEN` `FINEWINE_GAME_MODE` `FINEWINE_GRAPHICS` `FINEWINE_HUD` `FINEWINE_METALFX` `FINEWINE_NVIDIA` `FINEWINE_RAW_MOUSE` `FINEWINE_RENDER_SCALE` `FINEWINE_SYNC` `FINEWINE_VULKAN` |
| tag | supported | 3 | `color` `id` `name` |
| tool | supported | 8 | `cmd` `control` `notepad` `regedit` `taskmgr` `uninstaller` `winecfg` `winefile` |
| variable | supported | 3 | `id` `name` `value` |
<!-- /current-inventory -->

## Current evidence updates

`same` inherits only the ARM consumer or acceptance condition from that key's historical row. The rows below and the [integration evidence table](fex-settings-sidecars.md#current-integration-evidence) are disjoint; both override the frozen rows. Unchanged keys inherit the historical evidence. This is an overlay, **not** a second set of options. Historical line numbers are for `git show af9bea0:<path>`; new line references identify the integration source at review time. See `finewine-app/Sources/{FineWine,FineWineCore}` for Swift basenames, `scripts/fex-x64/` for runner scripts and `tests/runtime/fex-x64-launch.c` for the child environment. `plan.*` and `policy.*` are fields of `DarwinFEXPlan` and `DarwinFEXLaunchPolicy.Projection`; `hello.*` is a Swift feature case, not proof of permission or effective rendering. `fex.msi.v1` and `fex.dxmt-recipes.v1` are separate receipt-gated capabilities, not extra per-prefix switches.

| Scope | Keys | ARM / app consumer | FEX | FEX evidence or gap | Acceptance condition |
|---|---|---|---|---|---|
| action | `profileImportTarget` | same | supported | ProfilePreviewSheet:36,49 uses RunnerPresentation and FEXProgramDraft:17; global and preselected entries share the receipt | Correct x64 target plus confirmed FEX, no generic VM; missing or stale target cannot apply. |
| action | `profilePreview` | same | supported | ProfilePreviewSheet:73 and FEXProfileApplication:18 partition stored and edited changes before AppModel:1825 | Compare supported vs stored-only groups; preserve the full library copy and previous settings, never transfer permission. |
| category | `folders` `input` | same | supported | ConfigurationTab:154 and RunnerViews:41 gate folder, keyboard/mouse and DualSense controls independently. | Remove each receipt separately; search must show only the available groups. |
| category | `general` `advanced` `performance` `graphics` | same | supported | ConfigurationTab:74,84,113,117 adds negotiated registry, archive, audio, launch and environment routes | Search must track visible options when the same manifest gets a changed receipt. |
| prefix | `keepFEXDownloadsInPrefix` | PrefixSettings:620 FEX-specific private default; ARM uses foldersKeptInPrefix | supported | PrefixSettings:624 → DarwinFEXPlan:147 plan.keepDownloads with hello.folders. DarwinFEXDownloads:21 and PrefixService+Runner:199 separately require local consent for this UUID and location. | Test private default, local copy, new UUID, move, explicitly authorized target and revoke. Never use a real Downloads directory. |
| prefix | `foldersKeptInPrefix` | same | supported | PrefixSettings:624 keepsFEXDownloadsPrivate lets the common Downloads preference veto a share. DarwinFEXPlan:147 plan.keepDownloads with hello.folders. Documents stays private. | Neither removing Downloads from the list nor importing a profile may grant host access. Test both private flags independently. |
| prefix | `startWineAhead` | same | missing | Partial: PrefixService:826 → Runner:519 → DarwinFEXPlan:138 hello.wineAhead plan.startWineAhead → runner.py:729 and wine-session.sh:56,90. Opt-in preparation initializes an idle non-Steam prefix without launching the program. First setup and clean upgrades avoid a second INF installation; interrupted repairs finish pending replacements. No resident warm server. | Verify cancellation on selection change, no Steam warm-up and no concurrent startup. Compare with the standard resident interval separately. |
| prefix | `zeroPages` | same | supported | DarwinFEXPlan:139 hello.zeroPages plan.zeroPages → run-fex:568 → 0015-private-zero-backing.patch:61. LKD uses private copy-on-write zero backing for eligible empty mappings and falls back to anonymous memory. | Compare committed memory on first reads, writes, reset and recommit; confirm private writes and unchanged sub-page behavior. |
| prefix | `streamlineLog` | same | supported | PrefixSettings:715 and DarwinFEXPlan:140 hello.streamlineLog plan.streamlineLog → runner.py:863. SL_LOG_LEVEL, SL_LOG_NAME and SL_LOG_PATH are Windows child settings, not host variables. | Verify the isolated guest path and disable on reuse. No leakage into installers, probes or the host. Only applications using Streamline can emit its log. |
| prefix | `nativeDisplayMode` | same | supported | DarwinFEXPlan:141 hello.nativeDisplayMode plan.nativeDisplayMode → run-fex:309 → FineWineDisplayPolicy.h:18,53. The shared mode policy applies to a visible foreground fullscreen window without Retina. | Compare actual physical modes before, during, after focus loss and on exit. Test Retina exclusion and windowed fallback. |
| prefix | `restoreGamma` | same | supported | DarwinFEXPlan:142 hello.restoreGamma plan.restoreGamma → run-fex:308 → FineWineDisplayPolicy.h:84,104. Per-client Metal gamma is removed on deactivation and restored according to policy; not a global hardware ramp. | Change the ramp in one client, switch focus and return with both settings. Check isolation and cleanup on disconnect. |
| prefix | `dualSenseBluetoothAsWired` `dualSenseXInput` `dualSenseTriggerR2` `dualSenseTriggerL2` `dualSenseTriggerR2Strength` `dualSenseTriggerL2Strength` `dualSenseTriggerReplace` `dualSenseEdgeAsDualSense` `dualSenseAsDualShock4` `dualSenseImprovedRumble` | same | supported | ConfigurationTab:973 and PrefixSettings:856 reuse the existing editor and dualSenseVariables → DarwinFEXPlan:145 hello.dualSense plan.dualSense → run-fex:287,321,553 validated WSD controls → dualsense-host.c:279 and dualsense-guest.h:176 Wine bus, HID and XInput. | same |
| prefix | `windowsVersion` `windowsBuild` `virtualDesktop` `dllOverrides` | same | supported | DarwinFEXRegistry:55 plan.wineRegistry with hello.registry → run-fex:136 and wine-session.sh:78 ownership commit | same |
| desktop | `width` `height` | same | supported | DarwinFEXRegistry:70 checks representability and renders desktop edits | same |
| dll | `id` `name` `order` | same | supported | DarwinFEXRegistry:62 sorted normalized names, runner.py:465 prior registry state | same |
| prefix | `leftOptionIsAlt` `rightOptionIsAlt` `rawMouse` | same | supported | DarwinFEXInput:17 plan.input with hello.input → run-fex:285 WSD only | same |
| prefix | `matchAudioDevicePeriod` | same | supported | DarwinFEXInput:20 plan.input with hello.audioPeriod → run-fex:363 playback hint | Compare >10 ms through 100 ms vs no hint, disabled and changed device at next launch. |
| app | `ShaderCacheLimitsPerPrefix` | same | supported | Runner:350,353 transmits independent size defaults → DarwinFEXGraphics:31,33,57 chooses the relevant budget with hello.pipelineArchive or hello.mesaGraphics. | Change only the global defaults and compare inherited vs explicit values for each renderer. |
| limits | `archive` | same | supported | Runner:350 → DarwinFEXGraphics:60 → graphics.py:30 Metal archive only. | Verify finite, unlimited and disabled separately for a matching DXMT build. |
| limits | `mesa` | same | supported | Runner:353 → DarwinFEXGraphics:59 → graphics.py:11,25 guest Mesa only. | Compare global and explicit budgets; no Mesa settings on the DXMT path. |
| budget | `input` `unlimited` | same | supported | DarwinFEXGraphics:39 and graphics.py:11,30 validate finite sizes and the unlimited sentinel for each renderer. | Finite GiB→MiB, zero sentinel, omitted disabled, reject Bool and overflow. |
| prefix | `metalPipelineArchive` `useGlobalPipelineArchiveLimit` `pipelineArchiveLimit` | same | supported | DarwinFEXPlan:137 plan.dxmt with hello.pipelineArchive → DarwinFEXGraphics:60 → graphics.py:30 and DarwinFEXShaderPreparation:74. No archive for software rendering. | same |
| prefix | `graphicsBackend` | same | missing | Partial: RunnerViews:84 → DarwinFEXGraphics:10,56 plan.dxmt with hello.mesaGraphics → graphics.py:11 and 0025-wined3d-mesa.patch:127. The shared picker offers DXMT and guest WineD3D with software Mesa. DXVK is absent; D3D12 needs DXMT. | Compare D3D9/11 device rendering on both available routes, fallback for stored DXVK, and ensure unavailable choices do not overwrite stored selections. |
| prefix | `direct3D9Backend` | same | missing | Partial: DarwinFEXGraphics:65 plan.dxmt with hello.splitD3D9 and hello.mesaGraphics can select WineD3D/Mesa for D3D9 without changing D3D10/11/12. No DXVK or mtld3d. | Verify both API initialization orders, actual D3D9 pixels, D3D11 readback, D3D12 fence and a later DXMT-only launch. |
| prefix | `useDefaultD3D9` | PrefixSettings:504 automatic/explicit state of the existing D3D9 picker; standard Wine uses its chosen backend directly. | supported | RunnerViews:82 → DarwinFEXGraphics.separateD3D9 → plan.dxmt with hello.splitD3D9. The default for old and new data keeps Mesa off in DXMT sessions. | Require a verified split-capable guest, explicit selection and an eligible program. Do not turn a diagnostic into a software run. |
| prefix | `direct3D12Backend` | same | missing | RunnerViews:201 hello.d3d12 reports DXMT availability. wine-session.sh:106 disables D3D12 on software Mesa. Neither is a selectable vkd3d backend. | same |
| prefix | `mesaShaderLimit` `useGlobalMesaShaderLimit` | same | supported | DarwinFEXGraphics:57,59 plan.dxmt with hello.mesaGraphics → graphics.py:11,25 and wine-session.sh:106. Guest MESA_SHADER_CACHE_MAX_SIZE applies only to the private software Mesa cache. Zero becomes the maximum size, not Mesa's default. | same |
| prefix | `environment` | same | supported | DarwinFEXPlan:128 plan.locale and prefix-only plan.nativeSyscalls; DarwinFEXLaunchPolicy:155 policy.windowsEnvironment with hello.launchPolicy; runner.py:579 private Windows data | Custom allowed Windows values stay out of host/bootstrap. Verify reserved names, empty values, duplicates and explicit controls. |
| variable | `id` `name` `value` | same | supported | DarwinFEXLaunchPolicy:165 validates and partitions controls and ordinary Windows variables | Test case-folded duplicate and reserved keys, size limits and malformed values. |
| program | `unrealGamePath` | PrefixDetailView:579 and PrefixService:919 use UnrealLauncher:8,53 on the selected package only | supported | DarwinFEXLaunchPolicy:399 → runner.py:626,932 → DarwinFEXUnreal:74 passes a matching saved launcher's link to UnrealLauncher:62. Requires fex.unreal-launcher.v1, the user-selected AMD64 game, and an existing package Engine.ini without a competing profile. | Confirm unchanged launch target, no directory inference, no cross-install edits, no link on commands or stale invocations, default restore and user-owned values. |
| program | `environment` | same | supported | PrefixService+Runner:232 private invocation for path and run-file, not probes; PrefixDetailView:538 editor gate | Same EXE, two saved entries, separate environment overrides and no variables in the logged argument list. |
| action | `command` | same | supported | RunCommandSheet:31 and ProgramEditTarget:57 share DarwinFEXCommand:47 argument checks and DarwinFEXLaunchPolicy:394 environment validation. PrefixService+Runner:228 dispatches installed or local EXE or a restricted local MSI | Switch target, preserve allowed values without carrying Wine-only controls. Per-command logging is limited to explicit EXEs; shell associations remain separate. |
| prefix | `gameFixes` | same | supported | ConfigurationTab:758 → DarwinFEXLaunchPolicy:130 policy.guestEnvironment, policy.dllOverrides, policy.prependArguments and DarwinFEXUnreal:45 plan.unreal. The master switch affects automatic defaults, added fixes and INI policy, not explicit overrides. PrefixService+GameFixes:16 lists eligible defaults using the same locked C: lookup for the read-only tag in GameFixesTag:56. | Compare installed marker, no marker, disabled kind, replacement and master-off via the AMD64 topology probe. Commands do not acquire game defaults. |
| prefix | `gameFixChanges` | same | supported | RunnerViews:42 and FEXProfileApplication:93 use the same negotiated kinds as DarwinFEXLaunchPolicy:82,131. Each saved change reaches policy.guestEnvironment, policy.dllOverrides, policy.prependArguments or plan.unreal for its supported kind. | Round-trip and apply exclusions, added switches and numeric limits without erasing unsupported kinds. Driver-specific fixes and startup dialogs remain separate missing kinds. |
| fix | `off` `added` | same | supported | ConfigurationTab:811 → DarwinFEXLaunchPolicy:82,132 selects overrides for the supported kinds. FEXProfileApplication:96 keeps unhandled choices separate. Explicit installed game IDs take priority over in-drive detection in runner.py:693. | Exercise known-only versus addable kinds, explicit overrides and opt-outs. No invented fallback for unsupported kinds. |
| fix | `processorLimit` | same | supported | DarwinFEXLaunchPolicy:109 → run-fex:371 → heap-series.py:121 Wine reported count, not physical binding | Compare accepted 1–64 vs invalid values and Wine topology; do not assume hardware affinity. |
| kind | `heapDelayFree` `heapZeroMemory` `heapTopDown` `processorLimit` `noSHAInOpenSSL` `ignoreStartupShowWindow` | same | supported | DarwinFEXLaunchPolicy:74 → run-fex:368 validated guest controls, heap-series.py:55,121 | same |
| kind | `dllOverrides` `launchArguments` | same | supported | DarwinFEXLaunchPolicy:92,123 policy.prependArguments and policy.dllOverrides for approved libraries only | Compare explicit vs known library order, opt-out and deduplication on real program path vs command fixture. |
| known | `FINEWINE_CHROMIUM_FLAGS` | KnownVariables:43 browser defaults opt-out | supported | RunnerViews:44 and FEXProfileApplication:109 gate the preset on hello.chromiumDefaults. DarwinFEXPlan:124 sends only plan.disableChromiumDefaults. build.py:110 verifies the plan, relay and kernelbase; run-fex:405 maps true to the guest value `none`. | Compare a prefix opt-out with a program reset, absent input and legacy receipts. Reject custom flags; no inherited host or arbitrary browser arguments. |
| known | `WINE_HEAP_DELAY_FREE` `WINE_HEAP_ZERO_MEMORY` `WINE_HEAP_TOP_DOWN` `WINE_CPU_TOPOLOGY` `WINE_IGNORE_STARTUP_SHOW_WINDOW` | same | supported | DarwinFEXLaunchPolicy:78 allowed controls and run-fex:368 checked guest values | Verify validated settings reach the guest on the negotiated path and cannot replace host controls. |
| app | `DiscordAutoApplicationID` | AppModel:846,881 → DiscordApplications:158 catalog ranking | supported | AppModel:863–870 uses FEXDiscordIdentity:9 at launch and during startup grace; nil delegates only non-FEX to PrefixService:339 | Fixture-only: verify EXE fallback for a custom label, Steam/name/alias priority and no ambiguity or stale command match. Not discovery of later children. |
| prefix | `syncMode` | PrefixSettings:1055 WINEMSYNC, PrefixService:249 restart | supported | RunnerViews:48 hello.syncMode → DarwinFEXPlan:105 plan.ntSync → run-fex:453 supervisor LKD_NTSYNC | Standard sends 0; fast leaves LKD default. A separate wait/backend trace is needed to verify active NTSync; neither choice proves speed. |
| prefix | `gameMode` | LaunchPlan:595 loader eligibility | supported | RunnerViews:49 hello.gameMode → DarwinFEXPlan:106 plan.gameMode; runner.py:575 gameCandidate → display-identity.py:152,261 temporary bundle eligibility | On/off and graphical game vs tool, command or probe; verify category and Game Mode keys, not OS activation. |
| prefix | `skipUnrealShaderSetup` | LaunchPlan:712,723 shared UE policy | supported | DarwinFEXPlan:107 plan.unreal with hello.unrealSettings → runner.py:675 → FineWineRunnerPlan.main:13 → DarwinFEXUnreal:27 | On a synthetic installed C: project under the state lock, check set/undo, no project and command exclusions. No changes to a host game folder. |
| prefix | `tuneShaderCompilation` | LaunchPlan:289,306,711 Metal concurrency and UE workers | supported | DarwinFEXPlan:91 plan.tuneShaderCompilation, hello.shaderOverlay → run-fex:318 renderer; separate plan.unreal with hello.unrealSettings → LaunchPlan:725 UE thread setting | Distinguish DXMT compilation, engine-specific INI and the overlay; test each receipt independently. |
| prefix | `unrealEngineVideos` | PrefixSettings:1088 Media Foundation opt-in | supported | DarwinFEXUnreal:12 plan.unreal videos under hello.unrealVideos → run-fex:368 guest FINEWINE_UNREAL_ENGINE_VIDEOS → shared-wine.py:44 patch 0274 | Verify presence vs omission for the MF system-memory control only. Actual codec, playback and frame presentation are unverified. |
| kind | `unrealEngine` | LaunchPlan:710,718 table-driven overrides | supported | FEXProfileApplication:91 known opt-out, DarwinFEXUnreal:44 and LaunchPlan:718 derive eligible UE edits | Check known ID, disabled kind, absent project, preserving unrelated keys and rollback. |
| prefix | `macMessageBoxes` | PrefixSettings:1076 standard Wine alert opt-out | builtin | DarwinFEXPlan:18 hello.nativeAlerts → runner.py:709 native guest receipt; shared-wine.py:49 and build-host.sh:149 stage bridge and AppKit alert renderer. No switch in the plan. | Check present/absent receipt, ordinary message-box return values and fallback separately. Profile false is not an opt-out or proof all dialogs are native. |
| command | `file` `extraChannels` | same | supported | RunCommandSheet:195 → PrefixService:686 → PrefixService+Runner:229–240 → DarwinFEXCommand:8 and Runner:583. Only an explicit EXE command on a verified launch-policy runner gets the additional Wine channels and host log file. | Verify guest and staged EXEs, selected output and normal result directory, invalid channels and redirects. Never carry choices between prefixes or save them with a program. |
| program | `arguments` `workingDirectory` | same | supported | PrefixService+Runner:241,246 uses typed invocation on eligible paths; runner.py:477,679 stages argv and cwd. MSI has a separate restricted argument set | Check a leading dash, empty argument, program with spaces and explicit C: cwd; run-file still lacks cwd. |
| known | `WINE_RAM_REPORTING_BIAS` | KnownVariables:37 memory reporting offset | supported | RunnerViews:45 and FEXProfileApplication:110 require hello.fileMemoryOptions. DarwinFEXLaunchPolicy:128 → DarwinFEXPlan:127 plan.fileMemoryOptions → run-fex:412. heap-series.py:130,157 adjusts physical pages and performance counters. build.py:121 and runner.py:804 require both Unix ntdll and PE kernelbase. | Compare Win32 and NT values, program override, reset, removal and a one-page result without a load over 100%. This changes reporting, not allocation. |
| known | `WINE_DISABLE_SFN` | KnownVariables:41 synthetic short names | supported | RunnerViews:45 hello.fileMemoryOptions → DarwinFEXPlan:127 plan.fileMemoryOptions → run-fex:412. heap-series.py:107,115 controls directory enumeration and synthetic alias lookup; a real 8.3 name still resolves. | Check enumeration, the cached alias and the original long name in both an AMD64 parent and child. Confirm zero or an empty override restores normal lookup. |
| program | `windowsPath` | same | supported | AppModel:1125 → DarwinFEXDrive:28 locates a verified installed EXE on the owned C: drive. OpenedFilePresenter:111 and ProgramEditTarget:35 separate installed paths from local command inputs. AppModel:1141 rechecks identity before saving. | Verify a non-ASCII path, busy or mismatched drive, stale editor, duplicate path, and a keyed entry without an editable launch path. |
| action | `health` | same | supported | PrefixHealth:59 → DarwinFEXHealth:20 checks a matching local FEX tree, owner, setup markers, drive links and available space. Missing or mismatched runtimes stay unverified. | Check busy and conflicting owners, incomplete setup, missing guest mappings and low space. Never claim program or service health. |

### Current consumer checks

- **Launch:** `DarwinFEXLaunchPolicy` divides ordinary child variables, reviewed Wine controls and DLL orders. `runner.py` writes private Windows data and `wine-session.sh` hands the optional file to `fex-x64-launch.c:97–129,299` before CreateProcessW. This is not arbitrary host environment inheritance.
- **Feature gates:** compare `RunnerViews.shows…`, the two Swift feature enums, `runner.py`'s `NATIVE_UI` and `SETTINGS_CONSUMERS` maps, `build.py` receipts, helper projections and final readers. A missing receipt must not promote a control. `macMessageBoxes` is a standard Wine control; FEX alerts and file panels are bundled like menus, progress and fonts. The Finder picker is app UI, not the guest panel.
- **NTSync:** the runner maps shared fast/standard preferences to Linux LKD policy, not ARM Mach MSync. `patches/fex-darwin/abi12/0013-ntsync-backend-trace.patch` provides a way to distinguish the actual Wine backend in a separately authorized run. `tests/runtime/fex-x64-sync.py` checks both process IDs in the trace. The isolated bundle test logged 11 handshakes per case, in order `ntsync`, `server`, `ntsync`. The separate 0126 join experiment left a second critical section held by an exited thread and a mutex abandoned on both backends; the patch is not shipped for FEX.
- **Global cache:** `ShaderCacheLimitsPerPrefix` is a pair. Only the active renderer consumes its member: Metal pipeline archive or private software Mesa cache. A private shader DB, Metal archive, live overlay and a background recipe list are four different things.

### Cross-runtime verification

- **Configuration:** The eight common categories, profile preview and search use the same negotiated controls. Inactive backend choices and controller defaults survive switching. The guest drive supplies the prefix size in the list, header and details. Only a local per-prefix grant can share Downloads. Recheck document requests after a saved command or folder policy changes.
- **Windows resources:** Sending the correct locale is not enough. Compile Wine PO catalogs and NLS tables on the build host. The x64 upgrade check selected six of six Chinese resource blocks, up from zero under the same LCID; repeating did not reinstall the DLLs. Use `tests/runtime/fex-x64-locale.c --translations` for installed resource selection. Native alerts reuse the shared 0132–0136 call sites, not translated strings in the display host.
- **Display modes:** `tests/winemac/fex-mode-catalogue.py` compares reachable 32-bit Quartz modes with the ARM winemac implementation at the same Retina, scale and camera inset. `tests/runtime/run-fex-x64-modes.sh` checks the x64 guest list, `CDS_TEST`, old peers and fallback. These are read-only checks, not proof of a native Space transition or a physical mode switch.
- **Windows and input:** Exercise `fex-x64-frame-dpi`, `-frame-order`, `-fullscreen-frame`, `-mouse-motion`, `-native-shell`, `-dropdowns`, `-first-paint`, `-retained-frame` and `-gdi-retry` in `tests/runtime`. These socket fixtures cover Wine frames, focus-sensitive motion, control text and the first **real** draw, including legitimate white. They cannot prove actual macOS Space ownership or the camera behavior of a specific game.
- **Graphics and shader work:** Distinguish the requested API, device probes and actual process-specific swapchain creation (`fex-x64-swapchain-api.py`). DXMT’s D3D12 path is FL 11_1 / SM 6.0, not a claim of FL 12_0. Offline Vulkan dispatch through a private test library is not a Windows Vulkan driver or a presentable swapchain. The shader preparation probe recorded and built 12 local recipes, then confirmed an archive hit with recording disabled. UE's own startup compilation is independent; clearing the skip switch only undoes FineWine-owned INI edits.
- **Services and isolation:** `fex-x64-scm.py` checks slow startup, deadlines, observed status, successful stop and deletion, including an allowed interval before the identified service reports STOPPED. The architecture and self-built driver probes check actual AMD64 images and live FEX mappings. Neither an offline test nor an API entry proves a game's startup sequence.

### Remaining limitations

- **Partial routes:** the common graphics picker lacks DXVK, and advance preparation exits rather than retaining a server. Bottle import copies a portable program, not its entire installation environment. Winetricks covers eleven offline settings families, not arbitrary component installations. These routes remain `missing` for full parity. A managed runtime may be installed, rebuilt or removed, but moving it is distinct from moving a prefix.

- **Diagnostics and appearance:** `debugLogging` adds a Wine preset, optional DXMT archive logging, bounded layer events and a summary. Hang capture samples the host engine, not Windows stacks. Explicit EXE commands support a separate one-shot log. Static AppKit drawing uses the original Wine control cache. Interactive overlays (`liveMacControls`) require their own verified consumer and enabled appearance. The legacy `aceKernelCallbacks` belongs to the ARM path only, not this backlog.
- **Clock:** the guest CRT and Wine have a paired time-zone probe (`tests/runtime/fex-x64-clock.py`). A passing probe does not establish how a particular game selects a login scene.

- **Game files:** the six guest places are available when the prefix is stopped. Only verified text files are editable. The history is private to that UUID and distinct from a whole-prefix snapshot. The creation space check uses the nearest safe existing directory on the actual state volume, not the space on the metadata drive.
- **Storage and backup:** FEX saves the UUID-owned guest separately from the app listing. Duplicate and Restore as New publish independent guests before exposing the metadata. The snapshot workflow archives both trees and keeps the existing UUID lock during in-place restore and optional undo capture. Older metadata-only copies cannot be restored. Rename is a display-name edit. Move transfers the guest and listing together, preserving a local identity anchor. Directory-only moves and deletion remain blocked. Profiles retain settings only.
- **Tools:** The eight `WineTool` aliases now have dispatch entries. The interactive command prompt uses Wine's own x64 GUI console and does not change redirected `cmd.exe` launches. A dispatch entry is not proof that every tool operation succeeds. Local bootstrap diagnostics do not test any Windows program.
- **Global reach:** the overlay detail is live IPC; each global renderer limit is a typed per-launch value, not inherited preferences in a second process. Local DXMT recording and background replay are connected. Sharing those binary recipes through iCloud, Steam play/channel and complete guest child discovery for automatic presence remain distinct gaps. App language, theme, login, log retention and updater remain host services; they require no guest variables.


### Discord automatic application selection

`AppModel.refreshDiscord()` gates presence separately from automatic selection. The catalog matches Steam ID → name → alias → non-generic EXE; unmatched automatic lookup uses the built-in application, not the manual custom ID. `RunnerProcesses` tracks the launch label, not the guest process tree. A keyed probe, saved command, ambiguous label or empty running list is not evidence of a running guest executable. The original one-minute startup branch used the first program with a matching label; a duplicate is not a safe tie-breaker.

The independent `FEXDiscordIdentity.executableNames(in:running:)` in `FineWineCore/MacIntegration` provides a local, basename-only launch hint. Pass `prefix.metadata` and the **same** `runningProgramNames` snapshot. `nil` means use the original non-FEX path; `[]` means no reliable FEX hint and **must not** trigger a host scan. A unique installed C: EXE can supply a lowercased leaf; a child started later by a launcher is still unknown. Reuse the existing catalog filter and ranking; never use the label as a path, command, network query or process-discovery key. `FEXDiscordIdentityTests` uses synthetic in-memory fixtures only. The worktree now calls this helper in `AppModel:863–870`, including the startup grace branch. No presence is sent by the adapter or its tests. A launcher-to-child handoff still needs separate guest evidence.

## Historical baseline: af9bea0

<details>
<summary>Archived field-by-field evidence and acceptance checks — historical statuses only</summary>

<!-- historical-af9bea0 -->

Baseline: `af9bea0ecd5219157a0e289d45fd8f86e70d6a41`

**ISSUES — a saved setting is not necessarily an effective setting.** This is a source audit of the FineWine app, not a measurement of a running prefix. The comparison is with the standard ARM Wine path when its required capability is present. It does not assume that a generic VM runner, an old FEX bundle and a verified FEX display have the same features.

The most misleading cases **at af9bea0, not today**:

1. The program editor accepts environment entries which never reach `launch`. The prefix environment editor is hidden; the plan only passes four locale names. Presets are not an exception.
2. A profile can store and replace **all** prefix settings, including invisible ones. The import target picker excludes runners but the prefix's own chooser and new-prefix sheet do not. Neither a successful save nor the absence of an “unapplied” badge proves guest application.
3. Menus, progress and system fonts are bundled implementations, not opt-outs. Colors are seeded once even when `macAppearance` is false. D3D12 status is not a backend picker. Shader activity and compiler concurrency are not disk budgets or background preparation.
4. A runner owns a separate guest tree. Moving a metadata directory, copying it or restoring it is not a proven move, clone or restore of that tree. The owner check even binds an initialized state to its metadata path.

## How to read and reproduce

- `supported`: the indicated choice has a consuming path, subject to the stated gate. `builtin`: behavior exists independently of the saved choice; **not switch parity**. `missing`: no equivalent control or an incomplete route; any useful subset is identified. `unrelated`: only a different product or bookkeeping specific to a different implementation. Hidden, unsupported, optional or untested is not a reason to use `unrelated`.
- Rows name storage keys or symbols, not translated labels. A row grouping keys applies its status and test **to each**. Sections, actions, fields, enum choices and nested values overlap; do not add their counts to estimate coverage. `app` includes companion persistence keys, not just switches. Dynamic report keys are covered by `action.report`. Search text, temporary selections, navigation and confirmation dialogs are not new durable preferences.
- `Name:line` is a baseline source anchor, with `.swift` omitted. Swift basenames are under `finewine-app/Sources/{FineWine,FineWineCore}`; `FineWineRunnerPlan.main` is the helper entry point. `runner.py`, `run-fex`, `wine-session.sh` and `shared-wine.py` are in `scripts/fex-x64/`. Use `git show af9bea0:<path>` rather than line numbers in an evolving checkout. `plan.X` names a serialized `DarwinFEXPlan` field; `hello.X` names a `RunnerHello.FEXDisplayFeature`, not an instruction to enable it.
- ARM: `AppModel:556` saves the draft. `PrefixService:219–271` validates, handles folders and registry deltas, refreshes applied state. `LaunchPlan:320–351,825–907` merges launch settings, program overrides and fixes. The runner returns before both native paths (`PrefixService:220,681`). `runner.py:165–188,425–472` reads metadata and invokes `FineWineRunnerPlan.main:9–15`; `DarwinFEXPlan:33–94` and `run-fex:253–367` split **guest Wine**, **FEX compiler**, **WSD display** and **DXMT renderer** settings. Never forward arbitrary host variables to close a gap.
- `RunnerViews:5–85` and `ConfigurationTab:64–102` gate *both search and presentation*. Require the correct runtime ID, protocol, `fex.darwin.v1` and, for display settings, `fex.display.v1`. Test missing, stale, mismatched and present receipts separately (`runner.py:546–630`). A feature string is not visual evidence. A bundle without verified support must not advertise a switch. Repeat tests on a new and a reused disposable prefix; change one setting, verify the named sink and its negative control, then revert. The last column is **acceptance work**, not a list of executed tests.

Reproduce this historical section with `python3 -B tests/test-fex-settings-inventory.py --baseline`. The current inventory and maintenance instructions are above.

## Global settings and app-wide surfaces

### Navigation and visibility

A panel is classified here for availability of the panel itself, not all of its controls. All ten settings sections exist in the common shell. The configuration categories below refer to a verified FEX prefix, not a missing runner.

| Scope | Keys | ARM / app consumer | FEX | FEX evidence or gap | Acceptance condition |
|---|---|---|---|---|---|
| panel | `general` `appearance` | MainWindow:861,909 SettingsView | supported | MainWindow:861 common app | Search language, log limit, colors and icon style; open correct pane. |
| panel | `runtimes` `updates` | MainWindow:947,971 | supported | MainWindow:947 common list and updater | Bundled runner is labelled; inspect update channel separately. |
| panel | `shaders` `storage` | MainWindow:973,976 | supported | MainWindow:973 common cards, not guest parity | Check both cache controls and storage destination separately. |
| panel | `steam` `discord` | MainWindow:979,981 | supported | MainWindow:979 shared cards | Check host settings without assuming guest bridge support. |
| panel | `support` `about` | MainWindow:1017,1026 | supported | MainWindow:1017 shared donation, build and license views | Check presence and copy-details UI; no launch option or outbound request required. |
| category | `general` | ConfigurationTab:354 Windows and profiles | supported | ConfigurationTab:69 restricted general section | Profile and runtime visible; language needs locale; no version picker. |
| category | `graphics` | ConfigurationTab:500 graphics card | supported | ConfigurationTab:75 requires display | Remove display receipt: section and search hits disappear together. |
| category | `performance` | ConfigurationTab:737 | supported | ConfigurationTab:90 compiler options only | Search four compiler controls, not MSync. |
| category | `appearance` | ConfigurationTab:801 | supported | ConfigurationTab:99 icons only | Without verified icon-capable plan, do not show the category. |
| category | `folders` `input` | ConfigurationTab:851,868 | missing | ConfigurationTab:101 explicitly omitted | Test Downloads and both Option keys before exposing search hits. |
| category | `advanced` | ConfigurationTab:883 | supported | ConfigurationTab:95 command only | Run command reachable, no claim of DLL/env editing. |
| category | `diagnostics` | ConfigurationTab:952 | supported | ConfigurationTab:96 health notice and debug channels | Distinguish “not checked” from healthy and from actual checking. |

### General, appearance, library and maintenance

| Scope | Keys | ARM / app consumer | FEX | FEX evidence or gap | Acceptance condition |
|---|---|---|---|---|---|
| app | `finewine_language` | LanguageManager:49,59 selected language | supported | MainWindow:864 shared UI, not guest ACP | Set system and explicit language; re-open without changing guest locale. |
| action | `login` | AppModel:1678 SMAppService | supported | MainWindow:873 host login registration | Reflect enabled, disabled and denied states, independent of prefix. |
| app | `LaunchLogLimitMiB` `LaunchLogsUnlimited` | LaunchLogLimit:15 and AppModel:488 | supported | PrefixService+Runner:195 writes shared launch logs | Finite prunes old launch logs; unlimited skips pruning; not a guest cache limit. |
| app | `ShowStatusWindow` | StatusSplash:29 enabled | supported | AppModel+Runner:43 routes runner progress to splash | Disable while showing; re-enable, exercise progress then exit. |
| app | `OpenedFilePolicy` | AppModel:1560 auto-create vs ask | missing | AppModel:1592 auto-create uses usableWineRuntimes, not FEX; existing selection can reach run-file | Test ask with a dedicated x64 target, auto-create with FEX only, and refusal of unsupported files. |
| action | `associations` | AppModel:1653 Launch Services | supported | MainWindow:900 common association, separate from run-file | Check registration and restore independently of guest launch and isolated build handlers. |
| app | `PreviousExecutableHandlers` | AppModel:1646 restore previous handlers | supported | AppModel:1660 common undo state | Disable association and restore the saved handler, not a hard-coded one. |
| app | `FineWineAccentPalette` | Theme:38 palette and FineWineApp:9 tint | supported | MainWindow:913 shared UI | Switch palette; check shell preview, not a guest repaint. |
| app | `FineWineSettingsIconStyle` | MainWindow:756 SettingsIconTile | supported | MainWindow:929 shared icon style | Color vs monochrome changes settings tiles, not program icons. |
| app | `FineWineSidebarLayout` | MainWindow:85,310 shell layout | supported | FineWineApp:190 shares layout | Change via menu and main window, reopen; test filter by runtime, place and running. |
| app | `MenuPanelLayout` `MenuPanelListHeight` | MenuBarView:11,156 panel | supported | MenuBarView:13 independent of sidebar layout | Change layout and drag height, reopen and verify both. |
| app | `PrefixTags` `PrefixTagsDeleted` | PrefixTags:40,66 store and tombstones | supported | PrefixTags:119 shared ordering, metadata IDs | Rename, reorder, remove and reconnect an offline prefix; unrelated tags survive. |
| tag | `id` `name` `color` | PrefixTags:98,104,111 | supported | TagViews:215 tag color, not runtime data | Create tag, change name and color without losing membership. |
| app | `SidebarCollapsedGroups` `SidebarHiddenGroups` | SidebarGroups:117,122 | supported | TagViews:245 visibility and SidebarGroups:99 guard | Collapse vs hide; do not hide the last accessible group. |
| action | `runtimeInstall` | MainWindow:965 add runtime; Runtime:656 loader | missing | Runtime:668 bundled FEX verification and reserved identity, not a general FEX installer | Discover valid bundle, reject impostor; do not imply ARM runtime download installs FEX. |
| action | `runtimeMove` `runtimeRemove` | MainWindow:1091 non-bundled runtime row | unrelated | MainWindow:1091 external runtime management only; both bundled engines are immutable here | With both bundles present neither offers Move/Remove; external runtime still does. |
| action | `runtimeRegenerate` | MainWindow:961 RegenerateRuntimeSheet destination | missing | Runtime:668 no FEX regeneration contract in this workflow | Verify target manifest and helper set; regenerating ARM must not count. |
| app | `UpdateChannel` `UpdateChecksAutomatically` | Updates:64,76 selection and schedule | supported | Updates:490,498 app updater, not a runner updater | Switch channel, disable automatic, check manual eligibility with fixtures. |
| app | `UpdateSkippedTag` `UpdateLastChecked` | Updates:124,160 offer suppression and timestamp | supported | Updates:137 shared state | Simulated skipped release omitted automatically but included manually; last check displayed. |
| drives | `drives` `defaultDrive` `customFolders` | PrefixDrives:69,132,180 and Prefix:264 | supported | PrefixService:116 metadata place only, runner.py:182 separate state | Register, choose default, custom and disconnected destinations; inspect both storage roots. |
| app | `ShowPrefixesOnDisconnectedDrives` | AppModel:187 and MainWindow:1268 | supported | MainWindow:1272 shared drive list | Toggle disconnected visibility; forgetting is a separate action. |
| action | `movePrefix` `duplicate` `snapshots` | PrefixSnapshots:126,188,291 and Prefix:309 folder copies | missing | runner.py:182,196 separate state and path-bound owner; metadata alone insufficient | In a disposable fixture verify guest sentinel, identity, tags and restore/clone isolation, or refuse before changing paths. |
| action | `importBottle` | ImportBottleSheet:19 selects a Wine runtime | missing | runner.py:179 local Wine markers refused | Never relabel an ARM folder as FEX. Require explicit conversion or clear refusal. |
| app | `MacFoldersExplained` `MacFolderRefusalsIgnored` | MacFolderPermissions:37,58 prompt bookkeeping | unrelated | run-fex:345 private guest binds only; no corresponding linked-folder TCC workflow | Do not trigger ARM path prompts for runner state; Downloads control still missing below. |
| bottle | `backend` `msync` `upscaling` `metalHUD` `fpsCap` | CrossOverTools:75,102 external bottle editor | unrelated | CrossOverToolsView:99,160 CrossOver bottle only, not either FineWine prefix | Edit a synthetic bottle config, confirm no FineWine setting changes. |

### Shader settings, Steam and presence

| Scope | Keys | ARM / app consumer | FEX | FEX evidence or gap | Acceptance condition |
|---|---|---|---|---|---|
| app | `ShaderCacheLimitsPerPrefix` | ShaderPreparation:24,30 → LaunchPlan:276 | missing | run-fex:283 sets a DB path, no budget | Change only the global default and compare inherited and explicit prefixes. |
| limits | `archive` | ShaderCaches:21 → LaunchPlan:277 DXMT and KosmicKrisp | missing | run-fex:283 no Metal archive policy | Test finite 32 GiB default vs custom vs unlimited, independently for each archive. |
| limits | `mesa` | ShaderCaches:22 → LaunchPlan:292 Mesa disk cache | missing | run-fex:283 no Mesa backend or equivalent setting | Check 16 GiB default and distinct Mesa override; not the DXMT DB. |
| budget | `input` `unlimited` | ShaderCaches:5,12 and ShaderCacheLimits:59,76 | missing | RunnerViews:22 no budget feature | Validate positive decimal, zero, overflow, unlimited and restoration of finite input. |
| app | `PrepareShadersInBackground` | ShaderPreparationScheduler:72,86 and LaunchPlan:302 recipe capture | missing | run-fex:283 no FEX recipe producer/consumer | Check idle, power and running gates; verify actual recipe consumption, not compiler threads. |
| app | `SyncShaderListsWithICloud` `ShaderListOffersShown` | ShaderPreparationScheduler:160,177 offers and deduplication | missing | ShaderPreparationScheduler:154 driver-qualified lists, no FEX import path | Use local fake store; incompatible build skipped and matching list offered once. |
| app | `ShaderOverlayDetail` `ShaderOverlayLastShownDetail` | ShaderOverlay:42,52,64 and LaunchPlan:907 | supported | Runner:334 hello.shaderOverlay → runner.py:480 → run-fex:291 display and renderer IPC | Off/compact/detailed; restore last shown, change live, isolate development channel; no feature means no control. |
| action | `clearCache` | AppModel:331 and ConfigurationTab:1242 prefix/shared clear | missing | ConfigurationTab:690 hides cache card; run-fex:356 separate cache | Clear one inactive prefix only, explicitly consent to shared clear, refuse while running. |
| action | `steamTool` `steamPage` `steamChoice` | AppModel:1005,1026,1037 and MainWindow:1315 | supported | SteamGameTile:45 host tool choice and SteamGameSettings:357 NotProton page only | With fake client, check install/remove, per-game tool/default and page version gate; playback is separate. |
| app | `HideSteamPrefixes` | AppModel:198 visibility | supported | ShellViews:35 common Steam filter | Hide and restore Steam groups and game tiles without removing metadata. |
| app | `DiscordPresence` `DiscordApplicationID` | AppModel:727,759,827 session selection and fallback | supported | AppModel:1290 notes non-command sessions; PrefixService:332 uses runner names | Mock connection; enable, set/reset application, launch ordinary program then close; commands do not publish. |
| app | `DiscordAutoApplicationID` | AppModel:741,847,873 catalog lookup | missing | PrefixService:338 executable discovery still queries local Wine processes; names and fallback are not full guest detection | With a launcher and different child, match guest executable or fall back without inventing a match. |

## Container settings (`PrefixSettings`)

The decoder (`PrefixSettings:721–830`) is shared with the profile reader. The following is the **stored** surface, including the two compatibility fields, not derived properties such as `effectiveRenderScale`. `plan.*` in the FEX column denotes an input that survives projection, **not** a promise that every sub-option works. A missing route anchored at `DarwinFEXPlan:33` means the output contract omits it; `run-fex:347` is the guest environment boundary, not an invitation to inherit the host shell.

### Windows, compatibility, files and diagnostics

| Scope | Keys | ARM / app consumer | FEX | FEX evidence or gap | Acceptance condition |
|---|---|---|---|---|---|
| prefix | `windowsVersion` | PrefixSettings:968 Wine Version registry value | missing | DarwinFEXPlan:65 DPI edit only; ConfigurationTab:363 hidden | Switch 11→7, compare guest version API and registry after restart. |
| prefix | `windowsBuild` | PrefixSettings:973 both CurrentBuild values | missing | DarwinFEXPlan:65 no build or removal edits | Custom numeric build, clear, then select version with no default; reject overflow. |
| prefix | `nonUnicodeLanguage` | PrefixSettings:186,1119 and LaunchPlan:321 locale precedence | supported | DarwinFEXPlan:85 plan.locale, hello.locale → run-fex:351 | Compare automatic, explicit Japanese/Chinese/Korean, LC_ALL removal and actual guest ACP; not IME support. |
| prefix | `dllOverrides` | PrefixSettings:978 registry and LaunchPlan:345 default override exclusion | missing | run-fex:350 and wine-session.sh:107 set infrastructure overrides, not the list | Add, normalize, change order and delete a harmless sample DLL; check precedence. |
| dll | `id` `name` `order` | ConfigurationTab:901 row identity, PrefixSettings:983 load order | missing | ConfigurationTab:883 hidden for FEX | Duplicate normalized names rejected, disabled value preserved, deleted entry removed. |
| prefix | `environment` | PrefixSettings:1161 and LaunchPlan:330 explicit overrides last | missing | DarwinFEXPlan:88 plan.locale only: LANG, LC_ALL, LC_CTYPE, LC_MESSAGES | Test a harmless custom guest variable, locale override and denied host/reserved key; no spill to WSD. |
| variable | `id` `name` `value` | ConfigurationTab:930, PrefixSettings:337,363 and LaunchPlan:490 | missing | DarwinFEXPlan:93 name filter, PrefixService+Runner:221 no per-program transport | Preserve duplicate order, empty/remove and scope restrictions in profile round-trip. |
| prefix | `virtualDesktop` | PrefixSettings:994 Explorer Desktop and Desktops registry | missing | ConfigurationTab:520 and DarwinFEXPlan:65 no virtual desktop contract | Enable and resize, then disable and verify Desktop removal; WSD scaling is not this. |
| desktop | `width` `height` | ConfigurationTab:152 and PrefixSettings:863,996 | missing | ConfigurationTab:150 preserves draft only | Reject below 640×480, accept boundary and custom dimensions. |
| prefix | `foldersKeptInPrefix` | PrefixService:226 and ConfigurationTab:854 Downloads; Documents forced by PrefixSettings:618 | missing | run-fex:345 private home, no selectable Mac Downloads link or migration | Documents always private; switching Downloads cannot discard existing files or expose host folders implicitly. |
| prefix | `startWineAhead` | AppModel:902 and LaunchPlan:739 delayed warm-up | missing | PrefixService:78 no native planner, runner.py:416 one tree per identity | Idle selection, change settings and shutdown; no duplicate server or Steam warm-up. |
| prefix | `syncMode` | PrefixSettings:1040 WINEMSYNC and PrefixService:248 coordinated restart | missing | shared-wine.py:50 PE sync portions only; LKD NTSync is not a standard/fast selector | Test standard vs accelerated waits across two clients and mode change; never pass Mach settings blindly. |
| prefix | `hideHypervisor` | PrefixSettings:1075 emulator identity option | missing | PrefixSettings:1017 restricted compiler option list, DarwinFEXPlan:78 omits this choice | Compare plans for both values; no claim based on a default CPU identity. |
| prefix | `zeroPages` | PrefixSettings:1076 shared-zero backing request | missing | shared-wine.py:38 no runtime 0036; anonymous allocation is not this policy | Distinguish backing and private writes in an allocation fixture, not virtual size alone. |
| prefix | `hideWineExports` | PrefixSettings:1074 compatibility option | missing | run-fex:347 no guest setting | Check capability and effective plan change, not just a saved checkbox. |
| prefix | `aceKernelCallbacks` | PrefixSettings:1078 capability-gated field | missing | DarwinFEXPlan:33 no corresponding user policy | Schema/transport audit only; no component execution or behavioral claim. |
| prefix | `starRailWorkarounds` | PrefixSettings:1072 capability-gated opt-out | missing | run-fex:347 no user opt-out | Compare synthetic settings and projected guest policy only. |
| prefix | `gameFixes` | LaunchPlan:665,830 compatibility table and known arguments | missing | PrefixService:681 bypasses LaunchPlanner and PrefixDetailView:119 hides tag | With a synthetic known entry, off removes implicit changes but not explicit arguments. |
| prefix | `gameFixChanges` | GameFixChanges:175, LaunchPlan:667 and PrefixService+GameFixes:15 | missing | PrefixService:681 no fix resolution on runner launch | Round-trip disabled, added and CPU limit across profile versions; inspect effective result. |
| prefix | `debugChannels` | PrefixSettings:706,713 base channel list | supported | DarwinFEXPlan:72 plan.debugChannels → run-fex:349 WINEDEBUG | Empty/default, explicit channels, malformed and >1024-byte values; no accidental shell inheritance. |
| prefix | `debugLogging` | PrefixSettings:704,1089 and LaunchPlan:315 multi-layer diagnostics | missing | DarwinFEXPlan:72 plan.debugChannels supplies Wine preset only; no equivalent auxiliary layer logs | Toggle with default vs explicit channels, distinguish guest stderr from renderer, compiler and per-launch files. |
| prefix | `streamlineLog` | PrefixSettings:1084 SL_LOG settings | missing | ConfigurationTab:964 hidden; run-fex:347 no SL_LOG policy | Inspect isolated destination and level, ensure off does not keep stale values. |
| action | `health` | PrefixHealth:55 prefix checks | missing | PrefixHealth:59 runnerNotChecked notice; runner.py:635 ownership check only | Uninitialized and damaged disposable guests must not be reported healthy. |
| action | `hang` `report` | AppModel:699 hang snapshot and PerformanceReporting:53 per-prefix report store | missing | ConfigurationTab:737,952 ARM-only actions | Check feature-specific blocker and no implication of guest coverage from a stored report. |
| action | `gameFiles` `winetricks` | GameFilesViews:20, ConfigEditorSheet:114 form/raw and ConfigurationTab:884 verb picker | missing | runner.py:182 separate guest root; ConfigurationTab:883 no runner verb workflow | Test safe discovery, format selection and save on a fixture; no metadata-folder substitution. |

### Rendering, caches and display

| Scope | Keys | ARM / app consumer | FEX | FEX evidence or gap | Acceptance condition |
|---|---|---|---|---|---|
| prefix | `graphicsBackend` | LaunchPlan:126,225 effective D3D10/11 selection | missing | run-fex:283 DXMT fixed, wine-session.sh:96 Neptune overrides | Toggle DXMT/DXVK/WineD3D; validate actual device backend, not a DLL name. |
| prefix | `direct3D9Backend` | LaunchPlan:231 WineD3D, DXVK or mtld3d | missing | wine-session.sh:96 no D3D9 selector | Distinguish fallback imports from selecting a working device for each option. |
| prefix | `legacyDirect3DOnVulkan` | PrefixSettings:500,765 old boolean decoder mirror | builtin | FineWineRunnerPlan.main:9 shared decoder only, not backend support | Old true migrates to DXVK; explicit new option wins and rewrites mirror. |
| prefix | `vulkanDriver` | LaunchPlan:152,255 VulkanChoice and PrefixService:248 | missing | run-fex:283 no selectable Vulkan stack | Resolve both choices, mismatch fallback and server restart separately. |
| prefix | `direct3D12Backend` | LaunchPlan:255 vkd3d vs vkd3d-proton | missing | RunnerViews:28 hello.d3d12 is verified DXMT availability, not a choice | Missing/stale payload hides capability; verify each selectable renderer separately from D3D12 availability. |
| prefix | `metalPipelineArchive` | LaunchPlan:277 archive paths and sizes | missing | run-fex:283 DXMT shader database, not MTLBinaryArchive | Verify actual Metal archive create/reuse vs off on a second launch. |
| prefix | `useGlobalPipelineArchiveLimit` | PrefixSettings:459 effective archive budget | missing | ConfigurationTab:690 cache card absent | Change global limit with inherit on/off, verify stale stock migration. |
| prefix | `pipelineArchiveLimit` | LaunchPlan:277–287 finite MiB or supported unlimited | missing | run-fex:283 no archive capacity | Verify custom finite and unlimited independently of Mesa. |
| prefix | `useGlobalMesaShaderLimit` | PrefixSettings:459 effective Mesa budget | missing | ConfigurationTab:690 no inheritance | Change only global Mesa default; explicit archive setting stays unchanged. |
| prefix | `mesaShaderLimit` | LaunchPlan:292 Mesa directory and size | missing | run-fex:283 no Mesa cache capacity | Distinguish default, finite and unlimited; validate invalid input before applying. |
| prefix | `tuneShaderCompilation` | LaunchPlan:289,306 Metal concurrency and LaunchPlan:709 UE workers | supported | DarwinFEXPlan:61 plan.tuneShaderCompilation → run-fex:288 renderer FW_DXMT_MAX_CONCURRENT_COMPILATION; hello.shaderOverlay | Check renderer key on/off and no guest leakage. This covers Metal concurrency, not the UE side effect below. |
| prefix | `skipUnrealShaderSetup` | LaunchPlan:698,707 UE config edits | missing | PrefixService:681 skips UE edits, including worker tuning | Compare generated settings on enable, disable and restore; a host concurrency flag is insufficient. |
| prefix | `unrealEngineVideos` | PrefixSettings:1073 opt-in media path | missing | shared-wine.py:43 includes 0274 but run-fex:347 omits opt-in | Compare guest variable and local clip negotiation on/off. |
| prefix | `dlssThroughMetalFX` | PrefixSettings:1120–1131 runtime and backend gates | missing | run-fex:281 WSD spatial scaling only, not DLSS | Distinguish API availability from scaling a smaller plane. |
| prefix | `reportNvidiaGPU` | PrefixSettings:1147 Wine and DXMT identity policy | missing | run-fex:283 no adapter identity setting | Compare reported adapter properties with unchanged physical memory budget. |
| prefix | `trustFineWineNVNGX` | PrefixSettings:1138 nested capability gate | missing | DarwinFEXPlan:33 no equivalent setting | Verify the stored option cannot silently change host policy; schema/plan only. |
| prefix | `gameMode` | LaunchPlan:595 game loader eligibility | missing | runner.py:502 display identity is not game-loader policy | Check eligible program vs tool/command and disabled setting separately. |
| prefix | `steamForHoYoverse` | LaunchPlan:639,860 stand-in selection | missing | PrefixService:681 exits before PrefixService:701 | With synthetic metadata compare selected route vs ordinary launch; not Steam tool selection. |
| prefix | `retinaMode` | PrefixSettings:989 and PrefixSettings:898 DPI | supported | DarwinFEXPlan:55 plan.retinaMode → run-fex:263 WSD | Compare points/pixels on primary screen with automatic DPI on and off. |
| prefix | `automaticDPI` | PrefixSettings:733,898 legacy fallback and display scale | supported | DarwinFEXPlan:64 plan.dpi and plan.registry → run-fex:339 | Retina 2× gives 192; non-Retina 96; old explicit dpi without auto stays manual. |
| prefix | `dpi` | PrefixSettings:907 LogPixels | supported | DarwinFEXPlan:52,65 plan.registry → run-fex:136 → wine-session.sh:78 | Manual 72/480 accepted, out-of-range refused; change on reused prefix and read LogPixels. |
| prefix | `renderSizeEnabled` | PrefixSettings:549 and PrefixSettings:1054 | supported | DarwinFEXPlan:63 plan.renderPercent → run-fex:262 | Off gives 100; FEX allows fixed size together with automatic upscaling unlike ARM. |
| prefix | `renderScale` | PrefixSettings:544,551 clamp | supported | DarwinFEXPlan:63 plan.renderPercent, WSD run-fex:262 | With fixed size enabled compare 50, 75, 95 and clamp at endpoints. |
| prefix | `metalFXUpscaling` | PrefixSettings:1053 automatic scaling | supported | DarwinFEXPlan:60 plan.metalFXUpscaling → run-fex:281 hello.metalFX | Test opaque smaller D3D plane vs native-sized, child, alpha and GDI controls; not frame generation. |
| action | `liveUpscale` | MenuBarView:356 → AppModel:354 LiveUpscaling | missing | AppModel:359 native PID route, run-fex:281 startup policy only | Toggle during a running display; check existing and new surfaces without relaunch. |
| prefix | `metalHUD` | PrefixSettings:1047 HUD initial value | supported | DarwinFEXPlan:56 plan.metalHUD → run-fex:268 WSD, hello.metalHUD | Verify startup and session toggle on a visible layer; not total renderer GPU time. |
| prefix | `fullScreenMode` | PrefixSettings:1049 fullscreen environment | supported | DarwinFEXPlan:57 plan.fullScreenMode → run-fex:272 hello.fullScreenModes | Space vs borderless vs exclusive: menu, Dock and camera band; no hardware-capture claim. |
| prefix | `roundedWindows` | PrefixSettings:1050 borderless rounding | supported | DarwinFEXPlan:58 plan.roundedWindows → run-fex:269 hello.roundedWindows | Eligible borderless main window changes, popup and alpha controls do not. |
| prefix | `nativeDisplayMode` | PrefixSettings:1082 physical mode request | missing | run-fex:275 WSD fullscreen mode is not a hardware mode switch | Check actual display mode before, during, after; do not infer from window size. |
| prefix | `restoreGamma` | PrefixSettings:1081 restore policy | missing | run-fex:267 no restoration setting | Synthetic gamma change restores on exit when opted in; always restore fixture state. |

### Compiler and native presentation

All compiler options below pass through `PrefixSettings:1017` → `DarwinFEXPlan:78` → `run-fex:341`. The app default and core default need not match. Native UI receipts in this baseline are documented in `scripts/fex-x64/README.md:345–378`; the corresponding standard preferences are **not** consulted. Test fresh and existing guests with an explicit false value, not just the default picture.

| Scope | Keys | ARM / app consumer | FEX | FEX evidence or gap | Acceptance condition |
|---|---|---|---|---|---|
| prefix | `compactBlockRecords` | PrefixSettings:1019 FEX_COMPACTBLOCKRECORDS | supported | DarwinFEXPlan:80 plan.fex COMPACTBLOCKRECORDS=1 | Default on sends one option, off omits it; test invalidation with both modes. |
| prefix | `checkRewrittenCode` | PrefixSettings:1020 FEX_SMCCHECKS | supported | DarwinFEXPlan:79 plan.fex --smc=full | On uses full, off leaves runner default; exercise code rewrite fixture. |
| prefix | `translateSingleBlocks` | PrefixSettings:1021 FEX_MULTIBLOCK | supported | DarwinFEXPlan:80 plan.fex MULTIBLOCK=0 | Verify opt-in and fallback separately from SMC. |
| prefix | `fastX87` | PrefixSettings:1022 FEX_X87REDUCEDPRECISION | supported | DarwinFEXPlan:80 plan.fex X87REDUCEDPRECISION=1 | Compare emitted option and an x87 fixture that actually uses x87. |
| prefix | `macStyleIcons` | PrefixSettings:1057 and PrefixService:492 | supported | DarwinFEXPlan:59 plan.macStyleIcons → run-fex:278; RunnerViews:26 requires verified plan | Toggle eligible WSD icon; custom shortcut source and Dock identity are separate. |
| prefix | `macAppearance` | PrefixSettings:1005,1060 refresh/remove Mac styling | missing | DarwinFEXPlan:66 and run-fex:155 seed once irrespective of setting | False on first launch, change theme and disable on reuse; preserve unrelated user colors. |
| prefix | `nativeMacUIVersion` | PrefixSettings:789 old preference migration | builtin | FineWineRunnerPlan.main:9 shared decoding, not a user switch | Older version resets managed UI defaults once; current version preserves explicit false. |
| prefix | `macMenus` | PrefixSettings:1063 menu opt-out | builtin | DarwinFEXPlan:15 hello.nativeMenus, runner.py:601 image receipt; no disable path | Confirm popup dispatch and fallback; explicit false does not disable at baseline. |
| prefix | `macMenuBar` | PrefixSettings:1064 nested menu-bar opt-out | builtin | runner.py:601 native menus, no independent bar switch | Test active owner, popup and bar-only opt-out independently. |
| prefix | `macProgressPanels` | PrefixSettings:1068 native progress | builtin | DarwinFEXPlan:16 hello.nativeProgress, runner.py:551 | Check boot wait and shell cancellation; classic fallback on failed presentation; no profile opt-out. |
| prefix | `macSystemFont` | PrefixSettings:1069 native template font | builtin | DarwinFEXPlan:17 hello.nativeFont; run-fex:103 font setup | Check built-in template vs private dialog, missing font fallback and explicit false. |
| prefix | `macFileDialogs` | PrefixSettings:1058 file panel policy | missing | ConfigurationTab:801 no FEX selector; DarwinFEXPlan:33 no file panel route | Confirm native open/save, filter, cancel and Wine fallback on disposable files. |
| prefix | `macMessageBoxes` | PrefixSettings:1061 alerts | missing | DarwinFEXPlan:33 progress panels do not cover alerts | Verify buttons, owner modality, return value and opt-out. |
| prefix | `macDockAndNotifications` | PrefixSettings:1066 shell integration | missing | run-fex:276 program identity only, no shell switch | Exercise tray, Dock progress and notification opt-out separately. |
| prefix | `macColorFontPanels` | PrefixSettings:1067 native pickers | missing | DarwinFEXPlan:33 no color/font chooser bridge | Test accept, cancel and original Win32 result values. |
| prefix | `liveMacControls` | PrefixSettings:1071 gated by macAppearance | missing | DarwinFEXPlan:66 static palette, not live controls | Toggle independently of colors, check interactive control state and fallback. |

### Input and audio

| Scope | Keys | ARM / app consumer | FEX | FEX evidence or gap | Acceptance condition |
|---|---|---|---|---|---|
| prefix | `leftOptionIsAlt` | PrefixSettings:990 LeftOptionIsAlt | missing | ConfigurationTab:101 no input category; DarwinFEXPlan:65 no side mapping | Flip only left; observe Alt vs text and unchanged right. |
| prefix | `rightOptionIsAlt` | PrefixSettings:991 RightOptionIsAlt | missing | DarwinFEXPlan:65 no side mapping | Flip only right and repeat with mixed settings. |
| prefix | `rawMouse` | PrefixSettings:1079 capture raw motion | missing | run-fex:267 relative capture is not a raw-mode preference | Verify captured deltas, release and background window isolation. |
| prefix | `matchAudioDevicePeriod` | PrefixSettings:1080 audio period opt-out | missing | run-fex:347 no device period choice for Obelisk | Compare requested and effective output periods after device change. |
| prefix | `dualSenseBluetoothAsWired` | PrefixSettings:835 DS_BLUETOOTH | missing | run-fex:347 no shared controller policy | Compare reported transport without changing physical connection. |
| prefix | `dualSenseXInput` | PrefixSettings:838 XInput mode | missing | run-fex:347 no pad/rumble selector | Test off, rumble, pad, and DS4 conflict. |
| prefix | `dualSenseTriggerR2` `dualSenseTriggerL2` | PrefixSettings:840 per-side effect | missing | ConfigurationTab:101 no trigger controls | Change each side separately; off emits no effect. |
| prefix | `dualSenseTriggerR2Strength` `dualSenseTriggerL2Strength` | PrefixSettings:842 per-side strength | missing | run-fex:347 no strength transport | Test 0, 8 and invalid fallback with effect enabled. |
| prefix | `dualSenseTriggerReplace` | PrefixSettings:844 replacement per active side | missing | run-fex:347 no replacement policy | Both off vs one active; disabled side untouched. |
| prefix | `dualSenseEdgeAsDualSense` | PrefixSettings:846 Edge identity | missing | run-fex:347 no Edge route | Change identity and check DS4 precedence. |
| prefix | `dualSenseAsDualShock4` | PrefixSettings:838,847 pad identity | missing | run-fex:347 no DS4 mapping | DS4 overrides Edge and XInput pad, not unrelated input. |
| prefix | `dualSenseImprovedRumble` | PrefixSettings:848 legacy emulation opt-out | missing | run-fex:347 no rumble policy | Compare default and explicit legacy request across driver and program. |

## Per-container metadata, programs and commands

`PrefixMetadata` is not part of `SettingsProfile`. `Program` is not `PrefixSettings`. The runner's host `run-file` route copies a single local AMD64 EXE; guest `launch` accepts an absolute C: EXE or a known key. Storing a path, browsing for a Mac file, resolving a guest path and launching a keyed program are different operations.

| Scope | Keys | ARM / app consumer | FEX | FEX evidence or gap | Acceptance condition |
|---|---|---|---|---|---|
| metadata | `id` `name` `createdAt` | Prefix:281,296 create/rename | supported | runner.py:172,182 state keyed by UUID, Prefix:296 shared naming | Rename preserves identity and creation date; duplicate must not reuse state. |
| metadata | `runtimeID` | AppModel:321,570 selected runtime | supported | RunnerViews:66 and runner.py:177 exact dedicated runner | Missing FEX must not fall back to ARM, reject mixed local registry. |
| metadata | `runnerTarget` | PrefixService:92 runner-specific creation guard | supported | RunnerViews:128 sole target, PrefixService+Runner:119 immediate save | Auto-select sole available x64; absent, wrong or stale target fails closed. |
| metadata | `neverAskToUpgradeRuntime` | RuntimeReleases:167 and AppModel:1238 | unrelated | RuntimeReleases:151,169 native finewine-* upgrade offer only, not fex-darwin-x64 | Suppression reset persists; never offer replacement ARM Wine for FEX. |
| metadata | `settings` | AppModel:569 stored, PrefixService:235 ARM application | supported | runner.py:467 read on next launch; projection per field above | Change setting in metadata, launch twice, confirm actual sink not just JSON. |
| metadata | `appliedSettings` `appliedAppearance` | PrefixService:267 native registry delta bookkeeping | unrelated | PrefixDetailView:79 local registry tracking only; plan.initialColors is an independent seed, not applied-state tracking | No false pending badge; separately verify missing appearance refresh. |
| metadata | `programs` | PrefixService:410 list and program changes | supported | PrefixService+Runner:164 keyed merge and runner.py:452 label lookup | Add and update one entry; retain unrelated entries. |
| metadata | `tagIDs` | PrefixTags:73 and TagViews:305 | supported | SidebarGroups:61 shared grouping | Toggle membership, reconnect and preserve unknown IDs. |
| metadata | `steamAppID` | SteamPlay:800 game-to-prefix linkage | missing | SteamPlay+Runner:186 requires play/channel; runner.py:629 advertises neither | A mapped prefix must not silently fall back to ordinary ARM Steam playback. |
| metadata | `profileID` | AppModel:323,571 association; PrefixDetailView:122 badge | supported | ConfigurationTab:241 shared linkage, not live subscription | Edit one field: badge diverges, profile unchanged; detach preserves stored values. |
| program | `id` `name` | Prefix:163 lookup, PrefixService:505 shortcut | supported | PrefixService+Runner:224 and runner.py:449 unique valid non-command display label | Rename, duplicate paths and command fallback; do not use arguments as identity. |
| program | `windowsPath` | LaunchPlan:828 executable | supported | PrefixService+Runner:216 and runner.py:214,231 require absolute C: EXE for path launch | Verify spaces, non-ASCII and invalid/traversal path; keyed program takes precedence. |
| program | `arguments` | LaunchPlan:834 ordered user arguments | supported | Runner:364,373 → runner.py:86,241 → wine-session.sh:130 | Check empty, quoted, Unicode and option-like arguments, with keyed defaults first. |
| program | `workingDirectory` | LaunchPlan:837 default executable directory | supported | Runner:364 and runner.py:241,521 guest launch only | Verify explicit C: cwd, draft fallback and rejection of invalid directories; host run-file has no cwd. |
| program | `environment` | LaunchPlan:488,844 per-program merge | missing | PrefixDetailView:457 editor saves it, PrefixService+Runner:221 and Runner:357 omit it | Two programs in one prefix override the same harmless variable independently; reject prefix-only keys. |
| program | `shortcutPath` | PrefixService:505,519 create/remove .app | supported | PrefixDetailView:278 same host shortcut action | Create, relaunch by program ID, rename and remove without deleting program. |
| program | `iconPath` | PrefixService:491 explicit icon before EXE | missing | PrefixService:493 keyed PNG or metadata-folder lookup; runner.py:638 reports no icons | Check custom source for guest app vs shortcut vs WSD client icon separately. |
| program | `openGLThroughDirect3D9` | LaunchPlan:503,853 and PrefixService:480 GLDirect | missing | PrefixService:681 skips GLDirect path; no matching runner option | Verify eligible 32-bit helper, dependencies and cleanup, not merely a WoW64 import. |
| program | `runnerKey` | PrefixService+Runner:170 keyed list only; ARM uses path | supported | runner.py:237 known PROGRAMS key before path | Refresh same key without losing edits; unknown key refused. |
| program | `isCommand` | RunCommand:36 and LaunchPlan:825 shell start/wait | missing | PrefixService+Runner:211 handles host EXE and guest launch, not shell associations | Compare saved and immediate commands; document, URL, relative command and MSI are not guest EXE launches. |
| draft | `executable` `name` `workingDirectory` | PrefixService:410 program add, PrefixDetailView:447 edit | supported | FEXProgramDraft:17,31 and RunnerViews:247 validated manual C: entry | Require dedicated target, valid EXE and directory, derive blanks, refuse duplicate and preserve keyed entry. |
| action | `discoverPrograms` | PrefixService:432 scanner | missing | AppModel:1092 redirects to runner.py:637 static probes plus manual path, no installed-app scan | Discover newly installed synthetic shortcut; probes are not discovered apps. |
| action | `installer` | PrefixService:894 executable/installer | missing | PrefixService+Runner:244 permits EXE/MSI but runner.py:227 only local EXE | Check EXE and MSI separately; do not advertise unsupported formats. |
| action | `command` | RunCommandSheet:34,141 prefix, text, Run/Save | supported | RunCommand:6 and PrefixService+Runner:211 EXE subset | Save and invoke synthetic C: and host EXEs with arguments; no shell-parity claim. |
| command | `file` `extraChannels` | RunCommand:43,67 one-shot logging switch, destination and channels | missing | RunCommandSheet:58,152 suppresses command log and RunCommandSheet:145 drops command variables | Verify temporary overrides do not leak into saved program, default log or next launch. |
| tool | `winecfg` `regedit` `control` `uninstaller` `taskmgr` `winefile` `notepad` | LaunchPlan:30 and PrefixService:878 tools | supported | PrefixService+Runner:46,234 → runner.py:44,223 tool aliases (winefile → explorer) | Check each dispatch name, x64 target and result path; not proof of every tool UI. |
| tool | `cmd` | LaunchPlan:43 console tool | missing | PrefixService+Runner:51 emits cmd but runner.py:225 refuses interactive console | Distinguish tool refusal from a non-interactive cmd.exe path launch. |

## Profiles: stored versus effective

| Scope | Keys | ARM / app consumer | FEX | FEX evidence or gap | Acceptance condition |
|---|---|---|---|---|---|
| profile | `id` `name` | SettingsProfile:47 local store uniqueness | supported | AppModel:1718,1754 common library | Blank/duplicate names rejected; imported copy gets a fresh ID and available name. |
| profile | `settings` | SettingsProfile:23 PrefixSettings, not program/runtime metadata | supported | AppModel:1817 stores full copy, runner.py:467 applies subset at launch | Preserve unconsumed fields when exporting; never infer an effective setting from serialization. |
| share | `kind` `version` `profile` | SettingsProfile:79,111 typed envelope, strict fix validation | supported | SettingsProfile:136 shared import, not runner authorization | Check kind, v1 without changes, v2 with fixes, future version, invalid fixes and import twice. |
| action | `newWithProfile` | MainWindow:539,637 and Prefix:281 | supported | PrefixService:116–124 copies settings then returns before local Wine setup | New dedicated prefix keeps profile ID and runner target; ensure guest effects wait for launch. |
| action | `profileSave` `profileUpdate` | ConfigurationTab:317,321 and AppModel:1712,1747 | supported | MainWindow:1154 stored snapshot vs ConfigurationTab:317 draft snapshot | Save edited and stored values separately; updating library must not mutate other prefixes. |
| action | `profileChoose` `profileDetach` | ConfigurationTab:310,323 profile menu | supported | ConfigurationTab:243 and AppModel:1817 preselected target applies through common saver | Apply an existing profile; retain runtime, programs and tags. Detach changes association only. |
| action | `profileKeep` | AppModel:1803 automatic backup before switch | supported | SettingsProfile:149 deduplicates prior settings and current draft | Keep distinct old and unsaved settings; cancel changes nothing. Not a guest filesystem backup. |
| action | `profileManage` `profileShare` | ProfileViews:93 and AppModel:1739–1783 | supported | SettingsProfile:91,136 common duplicate/rename/delete/import/export | Shared add alone does not apply; deleting a profile leaves its copies in prefixes. |
| action | `profileImportTarget` | ProfilePreviewSheet:49 target picker | missing | ProfilePreviewSheet:53 filters all runners including FEX | Offer only confirmed FEX targets in addition to existing Wine; no VM, missing target, busy apply or implicit host sharing. |
| action | `profilePreview` | SettingsChanges:40,47,82 diff against stored and edited settings | missing | ProfilePreviewSheet:38 validation and diff do not distinguish supported from stored-only FEX changes | Mix graphics, compiler, env, Downloads and hidden settings; show effective vs stored-only; preserve local consent. |

## Secondary selectors and catalogs

The Advanced preset catalog is an editor shortcut, not permission to pass that key to the host. For all `known` rows the ARM editor is `KnownVariables:30–61` and the effective injection is `PrefixSettings:1161` → `LaunchPlan:330` (or the validated program overlay). Some features may exist with a fixed default on FEX: the row here grades the **named override**. Likewise Steam settings are temporary, not saved profiles: `SteamGameSettings:198,231` → `SteamPlay:742–749`; the runner branch returns at `SteamPlay:800–802` before that overlay. No Steam `play` + `channel` contract is advertised at this baseline. Tests use synthetic inputs, not real game or account data.

| Scope | Keys | ARM / app consumer | FEX | FEX evidence or gap | Acceptance condition |
|---|---|---|---|---|---|
| fix | `off` `added` | GameFixChanges:175,192 table delta and GameFixesTag:147,175 | missing | PrefixService:681 no per-title resolution | Disable one known kind and add a different permitted switch; check known-only exclusions. |
| fix | `processorLimit` | GameFixChanges:20,37,193 custom limit 1–64 | missing | shared-wine.py:56 selects heap.c from 0058, not CPU count | Check menu presets, replacement, invalid bounds and actual guest topology. |
| kind | `heapDelayFree` `heapZeroMemory` `heapTopDown` | GameFixChanges:14–17 heap flags | missing | PrefixService:681 skips automatic switch injection | Compare each change independently and explicit override priority. |
| kind | `processorLimit` `noSHAInOpenSSL` `ignoreStartupShowWindow` | GameFixChanges:20–25 runtime/application variables | missing | PrefixService:681 no table merge | Verify each synthetic table switch, then disable and remove it. |
| kind | `kosmicKrispFakeDepthBounds` | GameFixChanges:27 driver setting | missing | run-fex:283 no corresponding backend control | Check affected driver only; no unrelated DXMT flag. |
| kind | `dllOverrides` `startupDialogs` | LaunchPlan:722,882 override merge and dialog plan | missing | PrefixService:681 skips native launch handling | Configured order wins; dialog handling scoped to synthetic allowlist. |
| kind | `unrealEngine` `launchArguments` | LaunchPlan:689,830 UE edits and known arguments | missing | PrefixService+Runner:223 explicit arguments only | Test duplicate suppression and rollback with per-kind opt-out. |
| known | `FEX_SMCGRANULE` `FINEWINE_EAGER_CODE_MAP` `FINEWINE_PRECISE_PAGES` | KnownVariables:32 emulator/code map | missing | DarwinFEXPlan:78 compiler allowlist lacks these overrides | Check each explicitly; do not assume ARM-specific page mechanisms are portable. |
| known | `WINE_CPU_TOPOLOGY` `WINE_RAM_REPORTING_BIAS` | KnownVariables:36 CPU and RAM reports | missing | shared-wine.py:56 only heap hunk; DarwinFEXPlan:88 locale filter | Compare reported count/mask and memory values, not thread caps. |
| known | `WINE_HEAP_DELAY_FREE` `WINE_HEAP_ZERO_MEMORY` `WINE_HEAP_TOP_DOWN` | KnownVariables:38 heap presets | missing | DarwinFEXPlan:88 non-locale variables dropped | Distinguish existing heap code from a working editor override. |
| known | `WINE_DISABLE_SFN` `FINEWINE_NO_REDIST_STANDIN` `FINEWINE_CHROMIUM_FLAGS` | KnownVariables:41 file and browser controls | missing | run-fex:347 guest allowlist excludes presets | Check explicit opt-out vs built-in browser defaults and unrelated guest. |
| known | `FINEWINE_BREAK_JOIN_DEADLOCK` `FINEWINE_DUALSTACK_IPV4_OPTIONS` | KnownVariables:44 compatibility | missing | DarwinFEXPlan:88 no prefix transport | Toggle synthetic wait/socket cases separately, with rollback. |
| known | `WINE_IGNORE_STARTUP_SHOW_WINDOW` `FINEWINE_EMULATE_MODES` `FINEWINE_KEEP_CAMERA_ROWS` | KnownVariables:47 window/display overrides | missing | run-fex:267 WSD policy not user variable forwarding | Check initial show state, mode and display height independently. |
| known | `FINEWINE_DISPLAY_RESYNC` `FINEWINE_ACTIVATION_FIXES` `FINEWINE_FORCE_ACTIVATION` | KnownVariables:50 activation | missing | run-fex:267 no such overrides | Verify display change, focus and explicit opt-outs separately. |
| known | `FINEWINE_COMMAND_SHORTCUTS` `FINEWINE_GAME_INPUT_SOURCE` `FINEWINE_MAC_DROPDOWNS` | KnownVariables:54 keyboard and menus | missing | DarwinFEXPlan:88 locale names only; fixed shortcuts and menus not opt-outs | Verify each key independently with focus and combo-list fallback. |
| known | `FINEWINE_AUDIO_FOLLOW_OUTPUT` `FINEWINE_GAME_PRESENCE` `MESA_SHADER_CACHE_MAX_SIZE` | KnownVariables:58 output, presence, cache | missing | run-fex:347 no explicit guest overrides | Inspect output change, presence toggle and cache size separately. |
| steam | `FINEWINE_GRAPHICS` `FINEWINE_VULKAN` `FINEWINE_D3D12` `FINEWINE_SYNC` | SteamGameSettings:136 graphics and whole-prefix choices | missing | SteamPlay+Runner:186 no FEX play/channel | Exercise aliases and busy rejection for Vulkan and sync; no persistence. |
| steam | `FINEWINE_HUD` `FINEWINE_METALFX` `FINEWINE_RENDER_SCALE` | SteamGameSettings:143 runtime graphics overlay | missing | SteamPlay:801 not the working native FEX display plan | Check 0 and supported scales, automatic scaling precedence and next launch reset. |
| steam | `FINEWINE_DLSS` `FINEWINE_NVIDIA` `FINEWINE_FULLSCREEN` | SteamGameSettings:160 optional choices | missing | SteamPlay:801 no Steam launch overlay | Compare supported and unavailable choices, no persistent metadata change. |
| steam | `FINEWINE_GAME_MODE` `FINEWINE_RAW_MOUSE` | SteamGameSettings:164 launch-options only | missing | SteamPlay:801 no Steam launch overlay | Inputs accepted via launch options, not advertised on settings page. |

### Choice coverage

These are Swift case names, **not** necessarily the raw wire values. Their status and consumer are those of the relevant rows above. Exercise every value and migration fallback; see `PrefixSettings:164–302` for locale, controller, fullscreen, sync and DLL encodings. Also check Steam render presets (off, 50/67/75/85), general fixed scale 50–95, DPI 72–480, trigger strength 0–8 and profile CPU limits 1–64. Tag definitions, group order and panels apply independently of which runtime is selected.

| Enum | Cases |
|---|---|
| WindowsVersion | `win11` `win10` `win81` `win8` `win7` `vista` `winxp64` `winxp` |
| GraphicsBackend | `dxmt` `dxvk` `wined3d` |
| Direct3D9Backend | `wined3d` `dxvk` `mtld3d` |
| VulkanDriver | `moltenvk` `kosmickrisp` |
| Direct3D12Backend | `vkd3d` `vkd3dProton` |
| NonUnicodeLanguage | `automatic` `english` `japanese` `chineseSimplified` `chineseTraditional` `korean` |
| DualSenseXInputMode | `off` `rumble` `pad` |
| DualSenseTriggerEffect | `off` `resist` `weapon` `slope` `vibrate` `rumble` `recoil` |
| FullScreenMode | `space` `borderless` `exclusive` |
| SyncMode | `standard` `msync` |
| DLLLoadOrder | `nativeThenBuiltin` `builtinThenNative` `native` `builtin` `disabled` |
| ProtectedMacFolder | `documents` `desktop` `downloads` |
| AppLanguage | `system` `en` `zhHans` `zhHant` `ko` `ja` `ar` `es` |
| AccentPalette | `wine` `matcha` `sakura` `ai` `kintsugi` `hinoki` `yugen` `shibui` `sumi` `ataraxia` |
| SettingsIconStyle | `color` `monochrome` |
| UpdateChannel | `release` `beta` `nightly` |
| OpenedFilePolicy | `autoCreate` `ask` |
| ShaderOverlayDetail | `off` `compact` `detailed` |
| TagColor | `red` `orange` `yellow` `green` `mint` `teal` `blue` `indigo` `purple` `pink` `brown` `gray` |
| CrossOverBackend | `d3dmetal` `dxmt` `dxvk` `wined3d` `auto` |

## Evidence needed to promote a row

1. **Shared state:** exercise a fresh and legacy settings object, profile import/export and draft replacement. Check `SettingsProfileTests`, `PrefixSettingsTests`, `RunnerPresentationTests` and `DarwinFEXPlanTests` under `finewine-app/Tests` before assuming a particular suite covers a new case. Hidden values must survive a round-trip without silently acquiring host permissions.
2. **Transport:** compare typed Swift plan and mocked runner inputs in `tests/test-fex-x64-runner.py`, `test-fex-x64-font-plan.py` and `test-fex-x64-locale.py`. Test separate guest/WSD/renderer environments and an older helper. Do not promote solely because a variable appears in a plan or a preference is writable.
3. **Runtime:** for a future authorized run, use an isolated disposable fixture with an actual x64 consumer and a negative control. Verify the guest value, visible surface or file effect, as applicable. Avoid real prefixes, real account/profile data and privileged host paths. Include proof for both directions of a switch and its dependencies. The inventory check is intentionally independent of these runs.

</details>

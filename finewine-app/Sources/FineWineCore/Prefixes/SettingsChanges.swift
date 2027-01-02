import Foundation

extension PrefixSettings {
    /// Match dualSenseVariables() without normalizing a saved choice when a
    /// profile is loaded or the temporary DualShock 4 mode is toggled.
    public var displayedXInput: DualSenseXInputMode {
        get { dualSenseAsDualShock4 && dualSenseXInput == .pad ? .off : dualSenseXInput }
        set {
            guard !dualSenseAsDualShock4 || newValue != .pad else { return }
            dualSenseXInput = newValue
        }
    }
}

/// Says in plain words what changes when a prefix goes from one set of settings to another:
/// what a shared profile does, before it does it.
public enum SettingsChanges {
    public static func syncModeName(_ mode: SyncMode, fex: Bool) -> String {
        fex && mode == .msync ? "NTSync" : mode.displayName
    }

    /// The settings with a title of their own in the Configuration tab.
    static let titles: [String: String] = [
        "nonUnicodeLanguage": "config.nonunicode_label", "retinaMode": "config.retina_title",
        "metalFXUpscaling": "config.metalfx_upscale_title", "renderSizeEnabled": "config.render_size_title",
        "renderScale": "config.render_size_title", "automaticDPI": "config.auto_dpi_title", "dpi": "config.screen_dpi_label",
        "virtualDesktop": "config.virtual_desktop_title", "dlssThroughMetalFX": "config.dlss_metalfx_title",
        "reportNvidiaGPU": "config.report_nvidia_title", "trustFineWineNVNGX": "config.trust_finewine_nvngx_title",
        "metalPipelineArchive": "config.pipeline_archive_title", "tuneShaderCompilation": "config.tune_compile_title",
        "skipUnrealShaderSetup": "config.skip_unreal_setup_title", "unrealEngineVideos": "config.unreal_engine_videos_title",
        "fullScreenMode": "config.fullscreen_label", "nativeDisplayMode": "config.native_display_mode_title",
        "roundedWindows": "config.rounded_windows_title", "restoreGamma": "config.restore_gamma_title",
        "gameMode": "config.game_mode_title", "startWineAhead": "config.start_wine_ahead_title",
        "steamForHoYoverse": "config.hoyoverse_steam_title", "starRailWorkarounds": "config.star_rail_title",
        "gameFixes": "config.game_fixes_title", "hideWineExports": "config.hide_wine_title",
        "aceKernelCallbacks": "config.ace_callbacks_title", "metalHUD": "config.metal_hud_title",
        "hideHypervisor": "config.hide_hypervisor_title",
        "zeroPages": "config.zero_pages_title", "compactBlockRecords": "config.compact_records_title",
        "fastX87": "config.fast_x87_title", "checkRewrittenCode": "config.check_code_title",
        "translateSingleBlocks": "config.single_blocks_title", "matchAudioDevicePeriod": "config.audio_period_title",
        "macStyleIcons": "config.mac_icons_title", "macAppearance": "config.mac_appearance_title",
        "macSystemFont": "config.mac_font_title", "macFileDialogs": "config.mac_file_dialogs_title",
        "macMessageBoxes": "config.mac_message_boxes_title", "macProgressPanels": "config.mac_progress_title",
        "macMenus": "config.mac_menus_title", "macMenuBar": "config.mac_menu_bar_title",
        "macColorFontPanels": "config.mac_pickers_title", "macDockAndNotifications": "config.mac_shell_title",
        "liveMacControls": "config.live_controls_title", "rawMouse": "config.raw_mouse_title",
        "leftOptionIsAlt": "config.left_opt_alt", "rightOptionIsAlt": "config.right_opt_alt",
        "debugLogging": "config.debug_logging_title", "streamlineLog": "config.streamline_log_title",
        "dualSenseBluetoothAsWired": "config.ds_bluetooth_title",
        "dualSenseTriggerReplace": "config.ds_trigger_replace_title",
        "dualSenseEdgeAsDualSense": "config.ds_edge_title", "dualSenseAsDualShock4": "config.ds_ds4_title",
        "dualSenseImprovedRumble": "config.ds_rumble_improved_title",
    ]

    /// The same, when some settings were also edited and not applied: what differs from either.
    public static func summary(from stored: PrefixSettings, edited: PrefixSettings?, to new: PrefixSettings,
                               fex: Bool = false) -> [String] {
        let lines = summary(from: stored, to: new, fex: fex)
        return lines + (edited.map { summary(from: $0, to: new, fex: fex) } ?? []).filter { !lines.contains($0) }
    }

    /// One line per change; empty when nothing changes. A setting with no title is in the last
    /// line by its name in the file, so none is left unsaid.
    public static func summary(from old: PrefixSettings, to new: PrefixSettings, fex: Bool = false) -> [String] {
        var lines: [String] = []
        // Names and values are written out: they are what a shared profile could misuse,
        // so they also come first.
        // The FEX child uses case-insensitive Windows names. Fold only its active
        // projection, never the portable Wine rows or the profile being stored.
        func key(_ row: EnvironmentVariable) -> String { fex ? row.name.uppercased() : row.name }
        func inUse(_ all: [EnvironmentVariable]) -> [EnvironmentVariable] {
            var seen = Set<String>()
            return all.reversed().filter { seen.insert(key($0)).inserted }.reversed()
        }
        let oldVariables = inUse(old.environment), newVariables = inUse(new.environment)
        let previous = Dictionary(uniqueKeysWithValues: oldVariables.map { (key($0), $0.value) })
        lines += newVariables.filter { previous[key($0)] != $0.value }.map { tr("profile.change_env_set", "\($0.name)=\($0.value)") }
        let names = Set(newVariables.map(key))
        lines += oldVariables.filter { !names.contains(key($0)) }.map { tr("profile.change_env_removed", $0.name) }
        let oldDLLs = old.dllOverrides.map { "\($0.name) (\($0.order.displayName))" }, newDLLs = new.dllOverrides.map { "\($0.name) (\($0.order.displayName))" }
        lines += newDLLs.filter { !oldDLLs.contains($0) }.map { tr("profile.change_dll_set", $0) }
        let libraries = Set(new.dllOverrides.map(\.name))
        lines += old.dllOverrides.map(\.name).filter { !libraries.contains($0) }.map { tr("profile.change_dll_removed", $0) }
        lines += fixes(from: old.gameFixChanges, to: new.gameFixChanges)
        func value(_ title: String, _ text: String) { lines.append(tr("profile.change_value", tr(title), text)) }
        if old.windowsVersion != new.windowsVersion || old.windowsBuild != new.windowsBuild {
            value("config.win_version_label", new.effectiveWindowsBuild.map { "\(new.windowsVersion.displayName) (\($0))" }
                ?? new.windowsVersion.displayName)
        }
        if old.graphicsBackend != new.graphicsBackend { value("config.direct3d_label", new.graphicsBackend.displayName) }
        if old.direct3D9Backend != new.direct3D9Backend || old.useDefaultD3D9 != new.useDefaultD3D9 {
            let automatic = old.useDefaultD3D9 != new.useDefaultD3D9 && new.useDefaultD3D9
            value("config.d3d9_label", automatic ? tr("app.default") : new.direct3D9Backend.displayName)
        }
        if old.vulkanDriver != new.vulkanDriver { value("config.vulkan_driver_label", new.vulkanDriver.displayName) }
        if old.direct3D12Backend != new.direct3D12Backend { value("config.d3d12_label", new.direct3D12Backend.displayName) }
        if old.syncMode != new.syncMode { value("config.sync_label", syncModeName(new.syncMode, fex: fex)) }
        if old.dualSenseXInput != new.dualSenseXInput { value("config.ds_xinput_label", new.dualSenseXInput.displayName) }
        func trigger(_ label: String, _ effect: KeyPath<PrefixSettings, DualSenseTriggerEffect>, _ strength: KeyPath<PrefixSettings, Int>) {
            if old[keyPath: effect] != new[keyPath: effect] { value(label, new[keyPath: effect].displayName) }
            if old[keyPath: strength] != new[keyPath: strength] {
                let count = new[keyPath: strength]
                let amount = count > 0 && PrefixSettings.dualSenseStrengthRange.contains(count) ? String(count) : tr("config.ds_trigger_strength_default")
                value(label, "\(tr("config.ds_trigger_strength")) \(amount)")
            }
        }
        trigger("config.ds_trigger_l2_label", \.dualSenseTriggerL2, \.dualSenseTriggerL2Strength)
        trigger("config.ds_trigger_r2_label", \.dualSenseTriggerR2, \.dualSenseTriggerR2Strength)

        for folder in ProtectedMacFolder.allCases {
            let kept = new.foldersKeptInPrefix.contains(folder)
            if kept != old.foldersKeptInPrefix.contains(folder) {
                lines.append(tr(kept ? "profile.change_on" : "profile.change_off", tr("config.folder_keep_title", folder.displayName)))
            }
        }

        let said: Set<String> = ["gameFixChanges", "windowsVersion", "windowsBuild", "graphicsBackend", "direct3D9Backend", "useDefaultD3D9",
                                 "vulkanDriver", "direct3D12Backend", "environment", "dllOverrides", "foldersKeptInPrefix",
                                 "syncMode", "dualSenseXInput", "dualSenseTriggerL2", "dualSenseTriggerL2Strength", "dualSenseTriggerR2", "dualSenseTriggerR2Strength",
                                 "legacyDirect3DOnVulkan"] // the last one repeats direct3D9Backend
        let before = values(old), after = values(new)
        var titled: [(title: String, line: String)] = [], others: [String] = []
        for name in Set(before.keys).union(after.keys).subtracting(said) {
            let from = before[name] as? NSObject, to = after[name] as? NSObject
            guard from != to else { continue }
            guard let key = titles[name] else { others.append(name); continue }
            let title = tr(key)
            if let to, CFGetTypeID(to) == CFBooleanGetTypeID() {
                titled.append((title, tr(to == kCFBooleanTrue ? "profile.change_on" : "profile.change_off", title)))
            } else if let to, to is NSNumber || to is NSString {
                titled.append((title, tr("profile.change_value", title, "\(to)")))
            } else {
                titled.append((title, tr("profile.change_other_value", title)))
            }
        }
        lines += titled.sorted { ($0.title, $0.line) < ($1.title, $1.line) }.map(\.line)
        if !others.isEmpty { lines.append(tr("profile.change_more", others.sorted().joined(separator: ", "))) }
        // A value with line breaks must not look like more lines, or push others out of sight.
        return lines.map(oneLine)
    }

    static func oneLine(_ text: String) -> String {
        text.components(separatedBy: lineBreaking).joined(separator: "\u{23CE}")
    }

    /// Line breaks, control characters and those that turn the direction of the text around.
    /// Not all of `.controlCharacters`: it also has the joiners that emoji and Persian use.
    private static let lineBreaking = CharacterSet.newlines
        .union(CharacterSet(charactersIn: "\u{0}"..."\u{1F}")).union(CharacterSet(charactersIn: "\u{7F}"..."\u{9F}"))
        .union(CharacterSet(charactersIn: "\u{202A}"..."\u{202E}")).union(CharacterSet(charactersIn: "\u{2066}"..."\u{2069}"))

    /// The lines about the game fixes alone.
    public static func gameFixes(in settings: PrefixSettings) -> [String] {
        fixes(from: GameFixChanges(), to: settings.gameFixChanges)
    }

    private static func fixes(from old: GameFixChanges, to new: GameFixChanges) -> [String] {
        func on(_ kind: GameFixKind) -> String { tr("profile.change_fix_added", kind.summary("")) }
        var lines = GameFixKind.allCases.filter { new.added.contains($0) && !old.added.contains($0) }.map(on)
        lines += GameFixKind.allCases.filter { old.added.contains($0) && !new.added.contains($0) }
            .map { tr("profile.change_fix_removed", $0.summary("")) }
        if old.processorLimit != new.processorLimit {
            if let limit = new.processorLimit {
                lines.append(tr("profile.change_fix_added", GameFixKind.processorLimit.summary(String(limit))))
            } else if let limit = old.processorLimit {
                lines.append(tr("profile.change_fix_removed", GameFixKind.processorLimit.summary(String(limit))))
            }
        }
        // A limit of the user's own replaces the known one, on or off.
        var old = old, new = new
        if new.processorLimit != nil {
            old.off.remove(.processorLimit)
            new.off.remove(.processorLimit)
        }
        lines += GameFixKind.allCases.filter { new.off.contains($0) && !old.off.contains($0) }.map { $0.offSummary }
        lines += GameFixKind.allCases.filter { old.off.contains($0) && !new.off.contains($0) }.map { tr("profile.change_known_on", $0.title) }
        return lines
    }

    private static func values(_ settings: PrefixSettings) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(settings) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }
}

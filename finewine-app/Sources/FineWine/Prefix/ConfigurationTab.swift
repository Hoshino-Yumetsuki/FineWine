import SwiftUI
import AppKit
import FineWineCore

/// The groups of a prefix's settings, listed beside them as in the Mac's System Settings.
enum ConfigCategory: String, CaseIterable, Identifiable {
    case general, graphics, performance, appearance, folders, input, advanced, diagnostics
    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return tr("shell.config_general")
        case .graphics: return tr("config.graphics_card")
        case .performance: return tr("config.perf_card")
        case .appearance: return tr("config.appearance_card")
        case .folders: return tr("config.folders_card")
        case .input: return tr("shell.config_input")
        case .advanced: return tr("shell.config_advanced")
        case .diagnostics: return tr("detail.diagnostics")
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape.fill"
        case .graphics: return "display"
        case .performance: return "gauge.with.dots.needle.67percent"
        case .appearance: return "paintbrush.fill"
        case .folders: return "folder.fill"
        case .input: return "keyboard.fill"
        case .advanced: return "wrench.and.screwdriver.fill"
        case .diagnostics: return "stethoscope"
        }
    }

    /// The colour of its icon's tile.
    var color: Color {
        switch self {
        case .general: return .gray
        case .graphics: return .blue
        case .performance: return .orange
        case .appearance: return .purple
        case .folders: return .cyan
        case .input: return .green
        case .advanced: return .indigo
        case .diagnostics: return .red
        }
    }

    /// The strings of the settings in it, which the search looks through.
    private var keys: [String] {
        switch self {
        case .general: return ["app.default", "app.none", "config.build_number_detail", "config.build_number_label", "config.nonunicode_detail", "config.nonunicode_label", "config.runtime_label", "config.runtime_upgrade_ask_again", "config.runtime_upgrade_off_detail", "config.runtime_upgrade_off_label", "config.win_version_label", "config.windows_card", "profile.card", "profile.card_footnote", "profile.delete", "profile.detach", "profile.export", "profile.import", "profile.label", "profile.manage", "profile.no_profiles", "profile.none", "profile.rename", "profile.save_new", "profile.update"]
        case .graphics: return ["config.ace_callbacks_desc", "config.ace_callbacks_title", "config.auto_dpi_desc_normal", "config.auto_dpi_desc_retina", "config.auto_dpi_title", "config.d3d12_label", "config.d3d9_label", "config.direct3d_label", "config.dlss_metalfx_dxmt_desc", "config.dlss_metalfx_general_desc", "config.dlss_metalfx_title", "config.fullscreen_detail", "config.fullscreen_label", "config.game_fixes_desc", "config.game_fixes_title", "gamefix.choose_detail", "gamefix.choose_label", "config.game_mode_desc", "config.game_mode_title", "config.graphics_card", "config.height_label", "config.hide_wine_desc", "config.hide_wine_title", "config.hoyoverse_steam_desc", "config.hoyoverse_steam_title", "config.metal_hud_desc", "config.metal_hud_title", "config.metalfx_upscale_desc", "config.metalfx_upscale_title", "config.retina_metalfx_action", "config.retina_metalfx_hint", "config.native_display_mode_desc", "config.native_display_mode_title", "config.pipeline_archive_desc", "config.pipeline_archive_title", "config.render_size_desc", "config.render_size_title", "config.report_nvidia_desc", "config.report_nvidia_title", "config.restore_gamma_desc", "config.restore_gamma_title", "config.retina_desc", "config.retina_desc_scaled", "config.retina_title", "config.rounded_windows_desc", "config.rounded_windows_title", "config.screen_dpi_detail", "config.screen_dpi_label", "config.skip_unreal_setup_desc", "config.skip_unreal_setup_title", "config.star_rail_desc", "config.star_rail_title", "config.start_wine_ahead_desc", "config.start_wine_ahead_title", "config.trust_finewine_nvngx_desc", "config.trust_finewine_nvngx_title", "config.tune_compile_desc", "config.tune_compile_title", "config.virtual_desktop_desc", "config.virtual_desktop_title", "config.vulkan_driver_detail", "config.vulkan_driver_label", "config.width_label", "shadercache.card", "shadercache.inherit", "app.default", "shadercache.limits", "shadercache.legacy", "shadercache.archive_limit", "shadercache.mesa_limit", "shadercache.presets", "shadercache.unlimited", "shadercache.clear", "shadercache.clear_all", "shadercache.clear_all_message", "shadercache.clear_all_title", "shadercache.footnote", "shadercache.none", "shadercache.running", "shadercache.shared_header", "shadercache.show", "shadercache.total"]
        case .performance: return ["config.audio_period_desc", "config.audio_period_title", "config.compact_records_desc", "config.compact_records_title", "config.fast_x87_desc", "config.fast_x87_title", "config.hide_hypervisor_desc", "config.hide_hypervisor_title", "config.perf_card", "config.sync_detail", "config.sync_label", "config.zero_pages_desc", "config.zero_pages_title"]
        case .appearance: return ["config.appearance_card", "config.appearance_footnote", "config.live_controls_desc", "config.live_controls_title", "config.mac_appearance_desc", "config.mac_appearance_title", "config.mac_file_dialogs_desc", "config.mac_file_dialogs_title", "config.mac_font_desc", "config.mac_font_title", "config.mac_icons_desc", "config.mac_icons_title", "config.mac_menu_bar_desc", "config.mac_menu_bar_title", "config.mac_menus_desc", "config.mac_menus_title", "config.mac_message_boxes_desc", "config.mac_message_boxes_title", "config.mac_pickers_desc", "config.mac_pickers_title", "config.mac_progress_desc", "config.mac_progress_title", "config.mac_shell_desc", "config.mac_shell_title", "config.native_troubleshooting_desc", "config.native_troubleshooting_title"]
        case .folders: return ["config.folder_keep_desc", "config.folder_keep_title", "config.folders_card", "config.folders_footnote"]
        case .input: return ["config.ds_bluetooth_desc", "config.ds_bluetooth_title", "config.ds_ds4_desc", "config.ds_ds4_title", "config.ds_edge_desc", "config.ds_edge_title", "config.ds_rumble_improved_desc", "config.ds_rumble_improved_title", "config.ds_trigger_l2_label", "config.ds_trigger_r2_label", "config.ds_trigger_detail", "config.ds_trigger_strength", "config.ds_trigger_strength_default", "config.ds_trigger_replace_desc", "config.ds_trigger_replace_title", "config.ds_xinput_detail", "config.ds_xinput_label", "config.ds_xinput_pad_note", "config.dualsense_card", "config.dualsense_footnote", "config.keyboard_card", "config.left_opt_alt", "config.raw_mouse_desc", "config.raw_mouse_title", "config.right_opt_alt"]
        case .advanced: return ["config.add_override", "config.dll_overrides_card", "config.dll_overrides_footnote", "config.env_card", "config.env_footnote", "config.order_label", "config.remove_override", "winetricks.detail", "command.title", "command.detail"]
        case .diagnostics: return ["config.health_card", "config.health_ok", "config.health_copy_summary", "config.health_copied", "config.health_collect_logs", "config.health_open_last_log", "config.health_show_all", "config.health_show_less", "config.health_footnote", "config.health_recent_errors", "config.debug_card", "config.debug_footnote", "config.debug_logging_desc", "config.debug_logging_title", "config.hang_capture", "config.hang_card", "config.hang_desc", "config.hang_footnote", "config.hang_show", "config.streamline_log_desc", "config.streamline_log_title"]
        }
    }

    /// A nil list hides the category, including from search. Keep the runner's
    /// program launcher and log tools without advertising Wine-only settings.
    private func visibleKeys(for runner: RunnerSettings) -> [String]? {
        if runner.showsWineSettings { return keys }
        switch self {
        case .general:
            var visible = keys.filter {
                $0.hasPrefix("profile.") || $0.hasPrefix("config.runtime_") ||
                    (runner.showsLanguage && $0.hasPrefix("config.nonunicode_"))
            }
            if runner.showsRegistry {
                visible += ["config.windows_card", "config.win_version_label", "config.build_number_label", "config.build_number_detail", "app.default"]
            }
            return visible
        case .graphics:
            var visible: [String] = []
            if runner.showsRegistry {
                visible += ["config.virtual_desktop_title", "config.virtual_desktop_desc", "config.width_label", "config.height_label"]
            }
            if runner.showsPipelineArchive || runner.showsMesaGraphics {
                visible += ["shadercache.card", "app.default", "shadercache.show", "shadercache.inherit",
                            "shadercache.limits", "shadercache.presets", "shadercache.unlimited", "shadercache.total",
                            "shadercache.none", "shadercache.clear", "shadercache.running", "shadercache.footnote", "runtime_dl.refresh"]
            }
            if runner.showsPipelineArchive {
                visible += ["config.pipeline_archive_title", "shadercache.archive_limit", "shadercache.kind.dxmtShaders",
                            "shadercache.kind.dxmtPipelines", "shadercache.kind.dxmtRecipes", "shadercache.kind.metal"]
                if runner.showsMesaGraphics { visible.append("shadercache.fex_backends") }
            }
            if !runner.fexGameFixKinds.isEmpty {
                visible += ["config.game_fixes_title", "gamefix.choose_label", "app.default", "profile.off"]
                if runner.showsLaunchPolicy { visible.append("profile.on") }
            }
            if runner.showsWineAhead { visible += ["config.start_wine_ahead_title", "config.fex_warm_desc"] }
            if runner.showsGameMode { visible.append("config.game_mode_title") }
            if runner.showsUnrealSettings { visible += ["config.skip_unreal_setup_title", "config.skip_unreal_setup_desc"] }
            if runner.showsUnrealVideos { visible += ["config.unreal_engine_videos_title", "config.unreal_engine_videos_desc"] }
            if let status = runner.fexD3D12StatusKey {
                visible += ["config.d3d12_label", status, "config.retina_title", "config.retina_desc",
                            "config.auto_dpi_title", "config.auto_dpi_desc_normal", "config.auto_dpi_desc_retina",
                            "config.screen_dpi_label", "config.screen_dpi_detail", "config.render_size_title"]
            }
            if runner.showsSplitD3D9 { visible += ["config.d3d9_label", "config.fex_d3d9_desc"] }
            if runner.showsMesaGraphics { visible += ["config.direct3d_label", "config.fex_mesa_desc", "shadercache.mesa_limit", "shadercache.kind.mesa"] }
            if runner.showsNativeDisplayMode { visible += ["config.native_display_mode_title", "config.native_display_mode_desc"] }
            if runner.showsRestoreGamma { visible += ["config.restore_gamma_title", "config.fex_gamma_desc"] }
            if runner.showsFullScreenModes { visible += ["config.fullscreen_label", "config.fullscreen_detail"] }
            if runner.showsRoundedWindows { visible += ["config.rounded_windows_title", "config.rounded_windows_desc"] }
            if runner.showsMetalHUD { visible += ["config.metal_hud_title", "runner.fex.metal_hud_desc"] }
            if runner.showsMetalFX { visible += ["config.metalfx_upscale_title", "runner.fex.metalfx_desc"] }
            if runner.showsShaderOverlay {
                visible += ["config.tune_compile_title", "runner.fex.tune_compile_desc", "shaderoverlay.card",
                            "runner.fex.shader_overlay_desc", "shaderoverlay.show",
                            "shaderoverlay.detail", "shaderoverlay.compact", "shaderoverlay.detailed"]
            }
            return visible.isEmpty ? nil : visible
        case .performance:
            guard runner.usesFEX else { return nil }
            var visible = ["config.compact_records_title", "config.compact_records_desc", "config.fast_x87_title",
                           "runner.fex.fast_x87_desc", "config.check_code_title", "config.check_code_desc",
                           "config.single_blocks_title", "config.single_blocks_desc",
                           "runner.fex.report_title", "runner.fex.report_start", "runner.fex.report_scope"]
            if runner.showsZeroPages { visible += ["config.zero_pages_title", "config.zero_pages_desc"] }
            if runner.showsAudioPeriod { visible.append("config.audio_period_title") }
            if runner.showsSyncMode { visible += ["config.sync_label", "config.sync_detail"] }
            return visible
        case .advanced:
            var visible = ["command.title", "command.fex_detail"]
            if runner.showsFEXWinetricks { visible.append("winetricks.fex_detail") }
            if runner.showsRegistry {
                visible += ["config.dll_overrides_card", "config.dll_overrides_footnote", "config.add_override",
                            "config.remove_override", "config.order_label"]
            }
            let suggestions = runner.prefixEnvironment.environmentSuggestions
            if !suggestions.isEmpty {
                visible += ["config.env_card", "editor.add_variable", "editor.remove_variable", "editor.known_variables",
                            "config.env_name_placeholder", "config.env_value_placeholder"]
                visible += suggestions.compactMap { KnownVariable.named($0)?.descriptionKey }
            }
            return visible
        case .diagnostics:
            guard runner.usesFEX else { return nil }
            var visible = keys.filter { $0.hasPrefix("config.health_") }
            visible += ["config.debug_card", "config.fex_debug_detail", "config.debug_logging_title", "config.hang_card",
                        "config.fex_hang_desc", "config.fex_hang_footnote", "config.hang_show", "config.hang_capture"]
            if runner.showsStreamlineLog { visible.append("config.streamline_log_title") }
            return visible
        case .appearance:
            var visible: [String] = []
            if runner.showsMacAppearance { visible.append("config.mac_appearance_title") }
            if runner.showsNativeShell { visible += ["config.mac_shell_title", "config.mac_shell_desc"] }
            if runner.showsLiveControls { visible += ["config.live_controls_title", "config.live_controls_desc"] }
            if runner.drawsMacControls { visible.append("config.mac_appearance_desc") }
            if runner.showsMacIcons { visible += ["config.mac_icons_title", "runner.fex.mac_icons_desc"] }
            return visible.isEmpty ? nil : visible
        case .folders:
            return runner.showsFolders ? ["config.folders_card", "config.folder_keep_title", "config.folder_keep_desc"] : nil
        case .input:
            if runner.showsDualSense && runner.showsInput { return keys }
            if runner.showsDualSense { return keys.filter { $0.hasPrefix("config.ds_") || $0.hasPrefix("config.dualsense_") } }
            guard runner.showsInput else { return nil }
            return ["config.keyboard_card", "config.left_opt_alt", "config.right_opt_alt", "config.raw_mouse_title", "config.raw_mouse_desc"]
        }
    }

    func matches(_ search: String, runner: RunnerSettings = .standard) -> Bool {
        guard let visibleKeys = visibleKeys(for: runner) else { return false }
        let needle = search.trimmingCharacters(in: .whitespaces)
        if needle.isEmpty || title.localizedCaseInsensitiveContains(needle) { return true }
        if self == .performance && runner.usesFEX && runner.showsSyncMode,
           SyncMode.allCases.contains(where: { runner.syncModeName($0).localizedCaseInsensitiveContains(needle) }) { return true }
        if self == .advanced, runner.usesFEX,
           runner.prefixEnvironment.environmentSuggestions.contains(where: { $0.localizedCaseInsensitiveContains(needle) }) { return true }
        if self == .graphics && runner.fexGameFixKinds.contains(where: {
            FEXLaunchControls.title($0).localizedCaseInsensitiveContains(needle)
        }) { return true }
        if self == .folders && runner.usesFEX {
            let downloads = ProtectedMacFolder.downloads.displayName
            if ["config.folder_keep_title", "config.folder_keep_desc"].contains(where: {
                tr($0, downloads).localizedCaseInsensitiveContains(needle)
            }) { return true }
        }
        if self == .graphics && runner.showsDisplay {
            if ["DX12", "D3D12"].contains(where: { $0.localizedCaseInsensitiveContains(needle) }) { return true }
            if runner.showsMetalHUD && "Metal HUD".localizedCaseInsensitiveContains(needle) { return true }
        }
        return visibleKeys.contains { tr($0).localizedCaseInsensitiveContains(needle) }
    }
}

/// The prefix's settings, a category at a time with the categories listed beside them. Edits
/// go to a draft; Apply stores them and writes them to the registry.
struct ConfigurationTab: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    let prefix: Prefix
    /// The toolbar's search text: it narrows the categories to those with a matching setting.
    let search: String
    @State private var category: ConfigCategory = .general
    @State private var showingRunCommand = false
    @State private var showingWinetricks = false
    @State private var draft: PrefixSettings
    @State private var runtimeID: String?
    private var presentation = RunnerPresentation()
    /// The profile the prefix uses once applied (`PrefixMetadata.profileID`).
    @State private var profileID: String?
    @State private var desktopEnabled: Bool
    @State private var desktopWidth: Int
    @State private var desktopHeight: Int

    init(prefix: Prefix, search: String = "") {
        self.prefix = prefix
        self.search = search
        _draft = State(initialValue: prefix.metadata.settings)
        let choices = AppModel.shared.runtimes.filter(PrefixRuntimePolicy(prefix.metadata).includes)
        _runtimeID = State(initialValue: RunnerPresentation.configurationRuntimeID(prefix.metadata.runtimeID, in: choices))
        _profileID = State(initialValue: prefix.metadata.profileID)
        _desktopEnabled = State(initialValue: prefix.metadata.settings.virtualDesktop != nil)
        _desktopWidth = State(initialValue: prefix.metadata.settings.virtualDesktop?.width ?? 1920)
        _desktopHeight = State(initialValue: prefix.metadata.settings.virtualDesktop?.height ?? 1080)
    }

    /// The draft with the virtual desktop fields folded in.
    private var edited: PrefixSettings {
        guard runner.showsRegistry else { return draft }
        var settings = draft
        settings.virtualDesktop = desktopEnabled ? VirtualDesktop(width: desktopWidth, height: desktopHeight) : nil
        return settings
    }

    private var hasChanges: Bool {
        edited != prefix.metadata.settings || runtimeID != startingRuntimeID
            || profileID != prefix.metadata.profileID
            || prefix.metadata.hasUnappliedWineSettings(onRunner: runtimePolicy.isFEX || model.isOnRunner(prefix))
    }

    private var runtimePolicy: PrefixRuntimePolicy { PrefixRuntimePolicy(prefix.metadata) }
    private var runtimeChoices: [WineRuntime] { model.runtimes.filter(runtimePolicy.includes) }
    private var selectedRuntime: WineRuntime? { model.runtimes.first { $0.id == runtimeID && runtimePolicy.includes($0) } }

    private var startingRuntimeID: String? {
        RunnerPresentation.configurationRuntimeID(prefix.metadata.runtimeID, in: runtimeChoices)
    }

    /// Whether the chosen runtime is without a FineWine feature: its settings are greyed out,
    /// as nothing in that runtime would act on them.
    private func lacks(_ capability: RuntimeCapability) -> Bool {
        selectedRuntime.map { !$0.supports(capability) } ?? false
    }

    private var limitedRuntimeNote: String? {
        guard let runtime = selectedRuntime, runtime.capabilities.count < RuntimeCapability.allCases.count else { return nil }
        return l10n.tr("config.runtime_limited", runtime.name)
    }

    private var runner: RunnerSettings {
        guard runtimePolicy.allows(runtimeID, in: model.runtimes) else { return .unconfirmedFEX }
        return presentation.settings(for: selectedRuntime, selectedID: runtimeID)
    }
    private var canApplyRuntime: Bool {
        runner != .unconfirmedFEX
    }

    private func targetBinding(for runtime: WineRuntime) -> Binding<String?> {
        // Only creation may choose the FEX target. Opening settings must not repair a missing
        // target, or let a completed query for a previous runner write into this prefix.
        if runtimePolicy.isFEX { return .constant(prefix.metadata.runnerTarget) }
        return Binding(get: { (model.prefix(prefix.id) ?? prefix).metadata.runnerTarget }, set: { target in
            guard let current = model.prefix(prefix.id), current.metadata.runtimeID == runtime.id else { return }
            model.setRunnerTarget(target, for: current)
        })
    }

    private var fex: Bool { runner.usesFEX }
    private var categories: [ConfigCategory] {
        let mode = runner
        return ConfigCategory.allCases.filter { $0.matches(search, runner: mode) }
    }

    var body: some View {
        let problems = runner.validationProblems(for: edited)
        let categories = categories
        HStack(spacing: 0) {
            List(selection: Binding(get: { category }, set: { if let chosen = $0 { category = chosen } })) {
                ForEach(categories) { item in
                    Label {
                        Text(item.title)
                    } icon: {
                        SettingsIconTile(symbol: item.symbol, color: item.color)
                    }
                    .tag(item)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .frame(width: 210)
            Divider()
            ScrollView {
                if let first = categories.first {
                    settings(category: categories.contains(category) ? category : first, problems: problems)
                        .padding(20)
                        // room under the last setting for the floating buttons
                        .padding(.bottom, hasChanges ? 56 : 0)
                        .frame(maxWidth: 720)
                        .frame(maxWidth: .infinity)
                } else {
                    NoSearchResults(search: search)
                }
            }
        }
        .task(id: runtimeID) { await presentation.observe(runtimeID, in: model) }
        .onChange(of: prefix.metadata.runtimeID) { old, new in
            if old == RuntimeStore.fexRunnerID || new == RuntimeStore.fexRunnerID { runtimeID = startingRuntimeID }
        }
        // A new hello can change which settings match an existing search.
        .onChange(of: categories, initial: true) {
            if !categories.contains(category), let first = categories.first { category = first }
        }
        // The settings can be stored from elsewhere while this is open. The draft follows, or it
        // would show as a change that Apply turns back: the "Game fixes" panel changes its own
        // two, and using a profile replaces them all.
        .onChange(of: prefix.metadata.settings) { old, new in
            var onlyFixes = old
            onlyFixes.gameFixes = new.gameFixes
            onlyFixes.gameFixChanges = new.gameFixChanges
            if onlyFixes == new {
                if old.gameFixes != new.gameFixes { draft.gameFixes = new.gameFixes }
                if old.gameFixChanges != new.gameFixChanges { draft.gameFixChanges = new.gameFixChanges }
            } else {
                load(new)
            }
        }
        .onChange(of: prefix.metadata.profileID) { _, id in profileID = id }
        // Also when the profile has what is stored already: what was only edited here goes.
        .onChange(of: model.usedProfile) { _, used in
            guard let used, used.prefixID == prefix.id else { return }
            var settings = used.profile.settings
            // A profile can equal the saved settings after AppModel preserves folder consent.
            // In that case there will be no subsequent metadata change to correct the draft.
            if runtimeID == RuntimeStore.fexRunnerID || prefix.metadata.runtimeID == RuntimeStore.fexRunnerID {
                settings.preserveFEXFolders(from: prefix.metadata.settings)
            }
            load(settings)
            profileID = used.profile.id
        }
        .onChange(of: edited, initial: true) { _, settings in model.drafts[prefix.id] = settings }
        .onDisappear { model.drafts[prefix.id] = nil }
        // The bar at the top scrolls away with the settings, and a change made further down
        // was easy to leave unapplied (a switch turned on, never stored). While something is
        // unapplied the same two buttons stay in reach in the corner.
        .overlay(alignment: .bottomTrailing) {
            if hasChanges {
                HStack(spacing: 8) {
                    Button(l10n.tr("app.revert")) { revert() }
                        .fwButton()
                        .disabled(edited == prefix.metadata.settings && runtimeID == startingRuntimeID && profileID == prefix.metadata.profileID)
                    Button {
                        Task {
                            await model.apply(edited, runtimeID: runtimeID, profileID: profileID, to: prefix,
                                              explicitFEXFolders: runner.usesFEX && runner.showsFolders)
                        }
                    } label: {
                        Label(l10n.tr("app.apply"), systemImage: "checkmark")
                    }
                    .fwProminentButton()
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(!canApplyRuntime || !problems.isEmpty)
                    .help(problems.first ?? l10n.tr("config.changes_pending"))
                }
                .controlSize(.large)
                .padding(8)
                .fwGlass(in: Capsule())
                .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
                .padding(18)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.25), value: hasChanges)
    }

    private func revert() {
        load(prefix.metadata.settings)
        runtimeID = startingRuntimeID
        profileID = prefix.metadata.profileID
    }

    /// Puts `settings` in the draft, the virtual desktop fields included.
    private func load(_ settings: PrefixSettings) {
        draft = settings
        desktopEnabled = settings.virtualDesktop != nil
        if let desktop = settings.virtualDesktop {
            desktopWidth = desktop.width
            desktopHeight = desktop.height
        }
    }

    /// The profile the draft follows, and whether the draft still matches it.
    private var currentProfile: SettingsProfile? { model.profiles.first { $0.id == profileID } }

    private func profileMatches(_ profile: SettingsProfile) -> Bool {
        runtimePolicy.isFEX ? FEXProfileApplication.matches(profile, draft: edited) : profile.settings == edited
    }

    private func profileSettings(updating profile: SettingsProfile? = nil) -> PrefixSettings {
        runtimePolicy.isFEX ? FEXProfileApplication.portableSettings(edited, updating: profile) : edited
    }

    private var profileCard: some View {
        // A profile stores the full draft. Validate the portable settings as well
        // as the currently negotiated runner controls before saving or updating.
        let canSave = edited.validationProblems().isEmpty && (!runner.usesFEX || runner.validationProblems(for: edited).isEmpty)
        return Card(title: l10n.tr("profile.card"), symbol: "square.stack.3d.up",
             footnote: l10n.tr("profile.card_footnote")) {
            Row(label: l10n.tr("profile.label"), detail: profileDetail) {
                Menu {
                    if model.profiles.isEmpty {
                        Text(l10n.tr("profile.no_profiles"))
                    }
                    ForEach(model.profiles) { profile in
                        Button {
                            // Says what it changes first, and keeps what the prefix has.
                            model.profilePreviews.append(ProfilePreview(profile: profile, isShared: false, prefixID: prefix.id))
                        } label: {
                            if profile.id == profileID { Label(profile.name, systemImage: "checkmark") } else { Text(profile.name) }
                        }
                    }
                    Divider()
                    Button(l10n.tr("profile.save_new")) {
                        if let saved = model.saveProfile(profileSettings(), suggestedName: prefix.name) { profileID = saved.id }
                    }
                    .disabled(!canSave)
                    if let current = currentProfile {
                        Button(l10n.tr("profile.update", current.name)) { model.updateProfile(current, with: profileSettings(updating: current)) }
                            .disabled(profileMatches(current) || !canSave)
                        Button(l10n.tr("profile.detach", current.name)) { profileID = nil }
                    }
                    Divider()
                    Button(l10n.tr("profile.manage")) { model.showsProfileManager = true }
                    Button(l10n.tr("profile.import")) { model.importProfiles() }
                    if !model.profiles.isEmpty {
                        Menu(l10n.tr("profile.export")) {
                            ForEach(model.profiles) { profile in Button(profile.name) { model.exportProfile(profile) } }
                        }
                        Menu(l10n.tr("profile.rename")) {
                            ForEach(model.profiles) { profile in Button(profile.name) { model.renameProfile(profile) } }
                        }
                        Menu(l10n.tr("profile.delete")) {
                            ForEach(model.profiles) { profile in Button(profile.name) { model.deleteProfile(profile) } }
                        }
                    }
                } label: {
                    Text(currentProfile?.name ?? l10n.tr("profile.none"))
                }
                .fixedSize()
            }
        }
    }

    private var profileDetail: String {
        guard let current = currentProfile else { return l10n.tr("profile.none_in_prefix") }
        return profileMatches(current) ? l10n.tr("profile.matches") : l10n.tr("profile.differs")
    }

    @ViewBuilder private var generalCards: some View {
        profileCard

        if runner.showsWineSettings, let note = limitedRuntimeNote {
            Label(note, systemImage: "info.circle")
                .font(.callout).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .glassCard(padding: 14)
        }

        Card(title: l10n.tr("config.windows_card"), symbol: "macwindow") {
            if runner.showsRegistry {
                Row(label: l10n.tr("config.win_version_label")) {
                    Picker(l10n.tr("config.win_version_label"), selection: $draft.windowsVersion) {
                        ForEach(WindowsVersion.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                }
                Divider()
                Row(label: l10n.tr("config.build_number_label"), detail: l10n.tr("config.build_number_detail")) {
                    TextField(l10n.tr("app.default"), text: $draft.windowsBuild)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 110)
                }
                Divider()
            }
            if runner.showsLanguage {
                Row(label: l10n.tr("config.nonunicode_label"), detail: l10n.tr("config.nonunicode_detail")) {
                    Picker(l10n.tr("config.nonunicode_label"), selection: $draft.nonUnicodeLanguage) {
                        ForEach(NonUnicodeLanguage.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                }
                Divider()
            }
            Row(label: l10n.tr("config.runtime_label")) {
                RuntimePicker(label: l10n.tr("config.runtime_label"), choices: runtimeChoices, selection: $runtimeID)
                .labelsHidden().fixedSize()
                .disabled(runtimeChoices.count == 1 && selectedRuntime != nil)
            }
            // The runner target is stored immediately, independently of the draft.
            if let runtime = selectedRuntime, runtime.requiresTargetPicker, runtimeID == startingRuntimeID, canApplyRuntime {
                Divider()
                RunnerTargetPicker(runtime: runtime, selection: targetBinding(for: runtime))
                Divider()
                let addPrograms = l10n.tr("runner.programs_button")
                Row(label: addPrograms) {
                    Button(addPrograms) {
                        model.runnerProgramsRequest = RunnerProgramsRequest(id: prefix.id)
                    }
                    .fwButton()
                }
            }
            // "Don't ask again" at a program's start, undone here.
            if (model.prefix(prefix.id) ?? prefix).metadata.neverAskToUpgradeRuntime {
                Row(label: l10n.tr("config.runtime_upgrade_off_label"), detail: l10n.tr("config.runtime_upgrade_off_detail")) {
                    Button(l10n.tr("config.runtime_upgrade_ask_again")) {
                        model.setAsksToUpgradeRuntime(true, for: model.prefix(prefix.id) ?? prefix)
                    }
                    .fwButton()
                }
            }
        }
    }

    /// FEX exposes just the primary screen. Fixed rendering affects the pixel
    /// dimensions, not the backing scale used by automatic DPI.
    @ViewBuilder private var displayControls: some View {
        let screen = fex ? NSScreen.screens.first : NSScreen.main
        let displayScale = fex ? (screen?.backingScaleFactor ?? 1) : model.currentAppearance.displayScale
        let canSetRenderSize = runner.allowsRenderSize(for: draft, supportsUpscaling: !lacks(.upscaling))
        Toggle(isOn: $draft.retinaMode) {
            Text(l10n.tr("config.retina_title"))
            Text(fex ? l10n.tr("config.retina_desc") : retinaDescription())
        }
        Divider()
        if runner.showsMetalFX {
            Toggle(isOn: $draft.metalFXUpscaling) {
                Text(l10n.tr("config.metalfx_upscale_title"))
                Text(l10n.tr(fex ? "runner.fex.metalfx_desc" : "config.metalfx_upscale_desc"))
            }
            .disabled(runner.showsWineSettings && lacks(.upscaling))
            if runner.showsWineSettings,
               let cmp = retinaMetalFXIdleComparison(retinaMode: draft.retinaMode,
                                                      metalFXUpscaling: draft.metalFXUpscaling,
                                                      supportsUpscaling: !lacks(.upscaling)) {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "sparkles")
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    Text(l10n.tr("config.retina_metalfx_hint",
                                 cmp.fullWidth, cmp.fullHeight, cmp.pixelMultiplier,
                                 cmp.logicalWidth, cmp.logicalHeight))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button(l10n.tr("config.retina_metalfx_action")) {
                        draft.retinaMode = false
                    }
                    .controlSize(.small)
                }
                .padding(10)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
            Divider()
        }
        Toggle(isOn: $draft.renderSizeEnabled) {
            Text(l10n.tr("config.render_size_title"))
            if !fex { Text(l10n.tr("config.render_size_desc")) }
        }
        .disabled(!canSetRenderSize)
        if canSetRenderSize, let percent = runner.renderScale(for: draft) {
            HStack(spacing: 12) {
                Slider(value: Binding(get: { Double(draft.renderScale) },
                                      set: { draft.renderScale = Int(($0 / 5).rounded()) * 5 }),
                       in: Double(PrefixSettings.renderScaleRange.lowerBound)...Double(PrefixSettings.renderScaleRange.upperBound),
                       step: 5)
                    .accessibilityLabel(l10n.tr("config.render_size_title"))
                Text(renderSizeLabel(percent, screen: screen, runner: runner, retina: draft.retinaMode, mode: draft.fullScreenMode))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 190, alignment: .trailing)
            }
        }
        Divider()
        Toggle(isOn: $draft.automaticDPI) {
            Text(l10n.tr("config.auto_dpi_title"))
            if !fex || draft.automaticDPI {
                Text(draft.retinaMode
                     ? l10n.tr("config.auto_dpi_desc_retina", "\(draft.effectiveDPI(displayScale: displayScale))")
                     : l10n.tr("config.auto_dpi_desc_normal"))
            }
        }
        if !draft.automaticDPI {
            Row(label: l10n.tr("config.screen_dpi_label"), detail: l10n.tr("config.screen_dpi_detail")) {
                Stepper(value: $draft.dpi, in: PrefixSettings.dpiRange, step: 12) {
                    Text("\(draft.dpi)").monospacedDigit()
                }
            }
        }
    }

    @ViewBuilder private var graphicsCards: some View {
        Card(title: l10n.tr("config.graphics_card"), symbol: "display", footnote: runner.showsWineSettings ? graphicsNote : nil) {
            if let status = runner.fexD3D12StatusKey, !runner.usesMesa(for: draft) {
                Row(label: l10n.tr("config.d3d12_label")) {
                    Text(l10n.tr(status)).foregroundStyle(.secondary)
                }
                Divider()
            }
            if runner.showsWineSettings || runner.showsMesaGraphics {
                Row(label: l10n.tr("config.direct3d_label"), detail: fex ? l10n.tr("config.fex_mesa_desc") : GraphicsBackend.scopeNote) {
                    Picker(l10n.tr("config.direct3d_label"), selection: runner.graphicsBinding($draft)) {
                        ForEach(fex ? DarwinFEXGraphics.supportedBackends : GraphicsBackend.allCases, id: \.self) { backend in
                            Text(backend.displayName).tag(backend)
                                .disabled(!runner.offers(backend, runtime: selectedRuntime))
                        }
                    }
                    .labelsHidden().fixedSize()
                }
                Divider()
            }
            if runner.showsDisplay { displayControls }
            if runner.showsRegistry {
                if runner.showsDisplay { Divider() }
                Toggle(isOn: $desktopEnabled) {
                    Text(l10n.tr("config.virtual_desktop_title"))
                    Text(l10n.tr("config.virtual_desktop_desc"))
                }
                if desktopEnabled {
                    HStack {
                        TextField(l10n.tr("config.width_label"), value: $desktopWidth, format: .number.grouping(.never))
                            .textFieldStyle(.roundedBorder).frame(width: 80)
                        Text("×").foregroundStyle(.secondary)
                        TextField(l10n.tr("config.height_label"), value: $desktopHeight, format: .number.grouping(.never))
                            .textFieldStyle(.roundedBorder).frame(width: 80)
                    }
                }
            }
            if runner.showsWineSettings {
                Divider()
                Toggle(isOn: $draft.dlssThroughMetalFX) {
                    Text(l10n.tr("config.dlss_metalfx_title"))
                    Text((selectedRuntime?.effectiveGraphicsBackend(for: draft.graphicsBackend) ?? draft.graphicsBackend) == .dxmt
                         ? l10n.tr("config.dlss_metalfx_dxmt_desc")
                         : l10n.tr("config.dlss_metalfx_general_desc"))
                }
                .disabled(lacks(.dlss))
                Toggle(isOn: $draft.reportNvidiaGPU) {
                    Text(l10n.tr("config.report_nvidia_title"))
                    Text(l10n.tr("config.report_nvidia_desc", PrefixSettings.reportedGPUName))
                }
                .disabled(lacks(.gpuIdentity))
                Toggle(isOn: $draft.trustFineWineNVNGX) {
                    Text(l10n.tr("config.trust_finewine_nvngx_title"))
                    Text(l10n.tr("config.trust_finewine_nvngx_desc"))
                }
                .disabled(lacks(.dlss) || lacks(.trustFineWineNVNGX))
            }
            if runner.showsWineSettings || (runner.showsSplitD3D9 && DarwinFEXGraphics.canSplitD3D9(draft)) {
                if fex { Divider() }
                Row(label: l10n.tr("config.d3d9_label"), detail: fex ? l10n.tr("config.fex_d3d9_desc") : draft.direct3D9Backend.summary) {
                    Picker(l10n.tr("config.d3d9_label"), selection: runner.d3d9Binding($draft)) {
                        if fex {
                            Text(l10n.tr("app.default")).tag(Direct3D9Backend?.none)
                            Text(Direct3D9Backend.wined3d.displayName).tag(Direct3D9Backend?.some(.wined3d))
                            if let saved = draft.fexD3D9Selection, saved != .wined3d {
                                Text(l10n.tr("runner.target_unavailable", l10n.tr("app.default"), saved.displayName))
                                    .tag(Optional(saved)).disabled(true)
                            }
                        } else {
                            ForEach(Direct3D9Backend.allCases, id: \.self) { backend in
                                Text(backend.displayName).tag(Optional(backend))
                                    .disabled(selectedRuntime.map { !$0.offers(backend) } ?? false)
                            }
                        }
                    }
                    .labelsHidden().fixedSize()
                }
            }
            if runner.showsWineSettings {
                Row(label: l10n.tr("config.vulkan_driver_label"),
                    detail: l10n.tr("config.vulkan_driver_detail") + " " + draft.vulkanDriver.summary) {
                    Picker(l10n.tr("config.vulkan_driver_label"), selection: $draft.vulkanDriver) {
                        ForEach(VulkanDriver.allCases, id: \.self) { driver in
                            Text(driver.displayName).tag(driver)
                                .disabled(driver == .kosmickrisp && kosmicKrispProblem != nil)
                        }
                    }
                    .labelsHidden().fixedSize()
                }
                ForEach(vulkanDriverNotes, id: \.self) { settingNote($0) }
                Row(label: l10n.tr("config.d3d12_label"), detail: draft.direct3D12Backend.summary) {
                    Picker(l10n.tr("config.d3d12_label"), selection: $draft.direct3D12Backend) {
                        ForEach(Direct3D12Backend.allCases, id: \.self) { backend in
                            Text(backend.displayName).tag(backend)
                                .disabled(backend == .vkd3dProton && vkd3dProtonProblem != nil)
                        }
                    }
                    .labelsHidden().fixedSize()
                }
                if let problem = vkd3dProtonProblem { settingNote(problem) }
            }
            if runner.showsPipelineArchive {
                if fex && (runner.showsDisplay || runner.showsRegistry) { Divider() }
                Toggle(isOn: $draft.metalPipelineArchive) {
                    Text(l10n.tr("config.pipeline_archive_title"))
                    if runner.showsWineSettings { Text(l10n.tr("config.pipeline_archive_desc")) }
                }
            }
            if runner.showsShaderOverlay {
                if fex { Divider() }
                Toggle(isOn: $draft.tuneShaderCompilation) {
                    Text(l10n.tr("config.tune_compile_title"))
                    Text(fex ? l10n.tr("runner.fex.tune_compile_desc")
                             : l10n.tr("config.tune_compile_desc", "\(HostMachine.performanceCores)"))
                }
            }
            if runner.showsUnrealSettings {
                Toggle(isOn: $draft.skipUnrealShaderSetup) {
                    Text(l10n.tr("config.skip_unreal_setup_title"))
                    Text(l10n.tr("config.skip_unreal_setup_desc"))
                }
            }
            if runner.showsUnrealVideos {
                Toggle(isOn: $draft.unrealEngineVideos) {
                    Text(l10n.tr("config.unreal_engine_videos_title"))
                    Text(l10n.tr("config.unreal_engine_videos_desc"))
                }
            }
            if runner.showsFullScreenModes {
                if fex { Divider() }
                Row(label: l10n.tr("config.fullscreen_label"), detail: l10n.tr("config.fullscreen_detail")) {
                    Picker(l10n.tr("config.fullscreen_label"), selection: $draft.fullScreenMode) {
                        ForEach(FullScreenMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                }
                .disabled(runner.showsWineSettings && lacks(.fullScreenModes))
            }
            if runner.showsNativeDisplayMode {
                Toggle(isOn: $draft.nativeDisplayMode) {
                    Text(l10n.tr("config.native_display_mode_title"))
                    Text(l10n.tr("config.native_display_mode_desc"))
                }
                .disabled(fex ? draft.retinaMode : lacks(.nativeDisplayMode))
            }
            if runner.showsRoundedWindows {
                if fex { Divider() }
                Toggle(isOn: $draft.roundedWindows) {
                    Text(l10n.tr("config.rounded_windows_title"))
                    Text(l10n.tr("config.rounded_windows_desc"))
                }
                .disabled(runner.showsWineSettings && lacks(.roundedWindows))
            }
            if runner.showsRestoreGamma {
                Toggle(isOn: $draft.restoreGamma) {
                    Text(l10n.tr("config.restore_gamma_title"))
                    Text(l10n.tr(fex ? "config.fex_gamma_desc" : "config.restore_gamma_desc"))
                }
                .disabled(!fex && lacks(.restoreGamma))
            }
            if runner.showsGameMode {
                Toggle(isOn: $draft.gameMode) {
                    Text(l10n.tr("config.game_mode_title"))
                    if runner.showsWineSettings { Text(l10n.tr("config.game_mode_desc")) }
                }
                .disabled(runner.showsWineSettings && lacks(.gameMode))
            }
            if runner.showsWineAhead {
                Toggle(isOn: $draft.startWineAhead) {
                    Text(l10n.tr("config.start_wine_ahead_title"))
                    Text(l10n.tr(fex ? "config.fex_warm_desc" : "config.start_wine_ahead_desc"))
                }
            }
            if runner.showsWineSettings {
                Toggle(isOn: $draft.steamForHoYoverse) {
                    Text(l10n.tr("config.hoyoverse_steam_title"))
                    Text(l10n.tr("config.hoyoverse_steam_desc"))
                }
                .disabled(lacks(.steamStandIn))
                Toggle(isOn: $draft.starRailWorkarounds) {
                    Text(l10n.tr("config.star_rail_title"))
                    Text(l10n.tr("config.star_rail_desc"))
                }
                .disabled(lacks(.starRailWorkarounds))
            }
            if runner.showsWineSettings || !runner.fexGameFixKinds.isEmpty {
                if fex && (runner.showsDisplay || runner.showsRegistry || runner.showsPipelineArchive) { Divider() }
                Toggle(isOn: $draft.gameFixes) {
                    Text(l10n.tr("config.game_fixes_title"))
                    if runner.showsWineSettings { Text(l10n.tr("config.game_fixes_desc")) }
                }
                .disabled(runner.showsWineSettings && lacks(.compatSwitches))
                if fex {
                    fexGameFixControls.disabled(!draft.gameFixes)
                }
            }
            if runner.showsWineSettings {
                Row(label: l10n.tr("gamefix.choose_label"), detail: l10n.tr("gamefix.choose_detail")) {
                    GameFixesButton(prefix: prefix)
                }
                // The panel changes what is stored, not the draft.
                .disabled(lacks(.compatSwitches) || !prefix.metadata.settings.gameFixes)
                Toggle(isOn: $draft.hideWineExports) {
                    Text(l10n.tr("config.hide_wine_title"))
                    Text(l10n.tr("config.hide_wine_desc"))
                }
                .disabled(lacks(.compatSwitches))
                Toggle(isOn: $draft.aceKernelCallbacks) {
                    Text(l10n.tr("config.ace_callbacks_title"))
                    Text(l10n.tr("config.ace_callbacks_desc"))
                }
                .disabled(lacks(.aceCallbacks))
            }
            if runner.showsMetalHUD {
                Divider()
                Toggle(isOn: $draft.metalHUD) {
                    Text(l10n.tr("config.metal_hud_title"))
                    Text(fex ? l10n.tr("runner.fex.metal_hud_desc") : l10n.tr("config.metal_hud_desc"))
                }
                .disabled(runner.showsWineSettings && lacks(.metalHUD))
            }
        }

        if runner.showsShaderOverlay {
            ShaderOverlayCard(showsScope: true, fex: fex)
        }
        if runner.showsPipelineArchive || runner.showsMesaGraphics {
            ShaderCacheCard(prefix: prefix, settings: $draft, runtime: selectedRuntime, runner: runner)
                .id(prefix.id)
        }
    }

    /// Unlike the local Wine panel, the runner's fixes are projected at launch, not
    /// discovered by scanning a local game directory. Keep edits in the settings draft.
    private var fexGameFixControls: some View {
        DisclosureGroup(l10n.tr("gamefix.choose_label")) {
            ForEach(runner.fexGameFixKinds, id: \.self) { kind in
                let label = FEXLaunchControls.title(kind)
                Row(label: label) {
                    Picker(label, selection: FEXLaunchControls.choice(kind, in: $draft.gameFixChanges)) {
                        Text(l10n.tr("app.default")).tag(FEXLaunchControls.Choice.automatic)
                        if FEXLaunchControls.switches.contains(kind) {
                            Text(l10n.tr("profile.on")).tag(FEXLaunchControls.Choice.enabled)
                        }
                        Text(l10n.tr("profile.off")).tag(FEXLaunchControls.Choice.disabled)
                        if kind == .processorLimit {
                            ForEach(GameFixKind.processorLimits, id: \.self) { count in
                                Text("\(count)").tag(FEXLaunchControls.Choice.processors(count))
                            }
                        }
                    }
                    .labelsHidden().fixedSize()
                }
            }
        }
    }

    private var macIconStyleToggle: some View {
        Toggle(isOn: $draft.macStyleIcons) {
            Text(l10n.tr("config.mac_icons_title"))
            Text(l10n.tr(fex ? "runner.fex.mac_icons_desc" : "config.mac_icons_desc"))
        }
    }

    private var macSystemFontToggle: some View {
        Toggle(isOn: $draft.macSystemFont) {
            Text(l10n.tr("config.mac_font_title"))
            Text(l10n.tr("config.mac_font_desc"))
        }
    }

    private var macProgressToggle: some View {
        Toggle(isOn: $draft.macProgressPanels) {
            Text(l10n.tr("config.mac_progress_title"))
            Text(l10n.tr("config.mac_progress_desc"))
        }
    }

    @ViewBuilder private var macMenuToggles: some View {
        Toggle(isOn: $draft.macMenus) {
            Text(l10n.tr("config.mac_menus_title"))
            Text(l10n.tr("config.mac_menus_desc"))
        }
        Toggle(isOn: $draft.macMenuBar) {
            Text(l10n.tr("config.mac_menu_bar_title"))
            Text(l10n.tr("config.mac_menu_bar_desc"))
        }
        .disabled(!draft.macMenus)
    }

    private func settings(category: ConfigCategory, problems: [String]) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            applyBar(problems: problems)

            if category == .general { generalCards }
            if category == .graphics { graphicsCards }

            if category == .performance {
            if runner.showsWineSettings { PerformanceReportingCard(prefix: prefix, settings: edited) }
            else if fex { FEXPerformanceReportingCard(prefix: prefix) }

            Card(title: l10n.tr("config.perf_card"), symbol: "speedometer", footnote: fex ? nil : syncNote) {
                if runner.showsSyncMode {
                    Row(label: l10n.tr("config.sync_label"), detail: l10n.tr("config.sync_detail")) {
                        Picker(l10n.tr("config.sync_label"), selection: $draft.syncMode) {
                            ForEach(SyncMode.allCases, id: \.self) { Text(runner.syncModeName($0)).tag($0) }
                        }
                        .labelsHidden().fixedSize()
                    }
                    .disabled(runner.showsWineSettings && lacks(.msync))
                    Divider()
                }
                if runner.showsWineSettings {
                    Toggle(isOn: $draft.hideHypervisor) {
                        Text(l10n.tr("config.hide_hypervisor_title"))
                        Text(l10n.tr("config.hide_hypervisor_desc"))
                    }
                    .disabled(lacks(.emulator))
                    Divider()
                }
                if runner.showsZeroPages {
                    Toggle(isOn: $draft.zeroPages) {
                        Text(l10n.tr("config.zero_pages_title"))
                        Text(l10n.tr("config.zero_pages_desc"))
                    }
                    .disabled(!fex && lacks(.zeroPages))
                    Divider()
                }
                Group {
                    Toggle(isOn: $draft.compactBlockRecords) {
                        Text(l10n.tr("config.compact_records_title"))
                        Text(l10n.tr("config.compact_records_desc"))
                    }
                    Divider()
                    Toggle(isOn: $draft.fastX87) {
                        Text(l10n.tr("config.fast_x87_title"))
                        Text(fex ? l10n.tr("runner.fex.fast_x87_desc") : l10n.tr("config.fast_x87_desc"))
                    }
                    Divider()
                    Toggle(isOn: $draft.checkRewrittenCode) {
                        Text(l10n.tr("config.check_code_title"))
                        Text(l10n.tr("config.check_code_desc"))
                    }
                    Divider()
                    Toggle(isOn: $draft.translateSingleBlocks) {
                        Text(l10n.tr("config.single_blocks_title"))
                        Text(l10n.tr("config.single_blocks_desc"))
                    }
                }
                .disabled(!fex && lacks(.emulator))
                if runner.showsAudioPeriod {
                    Divider()
                    Toggle(isOn: $draft.matchAudioDevicePeriod) {
                        Text(l10n.tr("config.audio_period_title"))
                        if runner.showsWineSettings { Text(l10n.tr("config.audio_period_desc")) }
                    }
                    .disabled(runner.showsWineSettings && lacks(.audioDevicePeriod))
                }
            }
            }

            if category == .appearance {
                appearanceCard
            }

            if category == .folders && runner.showsFolders {
                Card(title: l10n.tr("config.folders_card"), symbol: "folder",
                     footnote: runner.showsWineSettings ? l10n.tr("config.folders_footnote") : nil) {
                    let downloads = ProtectedMacFolder.downloads.displayName
                    Toggle(isOn: runner.downloadsBinding($draft)) {
                        Text(l10n.tr("config.folder_keep_title", downloads))
                        Text(l10n.tr("config.folder_keep_desc", downloads))
                    }
                }
            }

            if category == .input && runner.showsInput {
                Card(title: l10n.tr("config.keyboard_card"), symbol: "keyboard") {
                    Toggle(l10n.tr("config.left_opt_alt"), isOn: $draft.leftOptionIsAlt)
                    Toggle(l10n.tr("config.right_opt_alt"), isOn: $draft.rightOptionIsAlt)
                    Divider()
                    Toggle(isOn: $draft.rawMouse) {
                        Text(l10n.tr("config.raw_mouse_title"))
                        Text(l10n.tr("config.raw_mouse_desc"))
                    }
                    .disabled(runner.showsWineSettings && lacks(.rawMouse))
                }
            }
            if category == .input && runner.showsDualSense {
                dualSenseCard
            }

            if category == .advanced { advancedCards }

            if category == .diagnostics {
            PrefixDiagnosticsCard(prefix: prefix)
            if runner.showsWineSettings || (runner.usesFEX && FEXProgramDraft.supports(prefix.metadata)) {
                HangSnapshotCard(prefix: prefix)
            }

            Card(title: l10n.tr("config.debug_card"), symbol: "ladybug",
                 footnote: l10n.tr(fex ? "config.fex_debug_detail" : "config.debug_footnote")) {
                TextField("-all", text: $draft.debugChannels)
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospaced())
                Divider()
                Toggle(isOn: $draft.debugLogging) {
                    Text(l10n.tr("config.debug_logging_title"))
                    if runner.showsWineSettings { Text(l10n.tr("config.debug_logging_desc")) }
                }
                if runner.showsStreamlineLog {
                    Divider()
                    Toggle(isOn: $draft.streamlineLog) {
                        Text(l10n.tr("config.streamline_log_title"))
                        Text(l10n.tr("config.streamline_log_desc", PrefixSettings.streamlineLogName))
                    }
                }
            }
            }
        }
    }

    private var appearanceCard: some View {
        Card(title: l10n.tr("config.appearance_card"), symbol: "paintbrush",
             footnote: runner.showsWineSettings ? l10n.tr("config.appearance_footnote") : nil) {
            if runner.showsMacIcons { macIconStyleToggle.disabled(!fex && lacks(.macIcons)) }
            if runner.showsMacAppearance || runner.showsNativeShell || runner.showsLiveControls {
                if runner.showsMacIcons { Divider() }
                DisclosureGroup(l10n.tr("config.native_troubleshooting_title")) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(l10n.tr("config.native_troubleshooting_desc"))
                            .font(.callout).foregroundStyle(.secondary)
                        if runner.showsMacAppearance {
                            Toggle(isOn: $draft.macAppearance) {
                                Text(l10n.tr("config.mac_appearance_title"))
                                if !fex || runner.drawsMacControls { Text(l10n.tr("config.mac_appearance_desc")) }
                            }
                        }
                        if runner.showsWineSettings {
                            macSystemFontToggle.disabled(lacks(.macSystemFont))
                            Toggle(isOn: $draft.macFileDialogs) {
                                Text(l10n.tr("config.mac_file_dialogs_title"))
                                Text(l10n.tr("config.mac_file_dialogs_desc"))
                            }
                            .disabled(lacks(.macFileDialogs))
                            Toggle(isOn: $draft.macMessageBoxes) {
                                Text(l10n.tr("config.mac_message_boxes_title"))
                                Text(l10n.tr("config.mac_message_boxes_desc"))
                            }
                            .disabled(lacks(.macMessageBoxes))
                            macProgressToggle.disabled(lacks(.macProgress))
                            macMenuToggles.disabled(lacks(.macMenus))
                            Toggle(isOn: $draft.macColorFontPanels) {
                                Text(l10n.tr("config.mac_pickers_title"))
                                Text(l10n.tr("config.mac_pickers_desc"))
                            }
                            .disabled(lacks(.macPickers))
                        }
                        if runner.showsNativeShell {
                            Toggle(isOn: $draft.macDockAndNotifications) {
                                Text(l10n.tr("config.mac_shell_title"))
                                Text(l10n.tr("config.mac_shell_desc"))
                            }
                            .disabled(!fex && lacks(.macShell))
                        }
                        if runner.showsLiveControls {
                            Toggle(isOn: $draft.liveMacControls) {
                                Text(l10n.tr("config.live_controls_title"))
                                Text(l10n.tr("config.live_controls_desc"))
                            }
                            .disabled((!fex && lacks(.liveControls)) || !draft.macAppearance)
                        }
                    }.padding(.top, 6)
                }
            }
        }
    }

    @ViewBuilder private var advancedCards: some View {
        if (runner.showsWineSettings && !model.isOnRunner(prefix)) ||
            (runner.showsFEXWinetricks && FEXProgramDraft.supports(prefix.metadata)) {
            HStack(spacing: 12) {
                Image(systemName: "shippingbox").foregroundStyle(Look.accent)
                Text(l10n.tr(fex ? "winetricks.fex_detail" : "winetricks.detail"))
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Winetricks…") { showingWinetricks = true }.fwButton().fixedSize()
            }
            .glassCard()
            .sheet(isPresented: $showingWinetricks) {
                WinetricksSheet(prefix: prefix)
            }
        }

        if runner.showsRegistry {
            Card(title: l10n.tr("config.dll_overrides_card"), symbol: "puzzlepiece.extension",
                 footnote: l10n.tr("config.dll_overrides_footnote")) {
                ForEach($draft.dllOverrides) { $override in
                    HStack {
                        TextField("d3d11", text: $override.name)
                            .textFieldStyle(.roundedBorder)
                            .font(.body.monospaced())
                            .frame(width: 200)
                        Picker(l10n.tr("config.order_label"), selection: $override.order) {
                            ForEach(DLLLoadOrder.allCases, id: \.self) { Text($0.displayName).tag($0) }
                        }
                        .labelsHidden()
                        Button {
                            draft.dllOverrides.removeAll { $0.id == override.id }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .help(l10n.tr("config.remove_override"))
                    }
                }
                Button {
                    draft.dllOverrides.append(DLLOverride(name: "", order: .nativeThenBuiltin))
                } label: {
                    Label(l10n.tr("config.add_override"), systemImage: "plus")
                }
                .fwButton().controlSize(.small)
            }
        }

        let editor = runner.prefixEnvironment
        if !editor.environmentSuggestions.isEmpty {
            Card(title: l10n.tr("config.env_card"), symbol: "terminal",
                 footnote: runner.showsWineSettings ? l10n.tr("config.env_footnote") : nil) {
                EnvironmentEditor(variables: $draft.environment, runner: editor)
            }
        }

        HStack(spacing: 12) {
            Image(systemName: "play.rectangle").foregroundStyle(Look.accent)
            Text(l10n.tr(prefix.isFEXMetadataPrefix ? "command.fex_detail" : "command.detail"))
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(l10n.tr("command.title") + "…") { showingRunCommand = true }
                .fwButton().fixedSize()
        }
        .glassCard()
        .sheet(isPresented: $showingRunCommand) {
            RunCommandSheet(prefixID: prefix.id)
        }
    }

    /// The DualSense settings (runtime patches 0084-0088), for the whole prefix.
    private var dualSenseCard: some View {
        Card(title: l10n.tr("config.dualsense_card"), symbol: "gamecontroller",
             footnote: l10n.tr("config.dualsense_footnote")) {
            Toggle(isOn: $draft.dualSenseBluetoothAsWired) {
                Text(l10n.tr("config.ds_bluetooth_title"))
                Text(l10n.tr("config.ds_bluetooth_desc"))
            }
            .disabled((!fex && lacks(.dualSense)))
            Divider()
            Row(label: l10n.tr("config.ds_xinput_label"), detail: l10n.tr("config.ds_xinput_detail")) {
                Picker(l10n.tr("config.ds_xinput_label"), selection: $draft.displayedXInput) {
                    ForEach(DualSenseXInputMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                            .disabled(mode == .pad && draft.dualSenseAsDualShock4)
                    }
                }
                .labelsHidden().fixedSize()
            }
            .disabled((!fex && lacks(.dualSense)))
            if draft.displayedXInput == .pad {
                Label(l10n.tr("config.ds_xinput_pad_note"), systemImage: "info.circle")
                    .font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            triggerRow(label: l10n.tr("config.ds_trigger_r2_label"),
                       effect: $draft.dualSenseTriggerR2, strength: $draft.dualSenseTriggerR2Strength)
            Divider()
            triggerRow(label: l10n.tr("config.ds_trigger_l2_label"),
                       effect: $draft.dualSenseTriggerL2, strength: $draft.dualSenseTriggerL2Strength)
            Toggle(isOn: $draft.dualSenseTriggerReplace) {
                Text(l10n.tr("config.ds_trigger_replace_title"))
                Text(l10n.tr("config.ds_trigger_replace_desc"))
            }
            .disabled((!fex && lacks(.dualSense)))
            Divider()
            Toggle(isOn: $draft.dualSenseEdgeAsDualSense) {
                Text(l10n.tr("config.ds_edge_title"))
                Text(l10n.tr("config.ds_edge_desc"))
            }
            .disabled((!fex && lacks(.dualSense)) || draft.dualSenseAsDualShock4)
            Toggle(isOn: $draft.dualSenseAsDualShock4) {
                Text(l10n.tr("config.ds_ds4_title"))
                Text(l10n.tr("config.ds_ds4_desc"))
            }
            .disabled((!fex && lacks(.dualSense)))
            Divider()
            Toggle(isOn: $draft.dualSenseImprovedRumble) {
                Text(l10n.tr("config.ds_rumble_improved_title"))
                Text(l10n.tr("config.ds_rumble_improved_desc"))
            }
            .disabled((!fex && lacks(.dualSense)))
        }
    }

    /// The effect menu is as wide as its longest choice, so with the strength menu beside it
    /// there is no room left for the label: the two menus go on a line of their own under it.
    private func triggerRow(label: String, effect: Binding<DualSenseTriggerEffect>, strength: Binding<Int>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                Text(l10n.tr("config.ds_trigger_detail"))
                    .font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12) {
                Spacer(minLength: 0)
                Picker(label, selection: effect) {
                    ForEach(DualSenseTriggerEffect.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                .labelsHidden().fixedSize()
                Picker(l10n.tr("config.ds_trigger_strength"), selection: strength) {
                    Text(l10n.tr("config.ds_trigger_strength_default")).tag(0)
                    ForEach(1...8, id: \.self) { Text("\($0)").tag($0) }
                }
                .fixedSize()
                .disabled(effect.wrappedValue == .off)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled((!fex && lacks(.dualSense)))
    }

    private var syncNote: String? {
        draft.syncMode == .msync
            ? l10n.tr("config.msync_note")
            : nil
    }

    /// A line under a setting that says why a choice is greyed out, or what it changes elsewhere.
    private func settingNote(_ text: String) -> some View {
        Label(text, systemImage: "info.circle")
            .font(.footnote).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Why KosmicKrisp cannot be used with the chosen runtime on this Mac; nil when it can.
    /// The choice is greyed out then, and a prefix that has it chosen already uses MoltenVK.
    private var kosmicKrispProblem: String? {
        guard let runtime = selectedRuntime else { return nil }
        switch runtime.unavailability(of: .kosmickrisp) {
        case .macOSTooOld: return l10n.tr("config.kosmickrisp_needs_macos", "\(VulkanDriver.kosmicKrispMinimumMacOS)")
        case .runtimeLacksIt: return l10n.tr("config.kosmickrisp_runtime_lacks", runtime.name)
        case nil: return nil
        }
    }

    /// What to know about the Vulkan driver as it is chosen now: why KosmicKrisp is not on
    /// offer, why a prefix that chose it stays on MoltenVK, and what does not work with it yet.
    private var vulkanDriverNotes: [String] {
        if let problem = kosmicKrispProblem { return [problem] }
        guard draft.vulkanDriver == .kosmickrisp else { return [] }
        if let game = GameFixes.moltenVKOnlyGame(in: prefix) {
            return [l10n.tr("config.kosmickrisp_pinned_game", game)]
        }
        // DLSS works there when the runtime's KosmicKrisp carries out FineWine's MetalFX request.
        if selectedRuntime?.kosmicKrispTakesMetalFXRequests == true {
            return [l10n.tr("config.kosmickrisp_limits_with_dlss")]
        }
        return [l10n.tr("config.kosmickrisp_limits")]
    }

    /// Why vkd3d-proton cannot be used as things are chosen now; nil when it can. The choice is
    /// greyed out then, and a prefix that has it chosen already uses Wine's vkd3d.
    private var vkd3dProtonProblem: String? {
        guard let runtime = selectedRuntime else { return nil }
        if !runtime.offers(.vkd3dProton) { return l10n.tr("config.vkd3d_proton_runtime_lacks", runtime.name) }
        if draft.vulkanDriver != .kosmickrisp || kosmicKrispProblem != nil
            || GameFixes.moltenVKOnlyGame(in: prefix) != nil {
            return l10n.tr("config.vkd3d_proton_needs_kosmickrisp")
        }
        return nil
    }

    private var graphicsNote: String? {
        guard let runtime = selectedRuntime else { return nil }
        var notes: [String] = []
        let active = runtime.effectiveGraphicsBackend(for: draft.graphicsBackend)
        if draft.graphicsBackend != active {
            notes.append(l10n.tr("config.graphics_note", runtime.name, draft.graphicsBackend.displayName, active.displayName))
        }
        // A Direct3D 9 choice kept from another runtime, which this one lacks.
        if !runtime.offers(draft.direct3D9Backend) {
            notes.append(l10n.tr("config.d3d9_note", runtime.name, draft.direct3D9Backend.displayName))
        }
        return notes.isEmpty ? nil : notes.joined(separator: "\n")
    }

    private func applyBar(problems: [String]) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                if !problems.isEmpty {
                    ForEach(problems, id: \.self) { problem in
                        Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                } else if hasChanges {
                    Label(model.isRunning(prefix)
                          ? l10n.tr("config.changes_running")
                          : l10n.tr("config.changes_pending"),
                          systemImage: "pencil.circle")
                } else {
                    Label(l10n.tr("config.settings_applied"), systemImage: "checkmark.circle").foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            Spacer()
            Button(l10n.tr("app.revert")) { revert() }
            .fwButton()
            .disabled(edited == prefix.metadata.settings && runtimeID == startingRuntimeID && profileID == prefix.metadata.profileID)
            Button(l10n.tr("app.apply")) {
                Task {
                    await model.apply(edited, runtimeID: runtimeID, profileID: profileID, to: prefix,
                                      explicitFEXFolders: runner.usesFEX && runner.showsFolders)
                }
            }
            .fwProminentButton()
            .disabled(!hasChanges || !canApplyRuntime || !problems.isEmpty)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(padding: 14, tint: problems.isEmpty && hasChanges ? Look.wine : nil)
    }
}


/// Explains the pixel cost of high-resolution mode for the current main display when scaled.
@MainActor
private func retinaDescription() -> String {
    let l10n = LanguageManager.shared
    if let screen = NSScreen.main,
       let cmp = PrefixSettings.retinaPixelComparison(pointWidth: screen.frame.width,
                                                      pointHeight: screen.frame.height,
                                                      displayScale: screen.backingScaleFactor) {
        return l10n.tr("config.retina_desc_scaled",
                       cmp.fullWidth, cmp.fullHeight, cmp.pixelMultiplier,
                       cmp.logicalWidth, cmp.logicalHeight)
    }
    return l10n.tr("config.retina_desc")
}

@MainActor
private func retinaMetalFXIdleComparison(retinaMode: Bool,
                                         metalFXUpscaling: Bool,
                                         supportsUpscaling: Bool) -> PrefixSettings.RetinaPixelComparison? {
    guard let screen = NSScreen.main else { return nil }
    return PrefixSettings.retinaMetalFXIdleComparison(retinaMode: retinaMode,
                                                      metalFXUpscaling: metalFXUpscaling,
                                                      supportsUpscaling: supportsUpscaling,
                                                      pointWidth: screen.frame.width,
                                                      pointHeight: screen.frame.height,
                                                      displayScale: screen.backingScaleFactor)
}


extension RunnerSettings {
    /// Match the camera inset and 640 × 480 floor in the FEX window server
    /// (patches/fex-darwin/host/0002). Standard Wine keeps its usual preview.
    func renderDimensions(_ percent: Int, points: CGSize, backingScale: Double,
                          retina: Bool, cameraHeight: Double = 0, mode: FullScreenMode = .space) -> CGSize {
        var size = points
        let scale = displayFeatures != nil && !retina ? 1 : backingScale
        var pixelsPerPoint = scale * Double(percent) / 100
        if displayFeatures != nil {
            let inset = ceil(cameraHeight + 1)
            // Old presenters always reserved the housing, regardless of the saved Wine mode.
            if (!showsFullScreenModes || mode == .space), cameraHeight > 0, inset < size.height / 2 {
                size.height -= inset
            }
            pixelsPerPoint = min(scale, max(pixelsPerPoint, 640 / size.width, 480 / size.height))
        }
        return CGSize(width: (size.width * pixelsPerPoint).rounded(), height: (size.height * pixelsPerPoint).rounded())
    }
}

@MainActor
private func renderSizeLabel(_ percent: Int, screen: NSScreen?, runner: RunnerSettings, retina: Bool, mode: FullScreenMode) -> String {
    guard let screen else { return "\(percent)%" }
    let size = runner.renderDimensions(percent, points: screen.frame.size, backingScale: screen.backingScaleFactor,
                                       retina: retina, cameraHeight: screen.safeAreaInsets.top, mode: mode)
    return LanguageManager.shared.tr("config.render_size_value", percent, Int(size.width), Int(size.height))
}


struct ShaderCacheCard: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    let prefix: Prefix
    @Binding var settings: PrefixSettings
    let runtime: WineRuntime?
    let runner: RunnerSettings
    @State private var errorKey: String?
    @AppStorage(ShaderPreparation.cacheLimitsKey) private var storedLimits = Data()
    @State private var refresh = 0
    @State private var entries: [ShaderCaches.Entry]?
    @State private var busy = false
    @State private var confirmShared = false

    private func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
    private var own: [ShaderCaches.Entry] { (entries ?? []).filter { !$0.shared } }
    private var shared: [ShaderCaches.Entry] { (entries ?? []).filter(\.shared) }

    private func clear(includingShared: Bool) {
        busy = true
        Task {
            do { try await model.clearShaderCaches(for: prefix, includingShared: includingShared) }
            catch { errorKey = (error as? DarwinFEXShaderCaches.Failure) == .busy ? "shadercache.running" : "error.destination_unavailable" }
            busy = false
            refresh += 1
        }
    }

    var body: some View {
        let defaults = ShaderPreparation.cacheLimits(from: storedLimits)
        let limits = settings.shaderCacheLimits(defaults: defaults)
        let fex = runner.usesFEX
        // Budgets are editable for every installed backend. Only active backends
        // validate and consume them, including WineD3D selected for D3D9 alone.
        let mesa = fex ? runner.showsMesaGraphics : settings.vulkanDriver == .kosmickrisp
        let dxmt = fex ? runner.showsPipelineArchive
            : (runtime?.effectiveGraphicsBackend(for: settings.graphicsBackend) ?? settings.graphicsBackend) == .dxmt
        let dxmtLimits = dxmt && (fex || runtime?.supportsDXMTArchiveLimits == true)
        let mesaLimits = mesa && (fex || runtime?.supportsShaderCacheLimits == true)
        let legacy = (dxmt && !dxmtLimits) || (mesa && !mesaLimits)
        let invalid = fex ? (runner.usesPipelineArchive(for: settings) && limits.archive.gib == nil)
                         || (runner.usesMesaCache(for: settings) && limits.mesa.gib == nil) : !limits.isValid
        Card(title: l10n.tr("shadercache.card"), symbol: "cpu", footnote: l10n.tr("shadercache.footnote")) {
            if dxmt || mesa || invalid {
                if dxmt || (!fex && (mesa || limits.archive.gib == nil)) {
                    ShaderCacheLimitRow(label: l10n.tr("shadercache.archive_limit"), limit: $settings.pipelineArchiveLimit,
                                        supportsLimits: dxmtLimits || mesaLimits, useDefault: $settings.useGlobalPipelineArchiveLimit,
                                        defaultLimit: defaults.archive)
                        .disabled(!settings.metalPipelineArchive && limits.archive.gib != nil)
                }
                if mesa || (!fex && limits.mesa.gib == nil) {
                    ShaderCacheLimitRow(label: l10n.tr("shadercache.mesa_limit"), limit: $settings.mesaShaderLimit,
                                        supportsLimits: mesaLimits, useDefault: $settings.useGlobalMesaShaderLimit,
                                        defaultLimit: defaults.mesa)
                }
                if invalid {
                    Text(l10n.tr("validation.shader_cache_limit", String(ShaderCacheLimit.maximumGiB)))
                        .font(.footnote).foregroundStyle(.orange)
                }
                if fex && mesa && dxmt {
                    Text(l10n.tr("shadercache.fex_backends"))
                        .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Text(l10n.tr("shadercache.inherit"))
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text(l10n.tr(legacy ? "shadercache.legacy" : "shadercache.limits"))
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Divider()
            }
            if let errorKey {
                Label(l10n.tr(errorKey), systemImage: "info.circle").font(.footnote).foregroundStyle(.secondary)
            }
            if let entries {
                if entries.isEmpty {
                    Text(l10n.tr("shadercache.none")).foregroundStyle(.secondary)
                }
                ForEach(own) { row($0) }
                if !shared.isEmpty {
                    Divider()
                    Text(l10n.tr("shadercache.shared_header")).font(.footnote).foregroundStyle(.secondary)
                    ForEach(shared) { row($0) }
                }
                Divider()
                HStack {
                    Text(l10n.tr("shadercache.total", size(own.reduce(0) { $0 + $1.bytes })))
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    Spacer()
                    Button { refresh += 1 } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .fwButton().disabled(busy).help(l10n.tr("runtime_dl.refresh"))
                    .accessibilityLabel(l10n.tr("runtime_dl.refresh"))
                    Button(l10n.tr("shadercache.clear")) { clear(includingShared: false) }
                        .fwButton().disabled(own.isEmpty || busy || model.isRunning(prefix))
                    if !fex {
                        Button(l10n.tr("shadercache.clear_all")) { confirmShared = true }
                            .fwButton().disabled(shared.isEmpty || busy || model.hasRunningPrograms)
                    }
                }
                if model.isRunning(prefix) || (!shared.isEmpty && model.hasRunningPrograms) {
                    Label(l10n.tr(model.isRunning(prefix) ? "shadercache.running" : "shadercache.shared_running"), systemImage: "info.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: [refresh, model.isRunning(prefix) ? 1 : 0, busy ? 1 : 0]) {
            guard !busy else { return }
            repeat {
                do {
                    let updated = try await model.shaderCacheEntries(for: prefix)
                    guard !Task.isCancelled else { return }
                    entries = updated
                    errorKey = nil
                } catch {
                    guard !Task.isCancelled else { return }
                    entries = []
                    errorKey = (error as? DarwinFEXShaderCaches.Failure) == .busy ? "shadercache.running" : "error.destination_unavailable"
                }
                guard model.isRunning(prefix) else { return }
                try? await Task.sleep(for: .seconds(15))
            } while !Task.isCancelled
        }
        .confirmationDialog(l10n.tr("shadercache.clear_all_title"), isPresented: $confirmShared) {
            Button(l10n.tr("shadercache.clear_all"), role: .destructive) {
                clear(includingShared: true)
            }
        } message: {
            Text(l10n.tr("shadercache.clear_all_message"))
        }
    }

    private func row(_ entry: ShaderCaches.Entry) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(l10n.tr("shadercache.kind.\(entry.kind.rawValue)"))
                Text(entry.url.lastPathComponent).font(.footnote).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Text(size(entry.bytes)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([entry.url])
            } label: { Image(systemName: "magnifyingglass") }
            .buttonStyle(.borderless)
            .help(l10n.tr("shadercache.show"))
        }
    }
}

/// Diagnostics: a hang snapshot of the prefix's frozen program (`HangSnapshot`). It acts at once
/// (nothing to apply): the button works while something runs in the prefix and its runtime has
/// the tool; its help says why when it does not.
struct HangSnapshotCard: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    let prefix: Prefix

    var body: some View {
        let desc = l10n.tr(prefix.isFEXMetadataPrefix ? "config.fex_hang_desc" : "config.hang_desc")
        let blocker = model.hangSnapshotBlocker(for: prefix)
        let busy = model.busy[prefix.id] != nil
        let folder = model.service.hangSnapshotFolder(for: prefix)
        Card(title: l10n.tr("config.hang_card"), symbol: "waveform.path.ecg",
             footnote: l10n.tr(prefix.isFEXMetadataPrefix ? "config.fex_hang_footnote" : "config.hang_footnote")) {
            Text(desc)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button {
                    Task { await model.captureHangSnapshot(for: prefix) }
                } label: {
                    Label(l10n.tr("config.hang_capture"), systemImage: "camera.metering.matrix")
                }
                .fwProminentButton()
                .disabled(blocker != nil || busy)
                .help(blocker ?? desc)
                Button(l10n.tr("config.hang_show")) { NSWorkspace.shared.open(folder) }
                    .fwButton()
                    .disabled(!FileManager.default.fileExists(atPath: folder.path))
                Spacer()
                if busy { ProgressView().controlSize(.small) }
            }
            if let blocker {
                Label(blocker, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Diagnostics: proactive `PrefixHealth` checks, recent log error/warning signatures, and
/// one-click Copy Issue Summary / Collect Logs actions.
struct PrefixDiagnosticsCard: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    let prefix: Prefix

    @State private var healthFindings: [PrefixHealth.Finding]?
    @State private var swapchains: [LogDiagnostics.Swapchain] = []
    @State private var logFindings: [LogDiagnostics.Finding] = []
    @State private var showAllFindings = false
    @State private var copied = false

    private func reload() async {
        healthFindings = nil
        let (health, logs) = await model.prefixDiagnostics(for: prefix)
        guard !Task.isCancelled else { return }
        healthFindings = health
        logFindings = logs.findings
        swapchains = logs.swapchains
    }

    var body: some View {
        let busy = model.busy[prefix.id] != nil
        Card(title: l10n.tr("config.health_card"), symbol: "stethoscope",
             footnote: l10n.tr("config.health_footnote")) {
            if let healthFindings {
                if healthFindings.contains(where: { $0.kind == .runnerNotChecked }) {
                    Label(l10n.tr("runner.pill") + " · " + l10n.tr("tools.c_drive_label") + " — " + l10n.tr("update.never_checked"),
                          systemImage: "info.circle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else if healthFindings.isEmpty {
                    Label(l10n.tr("config.health_ok"), systemImage: "checkmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(.green)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(healthFindings.enumerated()), id: \.offset) { _, finding in
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: finding.severity == .problem
                                      ? "exclamationmark.octagon.fill"
                                      : finding.kind == .fexLocalInitialized ? "checkmark.circle.fill"
                                      : finding.kind == .fexBusy ? "clock" : "exclamationmark.triangle.fill")
                                    .foregroundStyle(finding.severity == .problem ? Color.red :
                                                     finding.kind == .fexLocalInitialized ? Color.green : Color.orange)
                                Text(finding.detail)
                                    .font(.callout)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }

                if !swapchains.isEmpty {
                    Divider()
                    Label(l10n.tr("config.health_swapchains"), systemImage: "display")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                    ForEach(swapchains, id: \.self) { chain in
                        Text(verbatim: "\(chain.executable) · \(chain.api.rawValue)")
                            .font(.callout).textSelection(.enabled)
                    }
                }

                if !logFindings.isEmpty {
                    Divider()
                    HStack {
                        Text(l10n.tr("config.health_recent_errors", logFindings.count))
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if logFindings.count > 5 {
                            Button(showAllFindings
                                   ? l10n.tr("config.health_show_less")
                                   : l10n.tr("config.health_show_all", logFindings.count)) {
                                showAllFindings.toggle()
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                        }
                    }
                    let visible = showAllFindings ? Array(logFindings.prefix(15)) : Array(logFindings.prefix(5))
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(visible.enumerated()), id: \.offset) { _, item in
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: item.severity == .error
                                      ? "xmark.circle.fill"
                                      : "exclamationmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(item.severity == .error ? .red : .orange)
                                    .padding(.top, 2)
                                VStack(alignment: .leading, spacing: 1) {
                                    if let ctx = item.contextLabel {
                                        Text(ctx)
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.primary)
                                    }
                                    Text("\(item.summary) — \(item.sampleLine)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                        }
                    }
                }
            } else {
                ProgressView().controlSize(.small)
            }

            FlowLayout(spacing: 8) {
                Button {
                    Task {
                        await model.copyIssueSummary(for: prefix)
                        copied = true
                        try? await Task.sleep(for: .seconds(2))
                        copied = false
                    }
                } label: {
                    Label(copied ? l10n.tr("config.health_copied") : l10n.tr("config.health_copy_summary"),
                          systemImage: copied ? "checkmark" : "doc.on.clipboard")
                }
                .fwProminentButton()
                .disabled(busy)

                Button {
                    Task { await model.collectLogs(for: prefix) }
                } label: {
                    Label(l10n.tr("config.health_collect_logs"), systemImage: "doc.zipper")
                }
                .fwButton()
                .disabled(busy)

                if let lastLog = model.latestLogLocation(for: prefix) {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([lastLog])
                    } label: {
                        Label(l10n.tr("config.health_open_last_log"), systemImage: "folder")
                    }
                    .fwButton()
                }
            }
        }
        .task(id: "\(prefix.id)|\(model.isOnRunner(prefix))|\(prefix.isFEXMetadataPrefix && model.isRunning(prefix))") {
            await reload()
        }
    }
}

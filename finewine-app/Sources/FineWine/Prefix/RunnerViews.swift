import FineWineCore
import SwiftUI

/// Runner features describe the whole prefix, not capabilities of the ARM Wine driver.
enum RunnerSettings: Equatable, Sendable {
    typealias DisplayFeature = RunnerHello.FEXDisplayFeature
    typealias SettingsFeature = RunnerHello.FEXSettingsFeature

    case standard, unconfirmedFEX
    case fexSettings(Set<SettingsFeature>, prefixEditor: Bool = false)
    case fexDisplay(Set<DisplayFeature>, settings: Set<SettingsFeature> = [], prefixEditor: Bool = false)

    static let fex = Self.fexSettings([])

    init(fexHello hello: RunnerHello?) {
        guard let hello, hello.isDarwinFEX else { self = .unconfirmedFEX; return }
        // A registry-capable runner need not have a display, and vice versa.
        let settings = hello.fexSettingsFeatures ?? []
        if let display = hello.fexDisplayFeatures {
            self = .fexDisplay(display, settings: settings)
        } else {
            self = .fexSettings(settings)
        }
    }

    var displayFeatures: Set<DisplayFeature>? {
        guard case let .fexDisplay(features, _, _) = self else { return nil }
        return features
    }

    var settingsFeatures: Set<SettingsFeature> {
        switch self {
        case .standard, .unconfirmedFEX: return []
        case let .fexSettings(features, _), let .fexDisplay(_, features, _): return features
        }
    }

    var usesFEX: Bool { self != .standard && self != .unconfirmedFEX }
    var showsWineSettings: Bool { self == .standard }
    var showsRegistry: Bool { showsWineSettings || settingsFeatures.contains(.registry) }
    var showsLaunchPolicy: Bool { showsWineSettings || settingsFeatures.contains(.launchPolicy) }
    var fexGameFixKinds: [GameFixKind] { DarwinFEXLaunchPolicy.gameFixKinds(for: settingsFeatures) }
    var showsCompatibilityOptions: Bool { settingsFeatures.contains(.compatibilityOptions) }
    var showsChromiumDefaults: Bool { settingsFeatures.contains(.chromiumDefaults) }
    var showsFileMemoryOptions: Bool { settingsFeatures.contains(.fileMemoryOptions) }

    /// Only the configuration card edits the prefix. Keep the shared program and
    /// command editors on the narrower invocation policy, even for the same hello.
    var prefixEnvironment: RunnerSettings {
        switch self {
        case .standard, .unconfirmedFEX: return self
        case let .fexSettings(features, _): return .fexSettings(features, prefixEditor: true)
        case let .fexDisplay(display, features, _): return .fexDisplay(display, settings: features, prefixEditor: true)
        }
    }

    private var editsPrefix: Bool {
        switch self {
        case .standard, .unconfirmedFEX: return false
        case let .fexSettings(_, prefix), let .fexDisplay(_, _, prefix): return prefix
        }
    }

    var environmentSuggestions: Set<String> {
        let names = DarwinFEXLaunchPolicy.allowedNames(features: settingsFeatures)
        // The opt-out is consumed by the app, never the guest environment.
        var suggestions = showsLaunchPolicy ? names.union([FEXDiscordIdentity.presenceVariable])
            : names.subtracting(DarwinFEXLaunchPolicy.allowedNames)
        if editsPrefix && showsLanguage { suggestions.formUnion(FEXProfileApplication.localeVariables) }
        if editsPrefix && showsLaunchPolicy { suggestions.insert(FEXProfileApplication.nativeSyscalls) }
        return suggestions
    }

    func supportsFEXVariable(_ name: String) -> Bool {
        guard usesFEX else { return false }
        if !showsLaunchPolicy { return environmentSuggestions.contains(name) && EnvironmentVariable.isValidName(name) }
        if name == FEXProfileApplication.nativeSyscalls { return editsPrefix }
        return DarwinFEXLaunchPolicy.supportsEnvironmentVariable(name, features: settingsFeatures)
    }

    /// An old profile may have a differently cased control. It must be removable
    /// when validation rejects it, but it must never become a launch variable.
    func showsFEXVariable(_ name: String) -> Bool {
        supportsFEXVariable(name) || (showsFileMemoryOptions && DarwinFEXLaunchPolicy.fileMemoryOptionNames.contains(name.uppercased()))
    }

    func fileMemoryProblem(in variables: [EnvironmentVariable]) -> String? {
        guard showsFileMemoryOptions else { return nil }
        do { _ = try DarwinFEXLaunchPolicy.fileMemoryOptions(from: variables) }
        catch { return error.localizedDescription }
        return nil
    }

    var showsWineAhead: Bool { showsWineSettings || settingsFeatures.contains(.wineAhead) }
    var showsZeroPages: Bool { showsWineSettings || settingsFeatures.contains(.zeroPages) }
    var showsStreamlineLog: Bool { showsWineSettings || settingsFeatures.contains(.streamlineLog) }
    var showsNativeDisplayMode: Bool { showsWineSettings || settingsFeatures.contains(.nativeDisplayMode) }
    var showsRestoreGamma: Bool { showsWineSettings || settingsFeatures.contains(.restoreGamma) }
    var showsNativeShell: Bool { showsWineSettings || settingsFeatures.contains(.nativeShell) }
    var showsLiveControls: Bool { showsWineSettings || settingsFeatures.contains(.liveControls) }
    var showsFEXWinetricks: Bool { settingsFeatures.contains(.winetricksSettings) }
    var showsDualSense: Bool { showsWineSettings || settingsFeatures.contains(.dualSense) }
    var showsSplitD3D9: Bool { settingsFeatures.contains(.splitD3D9) && showsMesaGraphics }
    func d3d9Binding(_ draft: Binding<PrefixSettings>) -> Binding<Direct3D9Backend?> {
        guard showsWineSettings else { return showsSplitD3D9 ? draft.fexD3D9Selection : .constant(nil) }
        return Binding(get: { draft.wrappedValue.direct3D9Backend }, set: { selection in
            if let selection { draft.wrappedValue.direct3D9Backend = selection }
        })
    }

    func usesPipelineArchive(for settings: PrefixSettings) -> Bool {
        showsPipelineArchive && !usesMesa(for: settings) && settings.metalPipelineArchive
    }

    func usesMesaCache(for settings: PrefixSettings) -> Bool {
        usesMesa(for: settings) || (showsSplitD3D9 && DarwinFEXGraphics.separateD3D9(settings))
    }

    var showsMesaGraphics: Bool { settingsFeatures.contains(.mesaGraphics) }
    func offers(_ backend: GraphicsBackend, runtime: WineRuntime?) -> Bool {
        if showsWineSettings { return runtime?.offersGraphicsBackend(backend) ?? true }
        return showsMesaGraphics && DarwinFEXGraphics.supportedBackends.contains(backend)
    }

    func usesMesa(for settings: PrefixSettings) -> Bool {
        DarwinFEXGraphics.effectiveBackend(for: settings.graphicsBackend, mesaAvailable: showsMesaGraphics) == .wined3d
    }

    /// Show the active fallback, without rewriting an unsupported saved selection on refresh.
    func graphicsBinding(_ settings: Binding<PrefixSettings>) -> Binding<GraphicsBackend> {
        guard usesFEX else { return settings.graphicsBackend }
        return Binding(get: {
            DarwinFEXGraphics.effectiveBackend(for: settings.wrappedValue.graphicsBackend, mesaAvailable: showsMesaGraphics)
        }, set: { backend in
            if offers(backend, runtime: nil) { settings.wrappedValue.graphicsBackend = backend }
        })
    }

    var showsFolders: Bool { showsWineSettings || settingsFeatures.contains(.folders) }
    var showsInput: Bool { showsWineSettings || settingsFeatures.contains(.input) }
    var showsAudioPeriod: Bool { showsWineSettings || settingsFeatures.contains(.audioPeriod) }
    var showsPipelineArchive: Bool { showsWineSettings || settingsFeatures.contains(.pipelineArchive) }
    /// Older runners only style the system palette. Never advertise AppKit drawing
    /// based on palette support, or make native windows and dialogs optional.
    var drawsMacControls: Bool { showsMacAppearance && displayFeatures?.contains(.nativeControls) == true }
    var showsMacAppearance: Bool { showsWineSettings || settingsFeatures.contains(.appearance) }
    var showsSyncMode: Bool { showsWineSettings || settingsFeatures.contains(.syncMode) }
    var showsGameMode: Bool { showsWineSettings || settingsFeatures.contains(.gameMode) }
    var showsUnrealSettings: Bool { showsWineSettings || settingsFeatures.contains(.unrealSettings) }
    var showsUnrealVideos: Bool { showsWineSettings || settingsFeatures.contains(.unrealVideos) }
    var showsDisplay: Bool { showsWineSettings || displayFeatures != nil }
    var showsFullScreenModes: Bool { showsWineSettings || displayFeatures?.contains(.fullScreenModes) == true }
    var showsLanguage: Bool { showsWineSettings || displayFeatures?.contains(.locale) == true }
    var showsMetalHUD: Bool { showsWineSettings || displayFeatures?.contains(.metalHUD) == true }
    var showsRoundedWindows: Bool { showsWineSettings || displayFeatures?.contains(.roundedWindows) == true }
    var showsMetalFX: Bool { showsWineSettings || displayFeatures?.contains(.metalFX) == true }
    /// The FEX shader contract includes DXMT's concurrent compilation control, not cache management.
    var showsShaderOverlay: Bool { showsWineSettings || displayFeatures?.contains(.shaderOverlay) == true }
    /// Either presentation feature in runner.py verifies the WSD and plan that carry icon style.
    /// The older display and fullscreen contracts alone do not verify that plan.
    var showsMacIcons: Bool { showsMetalFX || showsShaderOverlay }

    /// The stored fast choice is shared, but FEX waits use the Linux NTSync ABI, not Mach semaphores.
    func syncModeName(_ mode: SyncMode) -> String {
        SettingsChanges.syncModeName(mode, fex: usesFEX)
    }

    // App keys run the runner's probes. Only an EXE path or run-file receives a launch policy.
    func showsProgramEnvironment(runnerKey: String?) -> Bool {
        showsWineSettings || (showsLaunchPolicy && (runnerKey ?? "").isEmpty)
    }

    /// The command sheet can switch prefixes. Never carry a Wine-only variable over to FEX.
    func commandEnvironment(_ variables: [EnvironmentVariable], onRunner: Bool) -> [EnvironmentVariable] {
        guard onRunner else { return variables }
        guard usesFEX && showsLaunchPolicy else { return [] }
        return variables.filter { DarwinFEXLaunchPolicy.supportsEnvironmentVariable($0.name, features: settingsFeatures) }
    }

    /// Local Wine also logs shell targets. FEX only carries the invocation policy for
    /// an ordinary EXE or a private document, not an MSI, probe, or another runner's command.
    func allowsCommandLog(for program: Program?, in prefix: PrefixMetadata, onRunner: Bool, hello: RunnerHello? = nil) -> Bool {
        guard onRunner else { return true }
        guard usesFEX, showsLaunchPolicy, FEXProgramDraft.supports(prefix),
              let program, program.isCommand, program.runnerKey == nil else { return false }
        if let hello {
            guard let target = FEXCommandTarget(program, hello: hello, settings: prefix.settings) else { return false }
            return target != .localMSI
        }
        let path = program.windowsPath
        if path.hasPrefix("/") { return (path as NSString).pathExtension.lowercased() == "exe" }
        var guest = FEXProgramDraft()
        guest.executable = path
        return !guest.suggestedName.isEmpty
    }

    /// Hidden settings are kept for a switch back to Wine, not validated as editable FEX controls.
    func validationProblems(for settings: PrefixSettings) -> [String] {
        guard usesFEX else { return settings.validationProblems() }
        var visible = PrefixSettings()
        if showsRegistry {
            visible.windowsBuild = settings.windowsBuild
            visible.virtualDesktop = settings.virtualDesktop
            visible.dllOverrides = settings.dllOverrides
        }
        if showsDisplay {
            visible.automaticDPI = settings.automaticDPI
            visible.dpi = settings.dpi
        }
        if usesMesaCache(for: settings) && !settings.useGlobalMesaShaderLimit {
            visible.mesaShaderLimit = settings.mesaShaderLimit
        }
        if usesPipelineArchive(for: settings) && !settings.useGlobalPipelineArchiveLimit {
            visible.pipelineArchiveLimit = settings.pipelineArchiveLimit
        }
        var problems = visible.validationProblems()
        if showsRegistry && problems.isEmpty {
            do { try FEXProfileApplication.validateRegistry(visible) }
            catch { problems.append(error.localizedDescription) }
        }
        if let problem = DarwinFEXPlan.debugChannelsProblem(for: settings) { problems.append(problem) }
        if showsCompatibilityOptions {
            do { _ = try DarwinFEXLaunchPolicy.compatibilityOptions(from: settings.environment) }
            catch { problems.append(error.localizedDescription) }
        }
        if showsChromiumDefaults {
            do { _ = try DarwinFEXLaunchPolicy.disableChromiumDefaults(from: settings.environment) }
            catch { problems.append(error.localizedDescription) }
        }
        if let problem = fileMemoryProblem(in: settings.environment) { problems.append(problem) }
        do { try FEXProfileApplication.validateEnvironment(settings, display: displayFeatures, features: settingsFeatures) }
        catch { problems.append(error.localizedDescription) }
        return problems
    }

    /// FEX starts private. Never infer permission to share Downloads from the ARM folder list.
    func downloadsBinding(_ settings: Binding<PrefixSettings>) -> Binding<Bool> {
        if !showsWineSettings { return settings.keepsFEXDownloadsPrivate }
        return Binding(
            get: { settings.wrappedValue.foldersKeptInPrefix.contains(.downloads) },
            set: { keep in
                settings.wrappedValue.foldersKeptInPrefix.removeAll { $0 == .downloads }
                if keep { settings.wrappedValue.foldersKeptInPrefix.append(.downloads) }
            })
    }

    /// The FEX payload supplies DXMT, not a choice of Wine's vkd3d backends.
    var fexD3D12StatusKey: String? {
        guard let displayFeatures else { return nil }
        return displayFeatures.contains(.d3d12) ? "runner.fex.d3d12_dxmt" : "runner.fex.d3d12_unreported"
    }

    func allowsRenderSize(for settings: PrefixSettings, supportsUpscaling: Bool) -> Bool {
        displayFeatures != nil || (showsWineSettings && supportsUpscaling && !settings.metalFXUpscaling)
    }

    func renderScale(for settings: PrefixSettings) -> Int? {
        switch self {
        case .standard: return settings.effectiveRenderScale
        case .fexDisplay: return settings.renderScaleForBackend(automaticUpscaling: false)
        case .unconfirmedFEX, .fexSettings: return nil
        }
    }
}

/// Only choices with a projection in DarwinFEXLaunchPolicy. A Wine profile can still
/// carry other fixes and variables; editing a supported one must not discard those.
enum FEXLaunchControls {
    static let switches = DarwinFEXLaunchPolicy.switches.filter(GameFixKind.switches.contains)

    enum Choice: Hashable { case automatic, enabled, disabled, processors(Int) }

    static func title(_ kind: GameFixKind) -> String {
        switch kind {
        case .launchArguments: return tr("gamefix.title_arguments")
        case .dllOverrides: return tr("gamefix.title_dlls")
        case .processorLimit: return tr("gamefix.title_processors")
        case .unrealEngine: return tr("gamefix.title_unreal")
        default: return kind.summary("")
        }
    }

    static func choice(_ kind: GameFixKind, in changes: Binding<GameFixChanges>) -> Binding<Choice> {
        Binding(get: {
            if kind == .processorLimit, let count = changes.wrappedValue.processorLimit { return .processors(count) }
            if changes.wrappedValue.added.contains(kind) { return .enabled }
            return changes.wrappedValue.off.contains(kind) ? .disabled : .automatic
        }, set: { choice in
            var value = changes.wrappedValue
            value.off.remove(kind)
            value.added.remove(kind)
            if kind == .processorLimit { value.processorLimit = nil }
            switch choice {
            case .automatic: break
            case .disabled: value.off.insert(kind)
            case .enabled:
                guard switches.contains(kind) else { return }
                value.added.insert(kind)
            case let .processors(count):
                guard kind == .processorLimit, GameFixKind.processorLimits.contains(count) else { return }
                value.processorLimit = count
            }
            changes.wrappedValue = value
        })
    }
}

extension WineRuntime {
    // A fixed-target runner is a single choice in the standard runtime picker.
    // PrefixService still verifies the target before creating the listing.
    var requiresTargetPicker: Bool { isRunner && !isFEXCandidate }

    func creationTarget(selected: String?) -> String? {
        guard isRunner else { return nil }
        return isFEXCandidate ? RuntimeStore.fexTarget : selected
    }

    fileprivate var isFEXCandidate: Bool { isRunner && id == RuntimeStore.fexRunnerID }

    /// The shared cache can run an external process on a miss. Only query from a worker.
    var fexHello: RunnerHello? {
        guard isFEXCandidate, isUsable, let hello = runnerHello, hello.isDarwinFEX else { return nil }
        return hello
    }

    var runnerSettings: RunnerSettings { isFEXCandidate ? RunnerSettings(fexHello: fexHello) : .standard }
    var isFEXDarwinRunner: Bool { runnerSettings.usesFEX }
}

/// A single reply supplies both the settings and actions such as MSI dispatch.
struct RunnerPresentation: DynamicProperty {
    @State private var confirmed: (runtime: WineRuntime, hello: RunnerHello)?

    /// A missing FEX runner must not silently select bundled Wine in the settings picker.
    static func configurationRuntimeID(_ id: String?, in runtimes: [WineRuntime]) -> String? {
        if id == RuntimeStore.fexRunnerID { return id }
        return runtimes.runtime(forPrefixRuntimeID: id)?.id ?? id
    }

    func hello(for runtime: WineRuntime?) -> RunnerHello? {
        guard let confirmed, confirmed.runtime == runtime else { return nil }
        return confirmed.hello
    }

    func settings(for runtime: WineRuntime?, selectedID: String? = nil) -> RunnerSettings {
        guard runtime?.isFEXCandidate == true else {
            return selectedID == RuntimeStore.fexRunnerID ? .unconfirmedFEX : .standard
        }
        return RunnerSettings(fexHello: hello(for: runtime))
    }

    func usesFEX(_ runtime: WineRuntime?) -> Bool { settings(for: runtime).usesFEX }

    /// A refresh can replace the receipt without changing the runtime manifest.
    /// Keep observing during a slow lookup and never publish the superseded reply.
    @MainActor func observe(_ id: String?, in model: AppModel) async {
        guard id == RuntimeStore.fexRunnerID else { confirmed = nil; return }
        var pending: Task<Void, Never>?
        defer { pending?.cancel() }
        for await runtimes in model.$runtimes.values {
            guard !Task.isCancelled else { return }
            pending?.cancel()
            confirmed = nil
            guard let runtime = runtimes.runtime(forPrefixRuntimeID: id) else { continue }
            pending = Task {
                let hello = await Task.detached(priority: .userInitiated) { runtime.fexHello }.value
                guard !Task.isCancelled, let hello else { return }
                confirmed = (runtime, hello)
            }
        }
    }
}

/// All container flows use the same runtime selector. A missing explicit
/// selection stays visible until the user chooses a replacement.
struct RuntimePicker: View {
    let label: String
    let choices: [WineRuntime]
    @Binding var selection: String?
    @ObservedObject private var l10n = LanguageManager.shared

    var body: some View {
        Picker(label, selection: $selection) {
            if !choices.contains(where: { $0.id == selection }) {
                Text(selection ?? l10n.tr("app.none")).tag(selection)
            }
            ForEach(choices) { Text($0.name).tag(Optional($0.id)) }
        }
    }
}

/// Picks the execution target for this prefix from `runner targets`.
struct RunnerTargetPicker: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    let runtime: WineRuntime
    @Binding var selection: String?
    @State private var targets: [RunnerTarget]?
    @State private var error: String?

    var body: some View {
        let label = l10n.tr("runner.target_label")
        let help = l10n.tr("runner.target_help")
        let errorTitle = l10n.tr("runner.targets_err")
        Row(label: label, detail: error.map { errorTitle + ": " + $0 } ?? help) {
            if let targets {
                Picker(label, selection: $selection) {
                    if selection == nil { Text(l10n.tr("runner.target_none")).tag(String?.none) }
                    ForEach(targets) { target in
                        Text(target.isAvailable ? target.name : l10n.tr("runner.target_unavailable", target.name, target.note ?? target.state))
                            .tag(Optional(target.id))
                    }
                    // A target the runner no longer lists stays shown, so the choice isn't lost silently.
                    if let selection, !targets.contains(where: { $0.id == selection }) {
                        Text(selection).tag(Optional(selection))
                    }
                }
                .labelsHidden()
                .fixedSize()
            } else {
                ProgressView().controlSize(.small)
                    .help(l10n.tr("runner.target_loading", runtime.name))
            }
        }
        .task(id: runtime.id) {
            targets = nil
            let result = await model.runnerTargets(for: runtime)
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let list):
                targets = list
                error = nil
                // The only usable target is taken for a prefix that has none yet.
                let usable = list.filter(\.isAvailable)
                if selection == nil, usable.count == 1 { selection = usable[0].id }
            case .failure(let failure):
                targets = []
                error = failure.localizedDescription
            }
        }
    }
}

/// Adds programs offered by the runner, or an installed executable by guest path on FEX.
struct RunnerProgramsSheet: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var l10n = LanguageManager.shared
    @Environment(\.dismiss) private var dismiss
    let prefixID: UUID
    var presentation = RunnerPresentation()
    @State private var programs: [RunnerProgram]?
    @State private var chosen: Set<String> = []
    @State private var installed: [Program] = []
    @State private var selectedPaths: Set<String> = []
    @State private var saving = false
    @State private var error: String?
    @State private var target: String?
    @State private var byPath = false
    @State private var draft = FEXProgramDraft()
    @State private var saveError: String?

    private var prefix: Prefix? { model.prefix(prefixID) }

    var body: some View {
        let runtime = model.runtimes.first { $0.id == prefix?.metadata.runtimeID && $0.isRunner }
        let fex = presentation.usesFEX(runtime)
        let canAddPath = fex && prefix.map { FEXProgramDraft.supports($0.metadata) } == true
        let entry = canAddPath && byPath ? prefix.map { draft.program(in: $0.metadata) } : nil
        VStack(alignment: .leading, spacing: 14) {
            Text(l10n.tr("runner.programs_title", prefix?.name ?? "")).font(.title2.weight(.semibold))
            if let prefix, let runtime, runtime.requiresTargetPicker {
                RunnerTargetPicker(runtime: runtime, selection: Binding(get: { target ?? prefix.metadata.runnerTarget }, set: { new in
                    target = new
                    if new != prefix.metadata.runnerTarget { model.setRunnerTarget(new, for: prefix) }
                }))
            }
            if canAddPath {
                Picker(l10n.tr("detail.add_program"), selection: $byPath) {
                    Text(l10n.tr("detail.tab_programs")).tag(false)
                    Text(l10n.tr("editor.executable_label") + " (C:)").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            Group {
                if let entry {
                    pathFields(entry)
                } else if let error {
                    let title = fex ? l10n.tr("runner.fex.programs_err") : l10n.tr("runner.programs_err")
                    Label(title + ": " + error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let programs {
                    if programs.isEmpty && installed.isEmpty {
                        Text(fex ? l10n.tr("detail.no_programs_title") : l10n.tr("runner.programs_none"))
                            .foregroundStyle(.secondary)
                    } else {
                        List {
                            if !installed.isEmpty {
                                Section(l10n.tr("detail.tab_programs")) {
                                    ForEach(installed) { program in
                                        choice(program.name, path: program.windowsPath, id: program.windowsPath,
                                               selection: $selectedPaths)
                                    }
                                }
                            }
                            if fex {
                                Section(l10n.tr("detail.diagnostics")) { offeredRows(programs) }
                            } else {
                                offeredRows(programs)
                            }
                        }
                        .frame(minHeight: 260)
                    }
                } else if prefix?.metadata.runnerTarget != nil {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(fex ? l10n.tr("runner.fex.programs_loading") : l10n.tr("runner.programs_loading"))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if entry == nil, let saveError {
                Label(saveError, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button(l10n.tr("app.cancel")) { dismiss() }
                    .fwButton()
                    .keyboardShortcut(.cancelAction)
                Button(l10n.tr("runner.programs_add")) {
                    if entry != nil {
                        guard let prefix, case let .success(program) = draft.program(in: prefix.metadata) else { return }
                        do { model.replace(try model.service.addProgram(program, to: prefix)) }
                        catch { saveError = error.localizedDescription; return }
                        dismiss()
                    } else if let prefix, let programs {
                        let keys = programs.filter { chosen.contains($0.key) }
                        let paths = installed.filter { selectedPaths.contains($0.windowsPath) }
                        guard !saving, !keys.isEmpty || !paths.isEmpty else { return }
                        saving = true
                        Task {
                            defer { saving = false }
                            do {
                                try await model.addRunnerPrograms(keys, installed: paths, to: prefix)
                                dismiss()
                            } catch { saveError = error.localizedDescription }
                        }
                    }
                }
                .fwProminentButton()
                .keyboardShortcut(.defaultAction)
                .disabled((prefix.map { !model.canOpenFile(in: $0) } ?? true) ||
                          (entry.map { (try? $0.get()) == nil } ?? (chosen.isEmpty && selectedPaths.isEmpty)))
            }
        }
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .padding(22)
        .frame(width: 520)
        .task(id: runtime?.id) { await presentation.observe(runtime?.id, in: model) }
        .task(id: prefix?.metadata.runnerTarget) {
            programs = nil
            installed = []
            chosen.removeAll()
            selectedPaths.removeAll()
            error = nil
            saveError = nil
            guard let prefix, prefix.metadata.runnerTarget != nil else { return }
            let result = await model.runnerProgramChoices(in: prefix)
            guard !Task.isCancelled, let current = self.prefix, OpenedFilePresenter.sameTarget(prefix, current) else { return }
            switch result {
            case .success(let choices):
                programs = choices.offered
                installed = choices.installed
            case .failure(let failure):
                error = failure.localizedDescription
            }
        }
    }

    private func offeredRows(_ programs: [RunnerProgram]) -> some View {
        ForEach(programs) { program in
            choice(program.name, path: program.path, id: program.key, selection: $chosen)
        }
    }

    private func choice(_ name: String, path: String, id: String, selection: Binding<Set<String>>) -> some View {
        Toggle(isOn: Binding(get: { selection.wrappedValue.contains(id) }, set: {
            if $0 { selection.wrappedValue.insert(id) } else { selection.wrappedValue.remove(id) }
        })) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                Text(path.isEmpty ? l10n.tr("runner.programs_store") : path)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
        }
    }

    private func pathFields(_ entry: Result<Program, FEXProgramDraft.Problem>) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            LabeledField(l10n.tr("editor.executable_label"), text: $draft.executable, prompt: l10n.tr("command.fex_placeholder"))
            LabeledField(l10n.tr("editor.name_label"), text: $draft.name, prompt: draft.suggestedName)
            LabeledField(l10n.tr("editor.start_in_label"), text: $draft.workingDirectory,
                         prompt: draft.suggestedDirectory.isEmpty ? l10n.tr("editor.start_in_prompt") : draft.suggestedDirectory)
            if let saveError {
                Label(l10n.tr("dialog.err_prog_add") + ": " + saveError, systemImage: "exclamationmark.triangle")
            } else if case let .failure(problem) = entry, !draft.executable.isEmpty {
                Label(draft.pathHint(problem), systemImage: "exclamationmark.triangle")
            }
        }
        .onChange(of: draft) { saveError = nil }
    }
}

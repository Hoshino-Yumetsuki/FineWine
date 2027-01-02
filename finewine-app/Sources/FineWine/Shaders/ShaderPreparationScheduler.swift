import AppKit
import Foundation
import IOKit.ps
import Metal
import UserNotifications
import FineWineCore

/// Decide from already-loaded metadata, before looking up a runtime or opening any recipe store.
/// The isolated build must not discover Wine caches or consult the sharing preference, even
/// when an old preference or an outstanding notification says otherwise.
enum ShaderPreparationScope: Equatable, Sendable {
    case standard, isolatedFEX

    var allowsSharedLists: Bool { self == .standard }

    func shouldSync(_ requested: @autoclosure () -> Bool) -> Bool {
        allowsSharedLists && requested()
    }

    func showsSharedOptions(in prefixes: [Prefix]) -> Bool {
        allowsSharedLists && (prefixes.isEmpty || prefixes.contains { !$0.metadata.looksLikeRunnerPrefix })
    }

    /// The local picker is available in both builds. Gate the prefix before runtime lookup,
    /// and let the worker verify the runner's receipts and actual renderer off the UI thread.
    func localRuntime(for prefix: Prefix, localRoot: URL, runtimeFor: (Prefix) -> WineRuntime?) -> WineRuntime? {
        guard DarwinFEXShaderList.supports(prefix, localRoot: localRoot), let runtime = runtimeFor(prefix),
              runtime.isRunner, runtime.id == RuntimeStore.fexRunnerID else { return nil }
        return runtime
    }

    func candidates(in prefixes: [Prefix], localRoot: URL,
                    runtimeFor: (Prefix) -> WineRuntime?) -> [(Prefix, WineRuntime?)] {
        if self == .standard { return prefixes.map { ($0, runtimeFor($0)) } }
        return prefixes.compactMap { prefix in
            localRuntime(for: prefix, localRoot: localRoot, runtimeFor: runtimeFor).map { (prefix, $0) }
        }
    }
}

/// Only automatically discovered KK offers have persistent notification history.
extension ShaderListSync.Offer {
    private static let offersShownKey = "ShaderListOffersShown"

    /// Persist only a content fingerprint. Neither a path nor a machine name belongs in defaults.
    func firstPresentation(for id: UUID, defaults: UserDefaults) -> Bool {
        var shown = defaults.dictionary(forKey: Self.offersShownKey) as? [String: String] ?? [:]
        let previous = shown[id.uuidString]
        guard previous != mark else { return false }
        shown[id.uuidString] = mark
        defaults.set(shown, forKey: Self.offersShownKey)
        // Upgrade an existing KK reminder without notifying a second time. A legacy
        // timestamp/count is never sufficient to authorize an import.
        return previous != "\(newest)-\(pipelines)"
    }
}

/// Runs shader preparation and the shared shader lists for the app (see `ShaderPreparation`).
///
/// Preparing is careful with the Mac: it starts only when the Mac is on power, nobody has used
/// keyboard or mouse for `idleNeeded`, no program of any prefix runs, the Mac is not hot and Low
/// Power Mode is off; and it stops as soon as one of those is no longer so. It only builds what
/// is not already in Metal's cache on this Mac (the lists' "warm" record), so after a game has run
/// here there is nothing to do until macOS is updated, the caches are cleared or another Mac's
/// lists are taken in.
///
/// FEX DXMT is strictly local. The worker replays captured metallibs into an
/// independent 0022 archive chunk, never the app's or another prefix's caches.
/// The shared KK lists: this Mac's finished lists go up when their game is not running; lists of
/// another Mac that this one does not have, made with the same driver build, are offered (a
/// notification, and in Settings) and only taken in when the user says so.
@MainActor
final class ShaderPreparationScheduler: NSObject, ObservableObject {
    static let shared = ShaderPreparationScheduler()
    let scope: ShaderPreparationScope = FineWinePaths.isIsolatedDevelopment ? .isolatedFEX : .standard

    /// What preparing is doing, for Settings.
    @Published private(set) var status = ""
    /// Shared offers can be accepted from Settings or their matching notification.
    @Published private(set) var offers: [UUID: ShaderListSync.Offer] = [:]
    /// A manual selection exists only in memory, never in notifications or shared defaults.
    @Published private(set) var localOffers: [UUID: DarwinFEXShaderList] = [:]
    @Published private var listWork: (id: UUID, task: Task<Void, Never>)?
    var reviewingList: Bool { listWork != nil }

    let idleNeeded: TimeInterval = 600
    private var timer: Timer?
    private var watch: Timer?
    private var job: Process?
    private var scan: Task<Void, Never>?
    private var turn = 0
    private static let category = "SHADER_LISTS"
    private static let importAction = "IMPORT"

    func start() {
        guard timer == nil else { return }
        if scope.allowsSharedLists { registerNotifications() }
        timer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { _ in
            Task { @MainActor in ShaderPreparationScheduler.shared.tick() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { self.tick() }
    }

    // MARK: Conditions

    var onPower: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else { return true }
        return type == kIOPMACPowerKey
    }

    var idleSeconds: TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    var anythingRuns: Bool {
        let model = AppModel.shared
        // These in-memory totals cover isRunning without probing or enumerating any prefix.
        if model.runningCount > 0 || !model.alive.isEmpty { return true }
        return scope == .isolatedFEX && (model.isCreatingPrefix || !model.busy.isEmpty || !model.copies.isEmpty)
    }

    var mayPrepare: Bool {
        let thermal = ProcessInfo.processInfo.thermalState
        return ShaderPreparation.prepares && onPower && idleSeconds >= idleNeeded && !anythingRuns
            && (thermal == .nominal || thermal == .fair) && !ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    // MARK: Work

    private func store(for prefix: Prefix) -> ShaderRecipeStore {
        ShaderRecipeStore(root: ShaderPreparation.recipesDirectory(inPrefix: prefix.directory))
    }

    private lazy var stamp: String = {
        ShaderPreparation.stamp(osBuild: ShaderPreparation.osBuild, gpuName: MTLCreateSystemDefaultDevice()?.name ?? "?")
    }()

    private struct Work: Sendable {
        let arguments: [String]
        let count: Int
        var input: Data?
    }

    func tick() {
        let scope = self.scope
        if scope.showsSharedOptions(in: AppModel.shared.prefixes), scope.shouldSync(ShaderPreparation.syncs) { syncLists() }
        else if !offers.isEmpty { stopSharing() }
        if !localOffers.isEmpty { localOffers = localOffers.filter { dxmtTarget($0.key) != nil } }
        guard job == nil, scan == nil, mayPrepare else {
            if !ShaderPreparation.prepares { status = "" }
            return
        }
        // No filesystem walk, runner handshake or driver hashing on the UI thread.
        let model = AppModel.shared
        let candidates = scope.candidates(in: model.prefixes, localRoot: model.service.paths.prefixes) {
            model.runtime(for: $0)
        }
        guard !candidates.isEmpty else { status = ""; return }
        scan = Task {
            defer { scan = nil }
            guard !Task.isCancelled else { return }
            var knownWarm = false
            let stamp = self.stamp
            let threads = max(1, HostMachine.performanceCores / 2)
            for i in 0..<candidates.count {
                let index = (turn + i) % candidates.count
                let (prefix, runtime) = candidates[index]
                let work = await Task.detached(priority: .background) {
                    Self.work(for: prefix, runtime: runtime, stamp: stamp, threads: threads, scope: scope)
                }.value
                guard !Task.isCancelled, mayPrepare, job == nil else { return }
                guard let work, model.prefix(prefix.id) == prefix, model.runtime(for: prefix) == runtime else { continue }
                if work.count == 0 { knownWarm = true; continue }
                turn = (index + 1) % candidates.count
                run(prefix: prefix, work: work)
                return
            }
            // A missing recorder, a busy prefix and a full archive are not proof
            // that FEX shaders are warm. Keep its last actual run status instead.
            if candidates.contains(where: { FEXProgramDraft.supports($0.0.metadata) }) {
                if status == tr("shaderprep.status_ready") { status = "" }
            } else {
                status = knownWarm ? tr("shaderprep.status_ready") : ""
            }
        }
    }

    nonisolated private static func work(for prefix: Prefix, runtime: WineRuntime?, stamp: String, threads: Int,
                                         scope: ShaderPreparationScope) -> Work? {
        if FEXProgramDraft.supports(prefix.metadata) {
            guard let job = try? DarwinFEXShaderPreparation.pending(for: prefix, runtime: runtime, stamp: stamp),
                  let input = try? JSONEncoder().encode(job), input.count <= 16384 else { return nil }
            return Work(arguments: ["--prepare-shaders", "--dxmt-local-v1"], count: job.count, input: input)
        }
        guard scope == .standard,
              ShaderPreparation.kosmicKrispRecipeDriver(for: prefix, runtime: runtime) != nil else { return nil }
        let store = ShaderRecipeStore(root: ShaderPreparation.recipesDirectory(inPrefix: prefix.directory))
        let cold = store.coldRecipes(stamp: stamp)
        guard let setting = cold.first?.setting else {
            return store.listFiles().isEmpty ? nil : Work(arguments: [], count: 0)
        }
        return Work(arguments: ["--prepare-shaders", store.root.path, setting.cacheFolder, String(threads),
                                setting.resourceFolder ?? "-", setting.modulesPath ?? "-"],
                    count: cold.filter { $0.setting == setting }.count)
    }

    private func run(prefix: Prefix, work: Work) {
        guard let exe = Bundle.main.executableURL else { return }
        let process = Process()
        process.executableURL = exe
        process.arguments = work.arguments
        let pipe = work.input == nil ? nil : Pipe()
        if let pipe { process.standardInput = pipe }
        process.qualityOfService = .background
        let log = AppModel.shared.service.logFile(for: prefix, name: "shader preparation")
        try? FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: log.path, contents: nil)
        if let handle = try? FileHandle(forWritingTo: log) {
            process.standardOutput = handle
            process.standardError = handle
        }
        process.terminationHandler = { child in
            Task { @MainActor in
                let s = ShaderPreparationScheduler.shared
                s.job = nil
                s.watch?.invalidate()
                s.watch = nil
                s.status = child.terminationStatus == 0
                    ? tr("shaderprep.status_last", prefix.metadata.name, Date().formatted(date: .omitted, time: .shortened)) : ""
            }
        }
        do { try process.run() } catch { return }
        job = process
        if let pipe, let data = work.input {
            let writer = pipe.fileHandleForWriting
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            DispatchQueue.global(qos: .utility).async {
                try? writer.write(contentsOf: data)
                try? writer.close()
            }
        }
        status = tr("shaderprep.status_running", prefix.metadata.name, "\(work.count)")
        // Stops the moment the Mac is needed again.
        watch = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            Task { @MainActor in
                let s = ShaderPreparationScheduler.shared
                guard let job = s.job, job.isRunning else { return }
                let thermal = ProcessInfo.processInfo.thermalState
                if !ShaderPreparation.prepares || !s.onPower || s.idleSeconds < 5 || s.anythingRuns
                    || thermal == .serious || thermal == .critical || ProcessInfo.processInfo.isLowPowerModeEnabled {
                    job.terminate()
                }
            }
        }
    }

    /// Stops a running preparation (a game is starting, or the setting went off).
    func stop() {
        scan?.cancel()
        listWork?.task.cancel()
        listWork = nil
        if !ShaderPreparation.prepares { localOffers = [:] }
        if let job, job.isRunning { job.terminate() }
    }

    // MARK: Shared lists

    private func registerNotifications() {
        let take = UNNotificationAction(identifier: Self.importAction, title: tr("shaderprep.notify_import"))
        AppNotifications.shared.register(UNNotificationCategory(identifier: Self.category, actions: [take], intentIdentifiers: [])) { response in
            let info = response.notification.request.content.userInfo
            guard let id = (info["prefix"] as? String).flatMap(UUID.init) else { return }
            if response.actionIdentifier == Self.importAction {
                guard let mark = info["mark"] as? String else { return }
                ShaderPreparationScheduler.shared.takeOffer(for: id, mark: mark)
            } else { AppModel.shared.openMainWindow() }
        }
    }

    private func driverBuild(for prefix: Prefix) -> String? {
        guard scope.allowsSharedLists, !prefix.metadata.looksLikeRunnerPrefix,
              FileManager.default.fileExists(atPath: store(for: prefix).root.path) else { return nil }
        return ShaderPreparation.kosmicKrispRecipeDriver(for: prefix, runtime: AppModel.shared.runtime(for: prefix))
    }

    private func syncLists() {
        guard scope.allowsSharedLists else { return }
        // Do not even resolve the cloud folder when all prefixes are local-only.
        let eligible = AppModel.shared.prefixes.compactMap { prefix in
            driverBuild(for: prefix).map { (prefix, $0) }
        }
        let ids = Set(eligible.map { $0.0.id })
        offers = offers.filter { ids.contains($0.key) }
        guard !eligible.isEmpty, let cloud = ShaderListSync.defaultCloudRoot() else { return }
        let sync = ShaderListSync(cloudRoot: cloud)
        let machine = ShaderPreparation.machineID
        for (prefix, driver) in eligible {
            let store = store(for: prefix)
            let game = sync.gameFolder(for: prefix)
            // A list is still being written while its game runs.
            if !AppModel.shared.isRunning(prefix) {
                sync.upload(from: store, game: game, machine: machine, driver: driver)
            }
            guard let offer = sync.offer(for: store, game: game, machine: machine, driver: driver) else {
                offers[prefix.id] = nil
                continue
            }
            present(offer, for: prefix)
        }
    }

    func stopSharing() { offers = [:] }

    private func present(_ offer: ShaderListSync.Offer, for prefix: Prefix) {
        guard scope.shouldSync(ShaderPreparation.syncs) else { return }
        offers[prefix.id] = offer
        guard offer.firstPresentation(for: prefix.id, defaults: ShaderPreparation.defaults) else { return }
        Task { @MainActor in
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert])) == true else { return }
            guard scope.shouldSync(ShaderPreparation.syncs), offers[prefix.id] == offer,
                  AppModel.shared.prefix(prefix.id) == prefix else { return }
            let content = UNMutableNotificationContent()
            content.title = tr("shaderprep.notify_title", prefix.metadata.name)
            content.body = tr("shaderprep.notify_body", offer.fromName, "\(offer.pipelines)")
            content.categoryIdentifier = Self.category
            content.userInfo = ["prefix": prefix.id.uuidString, "mark": offer.mark]
            try? await center.add(UNNotificationRequest(identifier: "shader-lists-\(prefix.id.uuidString)", content: content, trigger: nil))
        }
    }

    func takeOffer(for prefixID: UUID, mark: String) {
        guard scope.shouldSync(ShaderPreparation.syncs), let offer = offers[prefixID], offer.mark == mark,
              let prefix = AppModel.shared.prefix(prefixID), !AppModel.shared.isRunning(prefix),
              let driver = driverBuild(for: prefix), let cloud = ShaderListSync.defaultCloudRoot() else { return }
        let sync = ShaderListSync(cloudRoot: cloud)
        let store = store(for: prefix)
        let game = sync.gameFolder(for: prefix)
        guard sync.offer(for: store, game: game, machine: ShaderPreparation.machineID, driver: driver) == offer else {
            offers[prefixID] = nil
            return
        }
        guard sync.take(offer, into: store, game: game) == offer.files.count else { return }
        offers[prefixID] = nil
        status = tr("shaderprep.status_taken", "\(offer.pipelines)", prefix.name)
    }

    // MARK: Explicit local DXMT selections

    /// A manual FEX clear removes the exact libraries that qualified this offer.
    func discardDXMTOffer(for id: UUID) {
        if listWork?.id == id {
            listWork?.task.cancel()
            listWork = nil
        }
        localOffers[id] = nil
    }

    private func dxmtTarget(_ id: UUID) -> (Prefix, WineRuntime)? {
        guard ShaderPreparation.prepares else { return nil }
        let model = AppModel.shared
        guard let prefix = model.prefix(id), !model.isRunning(prefix), model.busy[id] == nil, model.copies[id] == nil,
              let runtime = scope.localRuntime(for: prefix, localRoot: model.service.paths.prefixes, runtimeFor: model.runtime(for:))
        else { return nil }
        return (prefix, runtime)
    }

    /// Only explicit file selections enter this path. No folder discovery, automatic upload or
    /// fallback to KK. Taking rechecks both receipts, driver identity, owner and local libraries.
    func reviewDXMT(for id: UUID, files: [URL]) {
        runDXMT(for: id, taking: false) { prefix, runtime in
            try DarwinFEXShaderList.offer(for: prefix, runtime: runtime, files: files)
        }
    }

    func takeDXMT(_ list: DarwinFEXShaderList, for id: UUID) {
        guard localOffers[id] == list else { return }
        runDXMT(for: id, taking: true) { prefix, runtime in
            try list.take(for: prefix, runtime: runtime) ? list : nil
        }
    }

    private func runDXMT(for id: UUID, taking: Bool,
                         operation: @escaping @Sendable (Prefix, WineRuntime) throws -> DarwinFEXShaderList?) {
        guard listWork == nil, let (prefix, runtime) = dxmtTarget(id) else { return }
        localOffers[id] = nil
        let task = Task.detached(priority: .utility) {
            let list = try? operation(prefix, runtime)
            await MainActor.run {
                guard !Task.isCancelled else { return }
                self.listWork = nil
                guard let current = self.dxmtTarget(id), current.0 == prefix, current.1 == runtime else { return }
                guard let list else {
                    self.status = tr("shaderprep.offer", prefix.name, tr("drive.this_mac"), "0")
                    return
                }
                if taking {
                    self.status = tr("shaderprep.status_taken", "\(list.pipelines)", prefix.name)
                } else {
                    self.localOffers[id] = list
                }
            }
        }
        listWork = (id, task)
    }
}

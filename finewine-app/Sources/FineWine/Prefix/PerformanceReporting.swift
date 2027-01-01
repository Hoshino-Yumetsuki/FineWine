import AppKit
import Foundation
import Metal
import SwiftUI
import UserNotifications
import FineWineCore

/// The privacy-bounded payload shown to the user before a performance report is sent.
struct PerformanceReport: Codable, Equatable {
    let schemaVersion: Int
    let fineWineVersion: String
    let game: String
    let macModel: String
    let cpu: String
    let gpu: String
    let ramGB: Int
    let avgFps: Double?
    let graphicsDriver: String
    let d3dLevel: String
    let durationSeconds: Int

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, fineWineVersion, game, macModel, cpu, gpu, ramGB, avgFps,
             graphicsDriver, d3dLevel, durationSeconds
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(fineWineVersion, forKey: .fineWineVersion)
        try container.encode(game, forKey: .game)
        try container.encode(macModel, forKey: .macModel)
        try container.encode(cpu, forKey: .cpu)
        try container.encode(gpu, forKey: .gpu)
        try container.encode(ramGB, forKey: .ramGB)
        if let avgFps { try container.encode(avgFps, forKey: .avgFps) }
        else { try container.encodeNil(forKey: .avgFps) }
        try container.encode(graphicsDriver, forKey: .graphicsDriver)
        try container.encode(d3dLevel, forKey: .d3dLevel)
        try container.encode(durationSeconds, forKey: .durationSeconds)
    }

    var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self), let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }
}

enum PerformanceReportStore {
    private static let prefix = "FineWine.performance-report."

    static func load(for prefixID: UUID) -> PerformanceReport? {
        guard let data = UserDefaults.standard.data(forKey: key(prefixID)) else { return nil }
        return try? JSONDecoder().decode(PerformanceReport.self, from: data)
    }

    static func save(_ report: PerformanceReport, for prefixID: UUID) {
        guard let data = try? JSONEncoder().encode(report) else { return }
        UserDefaults.standard.set(data, forKey: key(prefixID))
    }

    private static func key(_ id: UUID) -> String { prefix + id.uuidString }
}

struct PerformanceMachineInfo {
    static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let value = String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unavailable"
    private let model = sysctlString("hw.model") ?? "unavailable"
    private let cpu = sysctlString("machdep.cpu.brand_string") ?? "unavailable"
    private let gpu = MTLCreateSystemDefaultDevice()?.name ?? "unavailable"
    private let ramGB = Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024))

    static func report(game: String, settings: PrefixSettings, durationSeconds: Int, avgFps: Double?) -> PerformanceReport {
        Self().makeReport(game: game, durationSeconds: durationSeconds,
                          backend: settings.graphicsBackend.displayName, avgFps: avgFps)
    }

    // The runner reports a launch, not its renderer, graphics API or guest presents.
    func fexReport(game: String, durationSeconds: Int) -> PerformanceReport {
        makeReport(game: game, durationSeconds: durationSeconds, backend: "unavailable", avgFps: nil)
    }

    private func makeReport(game: String, durationSeconds: Int, backend: String, avgFps: Double?) -> PerformanceReport {
        PerformanceReport(
            schemaVersion: 1,
            fineWineVersion: version,
            game: game,
            macModel: model,
            cpu: cpu,
            gpu: gpu,
            ramGB: ramGB,
            avgFps: avgFps,
            graphicsDriver: backend.isEmpty ? "unavailable" : backend,
            // The prefix setting tells us the configured renderer, but not the API actually
            // selected by the game at runtime. Do not infer D3D11 or D3D12 from that setting.
            d3dLevel: "unavailable",
            durationSeconds: durationSeconds
        )
    }
}

@MainActor
final class PerformanceCapture: ObservableObject {
    @Published private(set) var isCapturing = false
    @Published private(set) var remainingSeconds = 60
    @Published private(set) var lastDurationSeconds: Int?
    @Published private(set) var status: String?
    @Published private(set) var report: PerformanceReport?

    private var task: Task<Void, Never>?

    func restore(for prefixID: UUID) {
        report = PerformanceReportStore.load(for: prefixID)
    }

    func start(prefix: Prefix, settings: PrefixSettings, isGameRunning: @escaping () -> Bool) {
        guard !isCapturing else { return }
        task?.cancel()
        isCapturing = true
        remainingSeconds = 60
        lastDurationSeconds = nil
        status = nil
        report = nil
        let started = ContinuousClock.now
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            for second in stride(from: 60, through: 1, by: -1) {
                if Task.isCancelled { return }
                if !isGameRunning() {
                    await self.finish(prefix: prefix, settings: settings, started: started, reason: "The game closed before capture finished.")
                    return
                }
                self.remainingSeconds = second
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            await self.finish(prefix: prefix, settings: settings, started: started, reason: nil)
        }
    }

    func cancel() {
        guard isCapturing else { return }
        task?.cancel()
        task = nil
        isCapturing = false
        status = "Performance capture cancelled."
    }

    private func finish(prefix: Prefix, settings: PrefixSettings, started: ContinuousClock.Instant, reason: String?) async {
        guard isCapturing else { return }
        let elapsed = max(1, Int((ContinuousClock.now - started).components.seconds))
        let finished = PerformanceMachineInfo.report(game: prefix.metadata.name, settings: settings,
                                                     durationSeconds: elapsed, avgFps: nil)
        report = finished
        PerformanceReportStore.save(finished, for: prefix.id)
        lastDurationSeconds = elapsed
        isCapturing = false
        task = nil
        status = reason ?? "Performance collection completed. FPS was unavailable because no live present counter was exposed by this runtime."
        await notifyCompleted()
    }

    private func notifyCompleted() async {
        let center = UNUserNotificationCenter.current()
        guard (try? await center.requestAuthorization(options: [.alert])) == true else { return }
        let content = UNMutableNotificationContent()
        content.title = "Performance collection complete"
        content.body = "Return to FineWine to review the performance report."
        try? await center.add(UNNotificationRequest(identifier: "finewine-performance-complete",
                                                     content: content, trigger: nil))
    }
}

struct PerformanceReportingCard: View {
    @EnvironmentObject private var model: AppModel
    let prefix: Prefix
    let settings: PrefixSettings
    @StateObject private var capture = PerformanceCapture()
    @State private var showingReport = false
    @State private var sendError: String?

    var body: some View {
        Card(title: "Performance reporting", symbol: "chart.line.uptrend.xyaxis",
             footnote: "Record about 1 minute of gameplay for performance reporting on the site.") {
            VStack(alignment: .leading, spacing: 10) {
                Text("We collect the Apple machine model, CPU, GPU, RAM, measured FPS when the runtime exposes it, graphics driver, and Direct3D level. No usernames, paths, serial numbers, or device IDs are collected.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if capture.isCapturing {
                    HStack {
                        ProgressView(value: Double(60 - capture.remainingSeconds), total: 60)
                        Text("\(capture.remainingSeconds)s remaining")
                            .monospacedDigit().frame(width: 100, alignment: .trailing)
                        Button("Cancel", role: .cancel, action: capture.cancel)
                    }
                } else if let report = capture.report {
                    HStack {
                        Label("Collection complete", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        Spacer()
                        Button("Record again") {
                            capture.start(prefix: prefix, settings: settings) { model.isRunning(prefix) }
                        }
                        .fwButton()
                        .disabled(!model.isRunning(prefix))
                        Button("Report performance") { showingReport = true }
                            .fwProminentButton()
                    }
                    if let duration = capture.lastDurationSeconds {
                        Text("Captured \(duration) seconds.").font(.caption).foregroundStyle(.secondary)
                    }
                    if report.avgFps == nil {
                        Text("FPS is unavailable for this runtime and will not be sent as a guessed value.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Button("Record ~1 minute of gameplay") {
                        capture.start(prefix: prefix, settings: settings) { model.isRunning(prefix) }
                    }
                    .fwProminentButton()
                    .disabled(!model.isRunning(prefix))
                    if !model.isRunning(prefix) {
                        Text("Start the game first, then begin the recording.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }

                if let status = capture.status {
                    Text(status).font(.caption).foregroundStyle(.secondary)
                }
                if let sendError {
                    Label(sendError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
        }
        .onAppear { capture.restore(for: prefix.id) }
        .sheet(isPresented: $showingReport) {
            if let report = capture.report {
                PerformanceReportSheet(report: report) { result in
                    if case .failure(let error) = result { sendError = error.localizedDescription }
                    else { showingReport = false; sendError = nil }
                }
            }
        }
    }
}

struct PerformanceReportSheet: View {
    let report: PerformanceReport
    let completion: (Result<Void, Error>) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var submitting = false
    @State private var submissionError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Report performance").font(.title2.weight(.semibold))
            Text("This is the exact data that would be submitted to the FineWine performance registry. Nothing is sent until you press Submit.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: .constant(report.json))
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 300).border(.quaternary)
            if let submissionError {
                Label(submissionError, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }
                Spacer()
                Button("Submit") { submit() }
                    .fwProminentButton()
                    .disabled(submitting || PerformanceReporting.endpoint == nil)
            }
        }
        .padding(20).frame(width: 620, height: 500)
    }

    private func submit() {
        guard let endpoint = PerformanceReporting.endpoint else {
            submissionError = PerformanceReportingError.endpointUnavailable.localizedDescription
            completion(.failure(PerformanceReportingError.endpointUnavailable))
            return
        }
        submitting = true
        submissionError = nil
        Task {
            do {
                try await PerformanceReporting.send(report, to: endpoint)
                await MainActor.run { completion(.success(())); dismiss() }
            } catch {
                await MainActor.run {
                    submitting = false
                    submissionError = error.localizedDescription
                    completion(.failure(error))
                }
            }
        }
    }
}

enum PerformanceReportingError: LocalizedError {
    case endpointUnavailable
    case server(String)

    var errorDescription: String? {
        switch self {
        case .endpointUnavailable: return "The performance registry endpoint has not been configured yet."
        case .server(let message): return message
        }
    }
}

enum PerformanceReporting {
    static let endpoint = URL(string: "https://finewine-compatibility-api.zhouryan16.workers.dev/submitReport")

    static func send(_ report: PerformanceReport, to endpoint: URL) async throws {
        let body = try JSONEncoder().encode(report)
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse, response.statusCode == 201 else {
            throw PerformanceReportingError.server("The performance registry rejected the report.")
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["status"] as? String == "approved" else {
            throw PerformanceReportingError.server("The performance registry returned an unexpected response.")
        }
    }
}

// MARK: - FEX x64 runner observations

/// Do not retain a prefix's settings, program list or name in a report. The runner
/// verifies its owner binding; also check that the selected folder still has our ID.
struct FEXPerformanceTarget: Equatable, Sendable {
    let id: UUID
    let directory: URL
    let runtime: WineRuntime
    private let runnerTarget: String

    init?(_ prefix: Prefix, runtime: WineRuntime?) {
        guard FEXProgramDraft.supports(prefix.metadata), let target = prefix.metadata.runnerTarget,
              prefix.directory.isFileURL, [nil, "", "localhost"].contains(prefix.directory.host),
              !prefix.directory.path.utf8.contains(0), !prefix.directory.pathComponents.contains(".."),
              let runtime, runtime.isRunner, runtime.id == RuntimeStore.fexRunnerID else { return nil }
        id = prefix.id
        directory = prefix.directory
        runnerTarget = target
        self.runtime = runtime
    }

    private struct Identity: Decodable {
        let id: UUID
        let runtimeID: String
        let runnerTarget: String
    }

    private func matchesSavedPrefix() -> Bool {
        // Match the two system aliases and metadata bound used by DarwinFEXHealth.
        let path = directory.appendingPathComponent(PrefixStore.metadataName).path
        let local = path.hasPrefix("/tmp/") || path.hasPrefix("/var/") ? "/private" + path : path
        let fd = open(local, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return false }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == getuid(), info.st_mode & 0o022 == 0, info.st_size > 0, info.st_size <= 16 << 20,
              let data = try? file.read(upToCount: Int(info.st_size) + 1), data.count == info.st_size,
              let saved = try? JSONDecoder().decode(Identity.self, from: data) else { return false }
        return saved.id == id && saved.runtimeID == RuntimeStore.fexRunnerID && saved.runnerTarget == runnerTarget
    }

    /// Empty is distinct from a failed query or an ambiguous/malformed session.
    /// `running` is available even without a display, debug logging or live MetalFX.
    func session() async throws -> UUID? {
        try await Task.detached(priority: .utility) {
            guard matchesSavedPrefix(), runtime.isUsable, runtime.runnerHello?.isDarwinFEX == true,
                  let client = runtime.runnerClient else { throw Unverified() }
            let running = try client.running(prefix: directory)
            guard matchesSavedPrefix() else { throw Unverified() }
            return try Self.session(in: running)
        }.value
    }

    struct Unverified: Error {}

    static func session(in running: [RunnerClient.RunningLaunch]) throws -> UUID? {
        guard !running.isEmpty else { return nil }
        guard running.count == 1, let id = UUID(uuidString: running[0].launch),
              id.uuidString.lowercased() == running[0].launch, id.uuid.6 >> 4 == 4,
              id.uuid.8 & 0xc0 == 0x80 else { throw Unverified() }
        return id
    }
}

/// A review belongs to one observed launch and lives only while its card is open.
/// Never restore the Wine defaults entry, consult a previous result file, or use
/// the launcher PID, a display capability or a log line as a guest measurement.
@MainActor
final class FEXPerformanceCapture: ObservableObject {
    typealias Target = FEXPerformanceTarget
    enum Phase: Equatable {
        case idle, observing(Int), notRunning, unverified, review, sending, failed, sent
    }

    private struct Observation {
        let target: Target
        let session: UUID
        let seconds: Int
        let ended: Bool
        let machine = PerformanceMachineInfo()
    }

    @Published private(set) var phase = Phase.idle
    @Published var title = "" { didSet { consent = false } }
    @Published var consent = false
    private var observation: Observation?
    private var task: Task<Void, Never>?
    private let lookup: (Target) async throws -> UUID?
    private let now: () -> SuspendingClock.Instant
    private let pause: () async throws -> Void
    private let send: (PerformanceReport, URL) async throws -> Void

    init(lookup: @escaping (Target) async throws -> UUID? = { try await $0.session() },
         now: @escaping () -> SuspendingClock.Instant = { .now },
         pause: @escaping () async throws -> Void = { try await Task.sleep(for: .seconds(1)) },
         send: @escaping (PerformanceReport, URL) async throws -> Void = PerformanceReporting.send) {
        self.lookup = lookup
        self.now = now
        self.pause = pause
        self.send = send
    }

    /// Only a deliberately entered public title can replace the anonymous preview.
    /// No automatic fallback to a launch name, executable, path or prefix label.
    static func publicTitle(_ input: String) -> String? {
        let allowed = CharacterSet.alphanumerics.union(.nonBaseCharacters)
            .union(CharacterSet(charactersIn: " -–—_+&'’()!"))
        guard input.utf8.count <= 128 else { return nil }
        let name = input.trimmingCharacters(in: .whitespaces)
        guard name.rangeOfCharacter(from: .letters) != nil,
              name.unicodeScalars.allSatisfy(allowed.contains), UUID(uuidString: name) == nil else { return nil }
        return name
    }

    var report: PerformanceReport? {
        observation.map { $0.machine.fexReport(game: Self.publicTitle(title) ?? "unavailable", durationSeconds: $0.seconds) }
    }
    var ended: Bool { observation?.ended == true }
    var canSubmit: Bool {
        (phase == .review || phase == .failed) && consent && Self.publicTitle(title) != nil && PerformanceReporting.endpoint != nil
    }

    func reset() {
        task?.cancel()
        task = nil
        observation = nil
        title = ""
        phase = .idle
    }

    @discardableResult
    func start(_ target: Target) -> Task<Void, Never>? {
        guard task == nil else { return nil }
        reset()
        phase = .observing(0)
        let work = Task { @MainActor in
            defer { if !Task.isCancelled { task = nil } }
            do {
                try Task.checkCancellation()
                let initial = try await lookup(target)
                try Task.checkCancellation()
                guard let initial else { phase = .notRunning; return }
                let start = now()
                var seconds = 0
                while seconds < 60 {
                    try await pause()
                    try Task.checkCancellation()
                    let current = try await lookup(target)
                    try Task.checkCancellation()
                    // A disappearing launch only bounds the observation. It proves
                    // neither successful gameplay nor a particular guest exit code.
                    guard let current else { break }
                    guard current == initial else { throw Target.Unverified() }
                    seconds = min(60, Int(start.duration(to: now()).components.seconds))
                    phase = .observing(seconds)
                }
                guard seconds > 0 else { throw Target.Unverified() }
                observation = Observation(target: target, session: initial, seconds: seconds, ended: seconds < 60)
                phase = .review
            } catch {
                if !Task.isCancelled { phase = .unverified }
            }
        }
        task = work
        return work
    }

    @discardableResult
    func submit(_ target: Target) -> Task<Void, Never>? {
        guard task == nil, canSubmit, let snapshot = observation, snapshot.target == target,
              let report, let endpoint = PerformanceReporting.endpoint else { return nil }
        consent = false
        phase = .sending
        let work = Task { @MainActor in
            defer { if !Task.isCancelled { task = nil } }
            do {
                // A finished launch remains reviewable, but never reassign its
                // measurements or consent to a new session in the same prefix.
                try Task.checkCancellation()
                let current = try await lookup(target)
                try Task.checkCancellation()
                guard self.report == report, current == nil || (!snapshot.ended && current == snapshot.session)
                else { throw Target.Unverified() }
            } catch {
                guard !Task.isCancelled else { return }
                observation = nil
                title = ""
                phase = .unverified
                return
            }
            do {
                try await send(report, endpoint)
                guard !Task.isCancelled else { return }
                observation = nil
                title = ""
                phase = .sent
            } catch {
                if !Task.isCancelled { phase = .failed }
            }
        }
        task = work
        return work
    }
}

struct FEXPerformanceReportingCard: View {
    @EnvironmentObject private var model: AppModel
    let prefix: Prefix

    var body: some View {
        // A picker draft is not a saved FEX prefix. Reject ambiguous IDs, too.
        let matches = model.prefixes.filter { $0.id == prefix.id }
        if FEXProgramDraft.supports(prefix.metadata), matches.count == 1, let saved = matches.first,
           saved.directory == prefix.directory,
           let target = FEXPerformanceTarget(saved, runtime: model.runtime(for: saved)) {
            FEXPerformancePanel(target: target, launches: model.running[prefix.id] ?? [])
                .id(prefix.id)
        }
    }
}

private struct FEXPerformancePanel: View {
    let target: FEXPerformanceTarget
    let launches: Set<Int32>
    @ObservedObject private var l10n = LanguageManager.shared
    @StateObject private var capture = FEXPerformanceCapture()

    var body: some View {
        Card(title: l10n.tr("runner.fex.report_title"), symbol: "chart.line.uptrend.xyaxis") {
            Text(l10n.tr("runner.fex.report_scope"))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            switch capture.phase {
            case .observing(let seconds):
                HStack {
                    ProgressView(value: Double(seconds), total: 60)
                    Text(Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond(padMinuteToLength: 1))))
                        .monospacedDigit()
                    Button(l10n.tr("app.cancel"), role: .cancel, action: capture.reset)
                }
            case .review, .sending, .failed:
                if let report = capture.report { preview(report) }
            case .idle, .notRunning, .unverified, .sent:
                if capture.phase == .notRunning {
                    Text(l10n.tr("error.hang_snapshot_not_running"))
                } else if capture.phase == .unverified {
                    Label(l10n.tr("runner.fex.report_unverified"), systemImage: "exclamationmark.triangle")
                } else if capture.phase == .sent {
                    Label(l10n.tr("runner.fex.report_sent"), systemImage: "checkmark.circle")
                }
                Button(l10n.tr("runner.fex.report_start")) { capture.start(target) }.fwProminentButton()
            }
        }
        .onDisappear { capture.reset() }
        .onChange(of: target) { _, _ in capture.reset() }
        .onChange(of: launches) { old, new in
            // A local relaunch invalidates a preview, but a PID disappearing
            // does not establish that the runner session ended.
            if !new.isSubset(of: old), capture.report != nil { capture.reset() }
        }
    }

    @ViewBuilder private func preview(_ report: PerformanceReport) -> some View {
        let disclosure = l10n.tr("runner.fex.report_consent")
        if capture.ended { Text(l10n.tr("runner.fex.report_ended")).foregroundStyle(.secondary) }
        TextField(l10n.tr("runner.fex.report_game"), text: $capture.title)
            .disabled(capture.phase == .sending)
        Toggle(disclosure, isOn: $capture.consent)
            .disabled(capture.phase == .sending || FEXPerformanceCapture.publicTitle(capture.title) == nil ||
                      disclosure == "runner.fex.report_consent")
        ScrollView {
            Text(verbatim: report.json).font(.system(.callout, design: .monospaced))
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        .environment(\.layoutDirection, .leftToRight)
        .frame(height: 230).border(.quaternary)
        if capture.phase == .failed {
            Label(l10n.tr("runner.fex.report_failed"), systemImage: "exclamationmark.triangle")
        }
        HStack {
            Button(l10n.tr("app.cancel"), role: .cancel, action: capture.reset)
            Spacer()
            if capture.phase == .sending { ProgressView().controlSize(.small) }
            Button(l10n.tr("runner.fex.report_submit")) { capture.submit(target) }
                .fwProminentButton().disabled(!capture.canSubmit)
        }
    }
}

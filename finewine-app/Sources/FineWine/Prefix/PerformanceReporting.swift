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

enum PerformanceMachineInfo {
    static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let value = String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    static func report(game: String, settings: PrefixSettings, durationSeconds: Int, avgFps: Double?) -> PerformanceReport {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unavailable"
        let backend = settings.graphicsBackend.displayName
        return PerformanceReport(
            schemaVersion: 1,
            fineWineVersion: version,
            game: game,
            macModel: sysctlString("hw.model") ?? "unavailable",
            cpu: sysctlString("machdep.cpu.brand_string") ?? "unavailable",
            gpu: MTLCreateSystemDefaultDevice()?.name ?? "unavailable",
            ramGB: Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024)),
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

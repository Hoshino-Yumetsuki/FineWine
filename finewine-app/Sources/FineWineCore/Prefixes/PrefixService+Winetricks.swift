import CryptoKit
import Foundation

extension PrefixService {
    private static let winetricksRelease = "20260125"
    private static let winetricksSHA256 = "431f82fc74000e6c864409f1d8fb495d696c03928808e3e8acffc45179312a7b"

    private var winetricksDirectory: URL { paths.root.appendingPathComponent("Winetricks", isDirectory: true) }

    /// Check the cached script again before execution, not just when the sheet opens.
    private func winetricksScript() async throws -> (file: URL, data: Data) {
        let file = winetricksDirectory.appendingPathComponent("\(Self.winetricksRelease)/winetricks")
        func verified(_ data: Data) -> Bool {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == Self.winetricksSHA256
        }
        if let data = try? Data(contentsOf: file), verified(data) { return (file, data) }
        let url = URL(string: "https://raw.githubusercontent.com/Winetricks/winetricks/\(Self.winetricksRelease)/src/winetricks")!
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw FineWineError(tr("update.err_download_status", http.statusCode))
        }
        guard verified(data) else { throw FineWineError(tr("update.err_checksum", "Winetricks")) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        return (file, data)
    }

    /// A sheet may outlive a restore, move or runtime change. Check the directory
    /// before even looking for the script, and again after the suspension point.
    private func currentWineWinetricksPrefix(_ prefix: Prefix) throws -> Prefix {
        guard !prefix.metadata.looksLikeRunnerPrefix,
              let current = prefixes.load(directory: prefix.directory), current.id == prefix.id,
              current.metadata.runtimeID == prefix.metadata.runtimeID,
              !current.metadata.looksLikeRunnerPrefix, !isOnRunner(current) else {
            throw FineWineError(tr("winetricks.unavailable"))
        }
        return current
    }

    public func winetricksCatalog(in prefix: Prefix) async throws -> WinetricksCatalog {
        if prefix.isFEXMetadataPrefix {
            let catalog = try fexWinetricksSetup(for: prefix).catalog
            return await catalog.refreshed(in: prefix)
        }
        _ = try currentWineWinetricksPrefix(prefix)
        let script = try await winetricksScript()
        let current = try currentWineWinetricksPrefix(prefix)
        return WinetricksCatalog(script: String(decoding: script.data, as: UTF8.self), prefix: current)
    }

    func winetricksPlan(_ names: Set<String>, in prefix: Prefix, catalog: WinetricksCatalog, script: URL) throws -> LaunchPlan {
        guard !catalog.offlineSettings else { throw FineWineError(tr("winetricks.unavailable")) }
        let verbs = try catalog.selection(names).map(\.id)
        let planner = try planner(for: currentWineWinetricksPrefix(prefix))
        let runtime = planner.runtime
        guard let wine = runtime.wineBinary else { throw FineWineError(tr("error.runtime_no_wine", runtime.name)) }
        guard let server = runtime.wineserverBinary else { throw FineWineError(tr("error.runtime_no_wineserver", runtime.name)) }
        let bins = [runtime.binDirectory, runtimes.bundledRoot?.appendingPathComponent("bin"),
                    Bundle.main.resourceURL?.appendingPathComponent("Winetricks/bin")].compactMap { $0 }
        guard let tools = bins.first(where: { FileManager.default.isExecutableFile(atPath: $0.appendingPathComponent("cabextract").path) }) else {
            throw FineWineError(tr("runtime_problem.named_missing", "cabextract"))
        }
        var env = planner.environment()
        if tools != runtime.binDirectory { env["PATH"] = tools.path + ":" + (env["PATH"] ?? "/usr/bin:/bin") }
        env["WINEPREFIX"] = prefix.directory.path
        env["WINE"] = wine.path
        env["WINE_BIN"] = wine.path
        env["WINESERVER"] = server.path
        env["WINESERVER_BIN"] = server.path
        // macOS strips DYLD_* from /bin/sh; Winetricks restores it for Wine from this variable.
        env["WINETRICKS_FALLBACK_LIBRARY_PATH"] = env["DYLD_FALLBACK_LIBRARY_PATH"]
        env["WINETRICKS_LATEST_VERSION_CHECK"] = "disabled"
        env["XDG_CONFIG_HOME"] = winetricksDirectory.appendingPathComponent("config").path
        env["XDG_DATA_HOME"] = winetricksDirectory.appendingPathComponent("data").path
        env["W_CACHE"] = winetricksDirectory.appendingPathComponent("cache").path
        return LaunchPlan(executable: URL(fileURLWithPath: "/bin/sh"),
                          arguments: [script.path, "-q", "--optout", "--no-isolate"] + verbs,
                          environment: env, workingDirectory: prefix.directory,
                          notes: ["Winetricks \(Self.winetricksRelease) — \(prefix.name): \(verbs.joined(separator: " "))"])
    }

    public func installWinetricks(_ names: Set<String>, in prefix: Prefix, log: URL) async throws {
        if prefix.isFEXMetadataPrefix {
            return try await installFEXWinetricks(names, in: prefix, log: log, caches: DarwinFEXShaderCaches())
        }
        _ = try currentWineWinetricksPrefix(prefix)
        let script = try await winetricksScript()
        let current = try currentWineWinetricksPrefix(prefix)
        let catalog = WinetricksCatalog(script: String(decoding: script.data, as: UTF8.self), prefix: current)
        let plan = try winetricksPlan(names, in: current, catalog: catalog, script: script.file)
        wineAheadGate.hold(current.id)
        defer { wineAheadGate.release(current.id) }
        guard endWineStartedAhead(in: current) else { throw FineWineError(tr("winetricks.running")) }
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            do {
                _ = try runner.start(plan, logFile: log) { continuation.resume(returning: $0) }
            } catch {
                continuation.resume(throwing: error)
            }
        }
        guard status == 0 else { throw FineWineError(tr("error.step_failed", "Winetricks", Int(status))) }
    }
}

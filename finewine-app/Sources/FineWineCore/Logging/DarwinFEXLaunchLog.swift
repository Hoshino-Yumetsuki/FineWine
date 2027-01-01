// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// An optional, bounded companion to the ordinary runner log. The raw stream stays in
/// that log; the attachment never stores a line, command, path, identifier or environment.
public final class DarwinFEXLaunchLog: @unchecked Sendable {
    private static let filename = "fex-session.log"
    private static let signature = "FineWine Darwin FEX session v1\n"
    private let directory: URL
    private let filename: String
    private let enabled: Bool
    private let limit: Int?
    private let lock = NSLock()
    private var finished = false
    private var counts: [String: Int] = [:]

    public init?(prefix: Prefix, log: URL, logsRoot: URL, limit: @autoclosure () -> LaunchLogLimit? = LaunchLogLimit()) {
        let parent = logsRoot.appendingPathComponent(prefix.directory.lastPathComponent, isDirectory: true)
        guard FEXProgramDraft.supports(prefix.metadata), log.isFileURL, logsRoot.isFileURL,
              !log.lastPathComponent.utf8.contains(0), !log.lastPathComponent.contains("/"),
              LogCollector.isLaunchLogName(log.lastPathComponent),
              log.deletingLastPathComponent().standardizedFileURL.path == parent.standardizedFileURL.path else { return nil }
        directory = parent
        filename = log.lastPathComponent
        enabled = prefix.metadata.settings.debugLogging
        self.limit = limit()?.bytes
    }

    /// Instead of logging the runner executable path and its untrusted arguments.
    public static func header(for command: String?) -> String {
        let verb = command.flatMap { ["launch", "run-file", "tool"].contains($0) ? $0 : nil } ?? "request"
        return "FineWine: Darwin FEX x64 \(verb)"
    }

    public var notes: [String] {
        enabled ? ["FineWine: debug logging is on; Darwin FEX session counters enabled"] : []
    }

    /// Called from the existing stderr reader, never from an additional pipe or a guest.
    /// Prefix matches are diagnostic observations only, not proof of an exception or frame.
    public func record(_ line: String) {
        guard enabled else { return }
        let start = line.prefix(160)
        let category: String
        if start.hasPrefix("[FEXCore E] NoExec instruction") { category = "core.noexec" }
        else if start.hasPrefix("[FEXCore E]") { category = "core.error" }
        else if start.hasPrefix("[fexdarwin]") { category = "engine" }
        else if start.hasPrefix("lkd:") { category = "lkd" }
        else if start.hasPrefix("wsd:") { category = "display" }
        else if start.hasPrefix("neptune unixlib wsi (wsd): alive:") { category = "wsi.heartbeat" }
        else if start.hasPrefix("neptune unixlib wsi") { category = "wsi" }
        else if start.hasPrefix("warn:") || start.hasPrefix("err:") { category = "layer.warning_or_error" }
        else if start.contains(":err:") { category = "wine.error" }
        else if start.contains(":warn:") { category = "wine.warning" }
        else { category = "other" }
        lock.lock(); defer { lock.unlock() }
        if !finished { counts[category, default: 0] += 1 }
    }

    /// Call once after RunnerClient has drained stderr and closed the main log. Diagnostics
    /// must never replace a launch outcome or make an otherwise successful start fail.
    public func finish(_ outcome: RunnerOutcome) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let totals = counts
        lock.unlock()
        guard let parent = try? DarwinFEXLocalDirectory(directory) else { return }
        let main = openat(parent.fd, filename, O_RDWR | O_APPEND | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard main >= 0 else { return }
        defer { close(main) }
        var info = stat()
        guard fstat(main, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o022 == 0, info.st_nlink == 1 else { return }
        let file = FileHandle(fileDescriptor: main)
        if enabled {
            var text = Self.signature + "runner.status=\(outcome.status)\n"
            switch outcome.kind {
            case .exited(let code):
                // With no result, RunnerOutcome can fall back to the wrapper's low byte.
                // Do not record that as a guest exit or trust arbitrary stderr as a result.
                guard outcome.result?.status == "exited" else {
                    text += "outcome=unconfirmed\n"
                    break
                }
                let status = code.map(String.init) ?? "unknown"
                text += "outcome=exited\nguest.exit=\(status)\n"
                try? file.write(contentsOf: Data("\n\(PrefixService.debugLoggingExitLine) \(status)\n".utf8))
            case .terminated(let forced): text += forced ? "outcome=forced\n" : "outcome=terminated\n"
            case .failed: text += "outcome=failed\n"
            }
            for name in totals.keys.sorted() { text += "\(name)=\(totals[name]!)\n" }
            let data = Data(text.utf8)
            let folder = String(filename.dropLast(4)) + " debug"
            if data.count <= min(limit ?? 4096, 4096),
               let debug = try? parent.directory(folder, create: true),
               (try? debug.create(Self.filename, data: data)) != nil {
                Self.retainRecent(in: parent, keeping: folder)
            }
        }
        if let limit { try? Self.shorten(file, limit: limit) }
    }

    // The app-wide sweep is periodic. Bound even a short, noisy run that ends between
    // sweeps. Match LaunchLogLimit's head/tail policy without walking unrelated prefixes.
    private static func shorten(_ file: FileHandle, limit: Int) throws {
        let end = try file.seekToEnd()
        guard limit >= 256, end > UInt64(limit) else { return }
        let length = min(limit / 10, 128 * 1024)
        try file.seek(toOffset: end - UInt64(length))
        guard let tail = try file.read(upToCount: length), tail.count == length else { return }
        try file.truncate(atOffset: UInt64(limit / 2))
        try file.write(contentsOf: Data("\nFineWine: this log passed its size limit, so its middle was removed here\n".utf8) + tail)
    }

    /// Keep only our own attachments in the standard debug folder convention. Never
    /// recursively remove another logger's directory, or follow a renamed folder.
    private static func retainRecent(in parent: DarwinFEXLocalDirectory, keeping: String) {
        let copy = dup(parent.fd)
        guard copy >= 0 else { return }
        guard let entries = fdopendir(copy) else { close(copy); return }
        defer { closedir(entries) }
        var folders: [String] = []
        while let entry = readdir(entries) {
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(bytes: $0.prefix(length), encoding: .utf8) }
            guard let name, name != keeping, name.hasSuffix(" debug"), LogCollector.stamp(inName: name) != nil else { continue }
            folders.append(name)
        }
        var left = PrefixService.debugLogFoldersKept - 1
        for name in folders.sorted(by: >) {
            guard let dir = try? parent.directory(name), let data = try? dir.read(filename, limit: 4096),
                  data.starts(with: signature.utf8) else { continue }
            if left > 0 { left -= 1; continue }
            if unlinkat(dir.fd, filename, 0) == 0 { _ = unlinkat(parent.fd, name, AT_REMOVEDIR) }
        }
    }
}

extension DarwinFEXLaunchLog {
    /// Only the combined stream goes to a user-selected file. Never create a
    /// result, attachment directory or pruning policy next to that file.
    static func openCommandOutput(_ url: URL, prefix: URL, runner: URL, result: URL) throws -> FileHandle {
        let path = try DarwinFEXLocalDirectory.path(url)
        let forbidden = try [prefix, runner].map { try DarwinFEXLocalDirectory.path($0).lowercased() + "/" }
        let lower = path.lowercased()
        guard !url.hasDirectoryPath, !forbidden.contains(where: lower.hasPrefix),
              lower != (try DarwinFEXLocalDirectory.path(result)).lowercased(),
              !lower.hasSuffix(".result.json"), !lower.contains("/library/application support/finewine-fex-darwin/"),
              !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw FineWineError(tr("command.invalid"))
        }
        // The save panel may have confirmed replacing an ordinary log. Validate
        // the opened file before truncation: a pipe, alias or second hard link
        // must not redirect output, block the UI or damage another document.
        let flags = O_WRONLY | O_CLOEXEC | O_NONBLOCK | O_APPEND | O_NOFOLLOW_ANY
        var fd = open(path, flags | O_CREAT | O_EXCL, 0o600)
        if fd < 0 && errno == EEXIST && ["log", "txt"].contains(url.pathExtension.lowercased()) {
            fd = open(path, flags)
        }
        guard fd >= 0 else { throw FineWineError(tr("error.step_failed", url.lastPathComponent, Int(errno))) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == getuid(), info.st_mode & 0o111 == 0,
              flock(fd, LOCK_EX | LOCK_NB) == 0, fchmod(fd, 0o600) == 0, ftruncate(fd, 0) == 0 else {
            close(fd)
            throw FineWineError(tr("command.invalid"))
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
}

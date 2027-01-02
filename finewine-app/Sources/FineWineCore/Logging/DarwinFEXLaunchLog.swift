// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// An optional, bounded companion to the ordinary runner log. The raw stream stays in
/// that log; the attachment never stores a line, command, path, identifier or environment.
public final class DarwinFEXLaunchLog: @unchecked Sendable {
    private static let filename = "fex-session.log"
    private static let signature = "FineWine Darwin FEX session v1\n"
    private static let attachmentLimit = 4096
    private let directory: URL
    private let filename: String
    private let enabled: Bool
    private let limit: Int?
    private let lock = NSLock()
    private var finished = false
    private var summary = StderrSummary()
    private var timeline: FEXLayerTimeline?
    private var attemptedTimeline = false
    private var folder: String { String(filename.dropLast(4)) + " debug" }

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
        enabled ? ["FineWine: debug logging is on; Darwin FEX layer event logs and summary enabled"] : []
    }

    /// Called from the existing stderr reader, never from an additional pipe or a guest.
    /// Prefix matches are diagnostic observations only, not proof of an exception or frame.
    public func record(_ line: String) {
        guard enabled else { return }
        let observation = StderrSummary.classify(line)
        lock.lock(); defer { lock.unlock() }
        guard !finished else { return }
        summary.add(observation)
        guard let layer = FEXLayerTimeline.layer(for: observation) else { return }
        if !attemptedTimeline {
            attemptedTimeline = true
            // The primary log has been opened by RunnerClient before any line arrives.
            // A missing/unsafe main file or a pre-existing folder must not gain a writer.
            if let parent = try? DarwinFEXLocalDirectory(directory), let file = openPrimary(in: parent) {
                defer { close(file) }
                timeline = FEXLayerTimeline(parent: parent, folder: folder, limit: limit)
            }
        }
        timeline?.record(layer, line: summary.lines, observation: observation)
    }

    /// Call once after RunnerClient has drained stderr and closed the main log. Diagnostics
    /// must never replace a launch outcome or make an otherwise successful start fail.
    public func finish(_ outcome: RunnerOutcome) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let snapshot = summary
        let events = timeline
        timeline = nil
        lock.unlock()
        events?.finish()
        guard let parent = try? DarwinFEXLocalDirectory(directory), let main = openPrimary(in: parent) else { return }
        defer { close(main) }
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
            let budget = min(limit ?? Self.attachmentLimit, Self.attachmentLimit)
            if let data = snapshot.attachment(header: text, budget: budget),
               let debug = try? parent.directory(folder, create: events == nil),
               events?.matches(debug) != false, (try? debug.create(Self.filename, data: data)) != nil {
                Self.retainRecent(in: parent, keeping: folder)
            }
        }
        if let limit { try? Self.shorten(file, limit: limit) }
    }

    private func openPrimary(in parent: DarwinFEXLocalDirectory) -> Int32? {
        let fd = openat(parent.fd, filename, O_RDWR | O_APPEND | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o022 == 0, info.st_nlink == 1 else { close(fd); return nil }
        return fd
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
            guard let dir = try? parent.directory(name), let data = try? dir.read(filename, limit: attachmentLimit),
                  data.starts(with: signature.utf8) else { continue }
            if left > 0 { left -= 1; continue }
            if unlinkat(dir.fd, filename, 0) == 0 {
                FEXLayerTimeline.prune(in: dir)
                _ = unlinkat(parent.fd, name, AT_REMOVEDIR)
            }
        }
    }
}

/// One bounded record per observed event kind, not per process, window or input line.
/// First/last are one-based positions in this launch's stderr reader, not timestamps
/// or offsets into the combined log. No input strings or numbers survive classification.
private struct StderrSummary {
    enum Counter: String {
        case display, engine, lkd, wsi, other
        case noexec = "core.noexec", coreError = "core.error", coreAssert = "core.assert"
        case archive = "dxmt.archive", heartbeat = "wsi.heartbeat", warningOrError = "layer.warning_or_error"
        case error = "wine.error", warning = "wine.warning", fixme = "wine.fixme", trace = "wine.trace"
    }

    enum Event: String, CaseIterable {
        case listening = "wsd.listening", metalFailed = "wsd.metal_failed", hello = "wsd.client_hello"
        case shown = "wsd.window_shown", frames = "wsd.frames_reported"
        case stalled = "wsd.frames_stalled", resumed = "wsd.frames_resumed"
        case requestFailed = "wsd.request_failed", backlog = "wsd.backlog_drop", disconnected = "wsd.disconnected"
        case archiveEnabled = "dxmt.archive_enabled", lookupHit = "dxmt.lookup_hit", wrote = "dxmt.archive_written"
        case incompatible = "dxmt.incompatible_chunk", serializeFailed = "dxmt.serialize_failed"
        case reportHits = "dxmt.report_with_hits", reportMisses = "dxmt.report_misses_only"
        case adapterWarning = "dxmt.adapter_warning", deviceError = "dxmt.device_error", fenceError = "dxmt.shared_fence_error"
        case d3d11 = "neptune.swapchain_d3d11", d3d12 = "neptune.swapchain_d3d12"
        case wsiReady = "neptune.wsi_ready", heartbeat = "neptune.heartbeat", driverMissing = "neptune.driver_unavailable"
        case noWindow = "neptune.no_window", noSwapchain = "neptune.no_free_swapchain", attachFailed = "neptune.attach_failed"
        case fenceTimeout = "neptune.fence_timeout", ignored = "neptune.present_ignored"
        case noShown = "neptune.report_zero_shown", someShown = "neptune.report_with_shown"
        case noexec = "fexcore.noexec", coreError = "fexcore.error", coreAssert = "fexcore.assert"
        case initFailed = "fexdarwin.init_failed", fatal = "fexdarwin.fatal"
        case syscall = "lkd.unimplemented_syscall", signalExit = "lkd.signal_exit", execFailed = "lkd.exec_failed"
        case memoryFailed = "lkd.reserve_failed", socketIO = "lkd.unsupported_socket_ioctl", bug = "lkd.bug"
        case dllLoaded = "wine.dll_loaded", importError = "wine.import_error", loaderError = "wine.loader_error"
        case sehError = "wine.seh_error", error = "wine.other_error", warning = "wine.warning", fixme = "wine.fixme"
    }

    typealias Observation = (counter: Counter, event: Event?)
    private struct Occurrences {
        let first: Int
        var last: Int
        var count = 0
    }

    private(set) var lines = 0
    private var counters: [Counter: Int] = [:]
    private var events: [Event: Occurrences] = [:]

    mutating func add(_ observation: Observation) {
        guard lines < Int.max else { return }
        lines += 1
        counters[observation.counter, default: 0] += 1
        guard let event = observation.event else { return }
        var entry = events[event] ?? Occurrences(first: lines, last: lines)
        entry.count += 1
        entry.last = lines
        events[event] = entry
    }

    func attachment(header: String, budget: Int) -> Data? {
        guard header.utf8.count <= budget else { return nil }
        var rows = counters.sorted { $0.key.rawValue < $1.key.rawValue }.map { "\($0.key.rawValue)=\($0.value)\n" }
        rows.append("stderr.lines=\(lines)\n")
        for event in Event.allCases {
            guard let entry = events[event] else { continue }
            rows.append("event.\(event.rawValue)=\(entry.count) first=\(entry.first) last=\(entry.last)\n")
        }
        // For small per-log limits, preserve the outcome and then complete rows.
        var size = rows.reduce(header.utf8.count) { $0 + $1.utf8.count }
        if size > budget {
            let marker = "summary.truncated=1\n"
            while size + marker.utf8.count > budget, let row = rows.popLast() { size -= row.utf8.count }
            if size + marker.utf8.count <= budget { rows.append(marker) }
        }
        return Data((header + rows.joined()).utf8)
    }

    static func classify(_ line: String) -> Observation {
        // Bound bytes, not grapheme clusters: even a single Character can be arbitrarily long.
        let start = String(decoding: line.utf8.prefix(160), as: UTF8.self)
        if start.hasPrefix("wsd:") { return (.display, display(start[...])) }
        if start.hasPrefix("dxmt-archive:") { return (.archive, archive(start)) }
        if start.hasPrefix("neptune: guest swapchain"), let chain = LogDiagnostics.Swapchain(line[...]) {
            return (.wsi, chain.api == .d3d12 ? .d3d12 : .d3d11)
        }
        let wsi = "neptune unixlib wsi (wsd): "
        if start.hasPrefix(wsi) {
            let body = start.dropFirst(wsi.count)
            if body.hasPrefix("alive:") {
                let report = afterNumber("alive: ", in: body)?.hasPrefix(" presents, ") == true
                return (.heartbeat, report ? .heartbeat : nil)
            }
            return (.wsi, neptune(body))
        }
        if start.hasPrefix("[FEXCore E] NoExec instruction") { return (.noexec, .noexec) }
        if start.hasPrefix("[FEXCore E] ") { return (.coreError, .coreError) }
        if start.hasPrefix("[FEXCore ASSERT] ") || start.hasPrefix("[FEXCore A] ") { return (.coreAssert, .coreAssert) }
        if start.hasPrefix("[fexdarwin] ") {
            if start.hasPrefix("[fexdarwin] FATAL ") || start.hasPrefix("[fexdarwin] fatal: ") { return (.engine, .fatal) }
            if start.hasPrefix("[fexdarwin] FEXCore InitCore failed") || start.hasPrefix("[fexdarwin] lkd_init failed ")
                || start.hasPrefix("[fexdarwin] lkd_init_config failed ") { return (.engine, .initFailed) }
            return (.engine, nil)
        }
        if start.hasPrefix("lkd:") {
            if start.hasPrefix("lkd: unimplemented syscall ") { return (.lkd, .syscall) }
            if afterNumber("lkd: pid ", in: start[...])?.hasPrefix(" dies of signal ") == true { return (.lkd, .signalExit) }
            if start.hasPrefix("lkd: exec_image failed with ") { return (.lkd, .execFailed) }
            if start.hasPrefix("lkd: mm: cannot reserve the guest window ") { return (.lkd, .memoryFailed) }
            if start.hasPrefix("lkd: net: socket ioctl 0x"), start.hasSuffix(" not implemented (-ENOTTY)") {
                return (.lkd, .socketIO)
            }
            if start.hasPrefix("lkd: BUG ") { return (.lkd, .bug) }
            return (.lkd, nil)
        }
        if start.hasPrefix("warn:") || start.hasPrefix("err:") { return (.warningOrError, renderer(start)) }
        return wine(start)
    }

    private static func afterNumber(_ prefix: String, in line: Substring) -> Substring? {
        guard line.hasPrefix(prefix) else { return nil }
        let tail = line.dropFirst(prefix.count)
        let digits = tail.prefix { $0.isASCII && $0.isNumber }
        guard (1...20).contains(digits.count), digits.first != "0" || digits.count == 1 else { return nil }
        return tail[digits.endIndex...]
    }

    private static func display(_ line: Substring) -> Event? {
        if line.hasPrefix("wsd: listening on ") { return .listening }
        if line.hasPrefix("wsd: Metal setup failed: ") { return .metalFailed }
        if let tail = afterNumber("wsd: window ", in: line) {
            if tail == " shown by macOS" { return .shown }
            if let report = afterNumber(" pid ", in: tail), afterNumber(": ", in: report)?.hasPrefix(" shown, queue ") == true {
                return .frames
            }
            if tail.hasPrefix(": no frame shown for ") { return .stalled }
            if tail.hasPrefix(": frames shown again after ") { return .resumed }
        }
        if let tail = afterNumber("wsd: client ", in: line) {
            if tail.hasPrefix(" hello version ") { return .hello }
            if tail == " disconnected" { return .disconnected }
            if tail.hasPrefix(" output backlog over ") { return .backlog }
            if afterNumber(": request ", in: tail)?.hasPrefix(" failed with ") == true { return .requestFailed }
        }
        return nil
    }

    private static func archive(_ line: String) -> Event? {
        if line.hasPrefix("dxmt-archive: enabled at ") { return .archiveEnabled }
        if line == "dxmt-archive: first Metal lookup hit" { return .lookupHit }
        if line.hasPrefix("dxmt-archive: wrote ") { return .wrote }
        if line.hasPrefix("dxmt-archive: removed incompatible chunk ") { return .incompatible }
        if line.hasPrefix("dxmt-archive: serialize failed: ") { return .serializeFailed }
        // A renderer may not run its exit handler. Only classify an explicit
        // report, not the absence of a hit or the presence of an archive file.
        let report = "dxmt-archive: finished hits="
        if let tail = afterNumber(report, in: line[...]), afterNumber(" misses=", in: tail)?.isEmpty == true {
            if !line.hasPrefix(report + "0 ") { return .reportHits }
            if tail != " misses=0" { return .reportMisses }
        }
        return nil
    }

    // The native DXMT logger has no layer tag. Match only complete, fixed
    // diagnostics from its adapter/device/fence code, never the severity alone.
    private static func renderer(_ line: String) -> Event? {
        switch line {
        case "warn:  Failed to open D3DKMT adapter": return .adapterWarning
        case "err:   D3D11CoreCreateDevice: Failed to create D3D11 device",
             "err:   D3D11CreateDevice: No default adapter available",
             "err:   D3D12CreateDevice: No default adapter available",
             "err:   D3D12CreateDevice: Not a DXMT adapter": return .deviceError
        case "err:   D3D11Fence: Invalid device handle",
             "err:   D3D11Fence: Failed to create D3DKMT handle",
             "err:   D3D11Fence: Failed to create mach port for shared fence",
             "err:   D3D11Fence: Failed to register mach port for shared fence": return .fenceError
        default: return nil
        }
    }

    private static func neptune(_ body: Substring) -> Event? {
        if body.hasPrefix("initialized for wsd window ") { return .wsiReady }
        if body.hasPrefix("wineobelisk.so is not loaded") || body.hasPrefix("wineobelisk.so lacks the wsd API") {
            return .driverMissing
        }
        if body.hasPrefix("no wsd window supplied") { return .noWindow }
        if body.hasPrefix("no free swapchain state") { return .noSwapchain }
        if body.hasPrefix("BUFFER_ATTACH failed for image ") { return .attachFailed }
        if afterNumber("fence of present ", in: body)?.hasPrefix(" not signaled after ") == true { return .fenceTimeout }
        if let tail = afterNumber("present of image ", in: body),
           tail.hasPrefix(" ignored (") || tail.hasPrefix(" for unknown swapchain ") { return .ignored }
        // These are cumulative snapshots, not additive frame or drop counts.
        if let tail = afterNumber("", in: body),
           afterNumber(" presents (", in: tail)?.hasPrefix(" shown events),") == true {
            return tail.hasPrefix(" presents (0 ") ? .noShown : .someShown
        }
        return nil
    }

    // Wine's __wine_dbg_header optionally prepends seconds.milliseconds and PID
    // before TID. Require a class and a channel at that position, never in a message.
    private static let wineHeader = try! NSRegularExpression(pattern:
        #"\A[ \t]*(?:[0-9]{1,10}\.[0-9]{3}:)?(?:[a-fA-F0-9]{4,8}:)?(?:[a-fA-F0-9]{4,8}|[0-9]{1,3}):(?=(?:err|warn|fixme|trace):[A-Za-z0-9_]+:)"#)

    private static func wine(_ line: String) -> Observation {
        if line.hasPrefix("wine: failed to start ") || line.hasPrefix("wine: could not load kernel32.dll,") {
            return (.error, .loaderError)
        }
        guard let match = wineHeader.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let header = Range(match.range, in: line) else { return (.other, nil) }
        let body = line[header.upperBound...]
        if body.hasPrefix("err:module:import_dll ") { return (.error, .importError) }
        if body.hasPrefix("err:module:loader_init ") || body.hasPrefix("err:module:LdrInitializeThunk ") {
            return (.error, .loaderError)
        }
        if body.hasPrefix("err:seh:") { return (.error, .sehError) }
        if body.hasPrefix("err:") { return (.error, .error) }
        if body.hasPrefix("warn:") { return (.warning, .warning) }
        if body.hasPrefix("fixme:") { return (.fixme, .fixme) }
        if body.hasPrefix("trace:loaddll:build_module Loaded ") || body.hasPrefix("trace:loaddll:build_ntdll_module Loaded ") {
            return (.trace, .dllLoaded)
        }
        return (.trace, nil)
    }
}

/// Chronological logs are useful *while* a launch is stuck. Never duplicate stderr text:
/// every row refers to a stderr line by ordinal and a fixed event name.
/// Keep independent per-layer limits so a noisy Wine trace cannot crowd out a display stall.
private final class FEXLayerTimeline {
    enum Layer: String, CaseIterable {
        case wine, fexcore, lkd, wsd, neptune, dxmt
        var file: String { "fex-\(rawValue).log" }
        var header: String { "FineWine Darwin FEX events v1 layer=\(rawValue)\n" }
    }

    static func layer(for observation: StderrSummary.Observation) -> Layer? {
        switch observation.counter {
        case .display: return .wsd
        case .engine, .coreError, .coreAssert, .noexec: return .fexcore
        case .lkd: return .lkd
        case .wsi, .heartbeat: return .neptune
        case .archive: return .dxmt
        case .warningOrError: return observation.event == nil ? nil : .dxmt
        case .error, .warning, .fixme, .trace: return .wine
        case .other: return nil
        }
    }

    private static let maximum = 512 * 1024
    private let directory: DarwinFEXLocalDirectory
    private let limit: Int
    private let started = DispatchTime.now().uptimeNanoseconds
    private var writers: [Layer: FileHandle] = [:]
    private var remaining: [Layer: Int] = [:]

    init?(parent: DarwinFEXLocalDirectory, folder: String, limit: Int?) {
        self.limit = min(limit ?? Self.maximum, Self.maximum)
        guard self.limit >= 128, folder.utf8.count <= 255,
              mkdirat(parent.fd, folder, 0o700) == 0,
              let directory = try? parent.directory(folder) else { return nil }
        self.directory = directory
    }

    func matches(_ dir: DarwinFEXLocalDirectory) -> Bool {
        (try? DarwinFEXDuplicate.same(directory, dir)) == true
    }

    func record(_ layer: Layer, line: Int, observation: StderrSummary.Observation) {
        if remaining[layer] == nil {
            remaining[layer] = 0 // Never retry a failed open on every subsequent stderr line.
            let fd = openat(directory.fd, layer.file, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return }
            let writer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            guard (try? writer.write(contentsOf: Data(layer.header.utf8))) != nil else { return }
            writers[layer] = writer
            remaining[layer] = limit - layer.header.utf8.count
        }
        guard let writer = writers[layer], let available = remaining[layer] else { return }
        let ms = (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        let event = observation.event?.rawValue ?? observation.counter.rawValue
        let row = Data("ms=\(ms) stderr=\(line) event=\(event)\n".utf8)
        let marker = Data("events.truncated=1\n".utf8)
        guard row.count + marker.count <= available else {
            try? writer.write(contentsOf: marker)
            writers[layer] = nil
            return
        }
        do {
            try writer.write(contentsOf: row)
            remaining[layer] = available - row.count
        } catch { writers[layer] = nil }
    }

    func finish() { writers.removeAll() }

    static func prune(in dir: DarwinFEXLocalDirectory) {
        for layer in Layer.allCases {
            guard let data = try? dir.read(layer.file, limit: maximum), data.starts(with: layer.header.utf8) else { continue }
            _ = unlinkat(dir.fd, layer.file, 0)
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

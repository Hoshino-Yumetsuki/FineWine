import CoreGraphics
import Foundation

/// Pure, read-only diagnostics helpers used by `LogCollector` to enrich `summary.txt` with
/// display topology, static Windows executable profiles, and high-signal error/warning
/// signatures extracted from collected logs. Nothing here touches the GPU or spawns processes.
public enum LogDiagnostics {
    public enum Severity: String, Comparable, Sendable {
        case error
        case warning

        public static func < (lhs: Severity, rhs: Severity) -> Bool {
            lhs == .error && rhs == .warning
        }
    }

    public enum Category: String, CaseIterable, Sendable {
        case crash
        case fexMemory = "fex-memory"
        case missingDLL = "missing-dll"
        case graphicsShader = "graphics-shader"
        case memoryPressure = "memory-pressure"
        case audio
        case antiCheat = "anti-cheat"
        case driver
        case exitCode = "exit-code"
        case unclassified
    }

    public struct Finding: Equatable, Sendable {
        public var severity: Severity
        public var category: Category
        public var source: String
        public var summary: String
        public var sampleLine: String
        public var programName: String?
        public var timestamp: String?

        public init(severity: Severity, category: Category, source: String, summary: String, sampleLine: String,
                    programName: String? = nil, timestamp: String? = nil) {
            self.severity = severity
            self.category = category
            self.source = source
            self.summary = summary
            self.sampleLine = sampleLine
            self.programName = programName
            self.timestamp = timestamp
        }

        /// Compact `"Program · YYYY-MM-DD HH:MM:SS"` label when metadata is available.
        public var contextLabel: String? {
            let parts = [programName, timestamp].compactMap { $0 }.filter { !$0.isEmpty }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
    }

    public struct LogInput: Sendable {
        public var path: String
        public var text: String
        public var programName: String?
        public var timestamp: String?

        public init(path: String, text: String, programName: String? = nil, timestamp: String? = nil) {
            self.path = path
            self.text = text
            self.programName = programName
            self.timestamp = timestamp
        }
    }

    /// Parses `(programName, timestamp)` from a FineWine launch log path such as
    /// `finewine/2026-12-21 03.20.00 DemoGame.log`.
    public static func parseLaunchMetadata(from path: String) -> (program: String?, timestamp: String?) {
        let name = (path as NSString).lastPathComponent
        guard name.count > 24, name.lowercased().hasSuffix(".log") else { return (nil, nil) }
        let prefix19 = String(name.prefix(19))
        let chars = Array(prefix19)
        guard chars.count == 19,
              chars[4] == "-", chars[7] == "-", chars[10] == " ",
              chars[13] == ".", chars[16] == "." else {
            return (nil, nil)
        }
        let stamp = prefix19.replacingOccurrences(of: ".", with: ":")
        let rest = name.dropFirst(20)
        let program = String(rest.dropLast(4)).trimmingCharacters(in: .whitespaces)
        return (program.isEmpty ? nil : program, stamp)
    }

    public struct ExecutableProfile: Equatable, Sendable {
        public var architecture: String
        public var renderingAPIs: [String]
        public var notableDLLs: [String]

        public init(architecture: String, renderingAPIs: [String], notableDLLs: [String]) {
            self.architecture = architecture
            self.renderingAPIs = renderingAPIs
            self.notableDLLs = notableDLLs
        }

        public var formatted: String {
            var parts = [architecture]
            if !renderingAPIs.isEmpty {
                parts.append("APIs: " + renderingAPIs.joined(separator: "/"))
            }
            if !notableDLLs.isEmpty {
                parts.append("notable: " + notableDLLs.joined(separator: ", "))
            }
            return parts.joined(separator: ", ")
        }
    }

    // MARK: Active displays

    /// Describes the Mac's currently active displays (logical points, physical pixels, scale,
    /// refresh rate, main/mirror flags) using CoreGraphics without opening any window or Metal
    /// context.
    public static func activeDisplaySummaries() -> [String] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }

        return ids.prefix(Int(count)).enumerated().compactMap { index, displayID in
            guard let mode = CGDisplayCopyDisplayMode(displayID) else { return nil }
            let logicalW = mode.width
            let logicalH = mode.height
            let pixelW = mode.pixelWidth
            let pixelH = mode.pixelHeight
            let scale = logicalW > 0 ? Double(pixelW) / Double(logicalW) : 1.0
            let scaleText = abs(scale - scale.rounded()) < 0.05
                ? "\(Int(scale.rounded()))x"
                : String(format: "%.2fx", scale)
            let hz = mode.refreshRate
            let hzText = hz > 0 ? String(format: "%.0f Hz", hz) : "dynamic Hz"

            var flags: [String] = []
            if CGDisplayIsMain(displayID) != 0 { flags.append("main") }
            if CGDisplayIsInMirrorSet(displayID) != 0 { flags.append("mirrored") }
            if CGDisplayIsBuiltin(displayID) != 0 { flags.append("built-in") }
            let flagSuffix = flags.isEmpty ? "" : " (\(flags.joined(separator: ", ")))"

            if pixelW != logicalW || pixelH != logicalH {
                return "Display \(index + 1)\(flagSuffix): \(logicalW)x\(logicalH) pt -> \(pixelW)x\(pixelH) px (\(scaleText)), \(hzText)"
            }
            return "Display \(index + 1)\(flagSuffix): \(pixelW)x\(pixelH) px (\(scaleText)), \(hzText)"
        }
    }

    // MARK: Static PE executable profile

    private static let notablePrefixes: [String] = [
        "unityplayer", "unreal", "ace-", "mhypbase", "easyanticheat", "beclient",
        "vanguard", "npgg", "steam_api", "nvngx_dlss", "libxess", "amd_fidelityfx",
        "vcruntime140", "msvcp140",
    ]

    /// Inspects a Windows PE header and its import table from raw bytes.
    public static func executableProfile(in data: Data) -> ExecutableProfile? {
        func u16(_ offset: Int) -> Int? {
            guard offset >= 0, offset + 2 <= data.count else { return nil }
            return Int(data[data.startIndex + offset]) | Int(data[data.startIndex + offset + 1]) << 8
        }
        func u32(_ offset: Int) -> Int? {
            guard let lo = u16(offset), let hi = u16(offset + 2) else { return nil }
            return lo | (hi << 16)
        }
        guard u16(0) == 0x5A4D, let pe = u32(0x3C), u32(pe) == 0x0000_4550,
              let machine = u16(pe + 4) else { return nil }

        let arch: String
        switch machine {
        case 0x014C: arch = "x86"
        case 0x8664: arch = "x64"
        case 0xAA64: arch = "ARM64"
        case 0xA641: arch = "ARM64EC"
        default: arch = String(format: "PE(0x%04x)", machine)
        }

        let imports = PEImports.importedDLLs(in: data)
        var apis: [String] = []
        let apiMap: [(String, String)] = [
            ("d3d12.dll", "D3D12"),
            ("d3d11.dll", "D3D11"),
            ("d3d10.dll", "D3D10"),
            ("d3d10_1.dll", "D3D10"),
            ("d3d10core.dll", "D3D10"),
            ("d3d9.dll", "D3D9"),
            ("d3d8.dll", "D3D8"),
            ("ddraw.dll", "DDraw"),
            ("vulkan-1.dll", "Vulkan"),
            ("opengl32.dll", "OpenGL"),
            ("dxgi.dll", "DXGI"),
        ]
        for (dll, label) in apiMap where imports.contains(dll) {
            if !apis.contains(label) { apis.append(label) }
        }

        let notable = imports.filter { dll in
            notablePrefixes.contains { dll.hasPrefix($0) }
        }.prefix(6)

        return ExecutableProfile(architecture: arch, renderingAPIs: apis, notableDLLs: Array(notable))
    }

    /// Maps the executable safely without reading the whole binary into memory.
    public static func executableProfile(at url: URL) -> ExecutableProfile? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return executableProfile(in: data)
    }

    // MARK: Log signature analyzer

    private struct Rule {
        var severity: Severity
        var category: Category
        var summary: String
        var match: (String, String) -> Bool // (originalLine, lowercasedLine)
    }

    private static let benignMarkers: [String] = [
        ":trace:", ":fixme:",
        "0 errors", "errors: 0", "error: 0", "error=0", "error_code=0", "error_count=0",
        "no error", "no errors", "without error",
        "protection enabled", "handler registered", "warning threshold", "fallback pool",
    ]

    /// Filters out noisy Wine trace/fixme channels and explicit zero-error / setup messages
    /// so benign lines cannot trigger diagnostic rules.
    static func isBenignLine(_ lower: String) -> Bool {
        benignMarkers.contains { lower.contains($0) }
    }

    // A registration may be retried and an entry point may load another driver
    // on the same thread. Only report the status on this line, never ascribe it
    // to a preceding request, the launch log's program or a particular product.
    private static let driverStages = [
        "wdfldr:WdfVersionBind Service lookup failed, status": "WDF service lookup",
        "wdfldr:WdfRegisterLibrary Library registration status": "WDF library registration",
        "wdfldr:WdfVersionBind Provider bind status": "WDF provider bind",
        "wdfldr:WdfVersionUnbind Client unbind status": "WDF explicit client unbind",
        "driverinit:init_driver image load failed, status": "Driver image load",
        "driverinit:init_driver entry setup failed, status": "Driver entry setup",
        "driverinit:init_driver DriverEntry returned status": "DriverEntry",
        "driverinit:ZwUnloadDriver unload request rejected, status": "Driver unload request",
        "driverinit:unload_driver unload setup failed, status": "Driver unload setup",
        "driverinit:unload_driver unload cleanup status": "Driver unload cleanup",
        "driverinit:abandon_driver shutdown retained image, status": "Driver image retained at shutdown",
        "driverinit:ServiceMain Host loop returned status": "Driver host loop",
    ]

    private static let driverTracePrefix = #"(?:[0-9]{1,10}\.[0-9]{3}:)?((?:[a-fA-F0-9]{4,8}:)?[a-fA-F0-9]{4,8}):trace:"#
    private static let driverChannel = try! NSRegularExpression(pattern:
        #"\A[ \t]*"# + driverTracePrefix + #"(?:wdfldr|driverinit):"#)
    private static let driverStatus = try! NSRegularExpression(pattern:
        #"\A"# + driverTracePrefix +
        #"(?:(wdfldr:[A-Za-z]+|driverinit:ServiceMain) |(driverinit:init_driver|driverinit:ZwUnloadDriver|driverinit:unload_driver|driverinit:abandon_driver) Service L"([^"\r\n]{1,300})": )"# +
        #"([A-Za-z, ]+) (0[xX][89a-fA-F][a-fA-F0-9]{7})\.\z"#)

    private static func hasDriverTraceMarker(_ line: Substring) -> Bool {
        var rest = line
        while let trace = rest.range(of: "trace:", options: .literal) {
            rest = rest[trace.upperBound...]
            if rest.hasPrefix("wdfldr:") || rest.hasPrefix("driverinit:") { return true }
        }
        return false
    }

    static func isDriverTrace(_ line: Substring) -> Bool {
        guard hasDriverTraceMarker(line) else { return false }
        let text = String(line)
        return driverChannel.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func driverFailure(_ line: String) -> (summary: String, sample: String)? {
        guard line.utf8.count <= 512,
              let match = driverStatus.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
        func field(_ index: Int) -> String {
            guard let range = Range(match.range(at: index), in: line) else { return "" }
            return String(line[range])
        }
        let stage = field(2) + field(3) + " " + field(5)
        let status = field(6).lowercased()
        var label: String
        if stage == "wdfldr:WdfVersionBind Invalid bind request, status", status == "0xc000000d" {
            label = "WDF bind request"
        } else if let knownStage = driverStages[stage] {
            label = knownStage
        } else {
            return nil
        }
        let name = field(4)
        if !name.isEmpty {
            let safe = name.utf8.count <= 255 && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_.-".contains($0)) }
            label += " (\(safe ? name : "[redacted]"))"
        }
        return ("\(label) returned \(status)", "\(field(1)) \(label): \(status)")
    }

    private static let rules: [Rule] = [
        Rule(severity: .error, category: .fexMemory,
             summary: "FEX/ARM64EC executable range fault or non-SEC_IMAGE section remap",
             match: { _, lower in
                 lower.contains("exception_execute_fault")
                     || lower.contains("status_section_not_image")
                     || (lower.contains("rtlvirtualunwind2") && lower.contains("stack overflow"))
             }),
        Rule(severity: .error, category: .crash,
             summary: "Wine/Windows unhandled exception or access violation",
             match: { _, lower in
                 lower.contains("unhandled exception")
                     || lower.contains("exception_access_violation")
                     || lower.contains("exception_illegal_instruction")
                     || lower.contains("status_access_violation")
                     || lower.contains("0xc00000fd")
                     || (lower.contains("stack overflow")
                         && (lower.contains("err:") || lower.contains("exception")
                             || lower.contains("ntdll") || lower.contains("wine")
                             || lower.contains("bytes") || lower.contains("addr")))
             }),
        Rule(severity: .error, category: .missingDLL,
             summary: "Missing Windows DLL or module load failure",
             match: { _, lower in
                 (lower.contains("err:module:import_dll") && lower.contains("not found"))
                     || lower.contains("status_dll_not_found")
                     || lower.contains("0xc0000135")
                     || (lower.contains("err:module:ldrinitializethunk") && lower.contains("failed"))
             }),
        Rule(severity: .error, category: .graphicsShader,
             summary: "Metal / DXMT / Vulkan shader or pipeline compilation failure",
             match: { _, lower in
                 lower.contains("mtllibraryerrordomain")
                     || lower.contains("shader compilation failed")
                     || (lower.contains("airconv")
                         && (lower.contains("assertion") || lower.contains("assert")
                             || lower.contains("failed") || lower.contains("err:") || lower.contains("error:")))
                     || lower.contains("vk_error_device_lost")
                     || lower.contains("gpu hang")
                     || (lower.contains("com.apple.agx") && (lower.contains("fault") || lower.contains("hang")))
             }),
        Rule(severity: .error, category: .memoryPressure,
             summary: "Out-of-memory or critical macOS memory pressure",
             match: { _, lower in
                 lower.contains("e_outofmemory")
                     || lower.contains("vk_error_out_of_device_memory")
                     || lower.contains("0xc0000017")
                     || lower.contains("memory pressure: critical")
                     || (lower.contains("out of memory")
                         && (lower.contains("err:") || lower.contains("fatal")
                             || lower.contains("failed") || lower.contains("cannot allocate")
                             || lower.contains("allocation")))
             }),
        Rule(severity: .warning, category: .memoryPressure,
             summary: "macOS memory pressure warning",
             match: { _, lower in
                 lower.contains("memory pressure: warn")
             }),
        Rule(severity: .error, category: .antiCheat,
             summary: "Easy Anti-Cheat could not load its client module",
             match: { _, lower in
                 lower.contains("[eac bootstrapper]") &&
                     (lower.contains("failed to map the anti-cheat module")
                      || lower.contains("failed to load the anti-cheat module"))
             }),
        Rule(severity: .warning, category: .antiCheat,
             summary: "Anti-cheat module or initialization error detected",
             match: { _, lower in
                 (lower.contains("mhypbase") || lower.contains("easyanticheat")
                  || lower.contains("battleye") || lower.contains("ace-base") || lower.contains("gameguard"))
                     && (lower.contains("err:") || lower.contains("error:")
                         || lower.contains("failed") || lower.contains("crash")
                         || lower.contains("unhandled") || lower.contains("access violation"))
             }),
        Rule(severity: .warning, category: .audio,
             summary: "Audio backend / CoreAudio initialization error",
             match: { _, lower in
                 (lower.contains("winecoreaudio") || lower.contains("coreaudio") || lower.contains("wasapi"))
                     && (lower.contains("err:") || lower.contains("error:") || lower.contains("failed"))
             }),
        Rule(severity: .warning, category: .exitCode,
             summary: "Program exited with a non-zero status code",
             match: { _, lower in
                 for marker in ["finewine: the program exited with status ", "exited with status ", "terminated with exit code "] {
                     if let range = lower.range(of: marker) {
                         let tail = lower[range.upperBound...].prefix { $0 == "-" || ($0.isASCII && $0.isNumber) }
                         if !tail.isEmpty && tail != "0" { return true }
                     }
                 }
                 return false
             }),
    ]

    /// Returns true when `lower` contains an NTSTATUS error code (`0xc000xxxx`).
    static func hasFatalNTSTATUS(_ lower: String) -> Bool {
        var idx = lower.startIndex
        while let range = lower.range(of: "0xc000", range: idx..<lower.endIndex) {
            let after = range.upperBound
            if lower.distance(from: after, to: lower.endIndex) >= 4 {
                let hex = lower[after..<lower.index(after, offsetBy: 4)]
                if hex.allSatisfy({ $0.isHexDigit }) { return true }
            }
            idx = range.upperBound
        }
        return false
    }

    /// Extracts the Wine channel name from `:err:<module>:` (e.g. `"win32u"`), or nil if not a Wine `:err:` line.
    static func wineErrorModule(_ lower: String) -> String? {
        guard let range = lower.range(of: ":err:") else { return nil }
        let after = lower[range.upperBound...]
        let module = after.prefix { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
        guard !module.isEmpty else { return nil }
        let rest = after.dropFirst(module.count)
        guard rest.first == ":" else { return nil }
        return String(module)
    }

    /// Extracts deduplicated, prioritized error and warning signatures from collected logs.
    public static func analyze(logs: [(path: String, text: String)], limit: Int = 20) -> [Finding] {
        analyze(inputs: logs.map { LogInput(path: $0.path, text: $0.text) }, limit: limit)
    }

    /// Extracts deduplicated, prioritized error and warning signatures with optional program name
    /// and timestamp context per log file.
    public static func analyze(inputs: [LogInput], limit: Int = 25) -> [Finding] {
        var findings: [Finding] = []
        var seen = Set<String>()
        var unclassifiedCount = 0
        let maxUnclassified = 8

        func record(_ finding: Finding, dedupKey: String? = nil) {
            let key = dedupKey ?? "\(finding.category.rawValue)|\(finding.summary)|\(finding.source)"
            guard seen.insert(key).inserted else { return }
            findings.append(finding)
        }

        for input in inputs {
            let path = input.path
            let text = input.text
            let parsed = parseLaunchMetadata(from: path)
            let program = input.programName ?? parsed.program
            let stamp = input.timestamp ?? parsed.timestamp

            if path.hasSuffix(".ips") {
                if var ipsFinding = parseIPSReport(path: path, text: text) {
                    if ipsFinding.programName == nil { ipsFinding.programName = program }
                    if ipsFinding.timestamp == nil { ipsFinding.timestamp = stamp }
                    record(ipsFinding)
                }
                continue
            }

            var lineCount = 0
            var remaining = text[...]
            while !remaining.isEmpty {
                let end = remaining.firstIndex(where: \.isNewline) ?? remaining.endIndex
                let rawLine = remaining[..<end]
                remaining = remaining[end...].dropFirst()
                guard !rawLine.isEmpty else { continue }
                lineCount += 1
                if hasDriverTraceMarker(rawLine) {
                    if let failure = driverFailure(rawLine.trimmingCharacters(in: .whitespaces)) {
                        record(Finding(severity: .warning, category: .driver, source: path,
                                       summary: failure.summary, sampleLine: failure.sample,
                                       programName: program, timestamp: stamp))
                    }
                    continue
                }
                // Only the opt-in driver signatures are scanned beyond the ordinary rules' cap.
                guard lineCount <= 20_000 else { continue }
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                if line.isEmpty { continue }
                let lower = line.lowercased()
                if isBenignLine(lower) { continue }
                var matchedSpecific = false
                for rule in rules where rule.match(line, lower) {
                    let clipped = line.count > 220 ? String(line.prefix(217)) + "..." : line
                    record(Finding(severity: rule.severity, category: rule.category,
                                   source: path, summary: rule.summary, sampleLine: clipped,
                                   programName: program, timestamp: stamp))
                    matchedSpecific = true
                    break
                }
                if !matchedSpecific && unclassifiedCount < maxUnclassified {
                    if lower.contains("assertion failed") || lower.contains("fatal error:")
                        || lower.contains("abort trap") || lower.contains("bus error")
                        || lower.contains("segmentation fault") || hasFatalNTSTATUS(lower) {
                        let clipped = line.count > 220 ? String(line.prefix(217)) + "..." : line
                        let key = "unclassified-fatal|\(path)|\(clipped.prefix(60))"
                        if !seen.contains(key) {
                            record(Finding(severity: .error, category: .unclassified,
                                           source: path,
                                           summary: "Unclassified fatal error or NTSTATUS fault",
                                           sampleLine: clipped,
                                           programName: program, timestamp: stamp), dedupKey: key)
                            unclassifiedCount += 1
                        }
                    } else if let module = wineErrorModule(lower) {
                        let clipped = line.count > 220 ? String(line.prefix(217)) + "..." : line
                        let key = "unclassified-wine-err|\(module)|\(path)"
                        if !seen.contains(key) {
                            record(Finding(severity: .warning, category: .unclassified,
                                           source: path,
                                           summary: "Unclassified Wine error in module '\(module)'",
                                           sampleLine: clipped,
                                           programName: program, timestamp: stamp), dedupKey: key)
                            unclassifiedCount += 1
                        }
                    }
                }
            }
        }

        findings.sort { lhs, rhs in
            if lhs.severity != rhs.severity { return lhs.severity < rhs.severity }
            let lt = lhs.timestamp ?? ""
            let rt = rhs.timestamp ?? ""
            if lt != rt { return lt > rt } // newest first within the same severity
            if lhs.category.rawValue != rhs.category.rawValue { return lhs.category.rawValue < rhs.category.rawValue }
            if lhs.source != rhs.source { return lhs.source < rhs.source }
            // A run of WDF retries must not hide the service's own failure in a capped summary.
            return lhs.category == .driver && !lhs.summary.hasPrefix("WDF ") && rhs.summary.hasPrefix("WDF ")
        }
        return Array(findings.prefix(limit))
    }

    /// Parses the second JSON payload of a macOS `.ips` crash report for exception/termination info.
    private static func parseIPSReport(path: String, text: String) -> Finding? {
        guard let firstNewline = text.firstIndex(of: "\n") else { return nil }
        let body = String(text[text.index(after: firstNewline)...])
        guard let data = body.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }

        let procName = (json["procName"] as? String) ?? "unknown"
        let exception = json["exception"] as? [String: Any]
        let excType = exception?["type"] as? String
        let excSignal = exception?["signal"] as? String
        let excSubtype = exception?["subtype"] as? String
        let termination = json["termination"] as? [String: Any]
        let indicator = termination?["indicator"] as? String

        let detailParts = [excType, excSignal, excSubtype, indicator].compactMap { $0 }.filter { !$0.isEmpty }
        guard !detailParts.isEmpty else { return nil }
        let sample = "\(procName): " + detailParts.joined(separator: " / ")
        return Finding(severity: .error, category: .crash, source: path,
                       summary: "macOS crash report (.ips) for \(procName)", sampleLine: sample)
    }
}

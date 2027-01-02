import Foundation

/// The Wine script catalog or a reviewed set of offline FEX settings.
/// Browsing either catalog must not start Wine.
public struct WinetricksCatalog: Sendable {
    public enum Category: String, Sendable { case dlls, fonts, settings }
    public enum Sort: Sendable { case name, publisher, year }

    public struct Verb: Identifiable, Sendable {
        public let id: String
        public let category: Category
        public let title: String
        public let publisher: String
        public let year: String
        public let manualDownload: Bool
        public fileprivate(set) var wineD3D = false
        fileprivate(set) var fexChoice: DarwinFEXWinetricks.Choice?
        fileprivate let conflicts: [String]
        fileprivate let files: [String]
        fileprivate var family: String { String(id.prefix { $0 != "=" }) }
        fileprivate var setting: String?

        fileprivate init(id: String, category: Category, fields: [Substring: String]) {
            self.id = id
            self.category = category
            let description = fields["title"] ?? ""
            title = description.replacingOccurrences(of: #",(?=\S)"#, with: ", ", options: .regularExpression)
            let company = fields["publisher"] ?? ""
            publisher = company.prefix(1).uppercased() + company.dropFirst()
            let date = fields["year"] ?? ""
            year = date.first?.isNumber == true ? date.replacingOccurrences(of: "-", with: "–") : ""
            manualDownload = fields["media"] == "manual_download"
            conflicts = (fields["conflicts"] ?? "").split(whereSeparator: \.isWhitespace).map(String.init)
            files = [fields["installed_file1"], fields["installed_exe1"]].compactMap { $0 }
                .flatMap { $0.split(separator: "|").map(String.init) }
            if category == .settings, id.contains("=") { setting = family }
        }
    }

    public let verbs: [Verb]
    public private(set) var installed: Set<String> = []
    private var history: Set<String> = []
    private let win64: Bool
    public private(set) var offlineSettings = false
    /// Matches in the last flushed guest HKCU. nil means no verified report,
    /// never that all options have their default values.
    public private(set) var currentSettings: Set<String>?

    init(fexWineD3D: Bool, fexTheme: Bool = false) {
        win64 = true
        offlineSettings = true
        verbs = DarwinFEXWinetricks.allCases.filter {
            (!$0.wineD3D || fexWineD3D) && ($0 != .theme || fexTheme)
        }.flatMap { family in
            family.choices.map { choice in
                var verb = Verb(id: choice.id, category: .settings, fields: ["title": choice.title])
                verb.wineD3D = family.wineD3D
                verb.fexChoice = choice
                return verb
            }
        }
    }

    init(script: String, prefix: Prefix) {
        win64 = CrossOverBottle.read(prefix.directory)?.is64Bit ?? true
        verbs = Self.parse(script, win64: win64)
        readHistory(in: prefix)
    }

    /// As in NotProton, leave out Linux desktop options, interactive prompts, and commands
    /// that change the prefix's links to the Mac. Only metadata in these three tabs is offered.
    private static let excluded: Set<Substring> = [
        "graphics", "windowmanagerdecorated", "windowmanagermanaged", "usetakefocus", "useegl",
        "grabfullscreen", "autostart_winedbg", "nocrashdialog", "set_userpath", "set_mididevice",
        "bad", "good", "vd", "isolate_home", "sandbox", "annihilate", "prefix", "arch"
    ]

    private static func parse(_ script: String, win64: Bool) -> [Verb] {
        var verbs: [Verb] = []
        var unsupported = Set<String>(), direct3D = Set<String>(), windowsVersions = Set<String>()
        var loader: String?
        var lines = script.split(separator: "\n", omittingEmptySubsequences: false).makeIterator()
        while let line = lines.next() {
            if line.hasPrefix("w_metadata ") {
                let words = line.split(whereSeparator: \.isWhitespace)
                guard words.count >= 3, let category = Category(rawValue: String(words[2])) else { continue }
                let name = words[1]
                guard !name.hasPrefix("-"), !excluded.contains(name.prefix { $0 != "=" }),
                      !["sound=alsa", "sound=oss", "sound=pulse"].contains(name) else { continue }
                var fields: [Substring: String] = [:]
                var more = line.hasSuffix("\\")
                while more, let field = lines.next() {
                    more = field.hasSuffix("\\")
                    let parts = field.drop(while: \.isWhitespace).split(separator: "=", maxSplits: 1)
                    guard parts.count == 2, parts[1].first == "\"" else { continue }
                    // A few paths quote only the variable, e.g. "${W_SYSTEM32_DLLS_WIN}"/l3codeca.acm.
                    let value = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: " \\")).replacingOccurrences(of: "\"", with: "")
                    fields[parts[0]] = value
                }
                verbs.append(Verb(id: String(name), category: category, fields: fields))
            } else if line.hasPrefix("load_"), let end = line.firstIndex(of: "(") {
                loader = String(line[..<end].dropFirst(5))
            } else if line == "}" {
                loader = nil
            } else if let loader {
                // All values of a setting share one load_<family>() function.
                let command = line.drop(while: \.isWhitespace)
                if command == (win64 ? "w_package_unsupported_win64" : "w_package_unsupported_win32") {
                    unsupported.insert(loader)
                } else if command.hasPrefix("winetricks_set_wined3d_var ") || command == #"[HKEY_CURRENT_USER\\Software\\Wine\\Direct3D]"# {
                    direct3D.insert(loader)
                } else if command.hasPrefix("w_set_winver ") {
                    windowsVersions.insert(loader)
                }
            }
        }
        verbs.removeAll { unsupported.contains($0.family) }
        for i in verbs.indices where verbs[i].category == .settings {
            let family = verbs[i].family
            verbs[i].wineD3D = direct3D.contains(family)
            if windowsVersions.contains(family) { verbs[i].setting = "winver" }
        }
        return verbs
    }

    public func rows(in category: Category, search: String, sort: Sort, ascending: Bool) -> [Verb] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let key: KeyPath<Verb, String>
        switch sort {
        case .name: key = \.id
        case .publisher: key = \.publisher
        case .year: key = \.year
        }
        return verbs.filter {
            $0.category == category && (query.isEmpty || $0.id.localizedCaseInsensitiveContains(query)
                || $0.title.localizedCaseInsensitiveContains(query) || $0.publisher.localizedCaseInsensitiveContains(query))
        }.sorted {
            let a = $0[keyPath: key], b = $1[keyPath: key]
            if a.isEmpty != b.isEmpty { return b.isEmpty }
            let order = a.localizedStandardCompare(b)
            if order == .orderedSame { return $0.id.localizedStandardCompare($1.id) == .orderedAscending }
            return order == (ascending ? .orderedAscending : .orderedDescending)
        }
    }

    /// The checkbox and Space key both replace previous offline choices in the
    /// same family. Keep conflicting choices in a single gesture visible to conflict(for:).
    public func checking(_ choices: [Verb], in selected: Set<String>) -> Set<String> {
        var result = selected
        if offlineSettings {
            let settings = Set(choices.compactMap(\.setting))
            for verb in verbs {
                if let key = verb.setting, settings.contains(key) { result.remove(verb.id) }
            }
        }
        result.formUnion(choices.map(\.id))
        return result
    }

    public func conflict(for selected: Set<String>) -> String? {
        var settings: [String: String] = [:]
        for verb in verbs where selected.contains(verb.id) {
            if let other = verb.conflicts.first(where: { $0 != verb.id && (selected.contains($0) || history.contains($0)) }) {
                return tr("winetricks.conflict", verb.id, other)
            }
            if let key = verb.setting, let other = settings.updateValue(verb.id, forKey: key) {
                return tr("winetricks.conflict", verb.id, other)
            }
        }
        return nil
    }

    /// Neither search text nor caller-supplied names ever become command-line options.
    func selection(_ names: Set<String>) throws -> [Verb] {
        let chosen = verbs.filter { names.contains($0.id) && !$0.manualDownload }
        guard !chosen.isEmpty, chosen.count == names.count else { throw FineWineError(tr("winetricks.invalid")) }
        if let problem = conflict(for: names) { throw FineWineError(problem) }
        return chosen
    }

    public func refreshed(in prefix: Prefix) async -> Self {
        if offlineSettings {
            return reporting(try? DarwinFEXWinetricks.read(in: prefix, caches: DarwinFEXShaderCaches()))
        }
        var copy = self
        copy.readHistory(in: prefix)
        return copy
    }

    func reporting(_ user: WineRegistryReader?) -> Self {
        var copy = self
        copy.currentSettings = user.map { hive in
            Set(verbs.compactMap { $0.fexChoice?.matches(hive) == true ? $0.id : nil })
        }
        return copy
    }

    public func canCheck(_ verb: Verb) -> Bool {
        !verb.manualDownload && (currentSettings != nil || verb.fexChoice?.requiresHive != true)
    }

    private mutating func readHistory(in prefix: Prefix) {
        // FEX has no host-side winetricks.log or drive_c in its metadata folder.
        guard !offlineSettings, !prefix.metadata.looksLikeRunnerPrefix else { return }
        let log = prefix.directory.appendingPathComponent("winetricks.log")
        let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        history = Set(text.split(whereSeparator: \.isWhitespace).map(String.init))
        installed.removeAll()
        // Winetricks checks conflicts against the log alone, but an installed badge also
        // needs the package's file. A past setting isn't evidence of its current value.
        for verb in verbs where history.contains(verb.id) && verb.files.contains(where: { installedFile($0, in: prefix) }) {
            installed.insert(verb.id)
        }
    }

    private func installedFile(_ path: String, in prefix: Prefix) -> Bool {
        var windows = path
        if path.hasPrefix("${"), let end = path.firstIndex(of: "}") {
            let directory: String
            switch path[..<end].dropFirst(2) {
            case "W_FONTSDIR_WIN": directory = "windows/Fonts"
            case "W_WINDIR_WIN": directory = "windows"
            case "W_PROGRAMS_WIN": directory = "Program Files"
            case "W_PROGRAMS_X86_WIN": directory = win64 ? "Program Files (x86)" : "Program Files"
            case "W_COMMONFILES_WIN": directory = "Program Files/Common Files"
            case "W_COMMONFILES_X86_WIN": directory = win64 ? "Program Files (x86)/Common Files" : "Program Files/Common Files"
            case "W_SYSTEM32_DLLS_WIN": directory = win64 ? "windows/syswow64" : "windows/system32"
            case "W_SYSTEM64_DLLS_WIN64", "W_SYSTEM64_DLLS_WIN64:-does_not_exist":
                guard win64 else { return false }
                directory = "windows/system32"
            default: return false
            }
            windows = "C:/" + directory + path[end...].dropFirst()
        }
        guard let file = WindowsPath.macURL(for: windows, inPrefix: prefix.directory),
              let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: PrefixHealth.wineDLLMarkerOffset + 32) else { return false }
        let stub = head.dropFirst(PrefixHealth.wineDLLMarkerOffset)
        return !PrefixHealth.wineDLLMarkers.contains { stub.starts(with: $0.utf8) }
    }
}

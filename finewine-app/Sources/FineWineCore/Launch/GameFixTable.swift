import Foundation

/// The games and programs with known fixes, read from `game-fixes.json`. The file can only
/// name fixes that are listed here, with values that are checked: it cannot set an environment
/// variable of its own choice. One bad entry rejects the whole file.
/// How to add a game: `docs/project-information/65-game-fixes-file.md`.
struct GameFixTable {
    /// The format of the file this version reads.
    static let format = 1

    /// By Steam app id.
    let games: [String: GameFixes]
    /// By the file name of the program, in lower case.
    let programs: [String: ProgramFix]
    /// Where each game's fixes come from, by Steam app id.
    let sources: [String: String]

    struct ProgramFix: Equatable {
        var name: String
        var source: String
        var moltenVKOnly: Bool
        var launchArguments: [String]
    }

    struct Invalid: Error, Equatable, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    /// The table that comes with the app. The unit tests read the same bytes, so a file with a
    /// mistake does not get past them; if one did, games would start without fixes.
    static let bundled: GameFixTable = {
        do {
            return try GameFixTable(json: Data(PackageResources.game_fixes_json))
        } catch {
            NSLog("FineWine: game-fixes.json was rejected, so no game gets its known fixes: \(error)")
            return GameFixTable(games: [:], programs: [:], sources: [:])
        }
    }()

    private init(games: [String: GameFixes], programs: [String: ProgramFix], sources: [String: String]) {
        self.games = games
        self.sources = sources
        self.programs = programs
    }

    init(json: Data) throws {
        let file = try Fields(JSONSerialization.jsonObject(with: json), at: "file",
                              allowed: ["format", "games", "programs"])
        let format = try file.integer("format")
        guard format == Self.format else { throw Invalid("file: format \(format) is not \(Self.format)") }

        var games: [String: GameFixes] = [:], sources: [String: String] = [:]
        for entry in try file.list("games") {
            let fields = try Fields(entry, at: "game", allowed: ["steamAppID", "name", "fixes", "reason", "source", "seen"])
            let id = try fields.string("steamAppID", matching: "[1-9][0-9]{0,11}")
            guard games[id] == nil else { throw Invalid("game \(id): listed twice") }
            try fields.checkNotes()
            sources[id] = try fields.string("source")
            games[id] = try Self.gameFixes(fields.value("fixes"), at: "game \(id)")
        }

        var programs: [String: ProgramFix] = [:]
        for entry in try file.list("programs") {
            let fields = try Fields(entry, at: "program", allowed: ["executable", "name", "fixes", "reason", "source", "seen"])
            let executable = try fields.string("executable", matching: Self.programName)
            guard executable == executable.lowercased() else { throw Invalid("program \(executable): not in lower case") }
            guard programs[executable] == nil else { throw Invalid("program \(executable): listed twice") }
            try fields.checkNotes()
            let fixes = try Fields(fields.value("fixes"), at: "program \(executable)", allowed: ["moltenVKOnly", "launchArguments"])
            guard !fixes.isEmpty else { throw Invalid("program \(executable): no fixes") }
            programs[executable] = ProgramFix(
                name: try fields.string("name"),
                source: try fields.string("source"),
                moltenVKOnly: try fixes.flag("moltenVKOnly"),
                launchArguments: try fixes.strings("launchArguments", matching: "-[A-Za-z0-9_.=-]+"))
        }
        self.init(games: games, programs: programs, sources: sources)
    }

    /// A program's file name, with no folder.
    private static let programName = #"[A-Za-z0-9_][A-Za-z0-9_ .-]*\.[Ee][Xx][Ee]"#

    private static func gameFixes(_ value: Any, at place: String) throws -> GameFixes {
        let fields = try Fields(value, at: place, allowed: [
            "heapDelayFree", "heapZeroMemory", "heapTopDown", "processorLimit", "noSHAInOpenSSL",
            "ignoreStartupShowWindow", "kosmicKrispFakeDepthBounds", "dllOverrides", "startupDialogs", "unrealEngine",
        ])
        var fixes = GameFixes()
        for kind in GameFixKind.switches where try fields.flag(kind.rawValue) { fixes.turnOn(kind) }
        if fields.has("processorLimit") {
            let limit = try fields.integer("processorLimit")
            guard GameFixKind.processorLimits.contains(limit) else { throw Invalid("\(place): processorLimit \(limit) is not 1 to 64") }
            fixes.turnOn(.processorLimit, value: String(limit))
        }
        // The game brings its own copy of a system library and needs it used first, or must not
        // find a library at all ("d").
        if fields.has("dllOverrides") {
            let overrides = try Fields(fields.value("dllOverrides"), at: "\(place): dllOverrides", allowed: nil)
            guard !overrides.isEmpty else { throw Invalid("\(place): dllOverrides is empty") }
            for name in overrides.names {
                guard Fields.matches(name, "[a-z0-9_][a-z0-9_.-]*") else { throw Invalid("\(place): \"\(name)\" is not a library name") }
                fixes.dllOverrides[name] = try overrides.string(name, matching: "n|b|n,b|b,n|d")
            }
        }
        // See `GameFixes.startupDialogExecutables`.
        fixes.startupDialogExecutables = try fields.strings("startupDialogs", matching: programName)
        if fields.has("unrealEngine") {
            let engine = try Fields(fields.value("unrealEngine"), at: "\(place): unrealEngine", allowed: ["project", "systemSettings"])
            let settings = try engine.list("systemSettings").map { entry -> (String, String) in
                let setting = try Fields(entry, at: "\(place): systemSettings", allowed: ["name", "value"])
                return (try setting.string("name", matching: "[A-Za-z][A-Za-z0-9_.]*"),
                        try setting.string("value", matching: "[A-Za-z0-9_.-]+"))
            }
            guard !settings.isEmpty else { throw Invalid("\(place): systemSettings is empty") }
            fixes.unrealEngine = UnrealEngineSettings(project: try engine.string("project", matching: "[A-Za-z0-9_]+"),
                                                      systemSettings: settings)
        }
        guard !fixes.isEmpty else { throw Invalid("\(place): no fixes") }
        return fixes
    }
}

/// One JSON object, read strictly: a name that is not expected, a missing value or one of
/// another type is an error that says where it is.
private struct Fields {
    private let values: [String: Any]
    private let place: String

    init(_ value: Any, at place: String, allowed: Set<String>?) throws {
        guard let values = value as? [String: Any] else { throw GameFixTable.Invalid("\(place): not an object") }
        if let allowed, let unknown = values.keys.filter({ !allowed.contains($0) }).min() {
            throw GameFixTable.Invalid("\(place): unknown name \"\(unknown)\"")
        }
        self.values = values
        self.place = place
    }

    var isEmpty: Bool { values.isEmpty }
    var names: [String] { values.keys.sorted() }
    func has(_ name: String) -> Bool { values[name] != nil }

    static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: "\\A(?:\(pattern))\\z", options: .regularExpression) != nil
    }

    func value(_ name: String) throws -> Any {
        guard let value = values[name] else { throw GameFixTable.Invalid("\(place): \(name) is missing") }
        return value
    }

    func string(_ name: String, matching pattern: String? = nil) throws -> String {
        guard let text = try value(name) as? String, !text.isEmpty else { throw GameFixTable.Invalid("\(place): \(name) is not a text") }
        if let pattern, !Self.matches(text, pattern) { throw GameFixTable.Invalid("\(place): \(name) cannot be \"\(text)\"") }
        return text
    }

    func list(_ name: String) throws -> [Any] {
        guard let list = try value(name) as? [Any] else { throw GameFixTable.Invalid("\(place): \(name) is not a list") }
        return list
    }

    /// A list of texts; none when the name is not there.
    func strings(_ name: String, matching pattern: String) throws -> [String] {
        guard has(name) else { return [] }
        let list = try list(name)
        guard !list.isEmpty else { throw GameFixTable.Invalid("\(place): \(name) is empty") }
        return try list.map {
            guard let text = $0 as? String, Self.matches(text, pattern) else {
                throw GameFixTable.Invalid("\(place): \(name) cannot have \"\($0)\"")
            }
            return text
        }
    }

    /// JSON's true and 1 both arrive as NSNumber, so the type is asked for.
    private static func isBoolean(_ value: Any) -> Bool { CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() }

    /// A switch: `true`, or not there. `false` is an error, as it would do nothing.
    func flag(_ name: String) throws -> Bool {
        guard let value = values[name] else { return false }
        guard Self.isBoolean(value), value as? Bool == true else { throw GameFixTable.Invalid("\(place): \(name) can only be true") }
        return true
    }

    func integer(_ name: String) throws -> Int {
        let value = try value(name)
        guard !Self.isBoolean(value), let number = value as? Int else { throw GameFixTable.Invalid("\(place): \(name) is not a whole number") }
        return number
    }

    /// What a person reads about the entry: where the fix comes from, always, and the rest if known.
    func checkNotes() throws {
        _ = try string("source")
        for name in ["name", "reason", "seen"] where has(name) { _ = try string(name) }
    }
}

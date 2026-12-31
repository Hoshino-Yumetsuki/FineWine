import Foundation

/// The kinds of fix a game can have, by their names in `game-fixes.json`.
public enum GameFixKind: String, Codable, CaseIterable, Sendable {
    case heapDelayFree, heapZeroMemory, heapTopDown, processorLimit, noSHAInOpenSSL
    case ignoreStartupShowWindow, kosmicKrispFakeDepthBounds
    case dllOverrides, startupDialogs, unrealEngine, launchArguments

    /// The variable the runtime reads for the fix, and its value; nil for the kinds that are not
    /// a variable. A processor limit's value is the limit.
    var variable: (name: String, value: String)? {
        switch self {
        // The game reads memory it has just freed.
        case .heapDelayFree: return ("WINE_HEAP_DELAY_FREE", "1")
        // The game reads memory it never wrote.
        case .heapZeroMemory: return ("WINE_HEAP_ZERO_MEMORY", "1")
        case .heapTopDown: return ("WINE_HEAP_TOP_DOWN", "1")
        // The most processors the game copes with. Proton's entry for DIRT 5 ("performance cores
        // only") is left out: the runtime limits the count and cannot choose which cores.
        case .processorLimit: return ("WINE_CPU_TOPOLOGY", "")
        // The game's own OpenSSL crashes when it uses the processor's SHA instructions.
        case .noSHAInOpenSSL: return ("OPENSSL_ia32cap", "~0x20000000")
        // The game's first window must not take the show state its launcher started it with
        // (runtime patch 0122; Proton's table, newer than Proton 11.0-2e).
        case .ignoreStartupShowWindow: return ("WINE_IGNORE_STARTUP_SHOW_WINDOW", "1")
        // A KosmicKrisp driver option (a Mesa driconf name); MoltenVK ignores it.
        case .kosmicKrispFakeDepthBounds: return ("kk_fake_depth_bounds", "true")
        case .dllOverrides, .startupDialogs, .unrealEngine, .launchArguments: return nil
        }
    }

    /// The fixes a user can add to any game: plain switches. The others name files of one game;
    /// DLL overrides and launch arguments have settings of their own.
    public static let switches: [GameFixKind] = allCases.filter { $0.variable != nil && $0 != .processorLimit }

    /// The limits `processorLimit` takes.
    public static let processorLimits = 1...64

    /// What the fix does, in plain words. `detail` is its value, for the kinds that have one.
    public func summary(_ detail: String) -> String {
        switch self {
        case .heapDelayFree: return tr("gamefix.kind_delay_free")
        case .heapZeroMemory: return tr("gamefix.kind_zero_memory")
        case .heapTopDown: return tr("gamefix.kind_top_down")
        case .processorLimit: return tr("gamefix.kind_processors", detail)
        case .noSHAInOpenSSL: return tr("gamefix.kind_no_sha")
        case .ignoreStartupShowWindow: return tr("gamefix.kind_show_window")
        case .kosmicKrispFakeDepthBounds: return tr("gamefix.kind_depth_bounds")
        case .dllOverrides: return tr("gamefix.kind_dlls", detail)
        case .startupDialogs: return tr("gamefix.kind_dialogs")
        case .unrealEngine: return tr("gamefix.kind_unreal", detail)
        case .launchArguments: return tr("gamefix.kind_arguments", detail)
        }
    }

    /// Says that the known fix is turned off.
    public var offSummary: String { tr("profile.change_known_off", title) }

    /// The fix named without its value, for a profile that turns it off in any game.
    var title: String {
        switch self {
        case .processorLimit: return tr("gamefix.title_processors")
        case .dllOverrides: return tr("gamefix.title_dlls")
        case .unrealEngine: return tr("gamefix.title_unreal")
        case .launchArguments: return tr("gamefix.title_arguments")
        default: return summary("")
        }
    }
}

/// One fix of a game in the table, to show it.
public struct KnownGameFix: Hashable, Identifiable, Sendable {
    public var kind: GameFixKind
    /// Its value: the processor limit, the libraries, the arguments. Empty for a plain switch.
    public var detail: String = ""
    /// Where it comes from: Proton, Siliconium, FineWine.
    public var source: String

    public var id: Self { self }
    public var summary: String { kind.summary(detail) }
}

/// What the user changed about the fixes a prefix's games get: known ones turned off, others
/// added. It is part of the prefix's settings, so a profile carries it. It can only name fixes
/// FineWine has, never a variable of its own choice, and is read as strictly as the table.
public struct GameFixChanges: Codable, Equatable, Sendable {
    /// Known fixes that are not applied.
    public var off: Set<GameFixKind> = []
    /// Fixes added to every program in the prefix (`GameFixKind.switches`).
    public var added: Set<GameFixKind> = []
    /// A processor limit, in place of the game's known one if it has one.
    public var processorLimit: Int?

    public init(off: Set<GameFixKind> = [], added: Set<GameFixKind> = [], processorLimit: Int? = nil) {
        self.off = off
        self.added = added
        self.processorLimit = processorLimit
    }

    public var isEmpty: Bool { self == GameFixChanges() }

    /// Whether a fix of the user's own takes the place of the game's known one of this kind:
    /// then turning the known one on or off changes nothing.
    public func replaces(_ kind: GameFixKind) -> Bool {
        added.contains(kind) || (kind == .processorLimit && processorLimit != nil)
    }

    private struct Name: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
        static let off = Name(stringValue: "off"), added = Name(stringValue: "added")
        static let processorLimit = Name(stringValue: "processorLimit")
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Name.self)
        func invalid(_ key: Name, _ text: String) -> DecodingError {
            .dataCorruptedError(forKey: key, in: c, debugDescription: text)
        }
        if let unknown = c.allKeys.first(where: { !["off", "added", "processorLimit"].contains($0.stringValue) }) {
            throw invalid(unknown, "unknown name")
        }
        off = Set(try c.decodeIfPresent([GameFixKind].self, forKey: .off) ?? [])
        added = Set(try c.decodeIfPresent([GameFixKind].self, forKey: .added) ?? [])
        processorLimit = try c.decodeIfPresent(Int.self, forKey: .processorLimit)
        guard added.isSubset(of: GameFixKind.switches) else { throw invalid(.added, "a fix that cannot be added") }
        if let limit = processorLimit, !GameFixKind.processorLimits.contains(limit) {
            throw invalid(.processorLimit, "out of range")
        }
    }

    /// The changes stored with a prefix, without what this FineWine does not know.
    struct Readable: Decodable {
        var changes = GameFixChanges()

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Name.self)
            func kinds(_ key: Name) -> Set<GameFixKind> {
                Set(((try? c.decodeIfPresent([String].self, forKey: key)) ?? nil ?? []).compactMap(GameFixKind.init(rawValue:)))
            }
            changes.off = kinds(.off)
            changes.added = kinds(.added).intersection(GameFixKind.switches)
            let limit = (try? c.decodeIfPresent(Int.self, forKey: .processorLimit)) ?? nil
            changes.processorLimit = limit.flatMap { GameFixKind.processorLimits.contains($0) ? $0 : nil }
        }
    }

    /// Lists in a fixed order, so that the same changes always make the same file.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Name.self)
        if !off.isEmpty { try c.encode(off.map(\.rawValue).sorted(), forKey: .off) }
        if !added.isEmpty { try c.encode(added.map(\.rawValue).sorted(), forKey: .added) }
        try c.encodeIfPresent(processorLimit, forKey: .processorLimit)
    }

    /// The changes that do something: without the runtime's switches, only turning off the fixes
    /// FineWine applies itself.
    func effective(withSwitches: Bool) -> GameFixChanges {
        withSwitches ? self : GameFixChanges(off: off.intersection([.launchArguments, .unrealEngine]))
    }

    /// For the launch log, so that a report says the game did not start with the usual fixes.
    var note: String? {
        guard !isEmpty else { return nil }
        var parts: [String] = []
        if !off.isEmpty { parts.append("off: " + off.map(\.rawValue).sorted().joined(separator: ", ")) }
        if !added.isEmpty { parts.append("added: " + added.map(\.rawValue).sorted().joined(separator: ", ")) }
        if let processorLimit { parts.append("processorLimit: \(processorLimit)") }
        return "FineWine: this prefix changes the game fixes (\(parts.joined(separator: "; ")))"
    }
}

extension GameFixes {
    mutating func turnOn(_ kind: GameFixKind, value: String? = nil) {
        if let variable = kind.variable { environment[variable.name] = value ?? variable.value }
    }

    /// These fixes with the user's changes: some off, others added.
    func changed(by changes: GameFixChanges) -> GameFixes {
        var fixes = self
        for kind in changes.off {
            if let variable = kind.variable { fixes.environment[variable.name] = nil }
            switch kind {
            case .dllOverrides: fixes.dllOverrides = [:]
            case .startupDialogs: fixes.startupDialogExecutables = []
            case .unrealEngine: fixes.unrealEngine = nil
            default: break
            }
        }
        for kind in changes.added { fixes.turnOn(kind) }
        if let limit = changes.processorLimit { fixes.turnOn(.processorLimit, value: String(limit)) }
        return fixes
    }

    /// The fixes one by one, to show them.
    func list(source: String) -> [KnownGameFix] {
        GameFixKind.allCases.compactMap { kind in
            if let variable = kind.variable {
                guard let value = environment[variable.name] else { return nil }
                return KnownGameFix(kind: kind, detail: kind == .processorLimit ? value : "", source: source)
            }
            switch kind {
            case .dllOverrides where !dllOverrides.isEmpty:
                return KnownGameFix(kind: kind, detail: dllOverrides.keys.sorted().joined(separator: ", "), source: source)
            case .startupDialogs where !startupDialogExecutables.isEmpty:
                return KnownGameFix(kind: kind, source: source)
            case .unrealEngine:
                guard let settings = unrealEngine?.systemSettings else { return nil }
                return KnownGameFix(kind: kind, detail: settings.map { "\($0.name)=\($0.value)" }.joined(separator: ", "), source: source)
            default: return nil
            }
        }
    }
}

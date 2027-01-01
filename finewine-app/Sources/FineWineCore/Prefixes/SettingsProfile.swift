import Foundation

/// A set of prefix settings the user saved under a name, to make new prefixes from or to switch
/// a prefix to. What a game needs is applied by itself (`GameFixes`), whatever profile its prefix
/// uses; a profile can add to that or turn some of it off (`PrefixSettings.gameFixChanges`).
public struct SettingsProfile: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var settings: PrefixSettings

    public init(id: String = UUID().uuidString, name: String, settings: PrefixSettings) {
        self.id = id
        self.name = name
        self.settings = settings
    }

    /// Profiles written by older versions of FineWine had more fields (a summary, programs and
    /// launch arguments, installer hints); their name and settings are what is kept.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? id
        settings = try c.decodeIfPresent(PrefixSettings.self, forKey: .settings) ?? PrefixSettings()
    }
}

/// The user's profiles: one JSON file each in the Profiles folder.
public struct ProfileStore {
    public let paths: FineWinePaths
    public init(paths: FineWinePaths) { self.paths = paths }

    private var folder: URL { paths.profiles }

    /// Every profile that reads, by name. A file that does not read is left alone.
    public func list() -> [SettingsProfile] {
        files().map(\.profile)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func profile(id: String?) -> SettingsProfile? {
        guard let id else { return nil }
        return files().first { $0.profile.id == id }?.profile
    }

    /// Stores a new profile, or replaces the one with the same id (in the file it was read from).
    @discardableResult
    public func save(_ profile: SettingsProfile) throws -> SettingsProfile {
        let name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw FineWineError(tr("profile.err_empty_name")) }
        guard !list().contains(where: { $0.id != profile.id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw FineWineError(tr("profile.err_name_taken", name))
        }
        var profile = profile
        profile.name = name
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = files().first { $0.profile.id == profile.id }?.url
            ?? folder.appendingPathComponent("\(profile.id).json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(profile).write(to: url, options: .atomic)
        return profile
    }

    /// Removes the profile's file. Prefixes made from it keep their settings.
    public func delete(id: String) throws {
        for file in files() where file.profile.id == id {
            try FileManager.default.removeItem(at: file.url)
        }
    }

    // MARK: Sharing

    /// The extension of a shared profile file.
    public static let fileExtension = "finewine"
    /// The uniform type of a shared profile file (declared in the app's Info.plist).
    public static let typeIdentifier = "io.github.stoicswe.finewine.profile"

    /// What a `.finewine` file holds: a marker, a format version, and the profile.
    struct SharedFile: Codable {
        static let kind = "finewine-profile"
        static let currentVersion = 2
        /// Version 2 can change the game fixes. A profile that does not is still written as
        /// version 1; one that does is refused by an older FineWine, which would leave them out.
        static func version(for profile: SettingsProfile) -> Int { profile.settings.gameFixChanges.isEmpty ? 1 : 2 }
        var kind: String
        var version: Int
        var profile: SettingsProfile
    }

    /// The `.finewine` file for a profile, to give to someone else.
    public static func exportData(_ profile: SettingsProfile) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(SharedFile(kind: SharedFile.kind, version: SharedFile.version(for: profile), profile: profile))
    }

    /// Writes the profile as a `.finewine` file at `url`.
    public func export(_ profile: SettingsProfile, to url: URL) throws {
        try Self.exportData(profile).write(to: url, options: .atomic)
    }

    /// The game fixes of a `.finewine` file, read strictly: `PrefixSettings` leaves out what it
    /// cannot read, and a shared profile must not be added with a part of it missing.
    private struct StrictFixes: Decodable {
        struct Profile: Decodable { var settings: Settings? }
        struct Settings: Decodable { var gameFixChanges: GameFixChanges? }
        var profile: Profile
    }

    /// Reads a `.finewine` file without adding it, to show what it would change.
    public static func readShared(_ url: URL) throws -> SettingsProfile {
        let data: Data
        do { data = try Data(contentsOf: url) } catch {
            throw FineWineError(tr("profile.err_import_unreadable", url.lastPathComponent))
        }
        guard let file = try? JSONDecoder().decode(SharedFile.self, from: data), file.kind == SharedFile.kind else {
            throw FineWineError(tr("profile.err_import_not_profile", url.lastPathComponent))
        }
        guard file.version <= SharedFile.currentVersion else {
            throw FineWineError(tr("profile.err_import_newer", url.lastPathComponent))
        }
        guard (try? JSONDecoder().decode(StrictFixes.self, from: data)) != nil else {
            throw FineWineError(tr("profile.err_import_fixes", url.lastPathComponent))
        }
        var profile = file.profile
        profile.settings.keepFEXDownloadsInPrefix = true // Sharing a profile never transfers a folder grant.
        if profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            profile.name = url.deletingPathExtension().lastPathComponent
        }
        profile.name = SettingsChanges.oneLine(profile.name)
        return profile
    }

    /// Adds a shared profile. It gets an id of its own, so adding the same file twice makes two
    /// profiles, and a name of its own if one is taken ("Name 2").
    @discardableResult
    public func add(shared profile: SettingsProfile) throws -> SettingsProfile {
        try save(SettingsProfile(name: availableName(profile.name), settings: profile.settings))
    }

    /// Adds the profile in a `.finewine` file (`readShared`, `add`).
    @discardableResult
    public func importProfile(from url: URL) throws -> SettingsProfile {
        try add(shared: Self.readShared(url))
    }

    /// Stores settings that are about to be replaced as a profile, to go back to them. Nil when
    /// a profile has exactly these already.
    @discardableResult
    public func keep(_ settings: PrefixSettings, name: String) throws -> SettingsProfile? {
        if list().contains(where: { $0.settings == settings }) { return nil }
        return try save(SettingsProfile(name: availableName(name), settings: settings))
    }

    /// `name`, or "name 2", "name 3", … if a profile has it already.
    public func availableName(_ name: String) -> String {
        let taken = Set(list().map { $0.name.lowercased() })
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard taken.contains(name.lowercased()) else { return name }
        var number = 2
        while taken.contains("\(name) \(number)".lowercased()) { number += 1 }
        return "\(name) \(number)"
    }

    private func files() -> [(url: URL, profile: SettingsProfile)] {
        let urls = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        return urls.compactMap { url in
            guard let data = try? Data(contentsOf: url),
                  let profile = try? JSONDecoder().decode(SettingsProfile.self, from: data) else { return nil }
            return (url, profile)
        }
    }
}

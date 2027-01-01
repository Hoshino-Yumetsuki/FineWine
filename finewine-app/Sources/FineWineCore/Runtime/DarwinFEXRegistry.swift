// SPDX-License-Identifier: LGPL-2.1-or-later
import Foundation

/// Recurring Wine registry policy for a single Darwin FEX prefix. Fonts and the
/// first-boot palette belong to the runner, not to this settings projection.
public struct DarwinFEXRegistry: Encodable, Equatable, Sendable {
    public static let feature = "fex.registry.v1"
    public static let version = 1

    /// Only the ownership needed to undo edits. Commit this under the UUID lock
    /// after the guest has imported the script, not when the user saves a draft.
    public struct State: Codable, Equatable, Sendable {
        public let version: Int
        public let managedBuild: Bool
        public let overrides: [String]
        public let managedDesktop: Bool
    }

    /// Import `data` with regedit /S. Hash `cacheData` instead: it represents the
    /// destination, so one-shot deletions and build resets do not cause a second import.
    public let data: Data
    public let cacheData: Data
    public let state: State

    /// A legacy FEX prefix has no ownership record. Do not infer one from the
    /// ordinary Wine prefix's appliedSettings or delete values observed in user.reg.
    public init(settings: PrefixSettings, displayScale: Double, replacing previous: State? = nil) throws {
        if let previous {
            guard previous.version == Self.version,
                  previous.overrides == Set(previous.overrides).sorted(),
                  previous.overrides.allSatisfy({ Self.safeName($0) && $0 == $0.lowercased() }) else {
                throw FineWineError("invalid previous FEX registry state")
            }
        }

        // Validate only settings used here. A saved environment or cache preference
        // for a different backend must neither block launch nor reach the .reg file.
        var policy = PrefixSettings()
        policy.windowsVersion = settings.windowsVersion
        policy.windowsBuild = settings.windowsBuild
        policy.automaticDPI = settings.automaticDPI
        policy.dpi = settings.dpi
        policy.retinaMode = settings.retinaMode
        policy.virtualDesktop = settings.virtualDesktop
        let overrides = settings.dllOverrides.map { (name: DLLOverride.normalizedName($0.name), entry: $0) }
            .sorted { $0.name < $1.name }
        policy.dllOverrides = overrides.map { $0.entry }
        guard displayScale.isFinite, displayScale > 0,
              policy.dllOverrides.allSatisfy({ Self.safeName($0.name) }),
              policy.validationProblems().isEmpty else {
            throw FineWineError("invalid FEX registry settings")
        }
        if let desktop = policy.virtualDesktop,
           Int32(exactly: desktop.width) == nil || Int32(exactly: desktop.height) == nil {
            throw FineWineError("invalid FEX desktop dimensions")
        }

        state = State(version: Self.version, managedBuild: policy.effectiveWindowsBuild != nil,
                      overrides: overrides.map { $0.name }, managedDesktop: policy.virtualDesktop != nil)

        func script(replacing old: State?) -> Data {
            var edits = policy.windowsRegistryEdits(replacingBuild: old?.managedBuild == true,
                                                    previousOverrides: old?.overrides ?? [])
            // A named Wine version ignores HKLM\CurrentBuildNumber. Keep the
            // explicit build in the same scope as the version preset (abi12/0012).
            if let build = policy.effectiveWindowsBuild.flatMap(UInt32.init) {
                edits.append(.dword(PrefixSettings.wineKey, "VersionBuild", build))
            } else if old?.managedBuild == true {
                edits.append(.delete(PrefixSettings.wineKey, "VersionBuild"))
            }
            edits.append(policy.dpiEdit(displayScale: displayScale))
            edits += policy.virtualDesktopEdits(removeIfDisabled: old?.managedDesktop == true)
            return RegistryFile.data(edits)
        }
        cacheData = script(replacing: nil)
        data = previous == nil || previous == state ? cacheData : script(replacing: previous)
    }

    // RegistryFile escapes quotes and backslashes. A literal line break or NUL
    // can still split or truncate a regedit command, including a deletion.
    private static func safeName(_ name: String) -> Bool {
        !name.isEmpty && name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }
}

// SPDX-License-Identifier: LGPL-2.1-or-later
import Foundation

/// Narrow, typed inputs for the Wine combo controls, playback and Mesa.
/// Neither an arbitrary FINEWINE_* switch nor a cache path crosses this boundary.
public struct DarwinFEXGuestOptions: Encodable, Equatable, Sendable {
    public static let dropdowns = "FINEWINE_MAC_DROPDOWNS"
    public static let mesa = LaunchPlanner.mesaCacheSizeVariable
    public static let audio = "FINEWINE_AUDIO_FOLLOW_OUTPUT"
    public static let activation = "FINEWINE_FORCE_ACTIVATION"
    public static let names: Set<String> = [dropdowns, mesa, audio, activation]

    public let macDropdowns: Bool?
    public let followOutput: Bool?
    public let forceActivation: Bool?
    public let mesaCacheMiB: Int?

    public static func supportedNames(_ features: Set<RunnerHello.FEXSettingsFeature>) -> Set<String> {
        guard features.contains(.guestOptions) else { return [] }
        return features.contains(.mesaGraphics) ? names : names.subtracting([mesa])
    }

    /// Empty values restore the setting from the corresponding card. The
    /// effective row is chosen *after* merging prefix and program overrides.
    init?(_ rows: [EnvironmentVariable], software: Bool) throws {
        func last(_ key: String) -> String? {
            guard let value = rows.last(where: { $0.name == key })?.value, !value.isEmpty else { return nil }
            return value
        }
        func toggle(_ name: String) throws -> Bool? {
            guard let value = last(name) else { return nil }
            guard value == "0" || value == "1" else {
                throw FineWineError(tr("gamefiles.err_value", name, "0 / 1"))
            }
            return value == "1"
        }
        macDropdowns = try toggle(Self.dropdowns)
        followOutput = try toggle(Self.audio)
        forceActivation = try toggle(Self.activation)
        if software, let value = last(Self.mesa) {
            if value == "unlimited" { mesaCacheMiB = 0 }
            else {
                let unit = value.last
                let digits = value.dropLast()
                let scale = unit == "G" ? 1024 : 1
                guard unit == "M" || unit == "G", let amount = Int(digits), amount > 0,
                      String(amount) == digits, amount <= ShaderCacheLimit.maximumGiB * 1024 / scale else {
                    throw FineWineError(tr("gamefiles.err_value", Self.mesa, "512M / 16G / unlimited"))
                }
                mesaCacheMiB = amount * scale
            }
        } else { mesaCacheMiB = nil }
        if macDropdowns == nil && followOutput == nil && forceActivation == nil && mesaCacheMiB == nil { return nil }
    }
}

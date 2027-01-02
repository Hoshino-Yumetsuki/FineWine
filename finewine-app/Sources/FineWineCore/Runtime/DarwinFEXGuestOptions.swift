// SPDX-License-Identifier: LGPL-2.1-or-later
import Foundation

/// Narrow, typed inputs for the Wine combo controls, playback and Mesa.
/// Neither an arbitrary FINEWINE_* switch nor a cache path crosses this boundary.
public struct DarwinFEXGuestOptions: Encodable, Equatable, Sendable {
    public static let dropdowns = "FINEWINE_MAC_DROPDOWNS"
    public static let mesa = LaunchPlanner.mesaCacheSizeVariable
    public static let audio = "FINEWINE_AUDIO_FOLLOW_OUTPUT"
    public static let activation = "FINEWINE_FORCE_ACTIVATION"
    public static let activationFixes = "FINEWINE_ACTIVATION_FIXES"
    public static let gameInput = "FINEWINE_GAME_INPUT_SOURCE"
    public static let resync = "FINEWINE_DISPLAY_RESYNC"
    private static let base: Set<String> = [dropdowns, mesa, audio, activation]
    public static let names = base.union([gameInput, resync, activationFixes])

    public let macDropdowns: Bool?
    public let followOutput: Bool?
    public let forceActivation: Bool?
    public let mesaCacheMiB: Int?

    public static func supportedNames(_ features: Set<RunnerHello.FEXSettingsFeature>) -> Set<String> {
        var supported = features.contains(.guestOptions) ? base : []
        if !features.contains(.mesaGraphics) { supported.remove(mesa) }
        if features.contains(.activationFixes) { supported.insert(activationFixes) }
        if features.contains(.gameInputSource) { supported.insert(gameInput) }
        if features.contains(.displayResync) { supported.insert(resync) }
        return supported
    }

    /// Empty values restore the setting from the corresponding card. The
    /// effective row is chosen *after* merging prefix and program overrides.
    private static func last(_ key: String, in rows: [EnvironmentVariable]) -> String? {
        guard let value = rows.last(where: { $0.name == key })?.value, !value.isEmpty else { return nil }
        return value
    }

    static func toggle(_ name: String, in rows: [EnvironmentVariable]) throws -> Bool? {
        guard let value = last(name, in: rows) else { return nil }
        guard value == "0" || value == "1" else {
            throw FineWineError(tr("gamefiles.err_value", name, "0 / 1"))
        }
        return value == "1"
    }

    static func displayResync(in rows: [EnvironmentVariable]) throws -> String? {
        guard let value = last(resync, in: rows) else { return nil }
        guard value == "always" else { throw FineWineError(tr("gamefiles.err_value", resync, "always")) }
        return value
    }

    init?(_ rows: [EnvironmentVariable], software: Bool) throws {
        macDropdowns = try Self.toggle(Self.dropdowns, in: rows)
        followOutput = try Self.toggle(Self.audio, in: rows)
        forceActivation = try Self.toggle(Self.activation, in: rows)
        if software, let value = Self.last(Self.mesa, in: rows) {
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

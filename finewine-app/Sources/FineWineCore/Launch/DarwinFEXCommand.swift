// SPDX-License-Identifier: LGPL-2.1-or-later
import Foundation

/// Per-invocation rows for an already negotiated fex.launch-policy.v1 command.
/// The log destination stays with the caller, never in argv or the environment.
enum DarwinFEXCommand {
    static func environment(for program: Program, settings: PrefixSettings,
                            log: CommandLog) throws -> [EnvironmentVariable] {
        guard program.isCommand, program.runnerKey == nil, program.windowsPath.lowercased().hasSuffix(".exe"),
              WindowsPath.lastComponent(program.windowsPath).utf8.count > 4 else {
            throw FineWineError(tr("command.invalid"))
        }

        var rows = program.environment
        let selected = rows.last { $0.name == "WINEDEBUG" }?.value ?? settings.wineDebugChannels
        // An explicit empty override means silence on FEX, even with debug logging on.
        let base = selected.isEmpty ? "-all" : selected
        let channels = log.wineDebugChannels(appendingTo: base)

        // DarwinFEXLaunchPolicy delegates the grammar and combined byte limit to
        // DarwinFEXPlan. Check only the winning channels here, without probing an
        // audio device or resolving the user's archive preferences in the app.
        var check = PrefixSettings()
        check.matchAudioDevicePeriod = false
        check.metalPipelineArchive = false
        check.debugChannels = channels
        _ = try DarwinFEXPlan(settings: check, displayScale: 1)

        guard channels != base else { return rows }
        rows.removeAll { $0.name == "WINEDEBUG" }
        rows.append(EnvironmentVariable(name: "WINEDEBUG", value: channels))
        return rows
    }
}

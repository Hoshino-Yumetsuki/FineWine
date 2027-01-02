// SPDX-License-Identifier: LGPL-2.1-or-later
import AppKit
import FineWineCore

// The Cocoa display server currently exports the display containing the menu
// bar. NSScreen.main would follow the focus to unrelated windows and monitors.
do {
    let mode = CommandLine.arguments.dropFirst().first
    let limit = mode == "--check-document" ? DarwinFEXDocument.maxInputBytes : 32 << 10
    var input = Data()
    while let bytes = try FileHandle.standardInput.read(upToCount: 8192), !bytes.isEmpty {
        input.append(bytes)
        guard mode == nil || input.count <= limit else { throw FineWineError("oversized runner plan request") }
    }
    if let mode {
        guard CommandLine.arguments.count == 3, let state = Int32(CommandLine.arguments[2]),
              String(state) == CommandLine.arguments[2] else { throw FineWineError("invalid runner plan mode") }
        // Only the UUID directory descriptor owned by the supervisor selects the drive.
        var detected: String?
        switch mode {
        case "--apply-unreal": try DarwinFEXUnreal.apply(input: input, stateFD: state) { detected = $0 }
        case "--check-document": try DarwinFEXDocument.check(input: input, stateFD: state)
        case "--check-steam-program": detected = try DarwinFEXSteam.verifiedAppID(input: input, stateFD: state)
        default: throw FineWineError("invalid runner plan mode")
        }
        if let detected { FileHandle.standardOutput.write(Data(detected.utf8)) }
        exit(0)
    }
    let scale = NSScreen.screens.first?.backingScaleFactor ?? 1
    let appearance = MainActor.assumeIsolated {
        MacAppearance.resolve(NSAppearance.currentDrawing(), displayScale: scale)
    }
    let plan = try DarwinFEXLaunchPolicy(input: input, displayScale: scale, initialAppearance: appearance)
    FileHandle.standardOutput.write(try JSONEncoder().encode(plan))
} catch {
    // Don't include untrusted settings values in the runner's diagnostic stream.
    let message = (error as? FineWineError)?.message ?? "invalid FineWine prefix settings"
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(126)
}

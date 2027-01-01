// SPDX-License-Identifier: LGPL-2.1-or-later
import AppKit
import FineWineCore

// The Cocoa display server currently exports the display containing the menu
// bar. NSScreen.main would follow the focus to unrelated windows and monitors.
do {
    let input = FileHandle.standardInput.readDataToEndOfFile()
    if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--apply-unreal",
       let state = Int32(CommandLine.arguments[2]) {
        // The supervisor holds the prefix lock; no filesystem path from a
        // profile or an environment variable is used as the state directory.
        var detected: String?
        try DarwinFEXUnreal.apply(input: input, stateFD: state) { detected = $0 }
        if let detected { FileHandle.standardOutput.write(Data(detected.utf8)) }
        exit(0)
    }
    guard CommandLine.arguments.count == 1 else { throw FineWineError("invalid runner plan mode") }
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

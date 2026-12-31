// SPDX-License-Identifier: LGPL-2.1-or-later
import AppKit
import FineWineCore

// The Cocoa display server currently exports the display containing the menu
// bar. NSScreen.main would follow the focus to unrelated windows and monitors.
do {
    let input = FileHandle.standardInput.readDataToEndOfFile()
    let settings = try JSONDecoder().decode(PrefixSettings.self, from: input)
    let scale = NSScreen.screens.first?.backingScaleFactor ?? 1
    let appearance = MainActor.assumeIsolated {
        MacAppearance.resolve(NSAppearance.currentDrawing(), displayScale: scale)
    }
    let plan = try DarwinFEXPlan(settings: settings, displayScale: scale, initialAppearance: appearance)
    FileHandle.standardOutput.write(try JSONEncoder().encode(plan))
} catch {
    // Don't include untrusted settings values in the runner's diagnostic stream.
    let message = (error as? FineWineError)?.message ?? "invalid FineWine prefix settings"
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(126)
}

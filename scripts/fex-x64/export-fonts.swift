// SPDX-License-Identifier: LGPL-2.1-or-later
import Foundation

@main
enum ExportFonts {
    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("export-fonts: \(message)\n".utf8))
        exit(1)
    }

    static func main() {
        guard CommandLine.arguments.count == 2 else { fail("expected an output .reg path") }
        // This Wine doesn't have FineWine's wine.inf patch 0029. Export the English
        // names as well as the localized names normally written by the app.
        let key = CJKFonts.replacementsKey
        var edits = CJKFonts.registryEdits()
        let replacements = CJKFonts.replacements
        for (region, name) in [("JP", "Yu Gothic UI"), ("SC", "Microsoft YaHei"),
                               ("TC", "Microsoft JhengHei"), ("KR", "Malgun Gothic")] {
            guard let source = replacements.first(where: { $0.name == name }) else {
                fail("missing CJK font mapping for \(name)")
            }
            // DirectWrite requests Noto directly. Keep the full ordered list, not an alias chain.
            edits.append(.multiString(key, "Noto Sans CJK \(region)", source.macFonts))
        }
        edits.append(.multiString(key, "Segoe UI", ["Arial"]))
        edits.append(.multiString(key, "Segoe UI Symbol", ["Arial Unicode MS"]))

        let output = URL(fileURLWithPath: CommandLine.arguments[1])
        do {
            try RegistryFile.data(edits).write(to: output, options: .withoutOverwriting)
        } catch {
            fail("\(output.path): \(error.localizedDescription)")
        }
    }
}

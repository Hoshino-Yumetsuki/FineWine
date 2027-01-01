import XCTest
@testable import FineWine
@testable import FineWineCore

final class FEXGameFilesPresentationTests: XCTestCase {
    private typealias Failure = DarwinFEXGameFiles.Failure
    private typealias Selection = FEXGameFileIO.Selection

    private var prefix: Prefix {
        var metadata = PrefixMetadata(name: "Game", runtimeID: RuntimeStore.fexRunnerID)
        metadata.runnerTarget = "x64"
        return Prefix(metadata: metadata, directory: URL(fileURLWithPath: "/example/metadata", isDirectory: true))
    }

    func testActionsRequireTheSameStoppedFEXTargetNotJustItsNameOrID() throws {
        let original = prefix, target = GameFilesTarget(original)
        var renamed = original
        renamed.metadata.name = "Renamed"
        XCTAssertEqual(try target.checkedFEX(renamed, busy: false), renamed)
        XCTAssertThrowsError(try target.checkedFEX(original, busy: true)) {
            XCTAssertEqual($0 as? Failure, .busy)
        }

        var moved = original, switched = original, unknown = original
        moved.directory = URL(fileURLWithPath: "/example/other", isDirectory: true)
        switched.metadata.runtimeID = "local-wine"
        unknown.metadata.runnerTarget = nil
        let invalid: [Prefix?] = [nil, prefix, moved, switched, unknown]
        for current in invalid {
            XCTAssertThrowsError(try target.checkedFEX(current, busy: false)) {
                XCTAssertEqual($0 as? Failure, .unavailable)
            }
        }
        // Even reopening the tab with invalid FEX metadata cannot select local Wine I/O.
        XCTAssertTrue(unknown.isFEXMetadataPrefix)
        XCTAssertThrowsError(try GameFilesTarget(unknown).checkedFEX(unknown, busy: false))
    }

    func testFailuresDoNotSuggestOverwritingOrDisplayPrivatePaths() {
        let path = "/example/private/guest/game.ini"
        XCTAssertEqual(FEXGameFileIO.message(Failure.changed, name: path), tr("editor.changed_title"))
        XCTAssertEqual(FEXGameFileIO.message(Failure.busy, name: path), tr("runner.fex.busy"))
        XCTAssertEqual(FEXGameFileIO.message(Failure.budgetExceeded, name: path), tr("runner.fex.storage_limit"))
        XCTAssertEqual(FEXGameFileIO.message(FineWineError(path), name: path), tr("error.destination_unavailable"))
    }

    func testFinderObtainsFreshVerifiedRootsAndNeverInventsAMissingDirectory() throws {
        for root in GameFileRoot.allCases {
            let selection = Selection.root(root)
            let url = URL(fileURLWithPath: "/example/guest/\(root.rawValue)", isDirectory: true)
            let result = try selection.resolve(roots: { requested in
                XCTAssertEqual(requested, root)
                return [url]
            }, verify: { $0 == url ? $0 : nil })
            XCTAssertEqual(result, [url])
            XCTAssertThrowsError(try selection.resolve(roots: { _ in [] }, verify: { $0 }))
            XCTAssertThrowsError(try selection.resolve(roots: { _ in [url] }, verify: { _ in nil }))
        }
    }

    func testFinderRevalidatesEverySelectedItemOnEachClickOrRevealsNothing() throws {
        let folder = URL(fileURLWithPath: "/example/guest/game", isDirectory: true)
        let file = folder.appendingPathComponent("settings.ini", isDirectory: false)
        let selection = Selection.items([folder, file])
        var seen: [URL] = []
        let urls = try selection.resolve(roots: { _ in [] }, verify: { seen.append($0); return $0 })
        XCTAssertEqual(urls, [folder, file])
        XCTAssertEqual(seen, urls)
        XCTAssertThrowsError(try selection.resolve(roots: { _ in [folder] }, verify: { $0 == file ? nil : $0 })) {
            XCTAssertEqual($0 as? Failure, .unavailable)
        }
        XCTAssertThrowsError(try Selection.items([]).resolve(roots: { _ in [folder] }, verify: { $0 }))
    }

    func testReloadRequiresTheExactFreshRowEvenWithIdenticallyNamedFiles() throws {
        func group(_ path: String) -> GameFileGroup {
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            let file = GameFile(url: folder.appendingPathComponent("config.ini", isDirectory: false),
                                name: "config.ini", size: 12, modified: nil)
            return GameFileGroup(name: folder.lastPathComponent, folder: folder, files: [file])
        }
        let other = group("/example/other/game"), current = group("/example/guest/game")
        let url = current.files[0].url
        XCTAssertEqual(try FEXGameFileIO.refreshedFile(for: url, in: [other, current]), current.files[0])
        XCTAssertThrowsError(try FEXGameFileIO.refreshedFile(for: url, in: [other])) {
            XCTAssertEqual($0 as? Failure, .unavailable)
        }
        XCTAssertThrowsError(try FEXGameFileIO.refreshedFile(for: url, in: []))
    }
}

import XCTest
@testable import FineWineCore

final class GameFixTableTests: XCTestCase {
    private func table(_ games: String = "", programs: String = "", format: String = "1") throws -> GameFixTable {
        try GameFixTable(json: Data(#"{"format": \#(format), "games": [\#(games)], "programs": [\#(programs)]}"#.utf8))
    }

    private func game(_ fixes: String, id: String = "7") -> String {
        #"{"steamAppID": "\#(id)", "source": "test", "fixes": \#(fixes)}"#
    }

    private func program(_ fixes: String, executable: String = "a.exe") -> String {
        #"{"executable": "\#(executable)", "name": "A", "source": "test", "fixes": \#(fixes)}"#
    }

    func testTheBundledFileIsAccepted() throws {
        let bundled = try GameFixTable(json: Data(PackageResources.game_fixes_json))
        XCTAssertFalse(bundled.games.isEmpty)
        XCTAssertFalse(bundled.programs.isEmpty)
    }

    func testAGameCanHaveSeveralFixes() throws {
        let fixes = try table(game(#"{"heapDelayFree": true, "processorLimit": 1, "dllOverrides": {"ddraw": "n,b"}, "startupDialogs": ["My Game.exe"]}"#)).games["7"]
        XCTAssertEqual(fixes, GameFixes(environment: ["WINE_HEAP_DELAY_FREE": "1", "WINE_CPU_TOPOLOGY": "1"],
                                        dllOverrides: ["ddraw": "n,b"], startupDialogExecutables: ["My Game.exe"]))
    }

    func testOneBadEntryRejectsTheFile() {
        let good = game(#"{"heapTopDown": true}"#, id: "1")
        let badGames = [
            // not a fix the app knows, so no variable can come from the file
            game(#"{"environment": {"DYLD_INSERT_LIBRARIES": "/tmp/a.dylib"}}"#),
            game(#"{"PATH": "/tmp"}"#),
            game("{}"),
            game("[]"),
            game(#"{"heapTopDown": false}"#),
            game(#"{"heapTopDown": 1}"#),
            game(#"{"heapTopDown": "true"}"#),
            game(#"{"processorLimit": 0}"#),
            game(#"{"processorLimit": 65}"#),
            game(#"{"processorLimit": 1.5}"#),
            game(#"{"processorLimit": true}"#),
            game(#"{"processorLimit": "8"}"#),
            game(#"{"dllOverrides": {}}"#),
            game(#"{"dllOverrides": {"ddraw": "native"}}"#),
            game(#"{"dllOverrides": {"ddraw;winmm": "n"}}"#),
            game(#"{"dllOverrides": {"C:\\ddraw": "n"}}"#),
            game(#"{"startupDialogs": []}"#),
            game(#"{"startupDialogs": ["..\\a.exe"]}"#),
            game(#"{"startupDialogs": ["dir/a.exe"]}"#),
            game(#"{"startupDialogs": ["a.exe\n"]}"#),
            game(#"{"startupDialogs": ["a.bat"]}"#),
            game(#"{"unrealEngine": {"project": "../A", "systemSettings": [{"name": "r.a", "value": "0"}]}}"#),
            game(#"{"unrealEngine": {"project": "A", "systemSettings": []}}"#),
            game(#"{"unrealEngine": {"project": "A", "systemSettings": [{"name": "r.a", "value": "0\n[Other]"}]}}"#),
            game(#"{"heapTopDown": true}"#, id: "1"),       // listed twice
            game(#"{"heapTopDown": true}"#, id: "07"),
            game(#"{"heapTopDown": true}"#, id: "x"),
            #"{"steamAppID": "7", "fixes": {"heapTopDown": true}}"#,     // no source
            #"{"steamAppID": "7", "source": "test"}"#,
            #"{"steamAppID": "7", "source": "test", "resaon": "typo", "fixes": {"heapTopDown": true}}"#,
        ]
        XCTAssertNoThrow(try table(good))
        for bad in badGames { XCTAssertThrowsError(try table(good + "," + bad), bad) }

        let badPrograms = [
            program("{}"),
            program(#"{"heapTopDown": true}"#),
            program(#"{"launchArguments": ["force-d3d11"]}"#),
            program(#"{"launchArguments": ["-a b"]}"#),
            program(#"{"moltenVKOnly": true}"#, executable: "A.exe"),
            program(#"{"moltenVKOnly": true}"#, executable: "dir\\\\a.exe"),
        ]
        XCTAssertNoThrow(try table(programs: program(#"{"moltenVKOnly": true}"#)))
        for bad in badPrograms { XCTAssertThrowsError(try table(programs: bad), bad) }
    }

    func testAnotherFormatOrABrokenFileIsRejected() {
        XCTAssertThrowsError(try table(format: "2"))
        XCTAssertThrowsError(try table(format: "\"1\""))
        for text in ["", "[]", "{", #"{"format": 1}"#, #"{"format": 1, "games": [], "programs": [], "more": 1}"#] {
            XCTAssertThrowsError(try GameFixTable(json: Data(text.utf8)), text)
        }
    }

    func testTheErrorSaysWhereTheMistakeIs() {
        XCTAssertThrowsError(try table(game(#"{"heapTopDwon": true}"#))) {
            XCTAssertEqual($0 as? GameFixTable.Invalid, GameFixTable.Invalid(#"game 7: unknown name "heapTopDwon""#))
        }
    }
}

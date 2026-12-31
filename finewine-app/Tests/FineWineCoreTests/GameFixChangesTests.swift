import XCTest
@testable import FineWineCore

final class GameFixChangesTests: XCTestCase {
    private func changes(_ json: String) throws -> GameFixChanges {
        try JSONDecoder().decode(GameFixChanges.self, from: Data(json.utf8))
    }

    /// A prefix with the game of that Steam app id, and the environment and arguments it starts with.
    private func launch(steamAppID: String?, exe: String = "game.exe", on: Bool = true, _ changes: GameFixChanges,
                        environment: [EnvironmentVariable] = [], capabilities: [String]? = nil) throws -> LaunchPlan {
        let sandbox = Sandbox()
        let runtime = WineRuntime(manifest: RuntimeManifest(id: "r", name: "R", version: "1", wineVersion: "12.0", capabilities: capabilities),
                                  root: sandbox.makeRuntime(), kind: .managed)
        var prefix = Prefix(metadata: PrefixMetadata(name: "P", runtimeID: "r"), directory: sandbox.root.appendingPathComponent("pfx"))
        prefix.metadata.steamAppID = steamAppID
        prefix.metadata.settings.gameFixes = on
        prefix.metadata.settings.gameFixChanges = changes
        prefix.metadata.settings.environment = environment
        sandbox.write("MZ", to: prefix.driveC.appendingPathComponent("G/\(exe)"))
        return try LaunchPlanner(runtime: runtime, prefix: prefix, baseEnvironment: [:])
            .plan(for: Program(name: "G", windowsPath: #"C:\G\"# + exe))
    }

    func testWhatAGameStartsWith() throws {
        let cores = "WINE_CPU_TOPOLOGY", zero = "WINE_HEAP_ZERO_MEMORY"
        let farCry4 = "298110"
        let cases: [(id: String?, on: Bool, changes: GameFixChanges, cores: String?, zero: String?, why: String)] = [
            (farCry4, true, .init(), "16", nil, "no change: the known fix"),
            (farCry4, true, .init(off: [.processorLimit]), nil, nil, "the known fix turned off"),
            (farCry4, true, .init(processorLimit: 8), "8", nil, "the user's limit in place of the known one"),
            (farCry4, true, .init(off: [.processorLimit], processorLimit: 8), "8", nil, "a limit of the user's own is not the one turned off"),
            (farCry4, true, .init(added: [.heapZeroMemory]), "16", "1", "one more fix"),
            (farCry4, false, .init(added: [.heapZeroMemory], processorLimit: 8), nil, nil, "the switch turns the added ones off too"),
            ("999999999", true, .init(added: [.heapZeroMemory]), nil, "1", "a game that is not listed"),
            (nil, true, .init(added: [.heapZeroMemory]), nil, "1", "a game not from Steam"),
            (nil, true, .init(off: [.heapZeroMemory, .processorLimit]), nil, nil, "nothing to turn off"),
        ]
        for item in cases {
            let environment = try launch(steamAppID: item.id, on: item.on, item.changes).environment
            XCTAssertEqual(environment[cores], item.cores, item.why)
            XCTAssertEqual(environment[zero], item.zero, item.why)
        }
    }

    func testTheUsersOwnVariableAndTheRuntimeKeepTheLastWord() throws {
        let added = GameFixChanges(processorLimit: 8)
        XCTAssertEqual(try launch(steamAppID: nil, added, environment: [EnvironmentVariable(name: "WINE_CPU_TOPOLOGY", value: "2")])
            .environment["WINE_CPU_TOPOLOGY"], "2")
        XCTAssertNil(try launch(steamAppID: nil, added, capabilities: []).environment["WINE_CPU_TOPOLOGY"], "a runtime without the switches")
    }

    func testLaunchArgumentsCanBeTurnedOffAlone() throws {
        XCTAssertEqual(try launch(steamAppID: nil, exe: "Endfield.exe", .init()).arguments.dropFirst(), ["-force-d3d11"])
        XCTAssertEqual(try launch(steamAppID: nil, exe: "Endfield.exe", .init(off: [.launchArguments])).arguments.dropFirst(), [])
    }

    func testTheLaunchLogSaysWhatWasChanged() throws {
        let note = "FineWine: this prefix changes the game fixes (off: heapDelayFree; added: heapTopDown, heapZeroMemory; processorLimit: 4)"
        let all = GameFixChanges(off: [.heapDelayFree], added: [.heapZeroMemory, .heapTopDown], processorLimit: 4)
        XCTAssertTrue(try launch(steamAppID: nil, all).notes.contains(note))
        XCTAssertFalse(try launch(steamAppID: nil, on: false, all).notes.contains(note), "none are applied")
        XCTAssertFalse(try launch(steamAppID: nil, all, capabilities: []).notes.contains { $0.contains("game fixes") }, "the runtime has no switches")
        XCTAssertTrue(try launch(steamAppID: nil, .init(off: [.launchArguments, .heapDelayFree]), capabilities: []).notes
            .contains("FineWine: this prefix changes the game fixes (off: launchArguments)"), "FineWine applies this one itself")
        XCTAssertFalse(try launch(steamAppID: nil, .init()).notes.contains { $0.contains("game fixes") })
    }

    /// Every game in the table can be listed, and turning all its fixes off leaves none.
    func testEveryKnownFixCanBeShownAndTurnedOff() {
        XCTAssertFalse(GameFixTable.bundled.games.isEmpty)
        for (id, fixes) in GameFixTable.bundled.games {
            let list = fixes.list(source: GameFixTable.bundled.sources[id] ?? "")
            XCTAssertFalse(list.isEmpty, id)
            for fix in list {
                XCTAssertFalse(fix.source.isEmpty, id)
                XCTAssertFalse(fix.summary.contains("gamefix."), "\(id): \(fix.kind) has no text")
            }
            XCTAssertTrue(fixes.changed(by: GameFixChanges(off: Set(list.map(\.kind)))).isEmpty, id)
        }
    }

    func testChangesReadBackAsWritten() throws {
        let all = GameFixChanges(off: [.unrealEngine, .dllOverrides], added: Set(GameFixKind.switches), processorLimit: 64)
        for value in [GameFixChanges(), all] {
            XCTAssertEqual(try JSONDecoder().decode(GameFixChanges.self, from: JSONEncoder().encode(value)), value)
        }
    }

    private let malformed = [
        #"{"added": ["heapTopDwon"]}"#, #"{"off": ["WINEDEBUG"]}"#, #"{"environment": {"DYLD_INSERT_LIBRARIES": "/x"}}"#,
        #"{"added": ["dllOverrides"]}"#, #"{"added": ["launchArguments"]}"#, #"{"added": ["processorLimit"]}"#, #"{"added": "heapTopDown"}"#,
        #"{"processorLimit": 0}"#, #"{"processorLimit": 65}"#, #"{"processorLimit": -1}"#, #"{"processorLimit": "8"}"#, #"{"processorLimit": 1.5}"#, "[]", "true",
    ]

    func testMalformedChangesAreRejected() {
        for json in malformed { XCTAssertThrowsError(try changes(json), json) }
    }

    func testAPrefixWithChangesItCannotReadStillLoads() throws {
        for json in malformed {
            let settings = try JSONDecoder().decode(PrefixSettings.self, from: Data(#"{"dpi": 120, "gameFixChanges": \#(json)}"#.utf8))
            XCTAssertEqual(settings.dpi, 120)
            XCTAssertTrue(settings.gameFixChanges.isEmpty, json)
        }
    }

    func testAPrefixKeepsTheChangesItCanRead() throws {
        let json = #"{"off": ["heapDelayFree", "fromANewerOne"], "added": ["heapZeroMemory", "dllOverrides"], "processorLimit": 8, "new": 1}"#
        let settings = try JSONDecoder().decode(PrefixSettings.self, from: Data(#"{"gameFixChanges": \#(json)}"#.utf8))
        XCTAssertEqual(settings.gameFixChanges, GameFixChanges(off: [.heapDelayFree], added: [.heapZeroMemory], processorLimit: 8))
    }

    func testAnAddedFixTakesThePlaceOfTheKnownOne() {
        let changes = GameFixChanges(added: [.heapZeroMemory], processorLimit: 8)
        XCTAssertEqual(GameFixKind.allCases.filter(changes.replaces), [.heapZeroMemory, .processorLimit])
        XCTAssertEqual(GameFixKind.allCases.filter(GameFixChanges(off: [.heapTopDown]).replaces), [])
    }

    // MARK: Profiles

    func testASharedProfileCarriesTheChanges() throws {
        let sandbox = Sandbox(), store = ProfileStore(paths: sandbox.paths)
        let file = sandbox.root.appendingPathComponent("a.finewine")
        var settings = PrefixSettings()
        settings.gameFixChanges = GameFixChanges(off: [.heapDelayFree], added: [.heapZeroMemory], processorLimit: 8)
        try store.export(SettingsProfile(name: "Smoother", settings: settings), to: file)
        // An older FineWine would leave the fixes out without a word, so it must refuse the file.
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains(#""version" : 2"#))

        let read = try ProfileStore.readShared(file)
        XCTAssertEqual(read.settings, settings)
        XCTAssertEqual(store.list(), [], "reading does not add it")
        XCTAssertEqual(try store.add(shared: read).settings, settings)
    }

    func testASharedProfileWithAFixThatIsNotAllowedIsRefusedWhole() throws {
        let sandbox = Sandbox(), store = ProfileStore(paths: sandbox.paths)
        let file = sandbox.root.appendingPathComponent("bad.finewine")
        for json in malformed {
            sandbox.write(#"{"kind":"finewine-profile","version":2,"profile":{"id":"x","name":"y","settings":{"gameFixChanges":\#(json)}}}"#, to: file)
            XCTAssertThrowsError(try store.importProfile(from: file), json)
        }
        XCTAssertEqual(store.list(), [])
    }

    func testSettingsAboutToBeReplacedAreKeptOnce() throws {
        let store = ProfileStore(paths: Sandbox().paths)
        var mine = PrefixSettings()
        mine.dpi = 144
        XCTAssertEqual(try store.keep(mine, name: "Before")?.name, "Before")
        XCTAssertNil(try store.keep(mine, name: "Before"), "a profile has them already")
        mine.dpi = 168
        XCTAssertEqual(try store.keep(mine, name: "Before")?.name, "Before 2")
        XCTAssertEqual(store.list().map(\.settings.dpi), [144, 168])
    }
}

final class SettingsChangesTests: XCTestCase {
    override func setUp() { LanguageManager.shared.selectedLanguage = .en }

    private func summary(_ edit: (inout PrefixSettings) -> Void) -> [String] {
        var new = PrefixSettings()
        edit(&new)
        return SettingsChanges.summary(from: PrefixSettings(), to: new)
    }

    func testEachChangeIsSaid() {
        XCTAssertEqual(summary { _ in }, [])
        XCTAssertEqual(summary { $0.gameFixChanges = .init(added: [.heapZeroMemory], processorLimit: 8) },
                       ["Fix added: Clears memory before the game gets it", "Fix added: Tells the game there are at most 8 processors"])
        XCTAssertEqual(summary { $0.gameFixChanges.off = [.processorLimit] }, ["Known fix no longer used: Limit the processors the game sees"])
        XCTAssertEqual(summary { $0.metalHUD = true; $0.gameMode = false },
                       ["Turned off: Game Mode", "Turned on: Start with the Metal performance overlay shown"])
        XCTAssertEqual(summary { $0.environment = [EnvironmentVariable(name: "WINEDEBUG", value: "+all")] }, ["Environment variable set: WINEDEBUG=+all"])
        XCTAssertEqual(summary { $0.dllOverrides = [DLLOverride(name: "d3d11", order: .disabled)] }, ["Library order set: d3d11 (\(DLLLoadOrder.disabled.displayName))"])
        XCTAssertEqual(summary { $0.renderSizeEnabled = true; $0.renderScale = 50 }, ["Set a render size: 50", "Turned on: Set a render size"])
        // What could do harm is not below the rest.
        XCTAssertEqual(summary { $0.gameMode = false; $0.gameFixChanges.processorLimit = 1; $0.environment = [EnvironmentVariable(name: "A", value: "1")] }.first,
                       "Environment variable set: A=1")
        // Settings with no title are named, not left out.
        XCTAssertEqual(summary { $0.debugChannels = "+heap" }, ["Other settings changed: debugChannels"])
    }

    func testAValueCannotPassForAnotherLine() {
        XCTAssertEqual(summary { $0.environment = [EnvironmentVariable(name: "A", value: "1\n\nIt changes nothing.\r\u{2028}")] },
                       ["Environment variable set: A=1\u{23CE}\u{23CE}It changes nothing.\u{23CE}\u{23CE}"])
    }

    func testANameKeepsItsJoinedEmojiButCannotTurnTheTextAround() {
        for name in ["\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} Co-op", "\u{645}\u{6CC}\u{200C}\u{62E}\u{648}\u{627}\u{647}\u{645}"] {
            XCTAssertEqual(SettingsChanges.oneLine(name), name)
        }
        XCTAssertEqual(SettingsChanges.oneLine("a\u{202E}b\u{2066}c\u{0}d\u{85}e"), "a\u{23CE}b\u{23CE}c\u{23CE}d\u{23CE}e")
    }

    func testOnlyTheLastOfARepeatedVariableCounts() {
        func settings(_ values: [String]) -> PrefixSettings {
            var settings = PrefixSettings()
            settings.environment = values.map { EnvironmentVariable(name: "A", value: $0) }
            return settings
        }
        XCTAssertEqual(SettingsChanges.summary(from: settings(["1", "2"]), to: settings(["2", "1"])), ["Environment variable set: A=1"])
        XCTAssertEqual(SettingsChanges.summary(from: settings(["1", "2"]), to: settings(["2"])), [])
    }

    func testDirect3D9IsSaidOnce() throws {
        for backend in Direct3D9Backend.allCases where backend != PrefixSettings().direct3D9Backend {
            XCTAssertEqual(summary { $0.direct3D9Backend = backend }.count, 1, "\(backend)")
        }
    }

    func testEditsNotAppliedAreSaidToo() {
        var edited = PrefixSettings()
        edited.metalHUD = true
        XCTAssertEqual(SettingsChanges.summary(from: PrefixSettings(), edited: edited, to: PrefixSettings()),
                       ["Turned off: Start with the Metal performance overlay shown"])
        var profile = edited
        profile.gameFixChanges.processorLimit = 8
        XCTAssertEqual(SettingsChanges.summary(from: PrefixSettings(), edited: edited, to: profile).count, 2, "each is said once")
    }

    func testGoingBackSaysTheOpposite() {
        var old = PrefixSettings()
        old.gameFixChanges = .init(off: [.heapTopDown], added: [.heapZeroMemory], processorLimit: 8)
        old.environment = [EnvironmentVariable(name: "A", value: "1")]
        XCTAssertEqual(SettingsChanges.summary(from: old, to: PrefixSettings()), [
            "Environment variable removed: A", "Fix removed: Clears memory before the game gets it", "Fix removed: Tells the game there are at most 8 processors",
            "Known fix used again: Hands out memory from the highest addresses first"])
    }

    func testAnotherLimitIsNotAlsoTheKnownOneComingBack() {
        var old = PrefixSettings(), new = PrefixSettings()
        old.gameFixChanges.off = [.processorLimit]
        new.gameFixChanges.processorLimit = 8
        XCTAssertEqual(SettingsChanges.summary(from: old, to: new), ["Fix added: Tells the game there are at most 8 processors"])
    }

    /// The same variables and libraries under new ids are no change.
    func testIdsAreNotAChange() {
        var a = PrefixSettings(), b = PrefixSettings()
        a.environment = [EnvironmentVariable(name: "A", value: "1")]
        b.environment = [EnvironmentVariable(name: "A", value: "1")]
        XCTAssertEqual(SettingsChanges.summary(from: a, to: b), [])
    }

    func testEveryTitleIsOfASettingThatExists() throws {
        let stored = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(PrefixSettings())) as? [String: Any])
        XCTAssertEqual(SettingsChanges.titles.keys.filter { stored[$0] == nil }.sorted(), ["virtualDesktop"], "nil by default")
    }
}

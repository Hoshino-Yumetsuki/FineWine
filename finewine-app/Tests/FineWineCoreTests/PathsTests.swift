import XCTest
@testable import FineWineCore

final class PathsTests: XCTestCase {
    func testStandardLocations() {
        let paths = FineWinePaths.standard(environment: [:], home: URL(fileURLWithPath: "/Users/me"))
        XCTAssertEqual(paths.root.path, "/Users/me/Library/Application Support/FineWine")
        XCTAssertEqual(paths.shortcuts.path, "/Users/me/Applications/FineWine")
        XCTAssertEqual(paths.prefixes.path, "/Users/me/Library/Application Support/FineWine/Prefixes")
        XCTAssertEqual(paths.runtimes.lastPathComponent, "Runtimes")
        XCTAssertEqual(paths.logs.lastPathComponent, "Logs")
        XCTAssertEqual(paths.profiles.lastPathComponent, "Profiles")
    }

    func testHomeOverrideMovesEverything() {
        let paths = FineWinePaths.standard(environment: ["FINEWINE_HOME": "/tmp/fw"], home: URL(fileURLWithPath: "/Users/me"))
        XCTAssertEqual(paths.root.path, "/tmp/fw/Support")
        XCTAssertEqual(paths.shortcuts.path, "/tmp/fw/Shortcuts")
    }

    func testRelativeOverrideIsIgnored() {
        let paths = FineWinePaths.standard(environment: ["FINEWINE_HOME": "relative"], home: URL(fileURLWithPath: "/Users/me"))
        XCTAssertEqual(paths.root.path, "/Users/me/Library/Application Support/FineWine")
    }

    func testDualDevelopmentHomeIsSharedOnlyWithTheLocalFEXRunner() {
        let account = URL(fileURLWithPath: "/Users/me", isDirectory: true)
        let local = RunnerClient(executable: account, runtimeID: RuntimeStore.fexRunnerID)
        let other = RunnerClient(executable: account, runtimeID: "another-runner")
        let fallback = "/Users/me/Library/Application Support/FineWine-DualDev"
        for override in [nil, "relative", "/private/lab/"] as [String?] {
            var env = ["HOME": account.path]
            env[FineWinePaths.homeOverrideVariable] = override
            let paths = FineWinePaths.standard(environment: env, home: account, isolated: true)
            let expected = override == "/private/lab/" ? "/private/lab" : fallback
            XCTAssertEqual(paths.root.path, expected + "/Support")
            XCTAssertEqual(paths.shortcuts.path, expected + "/Shortcuts")
            XCTAssertEqual(local.processEnvironment(from: env, home: account, isolated: true), ["HOME": expected])
            XCTAssertEqual(other.processEnvironment(from: env, home: account, isolated: true), ["HOME": account.path])
        }
        XCTAssertTrue(SystemVolumes(isolated: true).mounted().isEmpty)
    }

    func testEnsureDirectoriesCreatesTheTree() throws {
        let sandbox = Sandbox()
        try sandbox.paths.ensureDirectories()
        for dir in [sandbox.paths.prefixes, sandbox.paths.runtimes, sandbox.paths.logs] {
            var isDir: ObjCBool = false
            XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir) && isDir.boolValue)
        }
        XCTAssertNoThrow(try sandbox.paths.ensureDirectories(), "safe to call again")
    }
}

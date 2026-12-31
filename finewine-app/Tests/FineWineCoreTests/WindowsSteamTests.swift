import XCTest
@testable import FineWineCore

final class WindowsSteamTests: XCTestCase {
    private let sandbox = Sandbox()
    private var prefix: URL { sandbox.root.appendingPathComponent("pfx") }
    private var steam: URL { prefix.appendingPathComponent("drive_c/Program Files (x86)/Steam") }
    private var apps: URL { steam.appendingPathComponent("steamapps") }

    private func manifest(_ id: String, name: String = "A Game", folder: String = "Game", flags: String = "4") -> String {
        """
        "AppState"
        {
        \t"appid"\t\t"\(id)"
        \t"LauncherPath"\t\t"C:\\\\Program Files (x86)\\\\Steam\\\\steam.exe"
        \t"name"\t\t"\(name)"
        \t"StateFlags"\t\t"\(flags)"
        \t"installdir"\t\t"\(folder)"
        \t"InstalledDepots"
        \t{
        \t\t"837"
        \t\t{
        \t\t\t"manifest"\t\t"58392071832"
        \t\t}
        \t}
        }
        """.replacingOccurrences(of: "\n", with: "\r\n")
    }

    private func write(_ text: String, as id: String) {
        sandbox.write(text, to: apps.appendingPathComponent("appmanifest_\(id).acf"))
    }

    private func makeLibrary() {
        sandbox.write("Windows client", to: steam.appendingPathComponent("steam.exe"))
        sandbox.write("", to: apps.appendingPathComponent("common/Game/Game.exe"))
    }

    func testInstalledGamesLaunchThroughSteamEvenWithAnUpdatePending() {
        makeLibrary()
        sandbox.write("", to: apps.appendingPathComponent("common/Other Game/bin/launch.exe"))
        write(manifest("8371", name: #"Traveler's \"Map\"™"#), as: "8371")
        write(manifest("9031", name: "雪: Part II", folder: "Other Game", flags: "6"), as: "9031")
        write(manifest("9012", flags: "1026"), as: "9012")
        write(manifest("228980", name: "Steamworks Common Redistributables"), as: "228980")

        let programs = WindowsSteam.installedPrograms(in: prefix).sorted { $0.arguments < $1.arguments }
        XCTAssertEqual(programs.map(\.name), [#"Traveler's "Map"™"#, "雪: Part II"])
        XCTAssertEqual(programs.map { ProgramScanner.splitArguments($0.arguments) }, [["-applaunch", "8371"], ["-applaunch", "9031"]])
        for program in programs {
            XCTAssertEqual(program.windowsPath, #"C:\Program Files (x86)\Steam\steam.exe"#)
            XCTAssertEqual(program.workingDirectory, #"C:\Program Files (x86)\Steam"#)
            XCTAssertTrue(program.iconPath.isEmpty)
        }
    }

    func testRequiresTheWindowsClientAndItsLocalGameFolder() throws {
        write(manifest("73"), as: "73")
        sandbox.write("", to: apps.appendingPathComponent("common/Game/game.exe"))
        XCTAssertTrue(WindowsSteam.installedPrograms(in: prefix).isEmpty)
        let exe = steam.appendingPathComponent("steam.exe")
        try FileManager.default.createDirectory(at: exe, withIntermediateDirectories: false)
        XCTAssertTrue(WindowsSteam.installedPrograms(in: prefix).isEmpty)
        try FileManager.default.removeItem(at: exe)
        sandbox.write("Windows client", to: exe)
        write(manifest("73", folder: "Missing"), as: "73")
        XCTAssertTrue(WindowsSteam.installedPrograms(in: prefix).isEmpty)
    }

    func testRejectsMismatchedMalformedAndNestedManifestFields() {
        makeLibrary()
        write(manifest("81"), as: "82")
        for id in ["0", "00083", "+84", "4294967296"] { write(manifest(id), as: id) }
        write(manifest("85", name: "   "), as: "85")
        write(manifest("86", flags: "+4"), as: "86")
        write(String(manifest("87").dropLast()), as: "87")
        write(manifest("88").replacingOccurrences(of: "\"StateFlags\"\t\t\"4\"", with: """
            "UserConfig"
            {
                "StateFlags" "4"
            }
            """), as: "88")
        write(manifest("89") + String(repeating: " ", count: 1 << 20), as: "89")
        XCTAssertTrue(WindowsSteam.installedPrograms(in: prefix).isEmpty)
    }

    func testInstallDirectoryMustBeOneComponent() {
        makeLibrary()
        for folder in [".", "..", "../common/Game", #"..\common\Game"#, "Game/Game.exe", "Game\0/../Game", "Game/"] {
            write(manifest("302", folder: folder), as: "302")
            XCTAssertTrue(WindowsSteam.installedPrograms(in: prefix).isEmpty, folder)
        }
    }

    func testLinksToFilesOrFoldersOutsideThePrefixAreNotFollowed() throws {
        makeLibrary()
        write(manifest("302"), as: "302")
        let fm = FileManager.default
        let outside = sandbox.root.appendingPathComponent("outside")
        for item in [prefix.appendingPathComponent("drive_c"), steam.deletingLastPathComponent(), steam,
                     steam.appendingPathComponent("steam.exe"), apps, apps.appendingPathComponent("appmanifest_302.acf"),
                     apps.appendingPathComponent("common"), apps.appendingPathComponent("common/Game")] {
            try fm.moveItem(at: item, to: outside)
            try fm.createSymbolicLink(at: item, withDestinationURL: outside)
            XCTAssertTrue(WindowsSteam.installedPrograms(in: prefix).isEmpty, item.path)
            try fm.removeItem(at: item)
            try fm.moveItem(at: outside, to: item)
        }
    }

    func testRecognisesOnlyWindowsSteamAppLaunchArguments() {
        let steam = #"C:\Program Files (x86)\Steam\steam.exe"#
        XCTAssertEqual(WindowsSteam.appID(windowsPath: #"%ProgramFiles(x86)%/Steam/STEAM.EXE"#,
                                          arguments: ["-AppLaunch", "9031", "-windowed"]), "9031")
        XCTAssertEqual(WindowsSteam.appID(windowsPath: steam, arguments: ["-applaunch", "4294967295"]), "4294967295")
        for path in [#"D:\Steam\steam.exe"#, #"C:\Tools\steam.exe"#, "steam.exe", "/Applications/Steam.app/Contents/MacOS/steam_osx"] {
            XCTAssertNil(WindowsSteam.appID(windowsPath: path, arguments: ["-applaunch", "9031"]), path)
        }
        for arguments in [[], ["-applaunch"], ["-silent", "-applaunch", "9031"], ["steam://run/9031"],
                          ["-applaunch", "0"], ["-applaunch", "+1"], ["-applaunch", "4294967296"], ["-applaunch", "1a"]] {
            XCTAssertNil(WindowsSteam.appID(windowsPath: steam, arguments: arguments), arguments.description)
        }
    }
}

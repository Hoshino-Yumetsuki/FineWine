// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import XCTest
@testable import FineWineCore

final class DarwinFEXSteamTests: XCTestCase {
    // Use an existing entry with an observable DLL fix. No Steam client, guest or game is started.
    private let appID = "500810"

    private func plan(_ input: [String: Any]) throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: input)
        let policy = try DarwinFEXLaunchPolicy(input: data, displayScale: 1)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(policy)) as? [String: Any])
    }

    private func launch(lookup: String?, program: String?, command: Bool = false, exe: String = "Arcanum.exe",
                        settings: [String: Any] = [:], environment: [[String: String]] = []) throws -> [String: Any] {
        var context: [String: Any] = ["executable": exe, "isCommand": command, "environment": environment]
        context["steamAppID"] = lookup
        context["steamProgramAppID"] = program
        return try plan(["settings": settings, "launch": context])
    }

    func testSavedIdentityIsSeparateFromFixesAndDoesNotEnableNativeSyscalls() throws {
        XCTAssertNotNil(GameFixTable.bundled.games[appID])
        for fixes in [false, true] {
            let result = try launch(lookup: appID, program: appID, settings: ["gameFixes": fixes])
            XCTAssertEqual(result["steamAppID"] as? String, appID)
            XCTAssertNil(result["steamProgramAppID"])
            XCTAssertEqual(result["dllOverrides"] as? [String: String], fixes ? ["ddraw": "n,b"] : [:])
            XCTAssertEqual(result["nativeSyscalls"] as? Bool, false)
            XCTAssertEqual(result["windowsEnvironment"] as? [String: String], [:])
            XCTAssertEqual(result["guestEnvironment"] as? [String: String], [:])
        }
    }

    func testLegacyOrDetectedIDIsLookupOnlyAndCannotOverrideTheSavedID() throws {
        let lookup = try launch(lookup: appID, program: nil)
        XCTAssertEqual(lookup["dllOverrides"] as? [String: String], ["ddraw": "n,b"])
        XCTAssertNil(lookup["steamAppID"])
        XCTAssertNil(try launch(lookup: nil, program: appID)["steamAppID"])
        XCTAssertNil(try launch(lookup: "553850", program: appID)["steamAppID"])
        XCTAssertNil(try launch(lookup: nil, program: nil)["steamAppID"])
    }

    func testNativeChildRelayDoesNotGrantAnIdentityOrPutItInTheBootstrapEnvironment() throws {
        let row = ["id": UUID().uuidString, "name": "WINE_HACK_NATIVE_SYSCALLS", "value": "1"]
        for id in [nil, appID] {
            let result = try launch(lookup: appID, program: id, settings: ["environment": [row]])
            XCTAssertEqual(result["nativeSyscalls"] as? Bool, true)
            XCTAssertEqual(result["steamAppID"] as? String, id)
            XCTAssertEqual(result["windowsEnvironment"] as? [String: String], [:])
            XCTAssertEqual(result["guestEnvironment"] as? [String: String], [:])
        }
    }

    func testNoIdentityForCommandsToolsOrHelpers() throws {
        XCTAssertNil(try launch(lookup: appID, program: appID, command: true)["steamAppID"])
        for exe in ["Steam.EXE", "fwsteam.exe", "IScriptEvaluator.exe", "cmd.exe", "reg.exe", "msiexec.exe",
                    "fex-x64-driver.exe", "unins000.exe", #"C:\FineWineInput\input.exe"#, "/tmp/Arcanum.exe"] {
            XCTAssertNil(try launch(lookup: appID, program: appID, exe: exe)["steamAppID"], exe)
        }
    }

    func testOnlyCanonicalPositiveGameAppIDsFitTheWindowsAppField() throws {
        for invalid in ["", "0", "0" + appID, "+" + appID, "-" + appID, " " + appID, appID + "\n", appID + "\0",
                        "５００８１０", "4294967296", "18446744073709551615", "228980", "zenlesszonezero"] {
            XCTAssertNil(try launch(lookup: invalid, program: invalid)["steamAppID"], invalid.debugDescription)
        }
    }

    func testSettingsAndEnvironmentCannotSupplyOrReplaceAnIdentity() throws {
        let names = ["SteamAppId", "sTEAmgaMEID", "STEAM_COMPAT_APP_ID", "SteamOverlayGameId"]
        let rows = names.map { ["name": $0, "value": "553850"] }
        let prefixRows = names.map { ["id": UUID().uuidString, "name": $0, "value": "553850"] }
        let settings: [String: Any] = ["steamAppID": appID, "steamProgramAppID": appID, "environment": prefixRows]
        XCTAssertNil(try plan(settings)["steamAppID"])
        XCTAssertNil(try plan(["settings": settings, "steamProgramAppID": appID])["steamAppID"])
        for id in [nil, appID] {
            let result = try launch(lookup: appID, program: id, settings: settings, environment: rows)
            XCTAssertEqual(result["steamAppID"] as? String, id)
            XCTAssertEqual(result["windowsEnvironment"] as? [String: String], [:])
            XCTAssertEqual(result["guestEnvironment"] as? [String: String], [:])
        }
        let features = Set(RunnerHello.FEXSettingsFeature.allCases)
        for name in names { XCTAssertFalse(DarwinFEXLaunchPolicy.supportsEnvironmentVariable(name, features: features)) }
    }
}

/// Only a disposable state directory and header bytes. No client, Wine, launch or host library.
final class DarwinFEXSteamInstallationTests: XCTestCase {
    private let box = Sandbox()
    private let fm = FileManager.default
    private let id = "500810"
    private let path = #"C:\Games\steamapps\common\Arcanum\Bin\Arcanum.exe"#
    private let uuid = UUID()
    private var state: URL { box.root.appendingPathComponent(uuid.uuidString.lowercased()) }
    private var owner: URL { state.appendingPathComponent("runner.owner") }
    private var drive: URL { state.appendingPathComponent("home/prefix/drive_c") }
    private var apps: URL { drive.appendingPathComponent("Games/steamapps") }
    private var manifest: URL { apps.appendingPathComponent("appmanifest_\(id).acf") }
    private var exe: URL { apps.appendingPathComponent("common/Arcanum/Bin/Arcanum.exe") }
    private var fd: Int32 = -1

    private func acf(app: String = "500810", flags: String = "4", folder: String = "Arcanum", extra: String = "") -> String {
        """
        "AppState" {
            "appid" "\(app)" "name" "Arcanum" "StateFlags" "\(flags)" "installdir" "\(folder)"
            "InstalledDepots" { "shared" { "appid" "553850" "StateFlags" "2" "installdir" "Other" } }
            \(extra)
        }
        """
    }

    private func image(machine: Int = 0x8664) -> Data {
        var data = PEBuilder.make(images: [])
        data.replaceSubrange(0x84..<0x86, with: Bytes.le16(machine))
        data.replaceSubrange(0x96..<0x98, with: Bytes.le16(2))
        data.replaceSubrange(0xd4..<0xd8, with: Bytes.le32(0x400))
        return data
    }

    override func setUpWithError() throws {
        try fm.createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        box.write(box.root.appendingPathComponent("Metadata").path, to: owner)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: owner.path)
        box.write(image(), to: exe)
        box.write(acf(), to: manifest)
        fd = open(state.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 3)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
    }

    override func tearDownWithError() throws {
        if fd >= 0 { close(fd) }
    }

    private func check(_ target: String? = nil, app: String? = nil, descriptor: Int32? = nil) throws -> String? {
        let request = ["windowsPath": target ?? path, "steamAppID": app ?? id]
        return try DarwinFEXSteam.verifiedAppID(input: JSONEncoder().encode(request), stateFD: descriptor ?? fd)
    }

    func testOnlyNamedManifestInTheSameLibraryConfirmsTheExecutable() throws {
        XCTAssertEqual(try check(), id)
        box.write("\u{feff}" + acf(flags: "6"), to: manifest) // FullyInstalled with update pending.
        XCTAssertEqual(try check(path.uppercased()), id)
        XCTAssertNil(try check(app: "553850"))
        try fm.moveItem(at: manifest, to: exe.deletingLastPathComponent().appendingPathComponent(manifest.lastPathComponent))
        box.write(acf(), to: drive.appendingPathComponent("Other/steamapps/" + manifest.lastPathComponent))
        for relative in ["common/Arcanum/Bin", "common/Arcanum", "common"] {
            box.write(id, to: apps.appendingPathComponent(relative + "/steam_appid.txt"))
        }
        XCTAssertNil(try check())
    }

    func testIncompleteMalformedMismatchedOrAmbiguousManifestDoesNotAuthorize() throws {
        for text in [acf(app: "553850"), acf(app: "0" + id), acf(flags: "2"), acf(flags: "+4"), acf(flags: "4294967300"),
                     acf(folder: "Other"), acf(folder: "Arcanum."), acf(folder: "Arcanum/Bin"), acf(folder: ".."),
                     acf(extra: #""AppID" "500810""#), acf(extra: #""InstallDir" { "other" "value" }"#),
                     acf().replacingOccurrences(of: #""StateFlags" "4""#, with: #""Config" { "StateFlags" "4" }"#),
                     String(acf().dropLast()), acf() + acf()] {
            box.write(text, to: manifest)
            XCTAssertNil(try check(), text)
        }
        box.write(acf() + String(repeating: " ", count: WindowsSteam.manifestLimit), to: manifest)
        XCTAssertNil(try check())
        box.write(Data([0xff, 0xfe]), to: manifest)
        XCTAssertNil(try check())
    }

    func testMustBorrowTheExclusiveRunnerClaimAndLeaveItIntact() throws {
        let other = open(state.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(other, 3)
        defer { close(other) }
        for invalid in [Int32(-1), AT_FDCWD, 0, 1, 2, other] { XCTAssertNil(try check(descriptor: invalid)) }
        XCTAssertEqual(try check(), id)
        XCTAssertNotEqual(flock(other, LOCK_SH | LOCK_NB), 0)
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        XCTAssertNil(try check())
        XCTAssertEqual(flock(other, LOCK_EX | LOCK_NB), 0, "the helper did not adopt the idle state")
        XCTAssertEqual(flock(other, LOCK_UN), 0)
        XCTAssertEqual(flock(fd, LOCK_SH | LOCK_NB), 0)
        XCTAssertNil(try check())
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        try fm.removeItem(at: owner)
        XCTAssertNil(try check())
    }

    func testNoLinksAtAnyDepthEvenWhenTheTargetIsTheOriginalFile() throws {
        let outside = box.root.appendingPathComponent("outside")
        for url in [owner, state.appendingPathComponent("home"), state.appendingPathComponent("home/prefix"), drive,
                    drive.appendingPathComponent("Games"), apps, manifest, apps.appendingPathComponent("common"),
                    apps.appendingPathComponent("common/Arcanum"), exe.deletingLastPathComponent(), exe] {
            try fm.moveItem(at: url, to: outside)
            try fm.createSymbolicLink(at: url, withDestinationURL: outside)
            XCTAssertNil(try check(), url.lastPathComponent)
            try fm.removeItem(at: url)
            try fm.moveItem(at: outside, to: url)
        }
        for url in [owner, manifest, exe] {
            try fm.linkItem(at: url, to: outside)
            XCTAssertNil(try check(), url.lastPathComponent)
            try fm.removeItem(at: outside)
        }
        XCTAssertEqual(try check(), id)
    }

    func testWindowsAliasesAndUnsafeFilesAreAmbiguous() throws {
        for url in [manifest, exe, exe.deletingLastPathComponent(), apps] {
            let alias = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent.uppercased() + ".")
            box.write("alias", to: alias)
            XCTAssertNil(try check(), alias.lastPathComponent)
            try fm.removeItem(at: alias)
            try fm.setAttributes([.posixPermissions: 0o777], ofItemAtPath: url.path)
            XCTAssertNil(try check(), url.lastPathComponent)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        for data in [Data(), Data("MZ".utf8), image(machine: 0xaa64), LinkBuilder.make(target: path)] {
            box.write(data, to: exe)
            XCTAssertNil(try check())
        }
        try fm.removeItem(at: exe)
        XCTAssertNil(try check())
        XCTAssertEqual(mkfifo(exe.path, 0o600), 0)
        XCTAssertNil(try check())
    }

    func testNoCommandProbeHelperShortcutOrStagedProgramEvenWithMatchingFiles() throws {
        for name in ["Steam.exe", "cmd.exe", "fex-x64-window.exe", "regedit.exe", "iscriptevaluator.exe", "Setup.exe",
                     "input.exe", "Game.lnk", "Game.url", "Downloads/Arcanum.exe", "FineWineInput/Arcanum.exe",
                     "_CommonRedist/Arcanum.exe", "Windows/Arcanum.exe", "steamapps/common/Arcanum/Arcanum.exe"] {
            box.write(image(), to: exe.deletingLastPathComponent().appendingPathComponent(name))
            let target = WindowsPath.directory(path) + "\\" + name.replacingOccurrences(of: "/", with: "\\")
            XCTAssertNil(try check(target), name)
        }
        for bad in ["D:" + path.dropFirst(2), path + " -arg", "\"" + path + "\"", path + ":stream", path + "\0",
                    path.replacingOccurrences(of: "Games", with: #"Games\..\Games"#), path.replacingOccurrences(of: "\\", with: "/")] {
            XCTAssertNil(try check(bad), bad)
        }
        let extra: [String: Any] = ["windowsPath": path, "steamAppID": id, "isCommand": true]
        for data in [Data(), Data("{}".utf8), try JSONSerialization.data(withJSONObject: extra), Data(count: 32_769)] {
            XCTAssertNil(try DarwinFEXSteam.verifiedAppID(input: data, stateFD: fd))
        }
    }
}

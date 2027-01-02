// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import XCTest
@testable import FineWineCore

final class DarwinFEXWinetricksTests: XCTestCase {
    private let box = Sandbox()
    private let wine = RecordingRunner()
    private let feature = "fex.winetricks-settings.v1"
    private let mesa = "fex.mesa-graphics.v1"
    private let id = RuntimeStore.fexRunnerID
    private var fullFeatures: [String] {
        ["fex.darwin.v1", feature, mesa, "fex.display.v1", "fex.native-controls.v1", "fex.appearance.v1"]
    }

    private func caches(home: URL? = nil) throws -> DarwinFEXShaderCaches {
        let path = home ?? box.root
        return try DarwinFEXShaderCaches(environment: ["HOME": path.path], home: path, isolated: false)
    }

    private func apply(_ service: PrefixService, _ names: Set<String>, in prefix: Prefix, log: URL, home: URL? = nil) async throws {
        try await service.installFEXWinetricks(names, in: prefix, log: log, caches: caches(home: home))
    }

    private func fixture(features: [String]? = nil) throws -> (PrefixService, Prefix, FakeRunner) {
        let hello = RunnerHello(protocol: 1, runner: id, features: features ?? ["fex.darwin.v1", feature])
        let fake = FakeRunner(in: box, hello: String(decoding: try JSONEncoder().encode(hello), as: UTF8.self))
        // Reuse FakeRunner's registration and call log, but don't execute its
        // shell stub. Simulate only the reg.exe data model in this test's HOME.
        box.write(#"{"running":[]}"#, to: fake.root.appendingPathComponent("running.json"))
        box.write(#"{"protocol":1,"status":"exited","exitCode":0}"#, to: fake.root.appendingPathComponent("launch.json"))
        box.write(#"""
        #!/usr/bin/python3 -IB
        import json, os, sys
        from pathlib import Path
        os.umask(0o077)
        root = Path(__file__).resolve().parents[2]
        args = sys.argv[1:]
        with (root / 'calls.log').open('a') as calls:
            print('\x1f'.join(args) + '\x1f', file=calls)
        if args[0] in ('hello', 'targets', 'running'):
            print((root / (args[0] + '.json')).read_text())
        elif args[0] == 'check' and args[-2:] == ['--target', 'x64']:
            print('{"ok":true}')
        elif args[0] == 'launch' and args[-2] == '--result':
            result = Path(args[-1])
            reply = root / result.name
            with result.open('xb') as dest:
                dest.write((reply if reply.exists() else root / 'launch.json').read_bytes())
            if json.loads(result.read_bytes()).get('exitCode') != 0 or (root / 'no-write').exists():
                sys.exit(0)
            prefix = Path(args[2])
            uid = json.loads((prefix / 'finewine.json').read_bytes())['id'].lower()
            state = root.parent / 'Library/Application Support/FineWine-FEX-Darwin' / uid
            hive = state / 'home/prefix/user.reg'
            hive.parent.mkdir(parents=True, exist_ok=True)
            (state / 'runner.owner').write_text(str(prefix))
            sections = {r'Control Panel\\Desktop': {}}
            if hive.exists():
                for line in hive.read_text().splitlines():
                    if line.startswith('['):
                        values = sections.setdefault(line[1:-1], {})
                    elif line.startswith('"'):
                        field, data = line.split('=', 1)
                        values[field] = data
            cmd = [args[i+1] for i, arg in enumerate(args) if arg == '--arg']
            values = sections.setdefault(cmd[1][5:].replace('\\', '\\\\'), {})
            field = json.dumps(cmd[3])
            if cmd[0] == 'delete':
                del values[field]
            else:
                values[field] = json.dumps(cmd[7]) if cmd[5] == 'REG_SZ' else 'dword:%08x' % int(cmd[7])
            with hive.open('w') as out:
                print('WINE REGISTRY Version 2', file=out)
                for section, values in sections.items():
                    print('[' + section + ']', file=out)
                    for field, data in values.items():
                        print(field + '=' + data, file=out)
        else:
            sys.exit(127)
        """#, to: fake.executable)
        fake.install(in: box, id: id)
        let store = RuntimeStore(paths: box.paths, bundledRoot: nil, volumes: FakeVolumes())
        let service = PrefixService(paths: box.paths, runner: wine, runtimes: store, volumes: FakeVolumes())
        let prefix = try service.createPrefix(name: "Offline settings", runtime: XCTUnwrap(store.runtime(id: id)), runnerTarget: "x64")
        return (service, prefix, fake)
    }

    private func refuse(_ action: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do { try await action(); XCTFail("Expected refusal", file: file, line: line) } catch { }
    }

    func testSettingsOnlyCatalogNeverUsesScriptOrDetectsFilesInMetadata() async throws {
        let (service, prefix, fake) = try fixture()
        box.write("fontsmooth=gray", to: prefix.directory.appendingPathComponent("winetricks.log"))
        let catalog = try await service.winetricksCatalog(in: prefix)
        XCTAssertTrue(catalog.offlineSettings)
        XCTAssertEqual(catalog.verbs.map(\.id), ["fontsmooth=disable", "fontsmooth=gray", "fontsmooth=rgb", "fontsmooth=bgr",
                                                "fontgamma=1000", "fontgamma=1400", "fontgamma=1800", "fontgamma=2200", "fontgamma=default"])
        XCTAssertNil(catalog.currentSettings)
        XCTAssertTrue(catalog.verbs.allSatisfy { $0.category == .settings && !$0.manualDownload && !$0.title.isEmpty })
        XCTAssertEqual(catalog.rows(in: .settings, search: "RGB", sort: .name, ascending: true).map(\.id), ["fontsmooth=rgb"])
        XCTAssertTrue(catalog.rows(in: .dlls, search: "", sort: .name, ascending: false).isEmpty)
        XCTAssertTrue(catalog.rows(in: .fonts, search: "", sort: .name, ascending: false).isEmpty)
        XCTAssertNotNil(catalog.conflict(for: ["fontsmooth=gray", "fontsmooth=rgb"]))
        let refreshed = await catalog.refreshed(in: prefix)
        XCTAssertTrue(refreshed.installed.isEmpty)
        XCTAssertThrowsError(try service.winetricksPlan(["fontsmooth=gray"], in: prefix, catalog: catalog, script: fake.executable))
        XCTAssertFalse(FileManager.default.fileExists(atPath: box.paths.root.appendingPathComponent("Winetricks").path))
        XCTAssertTrue(fake.calls("launch").isEmpty)
    }

    func testWineD3DAndFontChoicesShareTheCatalogButNotASetting() throws {
        let catalog = WinetricksCatalog(fexWineD3D: true)
        let choices = catalog.rows(in: .settings, search: "csmt", sort: .name, ascending: true)
        XCTAssertEqual(choices.map(\.id), ["csmt=default", "csmt=force", "csmt=off", "csmt=on"])
        XCTAssertTrue(catalog.verbs.allSatisfy { $0.category == .settings && !$0.manualDownload && !$0.title.isEmpty })
        let off = try XCTUnwrap(choices.first { $0.id == "csmt=off" })
        let on = try XCTUnwrap(choices.last)
        let rgb = try XCTUnwrap(catalog.verbs.first { $0.id == "fontsmooth=rgb" })
        let combined = catalog.checking([on], in: ["fontsmooth=gray", "csmt=off"])
        XCTAssertEqual(combined, ["fontsmooth=gray", "csmt=on"])
        XCTAssertEqual(catalog.checking([rgb], in: combined), ["fontsmooth=rgb", "csmt=on"])
        XCTAssertEqual(try catalog.selection(catalog.checking([off, rgb], in: combined)).map(\.id), ["fontsmooth=rgb", "csmt=off"])
        XCTAssertNotNil(catalog.conflict(for: catalog.checking(choices, in: combined)))
        XCTAssertThrowsError(try catalog.selection(["csmt=off", "csmt=on", "fontsmooth=gray"]))
        XCTAssertThrowsError(try WinetricksCatalog(fexWineD3D: false).selection(combined))
    }

    func testOfflineSelectionReplacesOnlyTheChangedFamiliesAcrossSearchResults() throws {
        let catalog = WinetricksCatalog(fexWineD3D: true)
        let original: Set<String> = ["fontsmooth=bgr", "csmt=on", "cfc=disabled", "gsm=1", "psm=0", "vsm=2",
                                     "renderer=no3d", "videomemorysize=512"]
        let replacements = ["csmt=force", "cfc=enabled", "psm=3", "renderer=gl", "videomemorysize=default"]
        let rows = try replacements.map { id in
            try XCTUnwrap(catalog.rows(in: .settings, search: id.uppercased(), sort: .name, ascending: false).first { $0.id == id })
        }
        let selected = catalog.checking(rows, in: original)
        XCTAssertEqual(try catalog.selection(selected).map(\.id), ["fontsmooth=bgr", "csmt=force", "cfc=enabled",
                       "gsm=1", "psm=3", "vsm=2", "renderer=gl", "videomemorysize=default"])
        for id in replacements {
            XCTAssertThrowsError(try catalog.selection(original.union([id])), id)
        }
        let allPS = catalog.rows(in: .settings, search: "psm=", sort: .name, ascending: true)
        XCTAssertThrowsError(try catalog.selection(catalog.checking(allPS, in: selected)))
        XCTAssertEqual(catalog.rows(in: .settings, search: "videomemorysize=", sort: .name, ascending: false).count, 4)
    }

    func testWineD3DReceiptIsRequiredAgainBeforeAnyPartOfACombination() async throws {
        let (service, prefix, fake) = try fixture(features: ["fex.darwin.v1", feature, mesa])
        let catalog = try await service.winetricksCatalog(in: prefix)
        let names: Set<String> = ["fontsmooth=gray", "cfc=enabled", "psm=2", "videomemorysize=1024"]
        XCTAssertEqual(try catalog.selection(names).map(\.id), ["fontsmooth=gray", "cfc=enabled", "psm=2", "videomemorysize=1024"])
        box.write(#"{"protocol":1,"runner":"fex-darwin-x64","features":["fex.darwin.v1","fex.winetricks-settings.v1","fex.mesa-graphics.v10"]}"#,
                  to: fake.root.appendingPathComponent("hello.json"))
        let log = service.logFile(for: prefix, name: "Stale")
        await refuse { try await apply(service, names, in: prefix, log: log) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path))
        XCTAssertTrue(fake.calls("launch").isEmpty && wine.started.isEmpty && wine.ran.isEmpty)
        let current = try await service.winetricksCatalog(in: prefix)
        XCTAssertFalse(current.verbs.contains(where: \.wineD3D))
        for verb in catalog.verbs where verb.wineD3D {
            XCTAssertThrowsError(try current.selection(["fontsmooth=gray", verb.id]), verb.id)
        }
        XCTAssertNoThrow(try current.selection(["fontsmooth=gray"]))
    }

    func testThemeRequiresTheUXThemeConsumerAndDoesNotOverwriteTheManagedPalette() async throws {
        let (service, prefix, fake) = try fixture(features: fullFeatures)
        let catalog = try await service.winetricksCatalog(in: prefix)
        let choices: Set<String> = ["fontgamma=1800", "theme=dark"]
        XCTAssertEqual(try catalog.selection(choices).map(\.id), ["fontgamma=1800", "theme=dark"])
        XCTAssertThrowsError(try catalog.selection(choices.union(["theme=light"])))
        let reset = try XCTUnwrap(catalog.verbs.first { $0.id == "theme=default" })
        XCTAssertFalse(catalog.canCheck(reset))
        await refuse {
            try await apply(service, [reset.id, "fontgamma=1800"], in: prefix, log: service.logFile(for: prefix, name: "Empty"))
        }
        XCTAssertTrue(fake.calls("launch").isEmpty)
        try await apply(service, choices, in: prefix, log: service.logFile(for: prefix, name: "Dark"))
        let key = #"HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize"#
        let expected = [(#"HKCU\Control Panel\Desktop"#, "FontSmoothingGamma", "1800"),
                        (key, "AppsUseLightTheme", "0"), (key, "SystemUsesLightTheme", "0")]
        XCTAssertEqual(fake.calls("launch").count, expected.count)
        for (call, edit) in zip(fake.calls("launch"), expected) {
            let result = URL(fileURLWithPath: try XCTUnwrap(call.last))
            XCTAssertEqual(call, RunnerClient.launchArguments(prefix: prefix.directory, target: "x64",
                program: .path(DarwinFEXWinetricks.executable), arguments: ["add", edit.0,
                    "/v", edit.1, "/t", "REG_DWORD", "/d", edit.2, "/f"], result: result))
        }
        let report = catalog.reporting(try DarwinFEXWinetricks.read(in: prefix, caches: caches()))
        XCTAssertTrue(report.canCheck(reset))
        XCTAssertTrue(try XCTUnwrap(report.currentSettings).isSuperset(of: choices))
        for missing in ["fex.native-controls.v1", "fex.display.v1", "fex.appearance.v1"] {
            let hello = RunnerHello(protocol: 1, runner: id, features: fullFeatures.filter { $0 != missing } + [missing + "0"])
            box.write(try JSONEncoder().encode(hello), to: fake.root.appendingPathComponent("hello.json"))
            await refuse {
                try await apply(service, ["theme=light", "fontgamma=1000"], in: prefix, log: service.logFile(for: prefix, name: "Stale"))
            }
        }
        XCTAssertEqual(fake.calls("launch").count, expected.count)
    }

    func testReadbackChecksTypesCompleteGroupsAndOnlyGlobalHKCU() throws {
        let user = WineRegistryReader(text: #"""
        WINE REGISTRY Version 2
        [Control Panel\\Desktop]
        "FontSmoothing"="2"
        "FontSmoothingType"=dword:00000002
        "FontSmoothingOrientation"=dword:00000000
        "FontSmoothingGamma"=dword:00000708
        [Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize]
        "AppsUseLightTheme"=dword:00000000
        "SystemUsesLightTheme"=dword:00000001
        [SOFTWARE\\Wine\\Direct3D]
        "CSMT"=dword:00000003
        "MaxShaderModelGS"="2"
        "MaxShaderModelPS"=dword:00000005
        "renderer"="no3d"
        "shader_backend"="arb"
        [Software\\Wine\\AppDefaults\\Other.exe\\Direct3D]
        "MaxShaderModelVS"=dword:00000001
        "renderer"="gl"
        "VideoMemorySize"="512"
        """#)
        let catalog = WinetricksCatalog(fexWineD3D: true, fexTheme: true).reporting(user)
        XCTAssertEqual(catalog.currentSettings, ["fontsmooth=bgr", "fontgamma=1800", "csmt=force", "cfc=default",
                                                 "vsm=default", "renderer=no3d", "videomemorysize=default"])
        XCTAssertTrue(catalog.installed.isEmpty)
        XCTAssertNil(catalog.reporting(nil).currentSettings)
        let partial = WineRegistryReader(text: #"""
        [Control Panel\\Desktop]
        "FontSmoothing"="2"
        "FontSmoothingType"=dword:00000002
        [Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize]
        "AppsUseLightTheme"=dword:00000001
        """#)
        XCTAssertEqual(WinetricksCatalog(fexWineD3D: false, fexTheme: true).reporting(partial).currentSettings, [])
    }

    func testRepeatedApplyAndSelectiveResetSkipOnlyProvenMatches() async throws {
        let (service, prefix, fake) = try fixture(features: fullFeatures)
        let user = try caches()
        let catalog = try await service.winetricksCatalog(in: prefix)
        let choices: Set<String> = ["theme=light", "fontgamma=2200", "csmt=on", "psm=2"]
        try await apply(service, choices, in: prefix, log: service.logFile(for: prefix, name: "First"))
        let first = fake.calls("launch").count
        XCTAssertEqual(first, 5)
        try await apply(service, choices, in: prefix, log: service.logFile(for: prefix, name: "Repeat"))
        XCTAssertEqual(fake.calls("launch").count, first)
        let reset: Set<String> = ["theme=default", "csmt=default", "vsm=default", "videomemorysize=default"]
        for index in 1...2 {
            try await apply(service, reset, in: prefix, log: service.logFile(for: prefix, name: "Reset \(index)"))
            XCTAssertEqual(fake.calls("launch").count, first + 3)
            let report = catalog.reporting(try DarwinFEXWinetricks.read(in: prefix, caches: user))
            XCTAssertTrue(try XCTUnwrap(report.currentSettings).isSuperset(of: reset.union(["fontgamma=2200", "psm=2"])))
        }
        let deleted = fake.calls("launch").dropFirst(first)
        XCTAssertTrue(deleted.allSatisfy { $0.contains("delete") && $0.contains("/v") })
        XCTAssertEqual(deleted.compactMap { args in args.first { ["AppsUseLightTheme", "SystemUsesLightTheme", "csmt"].contains($0) } },
                       ["AppsUseLightTheme", "SystemUsesLightTheme", "csmt"])
    }

    func testExitZeroWithoutPersistingIsNotSuccessAndDoesNotLogTheHive() async throws {
        let (service, prefix, fake) = try fixture(features: fullFeatures)
        try await apply(service, ["theme=dark"], in: prefix, log: service.logFile(for: prefix, name: "Initial"))
        box.write("", to: fake.root.appendingPathComponent("no-write"))
        let log = service.logFile(for: prefix, name: "Unchanged")
        await refuse { try await apply(service, ["theme=light"], in: prefix, log: log) }
        let output = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(output.contains("HKCU ≠ theme=light"))
        XCTAssertFalse(output.contains("WINE REGISTRY"))
        XCTAssertFalse(service.wineAheadGate.isHeld(prefix.id))
        XCTAssertTrue(RunnerProcesses.shared.pids(prefix: prefix.directory).isEmpty)
    }

    func testBusyUnownedRedirectedOrCorruptHiveNeverProvidesDefaultsOrAllowsAnEdit() async throws {
        let (service, prefix, fake) = try fixture(features: fullFeatures)
        let store = try caches()
        let state = store.root.appendingPathComponent(prefix.id.uuidString.lowercased())
        let hive = state.appendingPathComponent("home/prefix/user.reg")
        box.write("WINE REGISTRY Version 2\n[Control Panel\\\\Desktop]\n", to: prefix.directory.appendingPathComponent("user.reg"))
        XCTAssertNil(try DarwinFEXWinetricks.read(in: prefix, caches: store))
        try await apply(service, ["fontsmooth=disable"], in: prefix, log: service.logFile(for: prefix, name: "Create"))
        let saved = try Data(contentsOf: hive)
        func reject() async {
            XCTAssertThrowsError(try DarwinFEXWinetricks.read(in: prefix, caches: store))
            await refuse { try await apply(service, ["fontgamma=1000", "csmt=default"], in: prefix,
                                            log: service.logFile(for: prefix, name: "Reject")) }
            XCTAssertEqual(fake.calls("launch").count, 1)
        }
        let claim = try DarwinFEXLocalDirectory(state)
        XCTAssertEqual(flock(claim.fd, LOCK_EX | LOCK_NB), 0)
        await reject()
        XCTAssertEqual(flock(claim.fd, LOCK_UN), 0)
        let fm = FileManager.default
        let outside = box.root.appendingPathComponent("outside.reg")
        try fm.moveItem(at: hive, to: outside)
        try fm.createSymbolicLink(at: hive, withDestinationURL: outside)
        await reject()
        try fm.removeItem(at: hive)
        try fm.linkItem(at: outside, to: hive)
        await reject()
        try fm.removeItem(at: hive)
        XCTAssertEqual(mkfifo(hive.path, 0o600), 0)
        await reject()
        try fm.removeItem(at: hive)
        for bad in ["", "bad\n", "WINE REGISTRY Version 2\n", "WINE REGISTRY Version 2\n[Control Panel\\\\Desktop]\n\0\n"] {
            box.write(bad, to: hive)
            await reject()
        }
        box.write(saved, to: hive)
        box.write("wrong", to: state.appendingPathComponent("runner.owner"))
        await reject()
        XCTAssertEqual(try Data(contentsOf: outside), saved)
    }

    func testOnlyFixedGuestRegistryArgumentsNoShellOrFolderGrants() async throws {
        let (service, prefix, fake) = try fixture(features: ["fex.darwin.v1", feature, mesa])
        let log = service.logFile(for: prefix, name: "Winetricks")
        let metadata = prefix.directory.appendingPathComponent(PrefixStore.metadataName)
        let old = try Data(contentsOf: metadata)
        try await apply(service, ["csmt=on", "fontsmooth=bgr"], in: prefix, log: log)
        let calls = fake.calls("launch")
        let desktop = #"HKCU\Control Panel\Desktop"#
        let edits = [(desktop, "FontSmoothingOrientation", "REG_DWORD", "0"), (desktop, "FontSmoothingType", "REG_DWORD", "2"),
                     (desktop, "FontSmoothing", "REG_SZ", "2"), (#"HKCU\Software\Wine\Direct3D"#, "csmt", "REG_DWORD", "1")]
        XCTAssertEqual(calls.count, edits.count)
        XCTAssertEqual(Set(calls.compactMap(\.last)).count, edits.count)
        for (call, edit) in zip(calls, edits) {
            let result = URL(fileURLWithPath: try XCTUnwrap(call.last))
            XCTAssertEqual(call, RunnerClient.launchArguments(prefix: prefix.directory, target: "x64",
                program: .path(#"C:\windows\system32\reg.exe"#), arguments: ["add", edit.0,
                    "/v", edit.1, "/t", edit.2, "/d", edit.3, "/f"], result: result))
            XCTAssertFalse(FileManager.default.fileExists(atPath: result.path))
        }
        XCTAssertEqual(try Data(contentsOf: metadata), old)
        XCTAssertFalse(FileManager.default.fileExists(atPath: prefix.driveC.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: prefix.directory.appendingPathComponent("winetricks.log").path))
        XCTAssertTrue(wine.started.isEmpty && wine.ran.isEmpty && fake.calls("run-file").isEmpty)
        XCTAssertTrue(RunnerProcesses.shared.pids(prefix: prefix.directory).isEmpty)
        let text = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(text.contains("fontsmooth=bgr csmt=on"))
        XCTAssertEqual(text.components(separatedBy: "reg.exe add").count, edits.count + 1)
        XCTAssertFalse(text.contains("--share-downloads"))
        let reader = try XCTUnwrap(service.winetricksLogReader(log, in: prefix))
        defer { try? reader.close() }
        XCTAssertEqual(try reader.readToEnd(), Data(text.utf8))
    }

    func testCSMTAloneChangesJustTheWineD3DDWord() async throws {
        let (service, prefix, fake) = try fixture(features: ["fex.darwin.v1", feature, mesa])
        for (name, value) in [("csmt=on", "1"), ("csmt=off", "0"), ("csmt=force", "3")] {
            let log = service.logFile(for: prefix, name: name)
            try await apply(service, [name], in: prefix, log: log)
            let call = try XCTUnwrap(fake.calls("launch").last)
            let result = URL(fileURLWithPath: try XCTUnwrap(call.last))
            XCTAssertEqual(call, RunnerClient.launchArguments(prefix: prefix.directory, target: "x64",
                program: .path(#"C:\windows\system32\reg.exe"#), arguments: ["add", #"HKCU\Software\Wine\Direct3D"#,
                    "/v", "csmt", "/t", "REG_DWORD", "/d", value, "/f"], result: result))
        }
        XCTAssertEqual(fake.calls("launch").count, 3)
        XCTAssertFalse(service.wineAheadGate.isHeld(prefix.id))
    }

    func testEveryOtherWineD3DChoiceUsesTheExpectedGuestValueTypeAndData() async throws {
        let (service, prefix, fake) = try fixture(features: ["fex.darwin.v1", feature, mesa])
        let catalog = try await service.winetricksCatalog(in: prefix)
        let key = #"HKCU\Software\Wine\Direct3D"#
        let levels = ["0", "1", "2", "3", "default"]
        let families = [("cfc", "CheckFloatConstants", "REG_SZ", ["disabled", "enabled", "default"]),
                        ("gsm", "MaxShaderModelGS", "REG_DWORD", levels),
                        ("psm", "MaxShaderModelPS", "REG_DWORD", ["3", "2", "1", "0", "default"]),
                        ("vsm", "MaxShaderModelVS", "REG_DWORD", ["1", "2", "3", "0", "default"]),
                        ("renderer", "renderer", "REG_SZ", ["gl", "no3d", "gdi", "default"]),
                        ("videomemorysize", "VideoMemorySize", "REG_SZ", ["1024", "2048", "512", "default"]),
                        ("shader_backend", "shader_backend", "REG_SZ", ["glsl", "default"])]
        var tested = Set<String>()
        for round in levels.indices {
            var names = Set<String>(), expected: [[String]] = []
            for (family, value, type, options) in families where round < options.count {
                let option = options[round]
                names.insert("\(family)=\(option)")
                expected.append(option == "default" ? ["delete", key, "/v", value, "/f"] :
                                    ["add", key, "/v", value, "/t", type, "/d", option, "/f"])
            }
            let log = service.logFile(for: prefix, name: "WineD3D \(round)")
            let before = fake.calls("launch").count
            try await apply(service, names, in: prefix, log: log)
            let calls = fake.calls("launch").dropFirst(before)
            XCTAssertEqual(calls.count, expected.count)
            for (call, command) in zip(calls, expected) {
                let result = URL(fileURLWithPath: try XCTUnwrap(call.last))
                XCTAssertEqual(call, RunnerClient.launchArguments(prefix: prefix.directory, target: "x64",
                    program: .path(#"C:\windows\system32\reg.exe"#), arguments: command, result: result))
                XCTAssertFalse(FileManager.default.fileExists(atPath: result.deletingLastPathComponent().path))
            }
            tested.formUnion(names)
        }
        let other = catalog.verbs.filter { $0.wineD3D && !$0.id.hasPrefix("csmt=") }
        XCTAssertEqual(other.count, tested.count)
        XCTAssertEqual(Set(other.map(\.id)), tested)
        XCTAssertTrue(wine.started.isEmpty && wine.ran.isEmpty && fake.calls("run-file").isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: box.paths.root.appendingPathComponent("Winetricks").path))
    }

    func testRejectsUnknownConflictingOrInjectedVerbsBeforeGuestStartup() async throws {
        let (service, prefix, fake) = try fixture(features: ["fex.darwin.v1", feature, mesa])
        let log = service.logFile(for: prefix, name: "Refuse")
        let invalid: [Set<String>] = [[], ["fontsmooth=off"], ["corefonts"], ["--unattended"], ["fontsmooth=gray\n"],
                                       ["fontsmooth=gray; touch"], ["fontsmooth=rgb", "fontsmooth=gray"], ["fontsmooth=bgr", "external"],
                                       ["csmt=off", "csmt=on"], ["csmt=1"], ["csmt=on\n"], ["csmt=on /f"], ["csmt=on;cmd"],
                                       ["fontsmooth=bgr", "csmt=off", "d3dx9"], ["csmt=on", "sandbox"],
                                       ["cfc=enabled", "psm=4"], ["gsm=-1"], ["vsm=03"], ["cfc=on"], ["renderer=vulkan"],
                                       ["videomemorysize=0"], ["videomemorysize=1024 /f"], ["videomemorysize=default\n"],
                                       ["shader_backend=arb"], ["shader_backend=glsl-vkd3d"], ["shader_backend=none"],
                                       ["fontgamma=0"], ["fontgamma=1800 /f"], ["fontgamma=1000", "fontgamma=default"],
                                       ["csmt=default", "csmt=force"], ["theme=dark"], ["theme=default"],
                                       ["cfc=enabled", "renderer=gl", "renderer=no3d"], ["csmt=on", "csmt=force"]]
        for names in invalid { await refuse { try await apply(service, names, in: prefix, log: log) } }
        XCTAssertTrue(fake.calls("launch").isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path))
    }

    func testCatalogReceiptIsRecheckedAndDoesNotFallBackToHostWine() async throws {
        let (service, prefix, fake) = try fixture()
        _ = try await service.winetricksCatalog(in: prefix)
        box.write(#"{"protocol":1,"runner":"fex-darwin-x64","features":["fex.darwin.v1","fex.registry.v1","fex.winetricks-settings.v10"]}"#,
                  to: fake.root.appendingPathComponent("hello.json"))
        await refuse { try await apply(service, ["fontsmooth=gray"], in: prefix, log: service.logFile(for: prefix, name: "Offline")) }
        await refuse { _ = try await service.winetricksCatalog(in: prefix) }
        XCTAssertTrue(fake.calls("launch").isEmpty && wine.started.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: box.paths.root.appendingPathComponent("Winetricks").path))
    }

    func testStaleWineViewCannotUseTheScriptRouteForAnFEXDirectory() async throws {
        let (service, prefix, fake) = try fixture()
        var stale = prefix
        stale.metadata.runtimeID = nil
        stale.metadata.runnerTarget = nil
        let native = WinetricksCatalog(script: "w_metadata cfc=enabled settings", prefix: stale)
        let log = service.logFile(for: stale, name: "Wrong route")
        XCTAssertThrowsError(try service.winetricksPlan(["cfc=enabled"], in: stale, catalog: native, script: fake.executable))
        await refuse { _ = try await service.winetricksCatalog(in: stale) }
        await refuse { try await service.installWinetricks(["cfc=enabled"], in: stale, log: log) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: box.paths.root.appendingPathComponent("Winetricks").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path))
        XCTAssertTrue(wine.started.isEmpty && wine.ran.isEmpty && fake.calls("launch").isEmpty)
    }

    func testMisdirectedLogURLsAreRejectedBeforeLaunchingOrCreatingALeaf() async throws {
        let (service, prefix, fake) = try fixture()
        let parent = service.logFile(for: prefix, name: "Ignored").deletingLastPathComponent()
        let fm = FileManager.default
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        // Use the actual URL escapes; a filesystem component constructor can re-escape or discard them.
        let paths = try ["missing/../wrong.log", "truncated%00tail.log", "split%0Aname.log", "part%2Fname.log"].map {
            try XCTUnwrap(URL(string: parent.absoluteString + $0))
        }
        let outside = box.paths.logs.appendingPathComponent("wrong.log")
        for log in paths + [outside] {
            XCTAssertNil(service.winetricksLogReader(log, in: prefix), log.absoluteString)
            let launches = fake.calls("launch").count
            do {
                try await apply(service, ["fontsmooth=disable"], in: prefix, log: log)
                XCTFail("Expected refusal for \(log.absoluteString)")
            } catch { }
            XCTAssertEqual(fake.calls("launch").count, launches, log.absoluteString)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: parent.path), [], log.absoluteString)
            XCTAssertFalse(service.wineAheadGate.isHeld(prefix.id), log.absoluteString)
        }
        XCTAssertFalse(fm.fileExists(atPath: outside.path))
    }

    func testLiteralPercentInLogNameDoesNotAliasAnEncodedNUL() async throws {
        let (service, prefix, fake) = try fixture()
        let parent = service.logFile(for: prefix, name: "Ignored").deletingLastPathComponent()
        let literal = try XCTUnwrap(URL(string: parent.absoluteString + "truncated%2500tail.log"))
        let invalid = try XCTUnwrap(URL(string: parent.absoluteString + "truncated%00tail.log"))
        try await apply(service, ["fontsmooth=disable"], in: prefix, log: literal)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.path), ["truncated%00tail.log"])
        let reader = try XCTUnwrap(service.winetricksLogReader(literal, in: prefix))
        try reader.close()
        XCTAssertNil(service.winetricksLogReader(invalid, in: prefix))
        XCTAssertEqual(fake.calls("launch").count, 1)
    }

    func testBusyWrongTargetStaleMetadataAndLogRedirectionFailClosed() async throws {
        let (service, prefix, fake) = try fixture()
        let log = service.logFile(for: prefix, name: "Refuse")
        let outside = box.root.appendingPathComponent("outside.log")
        box.write("keep", to: outside)
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: log, withDestinationURL: outside)
        XCTAssertNil(service.winetricksLogReader(log, in: prefix))
        await refuse { try await apply(service, ["fontsmooth=gray"], in: prefix, log: log) }
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "keep")
        try FileManager.default.removeItem(at: log)
        var stale = prefix
        stale.metadata.name = "Different"
        await refuse { try await apply(service, ["fontsmooth=gray"], in: stale, log: log) }
        stale.metadata.runnerTarget = "arm64"
        await refuse { _ = try await service.winetricksCatalog(in: stale) }
        box.write(#"{"running":[{"launch":"one","name":"active"}]}"#, to: fake.root.appendingPathComponent("running.json"))
        await refuse { try await apply(service, ["fontsmooth=gray"], in: prefix, log: log) }
        XCTAssertTrue(fake.calls("launch").isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path))
    }

    func testLogReaderRejectsReplacedFilesAndParentLinksWithoutFollowingThem() async throws {
        let (service, prefix, fake) = try fixture()
        let log = service.logFile(for: prefix, name: "Winetricks 字体 & GL")
        let parent = log.deletingLastPathComponent()
        let fm = FileManager.default
        XCTAssertNil(service.winetricksLogReader(log, in: prefix))
        try await apply(service, ["fontsmooth=disable"], in: prefix, log: log)
        let saved = box.root.appendingPathComponent("saved.log")
        try fm.linkItem(at: log, to: saved)
        XCTAssertNil(service.winetricksLogReader(log, in: prefix))
        try fm.removeItem(at: saved)
        let moved = box.root.appendingPathComponent("saved logs", isDirectory: true)
        try fm.moveItem(at: parent, to: moved)
        try fm.createSymbolicLink(at: parent, withDestinationURL: moved)
        XCTAssertNil(service.winetricksLogReader(log, in: prefix))
        let next = service.logFile(for: prefix, name: "Redirected")
        await refuse { try await apply(service, ["fontsmooth=gray"], in: prefix, log: next) }
        XCTAssertEqual(fake.calls("launch").count, 1)
        XCTAssertFalse(fm.fileExists(atPath: moved.appendingPathComponent(next.lastPathComponent).path))
    }

    func testZeroHostStatusWithUnknownGuestExitStopsTheBatch() async throws {
        let (service, prefix, fake) = try fixture(features: ["fex.darwin.v1", feature, mesa])
        box.write(#"{"protocol":1,"status":"exited","exitCode":null}"#, to: fake.root.appendingPathComponent("launch.json"))
        let log = service.logFile(for: prefix, name: "Unknown")
        await refuse { try await apply(service, ["fontsmooth=disable", "csmt=off"], in: prefix, log: log) }
        XCTAssertEqual(fake.calls("launch").count, 1)
        XCTAssertFalse(service.wineAheadGate.isHeld(prefix.id))
        XCTAssertTrue(RunnerProcesses.shared.pids(prefix: prefix.directory).isEmpty)
    }

    func testGuestFailureInMiddleStopsLaterFamiliesAndReleasesThePrefix() async throws {
        let (service, prefix, fake) = try fixture(features: ["fex.darwin.v1", feature, mesa])
        box.write(#"{"protocol":1,"status":"exited","exitCode":256}"#, to: fake.root.appendingPathComponent("1.result.json"))
        let log = service.logFile(for: prefix, name: "Mid-batch failure")
        await refuse { try await apply(service, ["fontsmooth=disable", "cfc=enabled", "psm=2"], in: prefix, log: log) }
        let calls = fake.calls("launch")
        XCTAssertEqual(calls.count, 2)
        XCTAssertTrue(calls.first?.contains("FontSmoothing") == true)
        XCTAssertTrue(calls.last?.contains("CheckFloatConstants") == true)
        XCTAssertFalse(try String(contentsOf: log, encoding: .utf8).contains("MaxShaderModelPS"))
        XCTAssertFalse(service.wineAheadGate.isHeld(prefix.id))
        XCTAssertTrue(RunnerProcesses.shared.pids(prefix: prefix.directory).isEmpty)
        try await apply(service, ["psm=2"], in: prefix, log: service.logFile(for: prefix, name: "Retry"))
        XCTAssertTrue(fake.calls("launch").last?.contains("MaxShaderModelPS") == true)
    }

    func testNativeWineCatalogUsesScriptMetadataAndTheSameFamilyConflicts() throws {
        let prefix = Prefix(metadata: PrefixMetadata(name: "Standard"), directory: box.root)
        let catalog = WinetricksCatalog(script: """
        w_metadata fontsmooth=disable settings
        w_metadata fontsmooth=rgb settings
        w_metadata csmt=off settings
        w_metadata csmt=on settings
        load_csmt()
        {
            winetricks_set_wined3d_var csmt
        }
        w_metadata corefonts fonts
        """, prefix: prefix)
        XCTAssertFalse(catalog.offlineSettings)
        let choices = catalog.verbs.filter(\.wineD3D)
        XCTAssertEqual(choices.map(\.id), ["csmt=off", "csmt=on"])
        let conflict = catalog.checking([try XCTUnwrap(choices.last)], in: ["csmt=off"])
        XCTAssertThrowsError(try catalog.selection(conflict))
        XCTAssertThrowsError(try catalog.selection(["fontsmooth=disable", "fontsmooth=rgb"]))
        XCTAssertEqual(try catalog.selection(["corefonts", "csmt=on", "fontsmooth=rgb"]).map(\.id), ["fontsmooth=rgb", "csmt=on", "corefonts"])
        XCTAssertThrowsError(try catalog.selection(["fontsmooth=gray"]))
    }
}

extension DarwinFEXWinetricksTests {
    /// Opt-in: use the packaged supervisor, real guest registry and a new HOME for
    /// every test. Each query starts a separate process after wineserver exited.
    func testPackagedRunnerPersistsFontModesAndCSMTInGuestHKCU() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["FINEWINE_RUN_FEX_WINETRICKS_TESTS"] == "1", let path = env["FINEWINE_TEST_FEX_X64"], !path.isEmpty else {
            throw XCTSkip("Set FINEWINE_RUN_FEX_WINETRICKS_TESTS=1 and FINEWINE_TEST_FEX_X64 for the offline guest test")
        }
        let input = URL(fileURLWithPath: path)
        let runtimeRoot = input.lastPathComponent == RuntimeStore.manifestName ? input.deletingLastPathComponent() : input
        var manifest = try XCTUnwrap(RuntimeStore.readManifest(in: runtimeRoot))
        guard manifest.id == id, manifest.formatVersion == 3, manifest.isRunner, manifest.runnerProtocol == 1,
              manifest.runner == "runner.py", manifest.declaredWineKeys.isEmpty else { throw FineWineError("Not a Darwin FEX package") }
        let proxy = box.root.appendingPathComponent("runner", isDirectory: true)
        let wrapper = proxy.appendingPathComponent("runner.py")
        let fm = FileManager.default
        try fm.createDirectory(at: proxy.appendingPathComponent("tmp"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: proxy.appendingPathComponent("packaged"), withDestinationURL: runtimeRoot.appendingPathComponent("runner.py"))
        box.write(#"""
        #!/usr/bin/python3 -IB
        import os, sys
        home = os.path.dirname(os.path.realpath(__file__))
        runner = os.path.join(home, 'packaged')
        os.execve(runner, [runner, *sys.argv[1:]], dict(HOME=home, TMPDIR=home+'/tmp', PATH='/usr/bin:/bin', LANG='en_US.UTF-8'))
        """#, to: wrapper)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        manifest.root = proxy.path
        try JSONEncoder().encode(manifest).write(to: proxy.appendingPathComponent(RuntimeStore.manifestName))
        let store = RuntimeStore(paths: box.paths, bundledRoot: nil, volumes: FakeVolumes())
        try store.addExternal(proxy)
        let service = PrefixService(paths: box.paths, runner: wine, runtimes: store, volumes: FakeVolumes())
        let runtime = try XCTUnwrap(store.runtime(id: id))
        let client = try XCTUnwrap(runtime.runnerClient)
        guard client.executable.path == wrapper.path else { throw FineWineError("Expected the sandbox runner") }
        let prefix = try service.createPrefix(name: "Guest Winetricks", runtime: runtime, runnerTarget: RuntimeStore.fexTarget)
        let metadata = prefix.directory.appendingPathComponent(PrefixStore.metadataName)
        let old = try Data(contentsOf: metadata)
        let catalog = try await service.winetricksCatalog(in: prefix)
        XCTAssertTrue(catalog.offlineSettings)
        let graphics: Set<String> = ["csmt=force", "cfc=enabled", "gsm=0", "psm=2", "vsm=3", "renderer=gl", "videomemorysize=1024"]
        XCTAssertTrue(try catalog.selection(graphics).allSatisfy(\.wineD3D))
        func query(_ key: String) throws -> [[String]] {
            let result = service.runnerResultFile(forLog: service.logFile(for: prefix, name: UUID().uuidString))
            let arguments = RunnerClient.launchArguments(prefix: prefix.directory, target: RuntimeStore.fexTarget,
                program: .path(DarwinFEXWinetricks.executable), arguments: ["query", key], result: result)
            let output = try client.query(arguments, in: prefix.directory, timeout: 180)
            XCTAssertFalse(output.timedOut)
            XCTAssertEqual(output.status, 0)
            let outcome = try XCTUnwrap(RunnerResult.read(from: result))
            XCTAssertEqual(outcome.protocol, 1)
            XCTAssertEqual(outcome.status, "exited")
            XCTAssertNil(outcome.failure)
            XCTAssertEqual(outcome.exitCode, 0)
            return String(decoding: output.stdout, as: UTF8.self).split(whereSeparator: \.isNewline).map {
                $0.split(whereSeparator: \.isWhitespace).map(String.init)
            }
        }
        let cases = [("bgr", "2", "0x2", "0x0", "on"), ("rgb", "2", "0x2", "0x1", nil),
                     ("disable", "0", "0x2", "0x1", "off"), ("gray", "2", "0x1", "0x1", nil)]
        for (mode, enabled, type, orientation, csmt) in cases {
            let log = service.logFile(for: prefix, name: "Winetricks \(mode)")
            var names: Set<String> = ["fontsmooth=" + mode]
            if let csmt { names.insert("csmt=" + csmt) }
            try await apply(service, names, in: prefix, log: log, home: proxy)
            let rows = try query(#"HKCU\Control Panel\Desktop"#)
            XCTAssertTrue(rows.contains(["FontSmoothing", "REG_SZ", enabled]), mode)
            XCTAssertTrue(rows.contains(["FontSmoothingType", "REG_DWORD", type]), mode)
            XCTAssertTrue(rows.contains(["FontSmoothingOrientation", "REG_DWORD", orientation]), mode)
            if let csmt {
                let direct3D = try query(#"HKCU\Software\Wine\Direct3D"#)
                XCTAssertTrue(direct3D.contains(["csmt", "REG_DWORD", csmt == "on" ? "0x1" : "0x0"]), csmt)
            }
        }
        let key = #"HKCU\Software\Wine\Direct3D"#
        try await apply(service, graphics, in: prefix, log: service.logFile(for: prefix, name: "WineD3D"), home: proxy)
        let values = try query(key)
        for row in [["csmt", "REG_DWORD", "0x3"], ["CheckFloatConstants", "REG_SZ", "enabled"],
                    ["MaxShaderModelGS", "REG_DWORD", "0x0"], ["MaxShaderModelPS", "REG_DWORD", "0x2"],
                    ["MaxShaderModelVS", "REG_DWORD", "0x3"], ["renderer", "REG_SZ", "gl"],
                    ["VideoMemorySize", "REG_SZ", "1024"]] {
            XCTAssertTrue(values.contains(row), row.joined(separator: " "))
        }
        try await apply(service, ["cfc=disabled", "videomemorysize=default"], in: prefix,
                                            log: service.logFile(for: prefix, name: "VRAM reset"), home: proxy)
        let reset = try query(key)
        XCTAssertFalse(reset.contains { $0.first == "VideoMemorySize" })
        XCTAssertTrue(reset.contains(["CheckFloatConstants", "REG_SZ", "disabled"]))
        XCTAssertTrue(reset.contains(["MaxShaderModelVS", "REG_DWORD", "0x3"]))
        XCTAssertTrue(try client.running(prefix: prefix.directory).isEmpty)
        XCTAssertEqual(try Data(contentsOf: metadata), old)
        XCTAssertFalse(fm.fileExists(atPath: prefix.driveC.path))
        XCTAssertFalse(fm.fileExists(atPath: box.paths.root.appendingPathComponent("Winetricks").path))
        XCTAssertTrue(wine.started.isEmpty && wine.ran.isEmpty)
    }
}

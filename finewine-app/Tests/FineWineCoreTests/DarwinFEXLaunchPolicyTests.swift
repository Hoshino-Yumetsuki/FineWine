// SPDX-License-Identifier: LGPL-2.1-or-later
import XCTest
@testable import FineWineCore

final class DarwinFEXLaunchPolicyTests: XCTestCase {
    private func wire(_ input: [String: Any]) throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: input)
        let plan = try DarwinFEXLaunchPolicy(input: data, displayScale: 1)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(plan)) as? [String: Any])
    }

    private func launch(_ settings: PrefixSettings = PrefixSettings(), exe: String = "game.exe", id: String? = nil,
                        command: Bool = false, variables: [(String, String)] = []) throws -> [String: Any] {
        var launch: [String: Any] = ["executable": exe, "isCommand": command,
                                     "environment": variables.map { ["name": $0.0, "value": $0.1] }]
        launch["steamAppID"] = id
        let saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings))
        return try wire(["settings": saved, "launch": launch])
    }

    func testSplitD3D9IsNegotiatedByTheRuntimeNotPrefixMetadata() throws {
        let launch: [String: Any] = ["executable": "app.exe", "isCommand": false]
        var settings: [String: Any] = ["graphicsBackend": "dxmt", "direct3D9Backend": "wined3d",
                                       "useGlobalMesaShaderLimit": false, "mesaShaderLimit": ["input": "5", "unlimited": false]]
        func projected(_ available: Bool, app: Bool = true) throws -> [String: Any] {
            var fields: [String: Any] = ["settings": settings, "splitD3D9": available]
            if app { fields["launch"] = launch }
            return try XCTUnwrap(try wire(fields)["dxmt"] as? [String: Any])
        }
        XCTAssertNil(try projected(true)["wineD3D9"], "Old profiles keep the fast DXMT-only default")
        settings["useDefaultD3D9"] = false
        let mixed = try projected(true)
        XCTAssertEqual(mixed["wineD3D9"] as? Bool, true)
        XCTAssertEqual(mixed["mesaShaderMiB"] as? Int, 5120)
        XCTAssertNotNil(mixed["pipelineArchiveMiB"])
        XCTAssertNil(mixed["wineD3D"])
        XCTAssertNil(try projected(true, app: false)["wineD3D9"])
        XCTAssertNil(try projected(false)["wineD3D9"])
        settings["direct3D9Backend"] = "dxvk"
        XCTAssertNil(try projected(true)["wineD3D9"])
        settings["graphicsBackend"] = "wined3d"
        XCTAssertNil(try projected(true)["wineD3D9"])
        XCTAssertEqual(try projected(true)["wineD3D"] as? Bool, true)
    }

    func testAudioOptOutIsScopedToOneLaunchAndNeverEntersWineVariables() throws {
        var settings = PrefixSettings()
        let key = DarwinFEXGuestOptions.audio
        settings.environment = [.init(name: key, value: "0")]
        let plan = try launch(settings)
        XCTAssertEqual(plan["guestOptions"] as? [String: Bool], ["followOutput": false])
        XCTAssertEqual(plan["guestEnvironment"] as? [String: String], [:])
        XCTAssertEqual(plan["windowsEnvironment"] as? [String: String], [:])
        XCTAssertEqual(try launch(settings, variables: [(key, "1")])["guestOptions"] as? [String: Bool], ["followOutput": true])
        XCTAssertNil(try launch(settings, variables: [(key, "")])["guestOptions"])
        XCTAssertThrowsError(try launch(settings, variables: [(key, "0other")]))
    }

    func testActivationOptOutIsIndependentOfStartupActivationAndNeverEntersTheGuest() throws {
        let name = DarwinFEXGuestOptions.activationFixes
        XCTAssertFalse(DarwinFEXLaunchPolicy.allowedNames(features: [.guestOptions, .displayResync]).contains(name))
        XCTAssertTrue(DarwinFEXLaunchPolicy.allowedNames(features: [.activationFixes]).contains(name))
        var settings = PrefixSettings()
        settings.environment = [.init(name: name, value: "0"), .init(name: DarwinFEXGuestOptions.activation, value: "1")]
        let plan = try launch(settings)
        XCTAssertEqual(plan["activationFixes"] as? Bool, false)
        XCTAssertEqual(plan["guestOptions"] as? [String: Bool], ["forceActivation": true])
        XCTAssertEqual(plan["guestEnvironment"] as? [String: String], [:])
        XCTAssertEqual(plan["windowsEnvironment"] as? [String: String], [:])
        XCTAssertEqual(try launch(settings, variables: [(name, "1")])["activationFixes"] as? Bool, true)
        XCTAssertNil(try launch(settings, variables: [(name, "")])["activationFixes"])
        settings.environment = [.init(name: name, value: "false")]
        XCTAssertThrowsError(try DarwinFEXLaunchPolicy.validatePrefixEnvironment(settings, features: [.activationFixes]))
        XCTAssertThrowsError(try launch(settings))
    }

    func testDisplayResyncAcceptsOnlyTheWinemacPolicyAndCanResetItPerProgram() throws {
        let key = DarwinFEXGuestOptions.resync
        XCTAssertFalse(DarwinFEXLaunchPolicy.allowedNames(features: [.guestOptions, .gameInputSource]).contains(key))
        XCTAssertTrue(DarwinFEXLaunchPolicy.allowedNames(features: [.displayResync]).contains(key))
        var settings = PrefixSettings()
        settings.environment = [.init(name: key, value: "always")]
        XCTAssertEqual(try launch(settings)["displayResync"] as? String, "always")
        XCTAssertNil(try launch(settings, variables: [(key, "")])["displayResync"])
        for value in ["1", "0", "ALWAYS", "always "] {
            XCTAssertThrowsError(try launch(settings, variables: [(key, value)]))
        }
    }

    func testInputSourceUsesItsOwnReceiptAndNeverBecomesAWindowsVariable() throws {
        let key = DarwinFEXGuestOptions.gameInput
        XCTAssertFalse(DarwinFEXLaunchPolicy.allowedNames(features: [.guestOptions]).contains(key))
        XCTAssertTrue(DarwinFEXLaunchPolicy.allowedNames(features: [.gameInputSource]).contains(key))
        var settings = PrefixSettings()
        settings.environment = [.init(name: key, value: "0")]
        let optedOut = try launch(settings)
        XCTAssertEqual(optedOut["gameInputSource"] as? Bool, false)
        XCTAssertNil(optedOut["guestOptions"])
        XCTAssertEqual(optedOut["windowsEnvironment"] as? [String: String], [:])
        XCTAssertEqual(optedOut["guestEnvironment"] as? [String: String], [:])
        for value in ["1", ""] {
            XCTAssertEqual(try launch(settings, variables: [(key, value)])["gameInputSource"] as? Bool, true)
        }
        settings.environment = [.init(name: key, value: "ABC")]
        XCTAssertThrowsError(try DarwinFEXLaunchPolicy.validatePrefixEnvironment(settings, features: [.gameInputSource]))
        XCTAssertThrowsError(try launch(settings))
        XCTAssertEqual(try launch(settings, variables: [(key, "0")])["gameInputSource"] as? Bool, false)
    }

    func testGuestOptionsMergeOverridesWithoutBecomingWindowsOrHostVariables() throws {
        let menu = "FINEWINE_MAC_DROPDOWNS", mesa = LaunchPlanner.mesaCacheSizeVariable
        var settings = PrefixSettings()
        settings.graphicsBackend = .wined3d
        settings.environment = [.init(name: menu, value: "0"), .init(name: mesa, value: "16G")]
        let base = try launch(settings)
        let guest = try XCTUnwrap(base["guestOptions"] as? [String: Any])
        XCTAssertEqual(guest["macDropdowns"] as? Bool, false)
        XCTAssertEqual(guest["mesaCacheMiB"] as? Int, 16 * 1024)
        XCTAssertEqual(base["windowsEnvironment"] as? [String: String], [:])
        XCTAssertEqual(base["guestEnvironment"] as? [String: String], [:])
        let changed = try launch(settings, variables: [(menu, "1"), (mesa, "384M")])
        let next = try XCTUnwrap(changed["guestOptions"] as? [String: Any])
        XCTAssertEqual(next["macDropdowns"] as? Bool, true)
        XCTAssertEqual(next["mesaCacheMiB"] as? Int, 384)
        XCTAssertNil(try launch(settings, variables: [(menu, ""), (mesa, "")])["guestOptions"])
        XCTAssertEqual((try launch(settings, variables: [(mesa, "unlimited")])["guestOptions"] as? [String: Any])?["mesaCacheMiB"] as? Int, 0)
        for bad in ["0", "0G", "-1M", "100.1G", "1g", "4GB", "1G;PATH=private", " 1G", "8589934592G", "99999999999999999999999M"] {
            XCTAssertThrowsError(try launch(settings, variables: [(mesa, bad)])) {
                XCTAssertFalse($0.localizedDescription.contains("private"))
            }
        }
        XCTAssertThrowsError(try launch(settings, variables: [(menu, "off")]))
        settings.graphicsBackend = .dxmt
        XCTAssertNil(try launch(settings, variables: [(menu, ""), (mesa, "inactive")])["guestOptions"])
        XCTAssertNil(try launch(variables: [(menu.lowercased(), "0"), ("MESA_SHADER_CACHE_DIR", "private")])["guestOptions"])
    }

    func testStreamlineUsesTheSameWindowsEnvironmentBudgetAndOutputAsWine() throws {
        var settings = PrefixSettings()
        let regular = (0..<64).map { ("Custom\($0)", "a") }
        let early = [("sl_log_level", "wrong"), ("SL_LOG_NAME", "wrong"), ("sl_log_path", "wrong")]
        XCTAssertEqual((try launch(settings, variables: regular)["windowsEnvironment"] as? [String: String])?.count, 64)
        settings.streamlineLog = true
        let env = try XCTUnwrap(try launch(settings, variables: Array(regular.prefix(61)) + early)["windowsEnvironment"] as? [String: String])
        XCTAssertEqual(env.count, 64)
        let wine = Dictionary(uniqueKeysWithValues: settings.environmentVariables().map { ($0.name, $0.value) })
        for key in ["SL_LOG_PATH", "SL_LOG_NAME", "SL_LOG_LEVEL"] { XCTAssertEqual(env[key], wine[key]) }
        XCTAssertThrowsError(try launch(settings, variables: Array(regular.prefix(62))))
        let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID,
                                features: ["fex.darwin.v1", "fex.launch-policy.v1", "fex.streamline-log.v1"])
        let rows = regular.map { EnvironmentVariable(name: $0.0, value: $0.1) }
        settings.environment = Array(rows.prefix(60))
        XCTAssertNoThrow(try DarwinFEXLaunchPolicy.validateProgramEnvironment([rows[60]], hello: hello, prefix: settings))
        XCTAssertThrowsError(try DarwinFEXLaunchPolicy.validateProgramEnvironment([rows[60], rows[61]], hello: hello, prefix: settings))
        settings.environment = Array(rows.prefix(61)) + early.map { EnvironmentVariable(name: $0.0, value: $0.1) }
        XCTAssertNoThrow(try DarwinFEXLaunchPolicy.validateProgramEnvironment([], hello: hello, prefix: settings))
        settings.environment.append(rows[61])
        XCTAssertThrowsError(try DarwinFEXLaunchPolicy.validateProgramEnvironment([], hello: hello, prefix: settings))
        XCTAssertThrowsError(try launch(settings))
    }

    func testProgramValidationUsesTheFinalUTF8BudgetEvenWithoutOverrides() throws {
        let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID,
                                features: ["fex.darwin.v1", "fex.launch-policy.v1", "fex.streamline-log.v1"])
        var settings = PrefixSettings()
        settings.streamlineLog = true
        let fixed = PrefixSettings.streamlineLogVariables.reduce(0) { $0 + $1.0.utf8.count + $1.1.utf8.count + 2 }
        let full = String(repeating: "🙂", count: 1024)
        settings.environment = (0..<7).map { EnvironmentVariable(name: "K\($0)", value: full) }
        let tail = String(repeating: "a", count: 32766 - fixed - 7 * 4100 - 4)
        settings.environment.append(.init(name: "K7", value: tail))
        XCTAssertNoThrow(try launch(settings))
        XCTAssertNoThrow(try DarwinFEXLaunchPolicy.validateProgramEnvironment([], hello: hello, prefix: settings))
        settings.environment[7].value.append("x")
        XCTAssertThrowsError(try launch(settings))
        XCTAssertThrowsError(try DarwinFEXLaunchPolicy.validateProgramEnvironment([], hello: hello, prefix: settings))
        let override = EnvironmentVariable(name: "k7", value: tail)
        XCTAssertNoThrow(try DarwinFEXLaunchPolicy.validateProgramEnvironment([override], hello: hello, prefix: settings))
    }

    func testLegacySettingsAndOptionalEnvelopeKeepRegistryOwnershipIndependent() throws {
        let bare = try wire(["dpi": 144, "unknownOldOption": true, "launch": "ignored"])
        let wrapped = try wire(["settings": ["dpi": 144], "launch": NSNull(), "previousRegistry": NSNull()])
        XCTAssertEqual(bare as NSDictionary, wrapped as NSDictionary)
        XCTAssertEqual(bare["dpi"] as? Int, 144)
        for key in ["prependArguments", "guestEnvironment", "windowsEnvironment", "dllOverrides"] { XCTAssertNil(bare[key]) }
        let previous: [String: Any] = ["version": 1, "managedBuild": false, "overrides": ["old"], "managedDesktop": false]
        var request: [String: Any] = ["settings": [:], "previousRegistry": previous]
        let registry = try XCTUnwrap(try wire(request)["wineRegistry"] as? [String: Any])
        let script = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(registry["data"] as? String)))
        XCTAssertTrue(try XCTUnwrap(String(data: script, encoding: .utf16)).contains("\"old\"=-"))
        request["launch"] = ["executable": "Endfield.exe", "isCommand": false] as [String: Any]
        let withLaunch = try wire(request)
        XCTAssertEqual(withLaunch["wineRegistry"] as? NSDictionary, registry as NSDictionary)
        XCTAssertEqual(withLaunch["prependArguments"] as? [String], ["-force-d3d11"])
        request["previousRegistry"] = ["version": 999]
        XCTAssertThrowsError(try wire(request))
        XCTAssertThrowsError(try wire(["settings": [:], "launch": ["executable": "game.exe"]]))
    }

    func testGuestABIOptInSurvivesTheLaunchEnvelopeButCannotComeFromAProgram() throws {
        let key = "WINE_HACK_NATIVE_SYSCALLS"
        XCTAssertFalse(DarwinFEXLaunchPolicy.supportsEnvironmentVariable(key, compatibilityOptions: true))
        for command in [false, true] {
            for (values, expected) in [([], false), (["01"], false), (["1", "0"], false), (["0", "1"], true)] {
                var settings = PrefixSettings()
                settings.environment = values.map { EnvironmentVariable(name: key, value: $0) }
                settings.environment.append(EnvironmentVariable(name: "FINEWINE_KEEP_CAMERA_ROWS", value: "1"))
                let result = try launch(settings, command: command, variables: [(key, expected ? "0" : "1")])
                XCTAssertEqual(result["nativeSyscalls"] as? Bool, expected)
                XCTAssertEqual(result["compatibilityOptions"] as? [String: Bool], ["FINEWINE_KEEP_CAMERA_ROWS": true])
                for field in ["windowsEnvironment", "guestEnvironment"] {
                    XCTAssertNil((result[field] as? [String: String])?[key])
                }
            }
        }
    }

    func testChromiumDefaultsAreOneTypedOptOutAndOnlyTheLastExactAssignmentWins() throws {
        let key = "FINEWINE_CHROMIUM_FLAGS", field = "disableChromiumDefaults"
        var settings = PrefixSettings()
        XCTAssertNil(try wire([:])[field])
        XCTAssertNil(try launch(variables: [(key.lowercased(), "none"), (key + "_MORE", "none")])[field])
        XCTAssertFalse(DarwinFEXLaunchPolicy.supportsEnvironmentVariable(key, compatibilityOptions: true))
        XCTAssertNil(RunnerClient.environment(from: [key: "none"])[key])
        for value in ["", "none"] {
            settings.environment = [EnvironmentVariable(name: key, value: "invalid"),
                                    EnvironmentVariable(name: key, value: value)]
            let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
            XCTAssertEqual(try wire(raw)[field] as? Bool, value == "none")
            for command in [false, true] {
                settings.gameFixes = !command
                XCTAssertEqual(try launch(settings, command: command)[field] as? Bool, value == "none")
                let override = value.isEmpty ? "none" : ""
                let result = try launch(settings, command: command, variables: [(key, "bad"), (key, override)])
                XCTAssertEqual(result[field] as? Bool, override == "none")
                XCTAssertFalse(String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self).contains(key))
                XCTAssertEqual(result["prependArguments"] as? [String], [])
            }
        }
        for bad in ["NONE", "0", "1", " ", "none ", "none\n", "none\0", "--example-private-flag"] {
            settings.environment = [EnvironmentVariable(name: key, value: bad)]
            XCTAssertThrowsError(try DarwinFEXPlan(settings: settings, displayScale: 1))
            XCTAssertEqual(try launch(settings, variables: [(key, "")])[field] as? Bool, false)
            XCTAssertThrowsError(try launch(variables: [(key, bad)])) {
                XCTAssertFalse($0.localizedDescription.contains("example-private-flag"))
            }
        }
    }

    func testFileMemoryOptionsAreTypedAndOnlyReachTheirOwnGuestTransport() throws {
        let sfn = "WINE_DISABLE_SFN", ram = "WINE_RAM_REPORTING_BIAS"
        let names = DarwinFEXLaunchPolicy.fileMemoryOptionNames
        XCTAssertEqual(names, [sfn, ram])
        XCTAssertEqual(try wire([:])["fileMemoryOptions"] as? [String: Int], [:])
        XCTAssertTrue(DarwinFEXLaunchPolicy.allowedNames(compatibilityOptions: true, chromiumDefaults: true)
            .isDisjoint(with: names))
        XCTAssertEqual(DarwinFEXLaunchPolicy.allowedNames(compatibilityOptions: false, fileMemoryOptions: true),
                       DarwinFEXLaunchPolicy.allowedNames.union(names))
        for key in names {
            XCTAssertNil(RunnerClient.environment(from: [key: "1"])[key])
            XCTAssertFalse(DarwinFEXLaunchPolicy.supportsEnvironmentVariable(key))
            XCTAssertTrue(DarwinFEXLaunchPolicy.supportsEnvironmentVariable(key, compatibilityOptions: false,
                                                                          fileMemoryOptions: true))
            for bad in [key.lowercased(), key + "_OTHER", "WINEPREFIX"] {
                XCTAssertFalse(DarwinFEXLaunchPolicy.supportsEnvironmentVariable(bad, compatibilityOptions: true,
                                                                               fileMemoryOptions: true))
            }
        }
        var settings = PrefixSettings()
        settings.environment = [.init(name: ram, value: "bad"), .init(name: ram, value: "1048576"),
                                .init(name: sfn, value: "1"), .init(name: "Custom", value: "abc"),
                                .init(name: "FINEWINE_COMMAND_SHORTCUTS", value: "0")]
        let raw = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings))
        let tool = try wire(["settings": raw, "existingPrefix": true])
        XCTAssertEqual(tool["fileMemoryOptions"] as? [String: Int], [ram: 1048576, sfn: 1])
        XCTAssertNil(tool["windowsEnvironment"])
        XCTAssertNil(tool["guestEnvironment"])
        for command in [true, false] {
            settings.gameFixes = !command
            let plan = try launch(settings, command: command,
                                  variables: [(ram, "invalid"), (ram, "4096"), (sfn, ""), (ram + "_EXTRA", "20")])
            XCTAssertEqual(plan["fileMemoryOptions"] as? [String: Int], [ram: 4096, sfn: 0])
            XCTAssertEqual(plan["compatibilityOptions"] as? [String: Bool], ["FINEWINE_COMMAND_SHORTCUTS": false])
            XCTAssertEqual(plan["windowsEnvironment"] as? [String: String], ["Custom": "abc"])
            XCTAssertEqual(plan["guestEnvironment"] as? [String: String], [:])
            let reset = try launch(settings, command: command, variables: [(ram, "")])
            XCTAssertEqual(reset["fileMemoryOptions"] as? [String: Int], [ram: 0, sfn: 1])
        }
    }

    func testFileMemoryOptionsRejectInvalidNamesAndValuesButNotOverriddenDefaults() throws {
        for key in DarwinFEXLaunchPolicy.fileMemoryOptionNames {
            var settings = PrefixSettings()
            settings.environment = [.init(name: key.lowercased(), value: "1")]
            XCTAssertThrowsError(try DarwinFEXPlan(settings: settings, displayScale: 1))
            XCTAssertThrowsError(try launch(variables: [(key.lowercased(), "1")]))
            let tooBig = key == "WINE_DISABLE_SFN" ? "2" : "1048577"
            for bad in [tooBig, "-1", "+1", "01", "1.0", " 1", "0\n", "0\0", "１", "private-value", String(repeating: "9", count: 100)] {
                settings.environment = [.init(name: key, value: bad)]
                XCTAssertThrowsError(try DarwinFEXPlan(settings: settings, displayScale: 1)) {
                    XCTAssertFalse($0.localizedDescription.contains("private-value"))
                }
                XCTAssertThrowsError(try launch(variables: [(key, "0"), (key, bad)]))
                let reset = try launch(settings, variables: [(key, "0")])
                XCTAssertEqual(reset["fileMemoryOptions"] as? [String: Int], [key: 0])
            }
        }
    }

    func testCompatibilityOptionsMergeForEXEsCommandsAndPrefixOnlyTools() throws {
        let keys = "FINEWINE_COMMAND_SHORTCUTS", camera = "FINEWINE_KEEP_CAMERA_ROWS"
        let dual = "FINEWINE_DUALSTACK_IPV4_OPTIONS"
        var settings = PrefixSettings()
        settings.environment = [EnvironmentVariable(name: keys, value: "0"),
                                EnvironmentVariable(name: camera, value: "1"),
                                EnvironmentVariable(name: dual, value: "0"),
                                EnvironmentVariable(name: "WINE_HEAP_ZERO_MEMORY", value: "1"),
                                EnvironmentVariable(name: "MySetting", value: "prefix")]
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        for tool in [try wire(saved), try wire(["settings": saved, "existingPrefix": true])] {
            XCTAssertEqual(tool["compatibilityOptions"] as? [String: Bool], [keys: false, camera: true, dual: false])
            XCTAssertNil(tool["guestEnvironment"])
            XCTAssertNil(tool["windowsEnvironment"])
        }
        for command in [true, false] {
            let plan = try launch(settings, command: command, variables: [
                (keys, "0"), (keys, "1"), (camera, "0"), (dual.lowercased(), "1"), ("MySetting", "app"),
                ("FINEWINE_MAC_MENUS", "0"), ("FINEWINE_KEEP_CAMERA_ROWS_EXTRA", "1")])
            XCTAssertEqual(plan["compatibilityOptions"] as? [String: Bool], [keys: true, camera: false, dual: false])
            XCTAssertEqual(plan["guestEnvironment"] as? [String: String], ["WINE_HEAP_ZERO_MEMORY": "1"])
            XCTAssertEqual(plan["windowsEnvironment"] as? [String: String], ["MySetting": "app"])
            XCTAssertEqual(plan["dllOverrides"] as? [String: String], [:])
            XCTAssertNil(plan["environment"])
        }
        XCTAssertEqual(try launch(settings)["compatibilityOptions"] as? [String: Bool],
                       [keys: false, camera: true, dual: false])
    }

    func testCompatibilityOptionsRequireCanonicalStringBitsAfterMerging() throws {
        for name in DarwinFEXLaunchPolicy.compatibilityOptionNames {
            var settings = PrefixSettings()
            settings.environment = [EnvironmentVariable(name: name, value: "private-invalid")]
            XCTAssertThrowsError(try DarwinFEXPlan(settings: settings, displayScale: 1))
            let overridden = try launch(settings, variables: [(name, "1")])
            XCTAssertEqual(overridden["compatibilityOptions"] as? [String: Bool], [name: true])
            for bad in ["", "true", "false", "01", "-1", "2", " 1", "0\n", "１", "private-invalid"] {
                XCTAssertThrowsError(try launch(variables: [(name, "1"), (name, bad)])) {
                    XCTAssertFalse($0.localizedDescription.contains("private-invalid"))
                }
            }
            for bad in [0, 1, true, false, NSNull()] as [Any] {
                let row: [String: Any] = ["name": name, "value": bad]
                let request: [String: Any] = ["executable": "app.exe", "isCommand": false, "environment": [row]]
                XCTAssertThrowsError(try wire(["settings": [:], "launch": request]))
            }
        }
    }

    func testCompatibilitySuggestionsDoNotChangeTheLegacyAPIOrOrdinaryVariableRules() {
        let expected: Set<String> = ["FINEWINE_COMMAND_SHORTCUTS", "FINEWINE_KEEP_CAMERA_ROWS", "FINEWINE_DUALSTACK_IPV4_OPTIONS"]
        let base = DarwinFEXLaunchPolicy.allowedNames(compatibilityOptions: false)
        XCTAssertEqual(base, DarwinFEXLaunchPolicy.allowedNames)
        XCTAssertEqual(DarwinFEXLaunchPolicy.compatibilityOptionNames, expected)
        XCTAssertTrue(base.isDisjoint(with: expected))
        XCTAssertEqual(DarwinFEXLaunchPolicy.allowedNames(compatibilityOptions: true), base.union(expected))
        for name in expected {
            XCTAssertFalse(DarwinFEXLaunchPolicy.supportsEnvironmentVariable(name))
            XCTAssertFalse(DarwinFEXLaunchPolicy.supportsEnvironmentVariable(name, compatibilityOptions: false))
            XCTAssertTrue(DarwinFEXLaunchPolicy.supportsEnvironmentVariable(name, compatibilityOptions: true))
            XCTAssertFalse(DarwinFEXLaunchPolicy.supportsEnvironmentVariable(name.lowercased(), compatibilityOptions: true))
        }
        for enabled in [false, true] {
            XCTAssertTrue(DarwinFEXLaunchPolicy.supportsEnvironmentVariable("MySetting", compatibilityOptions: enabled))
            XCTAssertFalse(DarwinFEXLaunchPolicy.supportsEnvironmentVariable("FINEWINE_MAC_MENUS", compatibilityOptions: enabled))
        }
    }

    func testExecutableFixesUseOriginalBasenameNotTheCommandOrStagingPath() throws {
        var settings = PrefixSettings()
        for exe in [#"C:\Games\EndField.EXE"#, "/tmp/game/ENDFIELD.exe", "endfield.exe"] {
            let actual = try launch(settings, exe: exe, id: "1361210")
            XCTAssertEqual(actual["prependArguments"] as? [String], ["-force-d3d11"])
            XCTAssertEqual(actual["guestEnvironment"] as? [String: String], ["WINE_IGNORE_STARTUP_SHOW_WINDOW": "1"])
            XCTAssertNil(actual["executable"])
            XCTAssertNil(actual["steamAppID"])
        }
        for other in ["NotEndfield.exe", #"C:\Endfield.exe\launcher.exe"#, "input.exe"] {
            XCTAssertEqual(try launch(exe: other)["prependArguments"] as? [String], [])
        }
        settings.gameFixChanges = GameFixChanges(off: [.launchArguments, .ignoreStartupShowWindow], added: [.noSHAInOpenSSL])
        let changed = try launch(settings, exe: "Endfield.exe", id: "1361210")
        XCTAssertEqual(changed["prependArguments"] as? [String], [])
        XCTAssertEqual(changed["guestEnvironment"] as? [String: String], ["OPENSSL_ia32cap": "~0x20000000"])
        settings.gameFixChanges.off = []
        for command in [true, false] {
            settings.gameFixes = command
            let plan = try launch(settings, exe: "Endfield.exe", id: "500810", command: command, variables: [("MyFlag", "yes")])
            XCTAssertEqual(plan["prependArguments"] as? [String], [])
            XCTAssertEqual(plan["guestEnvironment"] as? [String: String], [:])
            XCTAssertEqual(plan["dllOverrides"] as? [String: String], [:])
            XCTAssertEqual(plan["windowsEnvironment"] as? [String: String], ["MyFlag": "yes"])
        }
    }

    func testSavedFixChangesReachTheGuestAndIniIndependently() throws {
        var prefix = PrefixMetadata(name: "Guest", runtimeID: RuntimeStore.fexRunnerID)
        prefix.runnerTarget = "x64"
        prefix.settings.gameFixChanges = GameFixChanges(off: [.heapZeroMemory, .unrealEngine, .startupDialogs],
            added: [.heapDelayFree, .kosmicKrispFakeDepthBounds], processorLimit: 3)
        prefix.settings.gameFixes = false
        let saved = try JSONDecoder().decode(PrefixMetadata.self, from: JSONEncoder().encode(prefix))
        var settings = saved.settings
        XCTAssertFalse(settings.gameFixes)
        XCTAssertEqual(settings.gameFixChanges, prefix.settings.gameFixChanges)
        let key = "WINE_HEAP_TOP_DOWN"
        let off = try launch(settings, id: "553850", variables: [(key, "1")])
        XCTAssertEqual(off["guestEnvironment"] as? [String: String], [key: "1"])
        settings.gameFixes = true
        let guest = ["WINE_HEAP_DELAY_FREE": "1", "WINE_CPU_TOPOLOGY": "3"]
        for enableIni in [false, true] {
            if enableIni { settings.gameFixChanges.off.remove(.unrealEngine) }
            let plan = try launch(settings, id: "553850")
            XCTAssertEqual(plan["guestEnvironment"] as? [String: String], guest)
            let unreal = try XCTUnwrap(plan["unreal"] as? [String: Any])
            XCTAssertEqual((unreal["ini"] as? [String: Bool])?["gameFixes"], enableIni)
        }
        XCTAssertEqual(try launch(settings, id: "553850", command: true)["guestEnvironment"] as? [String: String], [:])
    }

    func testOnlySupportedSwitchesAndLastExplicitValuesWin() throws {
        var settings = PrefixSettings()
        settings.gameFixChanges = GameFixChanges(added: [.kosmicKrispFakeDepthBounds])
        let key = "WINE_IGNORE_STARTUP_SHOW_WINDOW"
        settings.environment = [EnvironmentVariable(name: key, value: "0"), EnvironmentVariable(name: "WINEDEBUG", value: "+pid"),
                                EnvironmentVariable(name: "LC_CTYPE", value: "de_DE")]
        let prefix = try launch(settings, id: "1361210")
        XCTAssertEqual(prefix["guestEnvironment"] as? [String: String], [key: "0"])
        XCTAssertEqual(prefix["debugChannels"] as? String, "+pid")
        settings.debugLogging = true
        settings.metalPipelineArchive = true
        let plan = try launch(settings, id: "1361210", variables: [(key, "0"), (key, "1"), ("LC_CTYPE", "ja_JP"),
                                                                  ("WINEDEBUG", "-all"), ("LANG", "fr_CA")])
        XCTAssertEqual(plan["guestEnvironment"] as? [String: String], [key: "1"])
        XCTAssertEqual(plan["debugChannels"] as? String, "-all")
        XCTAssertEqual((plan["dxmt"] as? [String: Any])?["logArchive"] as? Bool, true)
        XCTAssertEqual((plan["locale"] as? [String: String])?["LC_CTYPE"], "ja_JP.UTF-8")
        XCTAssertEqual((plan["locale"] as? [String: String])?["LANG"], "fr_CA.UTF-8")
        XCTAssertEqual(plan["windowsEnvironment"] as? [String: String], [:])
        for pair in [(key, "secret"), ("OPENSSL_ia32cap", "secret"), ("WINEDEBUG", "secret;"), ("LANG", "secret;")] {
            XCTAssertThrowsError(try launch(variables: [pair])) { XCTAssertFalse($0.localizedDescription.contains("secret")) }
        }
    }

    func testPortableHeapSwitchesHonorKnownOffAddedAndExplicitProgramValues() throws {
        for (id, kind, name) in [("1183470", GameFixKind.heapDelayFree, "WINE_HEAP_DELAY_FREE"),
                                 ("553850", .heapZeroMemory, "WINE_HEAP_ZERO_MEMORY"),
                                 ("71230", .heapTopDown, "WINE_HEAP_TOP_DOWN")] {
            var settings = PrefixSettings()
            XCTAssertEqual(try launch(id: id)["guestEnvironment"] as? [String: String], [name: "1"])
            settings.gameFixChanges.off = [kind]
            XCTAssertEqual(try launch(settings, id: id)["guestEnvironment"] as? [String: String], [:])
            settings.gameFixChanges.added = [kind]
            XCTAssertEqual(try launch(settings)["guestEnvironment"] as? [String: String], [name: "1"])
            settings.environment = [EnvironmentVariable(name: name, value: "0")]
            XCTAssertEqual(try launch(settings, id: id)["guestEnvironment"] as? [String: String], [name: "0"])
            let explicit = try launch(settings, id: id, variables: [(name, "1")])
            XCTAssertEqual(explicit["guestEnvironment"] as? [String: String], [name: "1"])
            XCTAssertEqual(explicit["windowsEnvironment"] as? [String: String], [:])
            XCTAssertThrowsError(try launch(variables: [(name, "2")]))
        }
    }

    func testCPUCountAllowsOnlyCanonicalDecimalAndNeverAnAffinityList() throws {
        let name = "WINE_CPU_TOPOLOGY"
        var settings = PrefixSettings()
        XCTAssertEqual(try launch(id: "607890")["guestEnvironment"] as? [String: String], [name: "16"])
        settings.gameFixChanges.off = [.processorLimit]
        XCTAssertEqual(try launch(settings, id: "607890")["guestEnvironment"] as? [String: String], [:])
        settings.gameFixChanges.processorLimit = 8
        XCTAssertEqual(try launch(settings, id: "607890")["guestEnvironment"] as? [String: String], [name: "8"])
        XCTAssertEqual(try launch(settings, id: "607890", command: true)["guestEnvironment"] as? [String: String], [:])
        settings.environment = [EnvironmentVariable(name: name, value: "4")]
        XCTAssertEqual(try launch(settings)["guestEnvironment"] as? [String: String], [name: "4"])
        for limit in GameFixKind.processorLimits {
            let plan = try launch(settings, variables: [(name, String(limit))])
            XCTAssertEqual(plan["guestEnvironment"] as? [String: String], [name: String(limit)])
            XCTAssertEqual(plan["windowsEnvironment"] as? [String: String], [:])
        }
        for invalid in ["", "0", "65", "-1", "01", "+1", " 3", "3\n", "３", "1.0", "0x10", "8:0,1", "2;private=1"] {
            XCTAssertThrowsError(try launch(settings, variables: [(name, invalid)])) {
                XCTAssertFalse($0.localizedDescription.contains("private"))
            }
        }
    }

    func testDLLDefaultsYieldToRegistryThenExplicitOrdersWithoutReplacingRunnerDLLs() throws {
        var settings = PrefixSettings()
        let key = "WINEDLLOVERRIDES"
        XCTAssertEqual(try launch(id: "500810")["dllOverrides"] as? [String: String], ["ddraw": "n,b"])
        settings.gameFixChanges.off = [.dllOverrides]
        XCTAssertEqual(try launch(settings, id: "500810")["dllOverrides"] as? [String: String], [:])
        settings.gameFixChanges.off = []
        settings.dllOverrides = [DLLOverride(name: "DDraw.dll", order: .builtin)]
        XCTAssertEqual(try launch(settings, id: "500810")["dllOverrides"] as? [String: String], [:])
        settings.environment = [EnvironmentVariable(name: key, value: "dinput=n;ddraw=b,n")]
        XCTAssertEqual(try launch(settings, id: "500810")["dllOverrides"] as? [String: String], ["dinput": "n", "ddraw": "b,n"])
        let value = "winedbg.exe=n;winemenubuilder.exe=n;d3d11,dxgi,d3d12=n;DDRAW.dll,winmm=b;gameinput=;secret=n"
        let plan = try launch(settings, id: "500810", variables: [(key, value)])
        XCTAssertEqual(plan["dllOverrides"] as? [String: String], ["ddraw": "b", "winmm": "b", "gameinput": "d"])
        XCTAssertEqual(plan["windowsEnvironment"] as? [String: String], [:])
        XCTAssertThrowsError(try launch(variables: [(key, "ddraw=b=secret")]))
    }

    func testWindowsValuesStaySeparateAndCannotControlTheRuntime() throws {
        let reserved = ["Path", "DYLD_INSERT_LIBRARIES", "Ld_Preload", "WINEARCH", "wineprefix", "wine_cpu_topology",
                        "wine_heap_delay_free", "Wine_Heap_Top_Down", "wine_heap_zero_memory", "wineDllOverrides", "FexDarwin_BIND",
                        "FEX_MULTIBLOCK", "FINEWINE_STARRAIL_WORKAROUNDS", "FINEWINE_HIDE_WINE_EXPORTS", "FINEWINE_MAC_FONT",
                        "WINEDLLPATH", "WINELOADER", "COMSPEC", "__COMPAT_LAYER", "SystemRoot", "PROCESSOR_ARCHITECTURE",
                        "PROCESSOR_ARCHITEW6432", "NUMBER_OF_PROCESSORS", "SteamAppId", "SSL_CERT_FILE", "WEBVIEW2_BROWSER_EXECUTABLE_FOLDER",
                        "NODE_OPTIONS", "DOTNET_STARTUP_HOOKS", "DXMT_CONFIG", "kk_fake_depth_bounds", "NPT_DEBUG", "VTEST_SOCKET_NAME"]
        for key in reserved + ["", "1NAME", "A=B", "非ASCII", "foo\0bar", "winedebug", "lang", "openssl_ia32cap"] {
            XCTAssertFalse(DarwinFEXLaunchPolicy.supportsEnvironmentVariable(key), key)
        }
        for key in DarwinFEXLaunchPolicy.allowedNames.union(["Foo", "_Base", "Game_Language3"]) {
            XCTAssertTrue(DarwinFEXLaunchPolicy.supportsEnvironmentVariable(key), key)
        }
        XCTAssertFalse(DarwinFEXLaunchPolicy.allowedNames.contains("Foo"))
        XCTAssertEqual(Set(DarwinFEXLaunchPolicy.switches), [.heapDelayFree, .heapZeroMemory, .heapTopDown,
                                                             .processorLimit, .ignoreStartupShowWindow, .noSHAInOpenSSL])
        var settings = PrefixSettings()
        settings.starRailWorkarounds = false
        settings.hideWineExports = true
        settings.environment = reserved.map { EnvironmentVariable(name: $0, value: "private-blocked") }
        settings.environment += [EnvironmentVariable(name: "Foo", value: "prefix"), EnvironmentVariable(name: "_Base", value: "")]
        let app = reserved.map { ($0, "private-blocked") } + [("FOO", "first"), ("fOo", "末尾 = private-game-value")]
        var plan = try launch(settings, exe: "StarRail.exe", variables: app)
        let windows = plan.removeValue(forKey: "windowsEnvironment") as? [String: String]
        XCTAssertEqual(windows, ["fOo": "末尾 = private-game-value", "_Base": ""])
        XCTAssertEqual(plan["guestEnvironment"] as? [String: String], [:])
        let text = String(decoding: try JSONSerialization.data(withJSONObject: plan), as: UTF8.self)
        XCTAssertFalse(text.contains("private-"))
        XCTAssertFalse(text.contains("StarRail"))
    }

    func testWindowsLimitsAreUTF8AndIncludeRecordDelimiters() throws {
        let maxName = String(repeating: "X", count: 64)
        let full = String(repeating: "🙂", count: 1024)
        let entries = (0..<64).map { ("K\($0)", "v") }
        let almostFull = (0..<7).map { ("K\($0)", full) }
        let tail = String(repeating: "a", count: 32766 - 7 * 4100 - 4)
        for good in [[(maxName, full)], entries, almostFull + [("K7", tail)]] {
            XCTAssertEqual(try (launch(variables: good)["windowsEnvironment"] as? [String: String])?.count, good.count)
        }
        for bad in [[("1bad", "x")], [("bad=name", "x")], [(maxName + "A", "x")], [("K", full + "x")],
                    [("K", "private\0value")], [("K", "private\nvalue")], [("K", "private\u{85}")],
                    entries + [("one_more", "x")], almostFull + [("K7", tail + "a")]] {
            XCTAssertThrowsError(try launch(variables: bad)) { XCTAssertFalse($0.localizedDescription.contains("private")) }
        }
    }
}

extension DarwinFEXLaunchPolicyTests {
    private func runtime(_ fake: FakeRunner, id: String = RuntimeStore.fexRunnerID) throws -> WineRuntime {
        let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: Data(fake.manifestJSON(id: id).utf8))
        return WineRuntime(manifest: manifest, root: fake.root, kind: .external)
    }

    func testChromiumProgramOptOutNeedsItsOwnReceiptAndRetainsAnEmptyReset() throws {
        let sandbox = Sandbox(), key = "FINEWINE_CHROMIUM_FLAGS", feature = "fex.chromium-defaults.v1"
        for enabled in [false, true] {
            let flags = ["fex.darwin.v1", "fex.launch-policy.v1", enabled ? feature : "fex.compatibility-options.v1"]
            let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID, features: flags)
            let fake = FakeRunner(in: sandbox, hello: String(decoding: try JSONEncoder().encode(hello), as: UTF8.self))
            let backend = try runtime(fake)
            func rows(_ values: [String]) throws -> [[String: String]] {
                let variables = values.map { EnvironmentVariable(name: key, value: $0) }
                let request = try DarwinFEXLaunchPolicy.Invocation(runtime: backend, isCommand: true,
                                                                   arguments: [], environment: variables)
                let data = try JSONEncoder().encode(XCTUnwrap(request))
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                return try XCTUnwrap(json["environment"] as? [[String: String]])
            }
            for value in ["none", ""] {
                XCTAssertEqual(try rows(["invalid", value]), enabled ? [["name": key, "value": value]] : [])
            }
            if enabled { XCTAssertThrowsError(try rows(["--custom"])) }
            else { XCTAssertEqual(try rows(["--custom"]), []) }
        }
    }

    func testPrivateInvocationRequiresTheExactFileMemoryReceipt() throws {
        let sandbox = Sandbox(), feature = "fex.file-memory-options.v1"
        let sfn = "WINE_DISABLE_SFN", ram = "WINE_RAM_REPORTING_BIAS"
        for enabled in [false, true] {
            let features = ["fex.darwin.v1", "fex.launch-policy.v1", "fex.compatibility-options.v1", "fex.chromium-defaults.v1",
                            enabled ? feature : feature + "0"]
            let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID, features: features)
            XCTAssertEqual(hello.fexSettingsFeatures?.contains(.fileMemoryOptions), enabled)
            let fake = FakeRunner(in: sandbox, hello: String(decoding: try JSONEncoder().encode(hello), as: UTF8.self))
            let backend = try runtime(fake)
            func rows(_ memory: String) throws -> [[String: String]] {
                let variables: [EnvironmentVariable] = [.init(name: ram, value: "bad"), .init(name: ram, value: memory),
                                                         .init(name: sfn, value: ""), .init(name: "Custom", value: "value")]
                let invocation = try DarwinFEXLaunchPolicy.Invocation(runtime: backend, isCommand: false,
                                                                      arguments: [], environment: variables)
                let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(XCTUnwrap(invocation))) as? [String: Any]
                return try XCTUnwrap(json?["environment"] as? [[String: String]])
            }
            let ordinary = [["name": "Custom", "value": "value"]]
            let controls = [["name": sfn, "value": ""], ["name": ram, "value": "4096"]]
            XCTAssertEqual(try rows("4096"), enabled ? ordinary + controls : ordinary)
            if enabled { XCTAssertThrowsError(try rows("1048577")) }
            else { XCTAssertEqual(try rows("invalid"), ordinary) }
        }
    }

    func testPrivateInvocationOnlySendsNegotiatedCompatibilityOptions() throws {
        let sandbox = Sandbox()
        let name = "FINEWINE_COMMAND_SHORTCUTS"
        let rows = [EnvironmentVariable(name: name, value: "0"), EnvironmentVariable(name: name, value: "1"),
                    EnvironmentVariable(name: "Custom", value: "ok")]
        for enabled in [false, true] {
            var features = ["fex.darwin.v1", "fex.launch-policy.v1"]
            if enabled { features.append("fex.compatibility-options.v1") }
            let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID, features: features)
            let fake = FakeRunner(in: sandbox, hello: String(decoding: try JSONEncoder().encode(hello), as: UTF8.self))
            let backend = try runtime(fake)
            let invocation = try XCTUnwrap(DarwinFEXLaunchPolicy.Invocation(runtime: backend, isCommand: false,
                                                                           arguments: [], environment: rows))
            let data = try JSONEncoder().encode(invocation)
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            var expected = [["name": "Custom", "value": "ok"]]
            if enabled { expected.append(["name": name, "value": "1"]) }
            XCTAssertEqual(request["environment"] as? [[String: String]], expected)
            let invalid = rows + [EnvironmentVariable(name: name, value: "2")]
            if enabled {
                XCTAssertThrowsError(try DarwinFEXLaunchPolicy.Invocation(runtime: backend, isCommand: true,
                                                                          arguments: [], environment: invalid))
            } else {
                XCTAssertNoThrow(try DarwinFEXLaunchPolicy.Invocation(runtime: backend, isCommand: true,
                                                                      arguments: [], environment: invalid))
            }
        }
    }

    func testOnlyNegotiatedFEXReceivesPrivateProgramAndRunFileRequests() throws {
        let sandbox = Sandbox()
        let hello = #"{"protocol":1,"runner":"fex-darwin-x64","features":["fex.darwin.v1","fex.launch-policy.v1"]}"#
        let fake = FakeRunner(in: sandbox, hello: hello)
        let capture = #"--launch-policy) /bin/cp -p "$2" "$DIR/request.json" || exit 126; shift 2;;"#
        sandbox.write(FakeRunner.script.replacingOccurrences(of: "--prefix)", with: capture + "\n--prefix)"), to: fake.executable)
        let backend = try runtime(fake)
        let setup = (runtime: backend, client: try XCTUnwrap(backend.runnerClient), target: "x64")
        let prefix = Prefix(metadata: PrefixMetadata(name: "FEX", runtimeID: backend.id), directory: sandbox.root)
        let service = PrefixService(paths: sandbox.paths, runner: RecordingRunner())
        let host = sandbox.root.appendingPathComponent("Endfield.exe")
        sandbox.write("MZ", to: host)
        let guest = #"C:\Games\Endfield.exe"#
        let args = ["--private-argument", "two words", "-force-d3d11", "", "--result"]
        for (path, command, verb) in [(guest, false, "launch"), (guest, true, "launch"), (host.path, true, "run-file")] {
            var program = Program(name: "Game", windowsPath: path, arguments: args,
                                  workingDirectory: command ? "" : #"C:\Games"#, environment: [
                                    EnvironmentVariable(name: "Game_Flag", value: "private-variable"),
                                    EnvironmentVariable(name: "DYLD_INSERT_LIBRARIES", value: "blocked"),
                                    EnvironmentVariable(name: "WINEDLLOVERRIDES", value: "winedbg.exe=n;ddraw=b")])
            program.isCommand = command
            let status = LockedBox<Int32?>(nil)
            _ = try service.launchOnRunner(program, in: prefix, setup: setup, events: nil, onExit: { status.set($0) })
            XCTAssertTrue(waitUntil { status.get() != nil })
            XCTAssertEqual(status.get(), 0)
            let call = try XCTUnwrap(fake.calls(verb).last)
            XCTAssertTrue(call.contains(path))
            if !command { XCTAssertTrue(call.contains(#"C:\Games"#)) }
            XCTAssertFalse(call.contains("--arg"))
            XCTAssertFalse(call.joined().contains("private-"))
            XCTAssertNil(fake.environment(of: verb)["Game_Flag"])
            let index = try XCTUnwrap(call.firstIndex(of: "--launch-policy"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: call[index + 1]))
            let copy = fake.root.appendingPathComponent("request.json")
            let attributes = try FileManager.default.attributesOfItem(atPath: copy.path)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: copy)) as? [String: Any])
            XCTAssertEqual(Set(request.keys), ["isCommand", "arguments", "environment"])
            XCTAssertEqual(request["isCommand"] as? Bool, command)
            XCTAssertEqual(request["arguments"] as? [String], args)
            XCTAssertEqual(request["environment"] as? [[String: String]], [["name": "Game_Flag", "value": "private-variable"],
                                                                          ["name": "WINEDLLOVERRIDES", "value": "ddraw=b"]])
            let log = try XCTUnwrap(call.firstIndex(of: "--result"))
            let url = URL(fileURLWithPath: call[log + 1]).deletingPathExtension().deletingPathExtension().appendingPathExtension("log")
            XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("private-"))
        }
        let status = LockedBox<Int32?>(nil)
        _ = try service.launchOnRunner(executable: host, in: prefix, setup: setup, events: nil, onExit: { status.set($0) })
        XCTAssertTrue(waitUntil { status.get() != nil })
        let data = try Data(contentsOf: fake.root.appendingPathComponent("request.json"))
        let fileRequest = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(fileRequest["isCommand"] as? Bool, false)
        XCTAssertEqual(fileRequest["arguments"] as? [String], [])
        XCTAssertEqual(fileRequest["environment"] as? [[String: String]], [])
        let probe = Program(name: "Probe", windowsPath: guest, runnerKey: "architecture")
        status.set(nil)
        _ = try service.launchOnRunner(probe, in: prefix, setup: setup, events: nil, onExit: { status.set($0) })
        XCTAssertTrue(waitUntil { status.get() != nil })
        XCTAssertFalse(try XCTUnwrap(fake.calls("launch").last).contains("--launch-policy"))
        for arg in ["secret\0", "secret\n", String(repeating: "x", count: 32767)] {
            XCTAssertThrowsError(try DarwinFEXLaunchPolicy.Invocation(runtime: backend, isCommand: false,
                                                                      arguments: [arg], environment: []))
        }
    }

    func testOldAndUnrelatedRunnersKeepArgvAndNeverReceiveProgramVariables() throws {
        let sandbox = Sandbox()
        for (id, features) in [(RuntimeStore.fexRunnerID, ["fex.darwin.v1"]), (RuntimeStore.fexRunnerID, ["fex.launch-policy.v1"]),
                               ("other", ["fex.darwin.v1", "fex.launch-policy.v1"])] {
            let hello = RunnerHello(protocol: 1, runner: RuntimeStore.fexRunnerID, features: features)
            let fake = FakeRunner(in: sandbox, hello: String(decoding: try JSONEncoder().encode(hello), as: UTF8.self))
            let backend = try runtime(fake, id: id)
            let setup = (runtime: backend, client: try XCTUnwrap(backend.runnerClient), target: "x64")
            let prefix = Prefix(metadata: PrefixMetadata(name: "Old", runtimeID: id), directory: sandbox.root)
            let program = Program(name: "Old", windowsPath: #"C:\Game.exe"#, arguments: ["normal"],
                                  environment: [EnvironmentVariable(name: "MyValue", value: "private-variable")])
            let service = PrefixService(paths: sandbox.paths, runner: RecordingRunner())
            let status = LockedBox<Int32?>(nil)
            _ = try service.launchOnRunner(program, in: prefix, setup: setup, events: nil, onExit: { status.set($0) })
            XCTAssertTrue(waitUntil { status.get() != nil })
            let call = try XCTUnwrap(fake.calls("launch").first)
            XCTAssertEqual(call[try XCTUnwrap(call.firstIndex(of: "--arg")) + 1], "normal")
            XCTAssertFalse(call.contains("--launch-policy"))
            XCTAssertFalse(call.joined().contains("private-variable"))
            XCTAssertNil(fake.environment(of: "launch")["MyValue"])
        }
    }
}

extension DarwinFEXLaunchPolicyTests {
    func testNegotiatedLaunchUsesTheWritersPrivateDirectoryDespiteAConflictingTempSetting() throws {
        let box = Sandbox()
        let fake = FakeRunner(in: box, hello: #"{"protocol":1,"runner":"fex-darwin-x64","features":["fex.darwin.v1","fex.launch-policy.v1"]}"#)
        let backend = try runtime(fake)
        let client = try XCTUnwrap(backend.runnerClient)
        let source = ["TMPDIR": box.root.path]
        let request = try XCTUnwrap(DarwinFEXLaunchPolicy.Invocation(runtime: backend, isCommand: true,
                                                                    arguments: [], environment: [])).write()
        defer { try? FileManager.default.removeItem(at: request) }
        for verb in ["launch", "run-file"] {
            let temp = try XCTUnwrap(client.startEnvironment(for: verb, from: source)["TMPDIR"])
            let expected = try DarwinFEXLocalDirectory.path(URL(fileURLWithPath: temp, isDirectory: true))
            XCTAssertEqual(request.deletingLastPathComponent().path, expected)
        }
        for verb in ["hello", "tool", "running"] {
            XCTAssertEqual(client.startEnvironment(for: verb, from: source)["TMPDIR"], box.root.path)
        }
    }

    func testCommandLogStreamsAreHostOnlyAndTheResultStaysInManagedLogs() throws {
        let sandbox = Sandbox()
        let hello = #"{"protocol":1,"runner":"fex-darwin-x64","features":["fex.darwin.v1","fex.launch-policy.v1"]}"#
        let fake = FakeRunner(in: sandbox, hello: hello)
        let capture = #"--launch-policy) /bin/cp -p "$2" "$DIR/request.json" || exit 126; shift 2;;"#
        sandbox.write(FakeRunner.script.replacingOccurrences(of: "--prefix)", with: capture + "\n--prefix)"), to: fake.executable)
        let backend = try runtime(fake)
        let setup = (runtime: backend, client: try XCTUnwrap(backend.runnerClient), target: "x64")
        var metadata = PrefixMetadata(name: "Logs", runtimeID: backend.id)
        metadata.runnerTarget = "x64"
        metadata.settings.debugChannels = "-all"
        let prefix = Prefix(metadata: metadata, directory: sandbox.paths.prefixes.appendingPathComponent("Logs"))
        let service = PrefixService(paths: sandbox.paths, runner: RecordingRunner())
        let fm = FileManager.default
        try fm.createDirectory(at: prefix.directory, withIntermediateDirectories: true)
        let local = sandbox.root.appendingPathComponent("exit7.exe")
        sandbox.write("MZ", to: local)
        let log = sandbox.root.appendingPathComponent("用户选择.log")
        let sibling = service.runnerResultFile(forLog: log)
        sandbox.write("keep", to: sibling)
        let command = CommandLog(file: log, extraChannels: " +pid , +tid ")
        for (verb, path) in [("launch", #"C:\Programs\exit7.exe"#), ("run-file", local.path)] {
            var program = Program(name: "Console", windowsPath: path, arguments: ["secret-arg"])
            program.isCommand = true
            sandbox.write("stale", to: log)
            let status = LockedBox<Int32?>(nil)
            _ = try service.launchOnRunner(program, in: prefix, setup: setup, commandLog: command,
                                           events: nil, onExit: { status.set($0) })
            XCTAssertTrue(waitUntil { status.get() != nil })
            XCTAssertEqual(status.get(), 7)
            let args = try XCTUnwrap(fake.calls(verb).last)
            let result = args[try XCTUnwrap(args.firstIndex(of: "--result")) + 1]
            XCTAssertTrue(result.hasPrefix(sandbox.paths.logs.path + "/"))
            XCTAssertFalse(args.joined().contains(log.path))
            XCTAssertNil(fake.environment(of: verb)["WINEDEBUG"])
            let request = try String(contentsOf: fake.root.appendingPathComponent("request.json"), encoding: .utf8)
            XCTAssertTrue(request.contains("-all,+pid,+tid"))
            XCTAssertFalse(request.contains(log.lastPathComponent))
            let content = try String(contentsOf: log, encoding: .utf8)
            XCTAssertTrue(content.contains("seven") && content.contains("exit 7"))
            XCTAssertFalse(content.contains("secret-arg") || content.contains("stale"))
            XCTAssertEqual(try String(contentsOf: sibling, encoding: .utf8), "keep")
            XCTAssertEqual(try fm.attributesOfItem(atPath: log.path)[.posixPermissions] as? Int, 0o600)
            XCTAssertTrue(program.environment.isEmpty)
        }
    }

    func testCommandOutputRefusesRedirectsAndProtectedFilesBeforeTruncation() throws {
        let box = Sandbox(), fm = FileManager.default
        let source = box.root.appendingPathComponent("original.log")
        box.write("keep", to: source)
        let link = box.root.appendingPathComponent("link.log")
        try fm.createSymbolicLink(at: link, withDestinationURL: source)
        let hard = box.root.appendingPathComponent("hard.log")
        try fm.linkItem(at: source, to: hard)
        let fifo = box.root.appendingPathComponent("pipe.log")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        let result = box.root.appendingPathComponent("report.result.json")
        let program = box.root.appendingPathComponent("program.exe")
        box.write("MZ", to: program)
        for file in [link, hard, fifo, box.root, program, result, box.paths.prefixes.appendingPathComponent("metadata.log"),
                     box.paths.runtimes.appendingPathComponent("component.log")] {
            XCTAssertThrowsError(try DarwinFEXLaunchLog.openCommandOutput(file, prefix: box.paths.prefixes,
                                                                         runner: box.paths.runtimes, result: result))
        }
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "keep")
        XCTAssertEqual(try String(contentsOf: program, encoding: .utf8), "MZ")
        XCTAssertFalse(fm.fileExists(atPath: result.path))
    }
}

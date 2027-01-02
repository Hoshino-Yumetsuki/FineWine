// SPDX-License-Identifier: LGPL-2.1-or-later
import Foundation

/// The helper accepts bare PrefixSettings or {settings, previousRegistry?, launch?}.
/// Only the runner knows the executable's original name (before run-file stages it as input.exe).
/// Neither a guest path nor a command line is a reason to open files on the Mac.
public struct DarwinFEXLaunchPolicy: Encodable {
    private struct Variable: Codable {
        let name: String
        let value: String
    }

    private struct Launch: Decodable {
        let executable: String
        let isCommand: Bool
        let steamAppID: String?
        let steamProgramAppID: String? // Only on a verified installed launch, never a fix lookup alone.
        let environment: [Variable]?
    }

    private struct Input: Decodable {
        var settings: PrefixSettings
        let previousRegistry: DarwinFEXRegistry.State?
        let existingPrefix: Bool
        let splitD3D9: Bool
        let launch: Launch?

        private enum CodingKeys: CodingKey { case settings, previousRegistry, launch, existingPrefix, splitD3D9 }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            if c.contains(.settings) {
                settings = try c.decode(PrefixSettings.self, forKey: .settings)
                previousRegistry = try c.decodeIfPresent(DarwinFEXRegistry.State.self, forKey: .previousRegistry)
                existingPrefix = try c.decodeIfPresent(Bool.self, forKey: .existingPrefix) ?? false
                splitD3D9 = try c.decodeIfPresent(Bool.self, forKey: .splitD3D9) ?? false
                launch = try c.decodeIfPresent(Launch.self, forKey: .launch)
            } else {
                settings = try PrefixSettings(from: decoder)
                previousRegistry = nil
                existingPrefix = false
                splitD3D9 = false
                launch = nil
            }
        }
    }

    private struct Projection: Encodable {
        let prependArguments: [String]
        var steamAppID: String?
        let guestEnvironment: [String: String]
        let dllOverrides: [String: String]
        // Private /request/windows.env only. Never pass these to FEX, Wine bootstrap or helpers.
        let windowsEnvironment: [String: String]
        // The prefix treats -all as its default when debug logging is enabled. A program
        // explicitly requesting silence overrides only Wine, not the DXMT archive logger.
        let debugChannels: String?
    }

    private let plan: DarwinFEXPlan
    private let projection: Projection?

    public init(input: Data, displayScale: Double, initialAppearance: MacAppearance? = nil) throws {
        var request = try JSONDecoder().decode(Input.self, from: input)
        if let launch = request.launch {
            projection = try Self.project(launch, settings: &request.settings, existingPrefix: request.existingPrefix)
        } else {
            projection = nil
        }
        plan = try DarwinFEXPlan(settings: request.settings, displayScale: displayScale, initialAppearance: initialAppearance,
                                 previousRegistry: request.previousRegistry, existingPrefix: request.existingPrefix,
                                 splitD3D9: request.splitD3D9 && request.launch != nil)
    }

    public func encode(to encoder: Encoder) throws {
        // Keep the existing flat plan, including future fields owned by DarwinFEXPlan.
        try plan.encode(to: encoder)
        try projection?.encode(to: encoder)
    }

    /// The portable subset of 0058, 0122, and a switch consumed by the game's own OpenSSL.
    /// The processor limit is numeric, not an entry in GameFixChanges.added.
    public static let switches: [GameFixKind] = [.heapDelayFree, .heapZeroMemory, .heapTopDown, .processorLimit,
                                                 .noSHAInOpenSSL, .ignoreStartupShowWindow]

    /// The picker and profile preview must describe the same consumers. The installed
    /// game's Engine.ini policy reads the master switch and its own opt-out separately.
    public static func gameFixKinds(for features: Set<RunnerHello.FEXSettingsFeature>) -> [GameFixKind] {
        var kinds: [GameFixKind] = features.contains(.launchPolicy) ? [.launchArguments, .dllOverrides] + switches : []
        if features.contains(.unrealSettings) { kinds.append(.unrealEngine) }
        return kinds
    }

    private static let guestNames = Set(switches.compactMap { $0.variable?.name })
    private static let locales: Set<String> = ["LANG", "LC_ALL", "LC_CTYPE", "LC_MESSAGES"]
    /// Known controls for suggestions, not the list of ordinary Windows variable names.
    public static let allowedNames: Set<String> = locales.union(["WINEDEBUG", "WINEDLLOVERRIDES"])
        .union(guestNames)
    public static let compatibilityOptionNames: Set<String> = [
        "FINEWINE_COMMAND_SHORTCUTS", "FINEWINE_KEEP_CAMERA_ROWS", "FINEWINE_DUALSTACK_IPV4_OPTIONS"
    ]
    public static let chromiumFlags = "FINEWINE_CHROMIUM_FLAGS"
    public static let fileMemoryOptionNames: Set<String> = ["WINE_DISABLE_SFN", "WINE_RAM_REPORTING_BIAS"]
    private static let extendedNames = allowedNames.union(compatibilityOptionNames)
    private static let libraries: Set<String> = ["ddraw", "dinput", "gameinput", "winmm"]

    /// A local Steam marker is a lookup key, not a variable to export. Only request
    /// another projection for table entries with a guest consumer.
    static func hasGuestFixes(_ id: String) -> Bool {
        let fixes = GameFixes.fixes(forSteamAppID: id)
        return !guestNames.isDisjoint(with: fixes.environment.keys) || !libraries.isDisjoint(with: fixes.dllOverrides.keys)
    }

    /// List known defaults even when disabled, but never advertise a DLL the guest won't load.
    static func knownFixes(executable: String, steamAppID: String?, kinds: Set<GameFixKind>) -> [KnownGameFix] {
        let arguments = kinds.contains(.launchArguments) ? GameFixes.knownArguments(forWindowsPath: executable) : []
        guard let id = steamAppID else { return arguments }
        var fixes = GameFixes.fixes(forSteamAppID: id)
        fixes.dllOverrides = fixes.dllOverrides.filter { libraries.contains($0.key) }
        return arguments + fixes.list(source: GameFixTable.bundled.sources[id] ?? "").filter { kinds.contains($0.kind) }
    }

    /// The original API remains the baseline for runners with only launch-policy.v1.
    public static func allowedNames(compatibilityOptions: Bool, chromiumDefaults: Bool = false,
                                    fileMemoryOptions: Bool = false) -> Set<String> {
        var names = compatibilityOptions ? extendedNames : allowedNames
        if chromiumDefaults { names.insert(chromiumFlags) }
        if fileMemoryOptions { names.formUnion(fileMemoryOptionNames) }
        return names
    }

    /// The app, saved profile, private invocation and helper all use this
    /// same set; only the local helper may assume every typed capability.
    public static func allowedNames(features: Set<RunnerHello.FEXSettingsFeature>) -> Set<String> {
        allowedNames(compatibilityOptions: features.contains(.compatibilityOptions),
                     chromiumDefaults: features.contains(.chromiumDefaults),
                     fileMemoryOptions: features.contains(.fileMemoryOptions))
            .union(DarwinFEXGuestOptions.supportedNames(features))
    }

    public static func supportsEnvironmentVariable(_ name: String, features: Set<RunnerHello.FEXSettingsFeature>) -> Bool {
        validName(name) && (!reserved(name) || allowedNames(features: features).contains(name)
            || (features.contains(.launchPolicy) && name == FEXDiscordIdentity.presenceVariable))
    }

    /// These Unix ntdll options are not ordinary Windows variables. Keep explicit
    /// resets in the typed plan so a program can cancel its prefix's setting.
    public static func fileMemoryOptions(from environment: [EnvironmentVariable]) throws -> [String: Int] {
        var result = [String: Int]()
        for entry in environment.reversed() where fileMemoryOptionNames.contains(entry.name.uppercased()) {
            guard fileMemoryOptionNames.contains(entry.name) else {
                throw FineWineError(tr("validation.env_invalid", entry.name))
            }
            guard result[entry.name] == nil else { continue }
            let bit = entry.name == "WINE_DISABLE_SFN"
            let value = entry.value.isEmpty ? "0" : entry.value
            // Require the canonical ASCII decimal spelling: no signs, padding or fractions.
            let maximum = bit ? 1 : 1_048_576
            guard let number = Int(value), (0...maximum).contains(number), String(number) == value else {
                let range = bit ? "0 / 1" : "0–\(maximum) MiB"
                throw FineWineError(tr("gamefiles.err_value", entry.name, range))
            }
            result[entry.name] = number
        }
        return result
    }

    /// Only the winning assignment matters. Never send browser arguments to the runner.
    public static func disableChromiumDefaults(from environment: [EnvironmentVariable]) throws -> Bool? {
        guard let entry = environment.last(where: { $0.name == chromiumFlags }) else { return nil }
        switch entry.value {
        case "none": return true
        case "": return false
        default: throw FineWineError(tr("gamefiles.err_value", chromiumFlags, "none / \(tr("app.default"))"))
        }
    }

    /// Only explicit ASCII control names count. Validate the winning value, never a shadowed
    /// prefix default. This also handles tools, which have no program launch envelope.
    public static func compatibilityOptions(from environment: [EnvironmentVariable]) throws -> [String: Bool] {
        var result = [String: Bool]()
        for entry in environment.reversed() where compatibilityOptionNames.contains(entry.name) {
            guard EnvironmentVariable.isValidName(entry.name), result[entry.name] == nil else { continue }
            guard entry.value == "0" || entry.value == "1" else {
                throw FineWineError(tr("gamefiles.err_value", entry.name, "0 / 1"))
            }
            result[entry.name] = entry.value == "1"
        }
        return result
    }

    private static func project(_ launch: Launch, settings: inout PrefixSettings, existingPrefix: Bool) throws -> Projection {
        let exe = WindowsPath.lastComponent(launch.executable)
        guard exe.lowercased().hasSuffix(".exe"), exe.utf8.count > 4,
              !launch.executable.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw FineWineError("invalid FEX executable")
        }
        let apply = settings.gameFixes && !launch.isCommand
        let changes = settings.gameFixChanges
        let known = launch.steamAppID.map { GameFixes.fixes(forSteamAppID: $0) } ?? GameFixes()
        let fixes = apply ? known.changed(by: changes) : GameFixes()
        // The runner removes exact duplicates against the user's argv without sending it here.
        let arguments = apply && !changes.off.contains(.launchArguments) ? GameFixes.launchArguments(forWindowsPath: exe) : []
        var projection = try projectEnvironment(launch.environment ?? [], settings: &settings, fixes: fixes, arguments: arguments)
        projection.steamAppID = DarwinFEXSteam.appID(saved: launch.steamProgramAppID, lookup: launch.steamAppID,
                                                    executable: launch.executable, isCommand: launch.isCommand)
        // runner.py forwards the private rows, not argv. Only its saved --path context
        // qualifies; prefix rows and a game-fix lookup alone cannot opt in.
        if existingPrefix, projection.steamAppID != nil {
            for row in launch.environment ?? [] {
                DarwinFEXSteam.applyOption(name: row.name, value: row.value, to: &settings)
            }
        }
        return projection
    }

    private static func projectEnvironment(_ environment: [Variable], settings: inout PrefixSettings,
                                           fixes: GameFixes, arguments: [String]) throws -> Projection {
        // Last explicit value wins, program over prefix over changed game defaults. Keep
        // locale and WINEDEBUG on DarwinFEXPlan's validated channels, never in guestEnvironment.
        // Use the same per-program budget and the same fixed destination as Wine.
        // Count the final winning names once, including any case-insensitive overrides.
        let logging = settings.streamlineLog ? PrefixSettings.streamlineLogVariables.map { Variable(name: $0.0, value: $0.1) } : []
        let (overrides, windows) = try explicitValues(settings.environment, adding: environment + logging,
                                                      features: Set(RunnerHello.FEXSettingsFeature.allCases))
        // The address-space policy is prefix-only. A program cannot opt into or out of it.
        let native = settings.environment.last { $0.name == "WINE_HACK_NATIVE_SYSCALLS" }
        settings.environment = overrides.compactMap { name, value in
            guard locales.contains(name) || compatibilityOptionNames.contains(name) || name == chromiumFlags
                || fileMemoryOptionNames.contains(name) || DarwinFEXGuestOptions.names.contains(name) else { return nil }
            return EnvironmentVariable(name: name, value: value)
        }
        if let native { settings.environment.append(native) }
        let channels = overrides["WINEDEBUG"]
        if let channels { settings.debugChannels = channels }
        var guest = [String: String]()
        for kind in switches {
            guard let variable = kind.variable, let value = overrides[variable.name] ?? fixes.environment[variable.name] else {
                continue
            }
            switch kind {
            case .processorLimit:
                // No affinity list, sign, leading zero or whitespace from a Wine profile.
                guard let limit = Int(value), GameFixKind.processorLimits.contains(limit), String(limit) == value else {
                    throw FineWineError("invalid FEX processor limit")
                }
            case .noSHAInOpenSSL:
                guard value == variable.value else { throw FineWineError("invalid FEX compatibility mask") }
            default:
                guard value == "0" || value == "1" else { throw FineWineError("invalid FEX compatibility switch") }
            }
            guest[variable.name] = value
        }
        // The registry already carries the user's DLL settings. Do not let a game default
        // override them. An explicit per-launch loader override still has higher priority.
        let registered = Set(settings.dllOverrides.map { DLLOverride.normalizedName($0.name) })
        var dlls = fixes.dllOverrides.filter { libraries.contains($0.key) && !registered.contains($0.key) }
        if let raw = overrides["WINEDLLOVERRIDES"] {
            dlls.merge(try orders(raw)) { _, explicit in explicit }
        }
        return Projection(prependArguments: arguments, guestEnvironment: guest, dllOverrides: dlls,
                          windowsEnvironment: windows, debugChannels: channels == "-all" || channels == "" ? "-all" : nil)
    }

    // Also enforced by fex-x64-launch.c. Fold ASCII before testing names: on Windows
    // Path, PATH and path all address the same variable. Only explicit rows are inputs.
    private static let reservedNames: Set<String> = [
        "PATH", "PATHEXT", "COMSPEC", "SYSTEMROOT", "SYSTEMDRIVE", "WINDIR", "OS", "NUMBER_OF_PROCESSORS",
        "ARCH", "ARCHITECTURE", "PROCESSOR", "COMPUTERNAME", "PROGRAMDATA", "PROGRAMFILES", "PROGRAMW6432",
        "COMMONPROGRAMFILES", "COMMONPROGRAMW6432", "ALLUSERSPROFILE", "USERPROFILE", "LOCALAPPDATA", "APPDATA",
        "PUBLIC", "HOME", "HOMEDRIVE", "HOMEPATH", "USER", "USERNAME", "USERDOMAIN", "LOGNAME", "LOGONSERVER",
        "TEMP", "TMP", "TMPDIR", "SHELL", "PWD", "OLDPWD", "ENV", "IFS", "CDPATH", "SHELLOPTS", "PSMODULEPATH",
        "LANG", "LANGUAGE", "LOCPATH", "TZ", "TZDIR", "DISPLAY", "WAYLAND_DISPLAY", "XAUTHORITY", "LIBPATH",
        "SHLIB_PATH", "LIBRARY_PATH", "CLASSPATH", "SSLKEYLOGFILE", "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY",
        "ALL_PROXY", "STEAMAPPID", "STEAMGAMEID", "STEAMOVERLAYGAMEID", "COMPAT_LAYER"
    ]
    private static let reservedPrefixes = [
        "__", "WINE", "FINEWINE", "FEX", "LKD_", "PROTON", "STEAM_", "PROCESSOR_", "LC_", "XDG_", "LD_", "DYLD_",
        "NPT_", "VTEST_", "VIRGL_", "RENDER_SERVER_", "NEPTUNE_", "OBELISK_", "DXMT", "FW_DXMT", "DXGI_", "DXVK",
        "D3D", "VK_", "VKD3D", "VULKAN_", "MVK_", "MTL_", "METAL_", "MESA_", "KK_", "GLIBC_", "GCONV_", "MALLOC_",
        "BASH_", "PYTHON", "PERL", "RUBY", "JAVA_", "_JAVA_", "JDK_", "NODE_", "DOTNET_", "COMPLUS_", "CORECLR_",
        "COR_", "QT_", "WEBVIEW2_", "CHROMIUM_", "CHROME_", "ELECTRON_", "OPENSSL", "SSL_", "CURL_", "GNUTLS_",
        "SSH_", "GIT_", "SUDO_", "SECURITY_", "ACE_", "EAC_", "EASYANTICHEAT", "BATTLEYE"
    ]

    /// The editor and both launch boundaries use the same name policy. Only exact spellings
    /// of known controls may opt into their separately validated transports.
    public static func supportsEnvironmentVariable(_ name: String) -> Bool {
        supportsEnvironmentVariable(name, compatibilityOptions: false)
    }

    public static func supportsEnvironmentVariable(_ name: String, compatibilityOptions: Bool,
                                                   chromiumDefaults: Bool = false, fileMemoryOptions: Bool = false) -> Bool {
        guard validName(name) else { return false }
        return !reserved(name) || allowedNames(compatibilityOptions: compatibilityOptions,
                                               chromiumDefaults: chromiumDefaults, fileMemoryOptions: fileMemoryOptions).contains(name)
    }

    private static func validName(_ name: String) -> Bool {
        name.utf8.count <= 64 && EnvironmentVariable.isValidName(name)
    }

    private static func reserved(_ name: String) -> Bool {
        let key = name.uppercased()
        return reservedNames.contains(key) || reservedPrefixes.contains(where: key.hasPrefix)
    }

    private static func explicitValues(_ environment: [EnvironmentVariable], adding extra: [Variable] = [],
                                       features: Set<RunnerHello.FEXSettingsFeature>) throws
        -> (controls: [String: String], windows: [String: String]) {
        let names = allowedNames(features: features)
        var controls = [String: String](), custom = [String: Variable]()
        for entry in environment.map({ Variable(name: $0.name, value: $0.value) }) + extra {
            guard validName(entry.name) else {
                throw FineWineError("invalid Windows variable name")
            }
            if names.contains(entry.name) {
                controls[entry.name] = entry.value
                continue
            }
            if features.contains(.fileMemoryOptions) && fileMemoryOptionNames.contains(entry.name.uppercased()) {
                throw FineWineError(tr("validation.env_invalid", entry.name))
            }
            if reserved(entry.name) { continue }
            custom[entry.name.uppercased()] = entry
            guard custom.count <= 64 else { throw FineWineError("too many Windows variables") }
        }
        var windows = [String: String](), remaining = 32766
        for entry in custom.values {
            let size = entry.value.utf8.count
            remaining -= entry.name.utf8.count + size + 2 // '=' and the record's NUL
            guard size <= 4096, remaining >= 0, !entry.value.unicodeScalars.contains(where: {
                $0.properties.generalCategory == .control || $0.value == 0x2028 || $0.value == 0x2029
            }) else { throw FineWineError("invalid Windows variable value or size") }
            windows[entry.name] = entry.value
        }
        return (controls, windows)
    }

    /// Never copy the raw loader string. In particular it cannot replace the runner's
    /// winemenubuilder/winedbg restrictions or its graphics DLLs.
    private static func orders(_ raw: String) throws -> [String: String] {
        var result = [String: String]()
        for entry in raw.split(separator: ";") {
            let pair = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { continue }
            for item in pair[0].split(separator: ",") {
                let name = DLLOverride.normalizedName(String(item))
                guard libraries.contains(name) else { continue }
                let rawOrder = pair[1].trimmingCharacters(in: .whitespaces).lowercased()
                let order = DLLLoadOrder(rawValue: rawOrder)?.environmentCode ?? rawOrder
                guard ["n,b", "b,n", "n", "b", "d", ""].contains(order) else {
                    throw FineWineError("invalid FEX library order")
                }
                result[name] = order.isEmpty ? "d" : order
            }
        }
        return result
    }
}

extension DarwinFEXLaunchPolicy {
    /// The app's half of --launch-policy. Send the actual invocation, not a path lookup in
    /// saved programs: two entries may use the same EXE and commands need not be saved.
    struct Invocation: Encodable {
        let isCommand: Bool
        let arguments: [String]
        private let environment: [Variable]

        init?(runtime: WineRuntime, isCommand: Bool, arguments: [String], environment: [EnvironmentVariable],
              installed: (program: Program, prefix: Prefix)? = nil, states: DarwinFEXShaderCaches? = nil) throws {
            guard runtime.id == RuntimeStore.fexRunnerID, let hello = runtime.runnerHello,
                  hello.isDarwinFEX, hello.has("fex.launch-policy.v1") else { return nil }
            self.isCommand = isCommand
            // Preserve RunnerClient's control-character rejection even off argv. CreateProcessW
            // has room for at most 32,767 UTF-16 units, including separators and terminator.
            var remaining = 32767
            for argument in arguments {
                remaining -= argument.utf16.count + 1
                guard remaining >= 0, !argument.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
                    throw FineWineError("invalid FEX program arguments")
                }
            }
            let features = hello.fexSettingsFeatures ?? []
            if features.contains(.compatibilityOptions) { _ = try DarwinFEXLaunchPolicy.compatibilityOptions(from: environment) }
            if features.contains(.chromiumDefaults) { _ = try DarwinFEXLaunchPolicy.disableChromiumDefaults(from: environment) }
            if features.contains(.fileMemoryOptions) { _ = try DarwinFEXLaunchPolicy.fileMemoryOptions(from: environment) }
            let (controls, windows) = try explicitValues(environment, features: features)
            var values = controls
            if let raw = values["WINEDLLOVERRIDES"] {
                values["WINEDLLOVERRIDES"] = try orders(raw).sorted { $0.key < $1.key }
                    .map { "\($0.key)=\($0.value)" }.joined(separator: ";")
            }
            values.merge(windows) { _, value in value }
            var rows = values.sorted { $0.key < $1.key }.map { Variable(name: $0.key, value: $0.value) }
            // Keep the original argument checks above and the reserved-name filter on all
            // editable environment rows. Only validated words can add these private controls.
            if !isCommand, let installed, installed.program.arguments == arguments,
               let options = DarwinFEXSteam.launchOptions(for: installed.program, in: installed.prefix, hello: hello, states: states) {
                self.arguments = options.arguments
                rows += options.values.map { Variable(name: $0.name, value: $0.value) }
            } else {
                self.arguments = arguments
            }
            self.environment = rows
        }

        func write() throws -> URL {
            let data = try JSONEncoder().encode(self)
            guard data.count <= 256 * 1024 else { throw FineWineError("FEX launch request too large") }
            // Foundation can shorten /private/var back to the /var symlink even after
            // resolvingSymlinksInPath(). O_NOFOLLOW_ANY needs the real directory spelling.
            guard let directory = realpath(FileManager.default.temporaryDirectory.path, nil) else {
                throw FineWineError("cannot resolve private FEX launch directory")
            }
            defer { free(directory) }
            let file = URL(fileURLWithPath: String(cString: directory), isDirectory: true)
                .appendingPathComponent("finewine-fex-launch-\(UUID().uuidString).json")
            let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw FineWineError("cannot create private FEX launch request") }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            do {
                try handle.write(contentsOf: data)
                try handle.close()
                return file
            } catch {
                unlink(file.path)
                throw FineWineError("cannot write private FEX launch request")
            }
        }
    }
}

extension DarwinFEXLaunchPolicy {
    /// Check editable rows against the same projection as the helper, without
    /// launching a runner, opening an audio device or consulting archive limits.
    public static func validateProgramEnvironment(_ environment: [EnvironmentVariable], hello: RunnerHello,
                                                  prefix: PrefixSettings = PrefixSettings()) throws {
        try validatePrefixEnvironment(prefix, features: hello.fexSettingsFeatures ?? [], adding: environment)
    }

    /// Validate one merged Windows environment. Even a program without its own
    /// rows inherits the prefix budget and any negotiated logging variables.
    public static func validatePrefixEnvironment(_ prefix: PrefixSettings, features: Set<RunnerHello.FEXSettingsFeature>,
                                                 adding environment: [EnvironmentVariable] = []) throws {
        let guests = DarwinFEXGuestOptions.supportedNames(features)
        if !guests.isEmpty {
            let merged = (prefix.environment + environment).filter { guests.contains($0.name) }
            let split = features.contains(.splitD3D9) && DarwinFEXGraphics.separateD3D9(prefix)
            _ = try DarwinFEXGuestOptions.toggle(DarwinFEXGuestOptions.activationFixes, in: merged)
            _ = try DarwinFEXGuestOptions.displayResync(in: merged)
            _ = try DarwinFEXGuestOptions.toggle(DarwinFEXGuestOptions.gameInput, in: merged)
            _ = try DarwinFEXGuestOptions(merged, software: prefix.graphicsBackend == .wined3d || split)
        }
        guard features.contains(.launchPolicy) else {
            if environment.isEmpty { return }
            throw FineWineError(tr("error.destination_unavailable"))
        }
        for entry in environment where !supportsEnvironmentVariable(entry.name, features: features) {
            throw FineWineError(tr("validation.env_invalid", entry.name))
        }
        var check = PrefixSettings()
        // Hidden Wine rows and controls with dedicated validators do not use
        // space in windows.env. Program overrides are validated above.
        check.environment = prefix.environment.filter { validName($0.name) && !reserved($0.name) }
        check.streamlineLog = features.contains(.streamlineLog) && prefix.streamlineLog
        check.matchAudioDevicePeriod = false
        check.metalPipelineArchive = false
        let rows = environment.map { Variable(name: $0.name, value: $0.value) }
        _ = try projectEnvironment(rows, settings: &check, fixes: GameFixes(), arguments: [])
        guard !environment.isEmpty else { return }
        if let problem = DarwinFEXPlan.debugChannelsProblem(for: check) { throw FineWineError(problem) }
        _ = try DarwinFEXPlan(settings: check, displayScale: 1)
    }
}

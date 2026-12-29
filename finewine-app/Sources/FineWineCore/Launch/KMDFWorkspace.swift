import Foundation

/// A local test workspace created by prepare-finewine-kmdf.py, not a managed
/// prefix. Never select a fallback runtime, run maintenance, or add host drives.
public enum KMDFWorkspace {
    private struct Receipt: Decodable {
        let formatVersion: Int
        let runtime, arch, sha256: String
        let runtimeFiles: [String: String]
    }

    private static let native = "lib/wine/aarch64-windows/"
    private static let installed = ["ntdll.dll", "ntoskrnl.exe", "services.exe", "winedevice.exe", "wdfldr.sys"]

    /// Only use names from the fixed layout, never interpret paths from the receipt.
    private static func checked(_ file: URL, directory: Bool = false) throws -> URL {
        let type = try FileManager.default.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType
        guard type == (directory ? .typeDirectory : .typeRegular),
              file.resolvingSymlinksInPath().path == file.path else {
            throw FineWineError("Unexpected KMDF workspace file or link: \(file.lastPathComponent)")
        }
        return file
    }

    private static func verify(_ file: URL, against expected: String?) throws {
        guard let expected, try UpdateInstaller.sha256(of: checked(file)) == expected else {
            throw FineWineError("KMDF build mismatch: \(file.lastPathComponent)")
        }
    }

    private static func checkProvider(_ file: URL, receipt: Receipt) throws {
        try verify(file, against: receipt.sha256)
        let image = try Data(contentsOf: file, options: .mappedIfSafe)
        let machine: UInt16 = receipt.arch == "arm64" ? 0xaa64 : 0x8664
        guard image.count >= 64, image.le16(at: 0) == 0x5a4d else { throw FineWineError("Missing KMDF DOS header") }
        let pe = Int(image.le32(at: 0x3c))
        guard pe >= 64, pe + 94 <= image.count, image.le32(at: pe) == 0x4550,
              image.le16(at: pe + 4) == machine, image.le16(at: pe + 20) >= 70,
              image.le16(at: pe + 24) == 0x20b, image.le16(at: pe + 92) == 1 else {
            throw FineWineError("Expected a native \(receipt.arch) KMDF driver")
        }
    }

    private static func checkRegistration(_ prefix: URL) throws {
        let hive = try WineRegistryReader(contentsOf: checked(prefix.appendingPathComponent("system.reg")))
        let key = #"System\ControlSet001\Services\Wdf01000"#
        let mapping = #"System\ControlSet001\Control\Wdf\Kmdf\KmdfLibrary\Versions\1"#
        // Wine stores REG_EXPAND_SZ as str(2), not as a plain registry string.
        guard hive.string(key: mapping, name: "Service") == "Wdf01000",
              hive.dword(key: key, name: "Type") == 1, hive.dword(key: key, name: "Start") == 3,
              hive.value(key: key, name: "ImagePath") == .other(#"str(2):"C:\\windows\\system32\\drivers\\Wdf01000.sys""#) else {
            throw FineWineError("KMDF service or version mapping has changed")
        }
    }

    private static func validServiceCode(_ code: String) -> Bool {
        let groups = code.utf8.split(separator: 0x2d, maxSplits: 3, omittingEmptySubsequences: false)
        return groups.count == 3 && groups.allSatisfy { group in
            (1...10).contains(group.count) && group.allSatisfy { (0x30...0x39).contains($0) }
        }
    }

    package struct RunOptions {
        package let trace: Bool
        package var expectedServiceCode: String?
        package var traceDriverIO = false
        package var traceDriverNotify = false
        package var traceServiceAPI = false
        package var traceDriverPath = false
        package var serviceLayout = false
        package var operands: [String] = []
    }

    /// Parse only the option prefix. Everything after the executable belongs to the program.
    package static func parseRunArguments(_ arguments: [String]) -> RunOptions? {
        var options = RunOptions(trace: arguments.first == "--trace")
        var remaining = arguments.dropFirst(options.trace ? 1 : 0)
        var seen = Set<String>()
        while let option = remaining.first, option.hasPrefix("--") {
            guard options.trace, seen.insert(option).inserted else { return nil }
            remaining.removeFirst()
            switch option {
            case "--expect-service-code":
                guard let value = remaining.popFirst(), validServiceCode(value) else { return nil }
                options.expectedServiceCode = value
            case "--trace-driver-io": options.traceDriverIO = true
            case "--trace-driver-notify": options.traceDriverNotify = true
            case "--trace-service-api": options.traceServiceAPI = true
            case "--trace-driver-path": options.traceDriverPath = true
            case "--service-layout": options.serviceLayout = true
            default:
                return nil
            }
        }
        guard !options.serviceLayout || options.expectedServiceCode != nil,
              remaining.count >= 3, !remaining.prefix(3).contains(where: { $0.isEmpty || $0.hasPrefix("--") }) else {
            return nil
        }
        options.operands = Array(remaining)
        return options
    }

    /// Supply only the shell locale as defaults, before the runtime's manifest is applied.
    static func baseEnvironment(from shell: [String: String]) -> [String: String] {
        var base = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        base["LANG"] = shell["LANG"]
        base["LC_ALL"] = shell["LC_ALL"]
        return base
    }

    public static func launchPlan(runtime: URL, workspace: URL, executable: String,
                                  arguments: [String] = [], trace: Bool = false,
                                  expectedServiceCode: String? = nil, traceDriverIO: Bool = false,
                                  traceDriverNotify: Bool = false, traceServiceAPI: Bool = false,
                                  traceDriverPath: Bool = false, serviceLayout: Bool = false) throws -> LaunchPlan {
        guard !traceDriverIO || trace else { throw FineWineError("Driver I/O diagnostics require tracing") }
        guard trace || !(traceDriverNotify || traceServiceAPI || traceDriverPath) else {
            throw FineWineError("Driver and service diagnostics require tracing")
        }
        guard !serviceLayout || expectedServiceCode != nil else {
            throw FineWineError("Service layout diagnostics require an expected service code")
        }
        if let expectedServiceCode {
            guard trace, validServiceCode(expectedServiceCode) else {
                throw FineWineError("A service code requires tracing and three hyphen-separated groups of 1–10 ASCII digits")
            }
        }
        let rt = runtime.standardizedFileURL.resolvingSymlinksInPath()
        let root = workspace.standardizedFileURL.resolvingSymlinksInPath()
        let receiptFile = try checked(root.appendingPathComponent("kmdf.json"))
        guard let receipt = try? JSONDecoder().decode(Receipt.self, from: Data(contentsOf: receiptFile)),
              receipt.formatVersion == 1, ["arm64", "amd64"].contains(receipt.arch) else {
            throw FineWineError("Prepare a new KMDF workspace with this version of prepare-finewine-kmdf.py")
        }
        var required = ["runtime.json", "bin/wine", "bin/wineserver", "share/wine/wine.inf",
                        "lib/wine/aarch64-unix/ntdll.so", "lib/wine/aarch64-unix/wine"] + installed.map { native + $0 }
        if receipt.arch == "amd64" { required += [native + "xtajit64.dll", native + "xtajit64.dll.winestub"] }
        guard Set(required) == Set(receipt.runtimeFiles.keys) else { throw FineWineError("Invalid KMDF runtime inventory") }
        for path in required { try verify(rt.appendingPathComponent(path), against: receipt.runtimeFiles[path]) }
        let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: Data(contentsOf: rt.appendingPathComponent("runtime.json")))
        let wine = WineRuntime(manifest: manifest, root: rt, kind: .external)
        guard !manifest.id.isEmpty, manifest.id == receipt.runtime, manifest.architecture == "arm64",
              !wine.isRunner, manifest.root == nil, wine.isUsable,
              let loader = wine.wineBinary, loader.path == rt.appendingPathComponent("bin/wine").path,
              wine.wineserverBinary?.path == rt.appendingPathComponent("bin/wineserver").path else {
            throw FineWineError("Expected the standalone runtime used to prepare this KMDF workspace")
        }

        let prefix = try checked(root.appendingPathComponent("pfx"), directory: true)
        let home = try checked(root.appendingPathComponent("home"), directory: true)
        let tmp = try checked(root.appendingPathComponent("tmp"), directory: true)
        let drive = try checked(prefix.appendingPathComponent("drive_c"), directory: true)
        let devices = try checked(prefix.appendingPathComponent("dosdevices"), directory: true)
        let fm = FileManager.default
        guard try fm.contentsOfDirectory(atPath: devices.path) == ["c:"],
              try fm.destinationOfSymbolicLink(atPath: devices.appendingPathComponent("c:").path) == "../drive_c",
              !fm.fileExists(atPath: prefix.appendingPathComponent("finewine.json").path) else {
            throw FineWineError("Expected a separate KMDF developer prefix with only drive C:")
        }
        _ = try checked(prefix.appendingPathComponent(".update-timestamp"))
        let system = drive.appendingPathComponent("windows/system32")
        for name in installed {
            let path = name == "wdfldr.sys" ? "drivers/" + name : name
            try verify(system.appendingPathComponent(path), against: receipt.runtimeFiles[native + name])
        }
        try checkProvider(system.appendingPathComponent("drivers/Wdf01000.sys"), receipt: receipt)
        try checkRegistration(prefix)

        let path = executable.replacingOccurrences(of: "/", with: "\\")
        guard path.prefix(3).lowercased() == "c:\\", path.lowercased().hasSuffix(".exe"),
              !path.dropFirst(3).contains(":"), !path.contains("\0"),
              !WindowsPath.components(path).contains(where: { $0 == ".." || $0 == "." }),
              let file = WindowsPath.macURL(for: path, inPrefix: prefix), file.path.hasPrefix(drive.path + "/") else {
            throw FineWineError(#"Expected an absolute path to an executable on C:\"#)
        }
        _ = try checked(file)
        var settings = PrefixSettings()
        settings.hideHypervisor = false
        let temporary = Prefix(metadata: PrefixMetadata(name: "KMDF", runtimeID: wine.id, settings: settings), directory: prefix)
        let planner = LaunchPlanner(runtime: wine, prefix: temporary,
                                    baseEnvironment: baseEnvironment(from: ProcessInfo.processInfo.environment))
        var env = planner.environment()
        env["HOME"] = home.path
        env["CFFIXED_USER_HOME"] = home.path
        env["TMPDIR"] = tmp.path + "/"
        // A different per-program .app for each disposable prefix or build
        // can turn each launch into a new macOS privacy decision. Stick to
        // the two loader images pinned by the receipt, including for children.
        env.removeValue(forKey: LaunchPlanner.loaderVariable)
        env.removeValue(forKey: "WINELOADER")
        env["FINEWINE_DOCK_NAMES"] = "0"
        env["FINEWINE_GAME_PRESENCE"] = "0"
        env["WINESERVER"] = rt.appendingPathComponent("bin/wineserver").path
        env["WINEMSYNC"] = "1"
        env.removeValue(forKey: "FINEWINE_PROCESS_STATUS")
        // Clear opt-in diagnostics even when the runtime manifest supplies them.
        env["FINEWINE_SERVICE_CODE"] = expectedServiceCode
        // Layout replaces comparison, but the runtime still requires a valid code.
        env["FINEWINE_SERVICE_LAYOUT"] = serviceLayout ? "1" : nil
        env["FINEWINE_DEVICE_OPEN"] = traceDriverIO ? "1" : nil
        if trace {
            var channels = "-all,+timestamp,+pid,trace+wdfldr,trace+driverinit"
            if expectedServiceCode != nil { channels += ",trace+servicenotify" }
            if traceDriverIO { channels += ",trace+driverio" }
            if traceDriverNotify { channels += ",trace+drivernotify" }
            if traceServiceAPI { channels += ",trace+serviceapi" }
            if traceDriverPath { channels += ",trace+driverpath" }
            env["WINEDEBUG"] = channels
            env["FINEWINE_PROCESS_STATUS"] = "1"
        }
        return LaunchPlan(executable: loader, arguments: [path] + arguments, environment: env,
                          workingDirectory: file.deletingLastPathComponent())
    }
}

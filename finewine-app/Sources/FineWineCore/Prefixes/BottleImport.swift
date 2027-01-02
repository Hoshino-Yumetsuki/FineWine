import Darwin
import Foundation

/// A CrossOver bottle (or any other Wine prefix) on disk, as something a FineWine prefix can
/// be made from. It is only ever read.
public struct CrossOverBottle: Identifiable, Equatable, Sendable {
    public var directory: URL
    public var name: String
    /// False for a 32-bit bottle, which no 64-bit Wine can open.
    public var is64Bit: Bool
    /// Whether it has CrossOver's own files; a plain Wine prefix has not.
    public var isCrossOver: Bool

    public var id: String { directory.path }
    public var driveC: URL { directory.appendingPathComponent("drive_c", isDirectory: true) }

    /// The registry files a prefix keeps at its top.
    public static let registryFiles = ["system.reg", "user.reg", "userdef.reg"]

    /// A bottle can be an untrusted directory. Inspect only a regular, local registry
    /// header; do not follow redirects or block the importer opening a named pipe.
    static func registryHeader(in root: DarwinFEXLocalDirectory) throws -> String {
        guard let head = try readFile("system.reg", in: root, limit: 1024, headerOnly: true), !head.isEmpty else {
            throw DarwinFEXLocalDirectory.Failure.unsafe
        }
        return String(decoding: head, as: UTF8.self)
    }

    /// A missing file contributes no preferences. A redirect, device, hard link or
    /// truncated read is not an absent file. No path-based reopen after validation.
    fileprivate static func readFile(_ name: String, in root: DarwinFEXLocalDirectory, limit: Int,
                                     headerOnly: Bool = false) throws -> Data? {
        guard try root.exists(name) else { return nil }
        let device = try root.device()
        let fd = openat(root.fd, name, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw DarwinFEXLocalDirectory.Failure.unsafe }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_dev == device,
              info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & 0o022 == 0,
              info.st_size >= 0, headerOnly || info.st_size <= limit else {
            throw DarwinFEXLocalDirectory.Failure.unsafe
        }
        let count = min(Int(info.st_size), limit)
        let bytes = try FileHandle(fileDescriptor: fd).read(upToCount: headerOnly ? limit : count + 1) ?? Data()
        guard bytes.count == count else { throw DarwinFEXLocalDirectory.Failure.unsafe }
        return bytes
    }

    /// The bottle in a folder, or nil when the folder is not a Wine prefix.
    public static func read(_ directory: URL) -> CrossOverBottle? {
        let directory = directory.standardizedFileURL
        guard let root = try? DarwinFEXLocalDirectory(directory),
              (try? root.directory("drive_c")) != nil,
              let head = try? registryHeader(in: root) else { return nil }
        return CrossOverBottle(directory: directory, name: directory.lastPathComponent,
                               is64Bit: !head.contains("#arch=win32"),
                               isCrossOver: (try? root.exists("cxbottle.conf")) == true)
    }

    /// Where CrossOver keeps bottles: its usual folder, and the one set in its preferences.
    public static func defaultFolders(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        var folders = [home.appendingPathComponent("Library/Application Support/CrossOver/Bottles", isDirectory: true)]
        if let custom = UserDefaults(suiteName: "com.codeweavers.CrossOver")?.string(forKey: "BottleDir"), !custom.isEmpty {
            let url = URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
            if !folders.contains(where: { $0.standardizedFileURL.path == url.path }) { folders.append(url) }
        }
        return folders
    }

    /// The bottles in those folders, by name.
    public static func list(in folders: [URL] = defaultFolders()) -> [CrossOverBottle] {
        folders.flatMap { folder in
            ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
                .compactMap(read)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The Windows user the bottle's files belong to: CrossOver always calls it "crossover",
    /// another Wine uses the Mac user's name.
    public var windowsUser: String? {
        let users = driveC.appendingPathComponent("users")
        let names = ((try? FileManager.default.contentsOfDirectory(at: users, includingPropertiesForKeys: [.isSymbolicLinkKey])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true && $0.hasDirectoryPath }
            .map(\.lastPathComponent)
            .filter { $0.caseInsensitiveCompare("Public") != .orderedSame && !$0.hasPrefix(".") }
            .sorted()
        return names.first { $0 == "crossover" } ?? names.first
    }
}

/// CrossOver's EnvironmentVariables section is not an environment to run with. Both
/// importers translate only explicit, typed preferences supported by the destination.
struct BottleImportSettings: Equatable {
    struct Support: Equatable {
        let display, hud, sync, renderSize, metalFX, dlss: Bool
        let backends: Set<GraphicsBackend>

        init(wine: WineRuntime) {
            display = true
            hud = wine.supports(.metalHUD)
            sync = wine.supports(.msync)
            renderSize = wine.supports(.upscaling)
            metalFX = renderSize
            dlss = wine.supports(.dlss)
            backends = Set(GraphicsBackend.allCases.filter(wine.offersGraphicsBackend))
        }

        init?(fex hello: RunnerHello) {
            guard let features = hello.fexSettingsFeatures, features.contains(.registry) else { return nil }
            let screen = hello.fexDisplayFeatures
            display = screen != nil
            renderSize = display
            hud = screen?.contains(.metalHUD) == true
            sync = features.contains(.syncMode)
            metalFX = screen?.contains(.metalFX) == true
            dlss = false // DXMT's NV extension is not the guest display upscaler.
            backends = features.contains(.mesaGraphics) ? Set(DarwinFEXGraphics.supportedBackends) : [.dxmt]
        }
    }

    let version: WindowsVersion?
    private let retina, hud, sync, metalFX, nvExtension: Bool?
    private let dpi, renderScale: Int?
    private let backend: GraphicsBackend?

    init(registry: PrefixRegistrySnapshot, configuration: String?) {
        version = registry.windowsVersion.flatMap(WindowsVersion.init(rawValue:))
        retina = registry.retinaMode
        dpi = registry.dpi.flatMap { PrefixSettings.dpiRange.contains($0) ? $0 : nil }
        let values = Self.preferences(configuration ?? "")
        func flag(_ name: String) -> Bool? {
            switch values[name] {
            case "0": return false
            case "1": return true
            default: return nil
            }
        }
        let active = values["CX_ACTIVE_GRAPHICS_BACKEND"] ?? values["CX_GRAPHICS_BACKEND"]
        backend = active.flatMap(GraphicsBackend.init(rawValue:))
        hud = flag("MTL_HUD_ENABLED")
        sync = flag("WINEMSYNC")
        metalFX = flag("FINEWINE_METALFX_AUTO") ?? (active == "d3dmetal" ? flag("D3DM_ENABLE_METALFX") : nil)
        nvExtension = active == "dxmt" ? flag("DXMT_ENABLE_NVEXT") : nil
        renderScale = values["FINEWINE_RENDER_SCALE"].flatMap { value in
            guard let scale = Int(value), String(scale) == value, PrefixSettings.renderScaleRange.contains(scale) else { return nil }
            return scale
        }
    }

    func applyPreferences(to settings: inout PrefixSettings, support: Support) {
        if support.display {
            if let retina { settings.retinaMode = retina }
            if let dpi { settings.automaticDPI = false; settings.dpi = dpi }
        }
        if let renderScale, support.renderSize {
            settings.renderSizeEnabled = true
            settings.renderScale = renderScale
        }
        if let hud, support.hud { settings.metalHUD = hud }
        if let sync, support.sync { settings.syncMode = sync ? .msync : .standard }
        if support.metalFX {
            if settings.renderSizeEnabled { settings.metalFXUpscaling = false }
            else if let metalFX { settings.metalFXUpscaling = metalFX }
        }
        if let backend, support.backends.contains(backend) {
            settings.graphicsBackend = backend
            if let nvExtension, support.dlss { settings.dlssThroughMetalFX = nvExtension }
        }
    }

    /// Same quoted section and active-backend precedence as CrossOver Tools. Do not
    /// interpret substitutions, commands, comments, or settings from other sections.
    private static func preferences(_ text: String) -> [String: String] {
        let allowed: Set<String> = ["CX_ACTIVE_GRAPHICS_BACKEND", "CX_GRAPHICS_BACKEND", "MTL_HUD_ENABLED",
                                    "WINEMSYNC", "D3DM_ENABLE_METALFX", "DXMT_ENABLE_NVEXT",
                                    "FINEWINE_METALFX_AUTO", "FINEWINE_RENDER_SCALE"]
        var values = [String: String](), environment = false
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { environment = line == "[EnvironmentVariables]"; continue }
            guard environment, line.first == "\"", let separator = line.firstIndex(of: "=") else { continue }
            let key = line[..<separator].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            guard key.count >= 3, key.last == "\"", value.count >= 2, value.first == "\"", value.last == "\"" else { continue }
            let name = String(key.dropFirst().dropLast())
            guard allowed.contains(name), values[name] == nil else { continue }
            values[name] = String(value.dropFirst().dropLast())
        }
        return values
    }

    static func configuration(in root: DarwinFEXLocalDirectory) throws -> String? {
        try text("cxbottle.conf", in: root, limit: 1 << 20)
    }

    static func text(_ name: String, in root: DarwinFEXLocalDirectory, limit: Int) throws -> String? {
        guard let bytes = try CrossOverBottle.readFile(name, in: root, limit: limit) else { return nil }
        guard !bytes.contains(0), let text = String(data: bytes, encoding: .utf8) else {
            throw DarwinFEXLocalDirectory.Failure.invalidData
        }
        return text
    }
}

extension PrefixService {
    /// Makes a FineWine prefix out of a CrossOver bottle. The bottle is copied (on the same
    /// APFS volume as a clone, which takes no time or space) and never changed.
    ///
    /// What comes over: the whole C: drive, with the installed programs and their data, and
    /// the registry. What changes in the copy:
    /// - the Windows user folder gets the name this Wine uses (the Mac user's; CrossOver's is
    ///   "crossover"), in the files and in the registry, with a link under the old name for
    ///   programs that wrote the old path into their own files;
    /// - the runtime then brings the prefix up to date, as Wine does for a prefix made by an
    ///   older version: its own system files replace CrossOver's;
    /// - supported display, sync and graphics preferences and the Windows version are kept;
    /// - only C: and Z: are set up: other drive letters of the bottle are not carried over.
    public func importBottle(_ bottle: CrossOverBottle, name: String, runtime: WineRuntime,
                             place: PrefixPlace = .thisMac, appearance: MacAppearance? = nil,
                             userName: String = NSUserName(), progress: CopyProgress = CopyProgress(),
                             stage: (@Sendable (String) -> Void)? = nil) throws -> Prefix {
        let fm = FileManager.default
        // Never copy donor Wine files into a runner's metadata directory. The FEX
        // path requires an explicit, checked portable program selection instead.
        guard !runtime.isRunner, runtime.id != RuntimeStore.fexRunnerID else {
            throw FineWineError(tr("runner.err_wine_only", name, runtime.name))
        }
        let problems = runtime.problems()
        guard problems.isEmpty else {
            throw FineWineError(tr("error.runtime_cant_use", runtime.name, problems.joined(separator: " ")))
        }
        guard bottle.is64Bit else { throw FineWineError(tr("bottle.err_32bit", bottle.name)) }
        // The registry files of a bottle in use are behind what its programs have changed.
        guard findProcesses(bottle.directory).isEmpty else { throw FineWineError(tr("bottle.err_running", bottle.name)) }

        stage?(tr("bottle.stage_measuring"))
        let size = FolderCopy.measure(bottle.driveC)
        progress.setTotal(size.bytes)

        let prefix = try prefixes.create(name: name, runtimeID: runtime.id, place: place)
        do {
            // A clone needs no room; a copy to another volume needs all of it.
            let volumes = prefixes.drives.volumes
            if let target = volumes.volume(containing: prefix.directory),
               target.root.standardizedFileURL != volumes.volume(containing: bottle.directory)?.root.standardizedFileURL,
               let free = target.availableBytes, free < size.allocated + PrefixStore.minimumFreeBytes {
                let format = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
                throw FineWineError(tr("bottle.err_space", bottle.name, format(size.allocated), format(free)))
            }

            stage?(tr("bottle.stage_copying"))
            try FolderCopy.copy(bottle.driveC, to: prefix.directory.appendingPathComponent("drive_c"), progress: progress)
            for file in CrossOverBottle.registryFiles {
                let source = bottle.directory.appendingPathComponent(file)
                guard fm.fileExists(atPath: source.path) else { continue }
                try fm.copyItem(at: source, to: prefix.directory.appendingPathComponent(file))
            }
            let devices = prefix.directory.appendingPathComponent("dosdevices", isDirectory: true)
            try fm.createDirectory(at: devices, withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: devices.appendingPathComponent("c:").path, withDestinationPath: "../drive_c")
            try fm.createSymbolicLink(atPath: devices.appendingPathComponent("z:").path, withDestinationPath: "/")

            if let old = bottle.windowsUser { try Self.renameWindowsUser(old, to: userName, in: prefix.directory) }

            var imported = prefix
            let preferences = BottleImportSettings(registry: .read(prefix: prefix.directory),
                configuration: try? BottleImportSettings.configuration(in: DarwinFEXLocalDirectory(bottle.directory)))
            if let version = preferences.version { imported.metadata.settings.windowsVersion = version }
            preferences.applyPreferences(to: &imported.metadata.settings, support: .init(wine: runtime))
            if imported.metadata.settings != prefix.metadata.settings { try prefixes.save(imported) }

            stage?(tr("bottle.stage_updating"))
            try runChecked(try planner(for: imported).plan(for: .update), what: tr("error.step_update_bottle"))
            installEmulatorIfMissing(in: imported, from: runtime)
            keepDesktopInPrefix(imported)
            stage?(tr("setup.applying_settings"))
            imported = try applySettings(to: imported, appearance: appearance)
            // Discover installed programs in the copy, including Windows Steam games.
            return (try? importDiscoveredPrograms(into: imported).prefix) ?? imported
        } catch {
            try? prefixes.delete(prefix)
            throw error
        }
    }

    /// Gives the Windows user folder another name: the folder, a link under the old name, and
    /// the paths in the registry files. Nothing happens when the names are the same or a
    /// folder with the new name is there already.
    static func renameWindowsUser(_ old: String, to new: String, in prefix: URL) throws {
        let fm = FileManager.default
        let users = prefix.appendingPathComponent("drive_c/users")
        let from = users.appendingPathComponent(old), to = users.appendingPathComponent(new)
        guard old.caseInsensitiveCompare(new) != .orderedSame, !new.isEmpty, !new.contains("/"),
              fm.fileExists(atPath: from.path), !fm.fileExists(atPath: to.path) else { return }
        try fm.moveItem(at: from, to: to)
        try fm.createSymbolicLink(atPath: from.path, withDestinationPath: new)

        // Wine's registry files hold other characters as escapes, so a name that needs none
        // can be put in as it is; any other name is left to the link.
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._- ")
        guard new.unicodeScalars.allSatisfy(plain.contains), old.unicodeScalars.allSatisfy(plain.contains) else { return }
        for file in CrossOverBottle.registryFiles {
            let url = prefix.appendingPathComponent(file)
            guard let data = try? Data(contentsOf: url) else { continue }
            let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
            // In the file a backslash is written twice: C:\\users\\crossover
            let changed = text.replacingOccurrences(of: "\\\\users\\\\\(old)", with: "\\\\users\\\\\(new)",
                                                    options: .caseInsensitive)
            if changed != text { try Data(changed.utf8).write(to: url, options: .atomic) }
        }
    }

    /// The x64 emulator goes into a prefix when Wine sets it up; a prefix that came from
    /// elsewhere and still lacks it after the update gets the runtime's.
    func installEmulatorIfMissing(in prefix: Prefix, from runtime: WineRuntime) {
        let fm = FileManager.default
        let source = runtime.root.appendingPathComponent("lib/wine/aarch64-windows/xtajit64.dll")
        let target = prefix.directory.appendingPathComponent("drive_c/windows/system32/xtajit64.dll")
        guard fm.fileExists(atPath: source.path), !fm.fileExists(atPath: target.path),
              fm.fileExists(atPath: target.deletingLastPathComponent().path) else { return }
        try? fm.copyItem(at: source, to: target)
    }
}

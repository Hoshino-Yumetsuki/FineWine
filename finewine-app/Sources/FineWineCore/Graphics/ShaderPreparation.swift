import CryptoKit
import Foundation
import Metal

/// Shader preparation: pipelines a game built are prepared again while the Mac is idle, so that
/// Metal finds them in its cache the next time the game asks; and, apart from that, the lists of
/// those pipelines can be shared between Macs through iCloud Drive.
///
/// KosmicKrisp (patch 0038) writes the lists into the prefix when `FW_KK_RECIPES_DIR` names a
/// folder (`ShaderRecipeStore`): every library's Metal source and compile options, and every
/// pipeline's description and Metal cache folder, plus which pipelines are already in Metal's
/// cache on this Mac's macOS build and GPU ("warm"). Preparing builds only the ones that are not
/// warm (`ShaderPreparer`), in a FineWine process of its own pointed at the game's Metal cache
/// folder. Both switches are app-wide and off until the user turns them on.
public enum ShaderPreparation {
    /// Prepare shaders in the background (when the Mac is plugged in and idle).
    public static let prepareKey = "PrepareShadersInBackground"
    /// Share the shader lists with the user's other Macs through iCloud Drive.
    public static let iCloudKey = "SyncShaderListsWithICloud"
    public static let cacheLimitsKey = "ShaderCacheLimitsPerPrefix"
    /// Where the settings are read from. Tests use a suite of their own.
    nonisolated(unsafe) public static var defaults: UserDefaults = .standard

    /// Read the pair together so a launch sees either the old or the new budgets.
    public static func cacheLimits(from data: Data?) -> ShaderCacheLimits {
        guard let data, let limits = try? JSONDecoder().decode(ShaderCacheLimits.self, from: data),
              limits.isValid else { return ShaderCacheLimits() }
        return limits
    }

    public static var cacheLimits: ShaderCacheLimits {
        get { cacheLimits(from: defaults.data(forKey: cacheLimitsKey)) }
        set {
            guard newValue.isValid, let data = try? JSONEncoder().encode(newValue) else { return }
            defaults.set(data, forKey: cacheLimitsKey)
        }
    }

    public static var prepares: Bool { defaults.bool(forKey: prepareKey) }
    public static var syncs: Bool { defaults.bool(forKey: iCloudKey) }
    /// Whether KosmicKrisp writes the lists: either switch needs them.
    public static var records: Bool { prepares || syncs }

    /// The variable that tells KosmicKrisp where the lists go.
    public static let recipesVariable = "FW_KK_RECIPES_DIR"

    public static func recipesDirectory(inPrefix prefix: URL) -> URL {
        prefix.appendingPathComponent(".finewine-shader-recipes", isDirectory: true)
    }

    /// FNV-1a 64, as KosmicKrisp hashes (bridge/mtl_compiler.m, fw_fnv).
    static func fnv(_ bytes: [UInt8], seed: UInt64 = 0xcbf29ce484222325) -> UInt64 {
        var h = seed
        for b in bytes { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return h
    }

    static func hex(_ h: UInt64) -> String { String(format: "%016llx", h) }

    /// The stamp warm pipelines are kept under: macOS build and GPU, as KosmicKrisp makes it.
    public static func stamp(osBuild: String, gpuName: String) -> String {
        hex(fnv(Array("\(osBuild)|\(gpuName)".utf8)))
    }

    public static var osBuild: String {
        var size = 0
        sysctlbyname("kern.osversion", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(size, 1))
        guard sysctlbyname("kern.osversion", &buf, &size, nil, 0) == 0 else { return "?" }
        return String(cString: buf)
    }

    /// This Mac's id in list file names, as KosmicKrisp makes it (hardware UUID, hashed).
    public static var machineID: String {
        var uuid = [UInt8](repeating: 0, count: 16)
        var wait = timespec(tv_sec: 0, tv_nsec: 0)
        var text = "unknown"
        if gethostuuid(&uuid, &wait) == 0 {
            text = NSUUID(uuidBytes: uuid).uuidString.lowercased()
        }
        return String(hex(fnv(Array(text.utf8))).prefix(8))
    }

    /// The build UUID of a Mach-O file (LC_UUID), for the driver a list was made with.
    public static func machOUUID(of url: URL) -> String? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count > 32 else { return nil }
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> String? in
            func u32(_ o: Int) -> UInt32 { raw.loadUnaligned(fromByteOffset: o, as: UInt32.self) }
            guard u32(0) == 0xfeedfacf else { return nil }      // thin 64-bit, as the runtime ships it
            let ncmds = Int(u32(16))
            var off = 32
            for _ in 0..<ncmds {
                guard off + 8 <= raw.count else { return nil }
                let cmd = u32(off), size = Int(u32(off + 4))
                if cmd == 0x1b, off + 24 <= raw.count {           // LC_UUID
                    return (0..<16).map { String(format: "%02x", raw[off + 8 + $0]) }.joined()
                }
                off += size
            }
            return nil
        }
    }
}

/// The lists KosmicKrisp writes into a prefix (see `ShaderPreparation`).
public struct ShaderRecipeStore {
    public let root: URL
    public init(root: URL) { self.root = root }

    public struct Header: Equatable {
        public var machine: String
        public var name: String
        public var os: String
        public var gpu: String
        public var driver: String
        public var time: Int
    }

    /// What a pipeline was built under, which a preparing process has to show Metal as well:
    /// Metal's cache folder (relative to the user cache folder when inside it), the game's main
    /// bundle resource folder ("@prefix/..." inside the prefix) and Metal's modules cache path
    /// ("@cache/..." inside the user cache folder). Metal hands the last two to its compiler as
    /// -working-directory and -fmodules-cache-path, and the length of that option text is part
    /// of every library's cache key: a library built under other paths is not found by the game
    /// (measured 2026-12-02). Lists from before KosmicKrisp recorded them have neither.
    public struct Setting: Hashable {
        public var cacheFolder: String
        public var resourceFolder: String?
        public var modulesPath: String?
        public init(cacheFolder: String, resourceFolder: String? = nil, modulesPath: String? = nil) {
            self.cacheFolder = cacheFolder
            self.resourceFolder = resourceFolder
            self.modulesPath = modulesPath
        }
    }

    public struct Recipe {
        public var key: String
        public var setting: Setting
        public var fields: [String: Any]
        public var cacheFolder: String { setting.cacheFolder }
    }

    public var libsDirectory: URL { root.appendingPathComponent("libs", isDirectory: true) }
    public var listsDirectory: URL { root.appendingPathComponent("lists", isDirectory: true) }
    public var warmDirectory: URL { root.appendingPathComponent("warm", isDirectory: true) }

    public func listFiles(fileManager: FileManager = .default) -> [URL] {
        ((try? fileManager.contentsOfDirectory(at: listsDirectory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "jsonl" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func lines(of url: URL) -> [[String: Any]] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
    }

    public static func header(of url: URL) -> Header? {
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              let first = text.split(separator: "\n").first else { return nil }
        return header(first)
    }

    fileprivate static func header(_ first: Substring) -> Header? {
        guard let d = (try? JSONSerialization.jsonObject(with: Data(first.utf8))) as? [String: Any],
              d["header"] as? Int == 1 else { return nil }
        return Header(machine: d["machine"] as? String ?? "?", name: d["name"] as? String ?? "?",
                      os: d["os"] as? String ?? "?", gpu: d["gpu"] as? String ?? "?",
                      driver: d["kk"] as? String ?? "?", time: d["time"] as? Int ?? 0)
    }

    /// Every pipeline in the lists, once each.
    public func recipes() -> [Recipe] {
        var seen = Set<String>(), out: [Recipe] = []
        for file in listFiles() {
            for d in Self.lines(of: file) where d["header"] == nil {
                guard let key = d["k"] as? String, let cache = d["cache"] as? String, seen.insert(key).inserted else { continue }
                out.append(Recipe(key: key, setting: Setting(cacheFolder: cache, resourceFolder: d["res"] as? String,
                                                             modulesPath: d["mod"] as? String), fields: d))
            }
        }
        return out
    }

    public func warmFile(stamp: String) -> URL { warmDirectory.appendingPathComponent("\(stamp).keys") }

    public func warmKeys(stamp: String) -> Set<String> {
        guard let text = try? String(contentsOf: warmFile(stamp: stamp), encoding: .utf8) else { return [] }
        return Set(text.split(separator: "\n").map(String.init))
    }

    /// The pipelines not yet in Metal's cache on this macOS build and GPU.
    public func coldRecipes(stamp: String) -> [Recipe] {
        let warm = warmKeys(stamp: stamp)
        return recipes().filter { !warm.contains($0.key) }
    }

    public func markWarm(_ keys: [String], stamp: String) {
        guard !keys.isEmpty else { return }
        try? FileManager.default.createDirectory(at: warmDirectory, withIntermediateDirectories: true)
        let file = warmFile(stamp: stamp)
        if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: file) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data((keys.joined(separator: "\n") + "\n").utf8))
    }

    /// Forgets what is warm, for when Metal's caches were cleared.
    public func forgetWarm() {
        try? FileManager.default.removeItem(at: warmDirectory)
    }

    /// A library's Metal source and compile options (libs/<key>.msl.z: a JSON line, then zlib).
    public func library(_ key: String) -> (source: String, version: UInt, mathMode: Int, functions: Int)? {
        guard let data = try? Data(contentsOf: libsDirectory.appendingPathComponent("\(key).msl.z")),
              let nl = data.firstIndex(of: 0x0a),
              let head = (try? JSONSerialization.jsonObject(with: data[..<nl])) as? [String: Any] else { return nil }
        let z = data[data.index(after: nl)...]
        // zlib: a 2-byte header and a 4-byte checksum around raw deflate, which Foundation reads.
        guard z.count > 6, let raw = try? (Data(z.dropFirst(2).dropLast(4)) as NSData).decompressed(using: .zlib) as Data,
              var text = String(data: raw, encoding: .utf8) else { return nil }
        if text.last == "\0" { text.removeLast() }
        return (text, (head["v"] as? NSNumber)?.uintValue ?? 0, (head["m"] as? NSNumber)?.intValue ?? 0,
                (head["f"] as? NSNumber)?.intValue ?? 0)
    }
}

/// Shares a library build among pipelines in one replay, without blocking builds of other keys.
final class ShaderReplayLibraries<Library> {
    private enum Entry {
        case building
        case ready(Library?)
    }

    private let condition = NSCondition()
    private var entries: [String: Entry] = [:]

    func library(for key: String, build: () -> Library?) -> Library? {
        condition.lock()
        while let entry = entries[key] {
            switch entry {
            case .building: condition.wait()
            case .ready(let library):
                condition.unlock()
                return library
            }
        }
        entries[key] = .building
        condition.unlock()

        let library = build()
        condition.lock()
        // A missing or unbuildable library is retried on the next replay, not by every pipeline.
        entries[key] = .ready(library)
        condition.broadcast()
        condition.unlock()
        return library
    }
}

/// Builds pipelines from the lists in this process, which must be set up for one setting first
/// (`setUp`), before Metal is used. Run by `FineWine --prepare-shaders`.
public final class ShaderPreparer {
    public let store: ShaderRecipeStore
    public let setting: ShaderRecipeStore.Setting
    private let stop: () -> Bool

    public init(store: ShaderRecipeStore, setting: ShaderRecipeStore.Setting, stop: @escaping () -> Bool) {
        self.store = store
        self.setting = setting
        self.stop = stop
    }

    /// The paths this process shows Metal for a setting: the cache folder written so that its
    /// length is the game's modules cache path's (Metal uses the cache folder as the modules path
    /// once it is set, and extra slashes keep it the same folder), and the resource folder.
    public struct Paths: Equatable {
        public var cache: String
        public var resource: String?
        /// False when the game's modules path is shorter than the cache folder can be written.
        public var lengthMatches: Bool
    }

    public static func paths(for setting: ShaderRecipeStore.Setting, prefix: URL, userCache: URL) -> Paths {
        let base = userCache.path.hasSuffix("/") ? String(userCache.path.dropLast()) : userCache.path
        let folder = setting.cacheFolder.hasPrefix("/") ? setting.cacheFolder : base + "/" + setting.cacheFolder
        let resource = setting.resourceFolder.map { r in
            r.hasPrefix("@prefix/") ? prefix.path + r.dropFirst("@prefix".count) : r
        }
        guard let mod = setting.modulesPath else { return Paths(cache: folder, resource: resource, lengthMatches: true) }
        let modules = mod.hasPrefix("@cache/") ? base + "/" + mod.dropFirst("@cache/".count) : mod
        let pad = modules.utf8.count - folder.utf8.count
        guard pad >= 0 else { return Paths(cache: folder, resource: resource, lengthMatches: false) }
        return Paths(cache: String(repeating: "/", count: pad) + folder, resource: resource, lengthMatches: true)
    }

    /// Shows Metal the setting's paths. Must run before this process uses Metal.
    public static func setUp(_ setting: ShaderRecipeStore.Setting, prefix: URL, userCache: URL) -> Paths? {
        let p = paths(for: setting, prefix: prefix, userCache: userCache)
        if let resource = p.resource { overrideMainResourcePath(resource) }
        guard setCacheFolder(p.cache, userCache: userCache) else { return nil }
        return p
    }

    /// Metal takes -working-directory from the main bundle's resource folder.
    static func overrideMainResourcePath(_ path: String) {
        guard let method = class_getInstanceMethod(Bundle.self, #selector(getter: Bundle.resourcePath)) else { return }
        typealias Getter = @convention(c) (AnyObject, Selector) -> NSString?
        let original = unsafeBitCast(method_getImplementation(method), to: Getter.self)
        let main = Bundle.main
        let block: @convention(block) (AnyObject) -> NSString? = { me in
            me === main ? path as NSString : original(me, #selector(getter: Bundle.resourcePath))
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    /// Metal's cache folder for this process (Metal's private MTLSetShaderCachePath, as DXMT
    /// uses it). A relative folder is inside the user cache folder, as KosmicKrisp records it.
    public static func setCacheFolder(_ folder: String, userCache: URL) -> Bool {
        let path = folder.hasPrefix("/") ? folder : userCache.appendingPathComponent(folder).path
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        typealias SetPath = @convention(c) (NSString) -> Void
        typealias GetPath = @convention(c) () -> Unmanaged<NSString>?
        guard let set = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "MTLSetShaderCachePath"),
              let get = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "MTLGetShaderCachePath") else { return false }
        unsafeBitCast(set, to: SetPath.self)(path as NSString)
        let now = unsafeBitCast(get, to: GetPath.self)()?.takeUnretainedValue() as String?
        return now.map { ($0 as NSString).standardizingPath == (path as NSString).standardizingPath } ?? false
    }

    public struct Result: Equatable { public var built = 0, failed = 0, skipped = 0, stopped = false }

    /// Builds the cold pipelines of this cache folder, `threads` at a time, and marks each one
    /// warm as it is done. Stops between pipelines when `stop` says so.
    public func run(threads: Int, log: (String) -> Void) -> Result {
        guard let device = MTLCreateSystemDefaultDevice() else { log("no Metal device"); return Result() }
        let stamp = ShaderPreparation.stamp(osBuild: ShaderPreparation.osBuild, gpuName: device.name)
        let todo = store.coldRecipes(stamp: stamp).filter { $0.setting == setting }
        log("\(todo.count) pipelines to prepare for \(setting.cacheFolder) (\(device.name), macOS \(ShaderPreparation.osBuild))")
        guard !todo.isEmpty, let compiler = try? device.makeCompiler(descriptor: MTL4CompilerDescriptor()) else { return Result() }

        let lock = NSLock()
        var result = Result()
        let libraries = ShaderReplayLibraries<MTLLibrary>()
        var warm: [String] = []
        func buildLibrary(_ key: String) -> MTLLibrary? {
            guard let lib = store.library(key) else { return nil }
            let options = MTLCompileOptions()
            if let v = MTLLanguageVersion(rawValue: lib.version) { options.languageVersion = v }
            if let m = MTLMathMode(rawValue: lib.mathMode) { options.mathMode = m }
            if let f = MTLMathFloatingPointFunctions(rawValue: lib.functions) { options.mathFloatingPointFunctions = f }
            let desc = MTL4LibraryDescriptor()
            desc.source = lib.source
            desc.options = options
            return try? compiler.makeLibrary(descriptor: desc)
        }
        func function(_ lib: String?, _ name: String?) -> MTL4LibraryFunctionDescriptor? {
            guard let lib, let name, let library = libraries.library(for: lib, build: { buildLibrary(lib) }) else { return nil }
            let fd = MTL4LibraryFunctionDescriptor()
            fd.name = name
            fd.library = library
            return fd
        }
        func int(_ v: Any?) -> Int { (v as? NSNumber)?.intValue ?? 0 }

        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = max(1, threads)
        queue.qualityOfService = .background
        for recipe in todo {
            queue.addOperation {
                if self.stop() {
                    lock.lock(); result.stopped = true; lock.unlock()
                    return
                }
                let f = recipe.fields
                var ok = false
                if f["t"] as? String == "c", let fd = function(f["lib"] as? String, f["fn"] as? String) {
                    let d = MTL4ComputePipelineDescriptor()
                    d.computeFunctionDescriptor = fd
                    d.maxTotalThreadsPerThreadgroup = int(f["threads"])
                    d.supportIndirectCommandBuffers = MTL4IndirectCommandBufferSupportState(rawValue: int(f["icb"])) ?? .disabled
                    ok = (try? compiler.makeComputePipelineState(descriptor: d)) != nil
                } else if f["t"] as? String == "r", let vfd = function(f["vlib"] as? String, f["vfn"] as? String) {
                    let d = MTL4RenderPipelineDescriptor()
                    d.vertexFunctionDescriptor = vfd
                    var fragmentOK = true
                    if f["flib"] != nil {
                        if let ffd = function(f["flib"] as? String, f["ffn"] as? String) { d.fragmentFunctionDescriptor = ffd }
                        else { fragmentOK = false }
                    }
                    d.inputPrimitiveTopology = MTLPrimitiveTopologyClass(rawValue: UInt(int(f["topo"]))) ?? .unspecified
                    d.rasterSampleCount = int(f["samples"])
                    d.alphaToCoverageState = MTL4AlphaToCoverageState(rawValue: int(f["a2c"])) ?? .disabled
                    d.alphaToOneState = MTL4AlphaToOneState(rawValue: int(f["a2o"])) ?? .disabled
                    d.isRasterizationEnabled = int(f["raster"]) != 0
                    d.maxVertexAmplificationCount = int(f["amp"])
                    d.supportIndirectCommandBuffers = MTL4IndirectCommandBufferSupportState(rawValue: int(f["icb"])) ?? .disabled
                    var attachmentsOK = true
                    for case let a as [NSNumber] in (f["ca"] as? [Any] ?? []) where a.count == 10 {
                        // Metal stops the process on an index it does not have; lists also come
                        // from other Macs and runtime builds.
                        guard (0..<8).contains(a[0].intValue), let att = d.colorAttachments[a[0].intValue] else {
                            attachmentsOK = false
                            break
                        }
                        att.pixelFormat = MTLPixelFormat(rawValue: a[1].uintValue) ?? .invalid
                        att.writeMask = MTLColorWriteMask(rawValue: a[2].uintValue)
                        att.blendingState = MTL4BlendState(rawValue: a[3].intValue) ?? .disabled
                        att.sourceRGBBlendFactor = MTLBlendFactor(rawValue: a[4].uintValue) ?? .one
                        att.destinationRGBBlendFactor = MTLBlendFactor(rawValue: a[5].uintValue) ?? .zero
                        att.rgbBlendOperation = MTLBlendOperation(rawValue: a[6].uintValue) ?? .add
                        att.sourceAlphaBlendFactor = MTLBlendFactor(rawValue: a[7].uintValue) ?? .one
                        att.destinationAlphaBlendFactor = MTLBlendFactor(rawValue: a[8].uintValue) ?? .zero
                        att.alphaBlendOperation = MTLBlendOperation(rawValue: a[9].uintValue) ?? .add
                    }
                    ok = fragmentOK && attachmentsOK && (try? compiler.makeRenderPipelineState(descriptor: d)) != nil
                }
                lock.lock()
                if ok {
                    result.built += 1
                    warm.append(recipe.key)
                    if warm.count >= 64 { self.store.markWarm(warm, stamp: stamp); warm.removeAll() }
                } else {
                    result.failed += 1
                }
                lock.unlock()
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        store.markWarm(warm, stamp: stamp)
        return result
    }
}

/// The lists shared through iCloud Drive (a plain folder: FineWine is not signed for CloudKit).
/// Each list file is written once by one Mac and never changed afterwards, and each library file
/// is named by its content, so a Mac only ever adds files the other side does not have.
public struct ShaderListSync {
    public let cloudRoot: URL
    public init(cloudRoot: URL) { self.cloudRoot = cloudRoot }

    /// `~/Library/Mobile Documents/com~apple~CloudDocs/FineWine/Shader Lists`, when iCloud Drive is on.
    public static func defaultCloudRoot(fileManager: FileManager = .default) -> URL? {
        let drive = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        guard fileManager.fileExists(atPath: drive.path) else { return nil }
        return drive.appendingPathComponent("FineWine/Shader Lists", isDirectory: true)
    }

    /// The folder a game's lists are shared in: its Steam app id when it has one, else the
    /// prefix's name, which the user can give the same on both Macs.
    public func gameFolder(for prefix: Prefix) -> URL {
        let id: String
        if let app = prefix.metadata.steamAppID, !app.isEmpty { id = "steam-\(app)" }
        else {
            id = prefix.metadata.name.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? String($0) : "-" }.joined()
        }
        return cloudRoot.appendingPathComponent(id, isDirectory: true)
    }

    static func names(in folder: URL, suffix: String) -> Set<String> {
        Set(((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(suffix) })
    }

    static func copy(_ from: URL, to: URL, expected: Data? = nil) -> Bool {
        guard (try? from.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return false }
        try? FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = to.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).part")
        guard (try? FileManager.default.copyItem(at: from, to: tmp)) != nil else { return false }
        defer { try? FileManager.default.removeItem(at: tmp) }
        if let expected {
            guard let data = try? Data(contentsOf: tmp), Data(SHA256.hash(data: data)) == expected else { return false }
        }
        return (try? FileManager.default.moveItem(at: tmp, to: to)) != nil
    }

    /// A shared KK list is not an arbitrary JSONL file. Validate the whole session,
    /// including references used as file names, before offering or copying anything.
    private struct List {
        let header: ShaderRecipeStore.Header
        let digest: Data
        var keys = Set<String>()
        var libraries = Set<String>()

        init?(_ file: URL) {
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let data = try? Data(contentsOf: file), let text = String(data: data, encoding: .utf8) else { return nil }
            let lines = text.split(separator: "\n")
            guard lines.count > 1, let header = ShaderRecipeStore.header(lines[0]),
                  !header.machine.isEmpty, file.lastPathComponent.hasPrefix(header.machine + "-") else { return nil }
            self.header = header
            digest = Data(SHA256.hash(data: data))
            for line in lines.dropFirst() {
                guard let d = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                      d["header"] == nil, let key = d["k"] as? String, !key.isEmpty, d["cache"] is String,
                      let type = d["t"] as? String, type == "c" || type == "r",
                      d[type == "c" ? "lib" : "vlib"] is String else { return nil }
                keys.insert(key)
                for field in ["lib", "vlib", "flib"] where d[field] != nil {
                    guard let name = d[field] as? String, !name.isEmpty,
                          name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
                    libraries.insert(name)
                }
            }
        }
    }

    /// A shared library can appear in several sessions in the same batch.
    private static func copyLibraries(_ list: List, from: URL, to: URL, have: inout Set<String>) -> Bool {
        for key in list.libraries {
            let name = key + ".msl.z"
            if have.contains(name) { continue }
            guard copy(from.appendingPathComponent(name), to: to.appendingPathComponent(name)) else { return false }
            have.insert(name)
        }
        return true
    }

    /// Copies this Mac's finished list files, and the libraries they name, that the cloud folder
    /// does not have yet. Lists of other Macs are never sent back. Returns how many files went up.
    @discardableResult
    public func upload(from store: ShaderRecipeStore, game: URL, machine: String, driver: String? = nil) -> Int {
        let cloudLists = game.appendingPathComponent("lists"), cloudLibs = game.appendingPathComponent("libs")
        let haveLists = Self.names(in: cloudLists, suffix: ".jsonl")
        var haveLibs = Self.names(in: cloudLibs, suffix: ".msl.z")
        let before = haveLibs.count
        var sent = 0
        for file in store.listFiles() where file.lastPathComponent.hasPrefix(machine + "-") && !haveLists.contains(file.lastPathComponent) {
            guard let list = List(file), list.header.machine == machine, driver == nil || list.header.driver == driver,
                  Self.copyLibraries(list, from: store.libsDirectory, to: cloudLibs, have: &haveLibs) else { continue }
            if Self.copy(file, to: cloudLists.appendingPathComponent(file.lastPathComponent)) { sent += 1 }
        }
        return sent + haveLibs.count - before
    }

    public struct Offer: Equatable, Sendable {
        public let files: [URL]
        public let fromName: String
        public let newest: Int
        public let pipelines: Int
        public let mark: String
        fileprivate let game: URL
        fileprivate let destination: URL
        fileprivate let digests: [Data]
    }

    /// Offer only sessions made on another Mac by the same KK driver, with genuinely new keys.
    public func offer(for store: ShaderRecipeStore, game: URL, machine: String, driver: String) -> Offer? {
        let local = Set(store.listFiles().map(\.lastPathComponent))
        let lists = game.appendingPathComponent("lists")
        let files = ((try? FileManager.default.contentsOfDirectory(at: lists, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "jsonl" && !$0.lastPathComponent.hasPrefix(machine + "-") && !local.contains($0.lastPathComponent) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !files.isEmpty else { return nil }
        let known = Set(store.recipes().map(\.key))
        var chosen: [URL] = [], digests: [Data] = [], newKeys = Set<String>()
        var newest: ShaderRecipeStore.Header?
        for file in files {
            guard let list = List(file), list.header.driver == driver, list.header.machine != machine,
                  !list.keys.isSubset(of: known) else { continue }
            chosen.append(file)
            digests.append(list.digest)
            newKeys.formUnion(list.keys.subtracting(known))
            if newest.map({ $0.time < list.header.time }) ?? true { newest = list.header }
        }
        guard let newest else { return nil }
        // Time and count alone cannot bind a notification to the session the user saw.
        var hash = SHA256()
        hash.update(data: Data(game.lastPathComponent.utf8))
        for digest in digests { hash.update(data: digest) }
        hash.update(data: Data(newKeys.sorted().joined(separator: "\0").utf8))
        return Offer(files: chosen, fromName: newest.name, newest: newest.time, pipelines: newKeys.count,
                     mark: "kk-v1-" + Data(hash.finalize()).base64EncodedString(), game: game,
                     destination: store.root, digests: digests)
    }

    /// Brings an offer's lists, and the libraries they name, into the prefix. Returns the lists taken.
    @discardableResult
    public func take(_ offer: Offer, into store: ShaderRecipeStore, game: URL) -> Int {
        guard offer.game == game, offer.destination == store.root else { return 0 }
        let cloudLibs = game.appendingPathComponent("libs")
        var haveLibs = Self.names(in: store.libsDirectory, suffix: ".msl.z")
        var taken = 0
        for (file, digest) in zip(offer.files, offer.digests) {
            guard let list = List(file), list.digest == digest,
                  Self.copyLibraries(list, from: cloudLibs, to: store.libsDirectory, have: &haveLibs) else { continue }
            if Self.copy(file, to: store.listsDirectory.appendingPathComponent(file.lastPathComponent), expected: digest) { taken += 1 }
        }
        return taken
    }
}

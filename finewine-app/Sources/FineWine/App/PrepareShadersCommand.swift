import Foundation
import FineWineCore

/// `FineWine --prepare-shaders <lists folder> <Metal cache folder> [threads] [resource folder]
/// [modules path]`: builds the cold pipelines of one setting (`ShaderRecipeStore.Setting`, "-" for
/// a path a list did not record) with ShaderPreparer and exits. SIGTERM stops it between
/// pipelines; what was built by then stays marked warm.
enum PrepareShadersCommand {
    nonisolated(unsafe) static var stopRequested = false

    static func run(_ args: [String]) -> Int32 {
        if args.first == "--dxmt-local-v1" {
            guard args.count == 1 else { return 2 }
            signal(SIGTERM) { _ in PrepareShadersCommand.stopRequested = true }
            do {
                var data = Data()
                while let part = try FileHandle.standardInput.read(upToCount: 16385 - data.count), !part.isEmpty {
                    data.append(part)
                    if data.count > 16384 { return 2 }
                }
                let request = try JSONDecoder().decode(DarwinFEXShaderPreparation.self, from: data)
                let result = try request.run { PrepareShadersCommand.stopRequested }
                print("prepare-shaders: DXMT built=\(result.built) skipped=\(result.skipped) failed=\(result.failed)")
                return result.stopped || result.failed > 0 ? 1 : 0
            } catch DarwinFEXShaderCaches.Failure.busy {
                print("prepare-shaders: DXMT state busy or changed")
                return 1
            } catch {
                print("prepare-shaders: cannot prepare the local DXMT archive")
                return 1
            }
        }
        guard args.count >= 2 else {
            FileHandle.standardError.write(Data("usage: FineWine --prepare-shaders <lists folder> <cache folder> [threads] [resource folder] [modules path]\n".utf8))
            return 2
        }
        signal(SIGTERM) { _ in PrepareShadersCommand.stopRequested = true }
        let store = ShaderRecipeStore(root: URL(fileURLWithPath: args[0], isDirectory: true))
        func path(_ i: Int) -> String? { args.count > i && args[i] != "-" ? args[i] : nil }
        let setting = ShaderRecipeStore.Setting(cacheFolder: args[1], resourceFolder: path(3), modulesPath: path(4))
        let threads = args.count > 2 ? Int(args[2]) ?? 2 : 2
        let prefix = store.root.deletingLastPathComponent()
        guard let userCache = ShaderCaches.darwinUserCacheDirectory(),
              let paths = ShaderPreparer.setUp(setting, prefix: prefix, userCache: userCache) else {
            print("prepare-shaders: could not point Metal at \(setting.cacheFolder)")
            return 1
        }
        if !paths.lengthMatches {
            print("prepare-shaders: the game's modules path is shorter than \(paths.cache); libraries will not be found by the game")
        }
        typealias GetPath = @convention(c) () -> Unmanaged<NSString>?
        if let get = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "MTLGetShaderCachePath") {
            print("prepare-shaders: Metal cache folder \(unsafeBitCast(get, to: GetPath.self)()?.takeUnretainedValue() ?? "?")")
        }
        print("prepare-shaders: resource folder \(paths.resource ?? "(own)")")
        let preparer = ShaderPreparer(store: store, setting: setting) { PrepareShadersCommand.stopRequested }
        let start = Date()
        let result = preparer.run(threads: threads) { print("prepare-shaders: \($0)") }
        // Metal stores what it compiled in its cache a moment later, on a queue of its own;
        // leaving at once loses the libraries' entries (seen: the library list stayed empty).
        Thread.sleep(forTimeInterval: Double(ProcessInfo.processInfo.environment["FW_PREPARE_SETTLE_S"] ?? "") ?? 3)
        print(String(format: "prepare-shaders: %d built, %d failed%@ in %.1f s", result.built, result.failed,
                     result.stopped ? ", stopped early" : "", Date().timeIntervalSince(start)))
        return 0
    }
}

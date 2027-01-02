// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation
import Metal

/// One explicitly selected, offline batch of the DXMT bridge's immutable descriptors.
/// Keep the selection in memory only. Never look for libraries alongside these files:
/// both functions must resolve against the destination's own private recording store.
public struct DarwinFEXShaderList: Equatable, Sendable {
    public var pipelines: Int { files.count }
    private let files: [URL]
    private let runtime: URL
    private let prefix: URL
    private let id: UUID
    private let revision: String

    /// Local selections and isolated preparation must stay in the active app's own
    /// prefix tree. A place tag alone does not prove the prefix belongs to this home.
    public static func supports(_ prefix: Prefix, localRoot: URL) -> Bool {
        guard prefix.place == .thisMac, FEXProgramDraft.supports(prefix.metadata),
              prefix.metadata.settings.metalPipelineArchive,
              DarwinFEXGraphics.effectiveBackend(for: prefix.metadata.settings.graphicsBackend, mesaAvailable: true) == .dxmt,
              ShaderPreparation.isLocalShaderPath(localRoot), (localRoot.host ?? "").isEmpty,
              ShaderPreparation.isLocalShaderPath(prefix.directory), (prefix.directory.host ?? "").isEmpty,
              !prefix.directory.lastPathComponent.isEmpty, !prefix.directory.lastPathComponent.hasPrefix("."),
              let parent = try? DarwinFEXLocalDirectory.path(prefix.directory.deletingLastPathComponent()),
              let root = try? DarwinFEXLocalDirectory.path(localRoot) else { return false }
        return parent == root
    }

    public static func offer(for prefix: Prefix, runtime: WineRuntime, files: [URL]) throws -> Self? {
        try review(files, for: prefix, runtime: runtime, localRoot: FineWinePaths.standard().prefixes,
                   caches: DarwinFEXShaderCaches())
    }

    public func take(for prefix: Prefix, runtime: WineRuntime) throws -> Bool {
        try Self.review(files, for: prefix, runtime: runtime, localRoot: FineWinePaths.standard().prefixes,
                        caches: DarwinFEXShaderCaches(), accepting: self) != nil
    }

    // Tests substitute only the app's local paths and a fixture runtime, not the driver gate.
    static func review(_ files: [URL], for prefix: Prefix, runtime: WineRuntime, localRoot: URL,
                       caches: DarwinFEXShaderCaches, accepting: Self? = nil) throws -> Self? {
        if let accepting {
            guard accepting.id == prefix.id, accepting.prefix == prefix.directory,
                  accepting.runtime == runtime.root, Set(accepting.files) == Set(files) else { return nil }
        }
        // Bound a selection to 4 MiB of descriptors (the recorder caps each at 16 KiB).
        guard supports(prefix, localRoot: localRoot), ShaderPreparation.prepares, !Task.isCancelled,
              (1...256).contains(files.count), let first = files.first, ShaderPreparation.isLocalShaderPath(first) else { return nil }
        let folder = first.deletingLastPathComponent()
        guard files.allSatisfy({ ShaderPreparation.isLocalShaderPath($0) && $0.pathExtension == "dxmtrecipe"
                  && $0.deletingLastPathComponent() == folder }),
              let driver = DarwinFEXShaderPreparation.recipeDriver(for: prefix, runtime: runtime) else { return nil }
        let source = try DarwinFEXLocalDirectory(folder)
        var fs = statfs()
        guard fstatfs(source.fd, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
        return try caches.withState(id: prefix.id, directory: prefix.directory, exclusive: false) { fd, url, data, verify -> Self? in
            guard flock(fd, LOCK_SH | LOCK_NB) == 0, flock(fd, LOCK_UN) == 0 else { return nil }
            let snapshot = try DarwinFEXShaderPreparation.Snapshot(fd: fd, url: url, metadata: data, driver: driver,
                                                                  stamp: "dxmt-list-v1")
            guard snapshot.fits(1) else { return nil }
            let records = snapshot.records
            var batch: [(URL, Data)] = []
            var libraries = Set<String>()
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            for file in Set(files).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard !Task.isCancelled else { return nil }
                let key = file.deletingPathExtension().lastPathComponent
                guard file.lastPathComponent == key + ".dxmtrecipe", !(try records.exists(file.lastPathComponent)) else { continue }
                do {
                    let (bytes, recipe) = try DXMTShaderRecipes.readRecipe(key, at: source.fd)
                    try recipe.validate(driver: driver)
                    // Only the recorder's sorted v1 fields, not unknown paths, payloads or duplicate keys.
                    guard try encoder.encode(recipe) == bytes else { continue }
                    if let render = recipe.render { try render.apply(to: MTLRenderPipelineDescriptor()) }
                    for function in [recipe.function, recipe.fragment].compactMap({ $0 }) where !libraries.contains(function.library) {
                        try autoreleasepool { _ = try DXMTShaderRecipes.readLibrary(function.library, at: records.fd) }
                        libraries.insert(function.library)
                    }
                    batch.append((file, bytes))
                } catch { continue }
            }
            guard !batch.isEmpty else { return nil }
            let offer = Self(files: batch.map(\.0), runtime: runtime.root, prefix: prefix.directory,
                             id: prefix.id, revision: snapshot.revision)
            // Re-read the entire approved subset on acceptance. No state lock during hashing.
            guard accepting == nil || accepting == offer, flock(fd, LOCK_EX | LOCK_NB) == 0,
                  flock(records.fd, LOCK_EX | LOCK_NB) == 0 else { return nil }
            try verify()
            guard snapshot.stable, !Task.isCancelled, ShaderPreparation.prepares else { return nil }
            if accepting != nil { try publish(batch, into: records) }
            return offer
        } ?? nil
    }

    /// Stage privately and never replace an existing record. New names invalidate the
    /// normal preparation receipt; only the idle worker can mark a batch prepared.
    private static func publish(_ batch: [(URL, Data)], into records: DarwinFEXLocalDirectory) throws {
        var staged: [(String, String)] = []
        var installed: [String] = []
        defer { for (tmp, _) in staged { unlinkat(records.fd, tmp, 0) } }
        for (file, data) in batch {
            let tmp = UUID().uuidString
            staged.append((tmp, file.lastPathComponent))
            try records.create(tmp, data: data)
        }
        for (tmp, name) in staged {
            guard !Task.isCancelled, ShaderPreparation.prepares,
                  renameatx_np(records.fd, tmp, records.fd, name, UInt32(RENAME_EXCL)) == 0 else {
                for file in installed { unlinkat(records.fd, file, 0) }
                throw DarwinFEXShaderCaches.Failure.unsafeState
            }
            installed.append(name)
        }
    }
}

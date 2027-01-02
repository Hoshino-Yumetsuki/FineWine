// SPDX-License-Identifier: LGPL-2.1-or-later
import CryptoKit
import Darwin
import Foundation
import Metal

/// DXMT uses translated metallibs, not KosmicKrisp's MSL/Metal 4 lists.
/// This format is local only. Never feed it to ShaderListSync or take an
/// archive destination, cache path or driver identity from a recipe.
public struct DXMTShaderRecipes {
    public static let directoryVariable = "FW_DXMT_RECIPES_DIR"

    /// Use the LC_UUID of the verified winemetal.so or dxmt-native image.
    /// The caller owns the prefix lock and selects a private local directory.
    public let directory: URL
    public let driver: String

    public init(directory: URL, driver: String) throws {
        guard directory.isFileURL, Self.isHex(driver, length: 32) else { throw Failure.invalid }
        self.directory = directory
        self.driver = driver
    }

    enum Failure: Error { case invalid, unsafeDirectory, missingFunction }

    private static func isHex(_ value: String, length: Int) -> Bool {
        value.utf8.count == length && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    struct Function: Codable {
        let name, library: String
        var valid: Bool {
            isHex(library, length: 64) && !name.isEmpty && name.utf8.count <= 255 &&
                name.utf8.allSatisfy { (33...126).contains($0) }
        }
    }

    struct Color: Codable {
        let format, mask, rgb, alpha, srcRGB, dstRGB, srcAlpha, dstAlpha: UInt
        let blend: Bool

        func apply(to color: MTLRenderPipelineColorAttachmentDescriptor) throws {
            guard let format = MTLPixelFormat(rawValue: format), mask <= 15,
                  let rgb = MTLBlendOperation(rawValue: rgb), let alpha = MTLBlendOperation(rawValue: alpha),
                  let srcRGB = MTLBlendFactor(rawValue: srcRGB), let dstRGB = MTLBlendFactor(rawValue: dstRGB),
                  let srcAlpha = MTLBlendFactor(rawValue: srcAlpha), let dstAlpha = MTLBlendFactor(rawValue: dstAlpha)
            else { throw Failure.invalid }
            color.pixelFormat = format
            color.writeMask = MTLColorWriteMask(rawValue: mask)
            color.isBlendingEnabled = blend
            color.rgbBlendOperation = rgb
            color.alphaBlendOperation = alpha
            color.sourceRGBBlendFactor = srcRGB
            color.destinationRGBBlendFactor = dstRGB
            color.sourceAlphaBlendFactor = srcAlpha
            color.destinationAlphaBlendFactor = dstAlpha
        }
    }

    struct Render: Codable {
        let colors: [Color]
        let fragmentBuffers: UInt32
        let depth, stencil, topology, partition, step, winding: UInt
        let factor, samples: Int
        let coverage, rasterize: Bool

        func apply(to descriptor: MTLRenderPipelineDescriptor) throws {
            guard colors.count == 8, [1, 2, 4, 8].contains(samples), (0...64).contains(factor),
                  let depth = MTLPixelFormat(rawValue: depth), let stencil = MTLPixelFormat(rawValue: stencil),
                  let topology = MTLPrimitiveTopologyClass(rawValue: topology),
                  let partition = MTLTessellationPartitionMode(rawValue: partition),
                  let step = MTLTessellationFactorStepFunction(rawValue: step),
                  let winding = MTLWinding(rawValue: winding) else { throw Failure.invalid }
            for (i, color) in colors.enumerated() { try color.apply(to: descriptor.colorAttachments[i]) }
            descriptor.depthAttachmentPixelFormat = depth
            descriptor.stencilAttachmentPixelFormat = stencil
            descriptor.rasterSampleCount = samples
            descriptor.isAlphaToCoverageEnabled = coverage
            descriptor.isRasterizationEnabled = rasterize
            descriptor.inputPrimitiveTopology = topology
            descriptor.tessellationPartitionMode = partition
            descriptor.tessellationFactorStepFunction = step
            descriptor.tessellationOutputWindingOrder = winding
            descriptor.maxTessellationFactor = factor
            immutable(fragmentBuffers, descriptor.fragmentBuffers)
        }
    }

    private static func immutable(_ mask: UInt32, _ buffers: MTLPipelineBufferDescriptorArray) {
        for i in 0..<31 where mask & (1 << i) != 0 { buffers[i].mutability = .immutable }
    }

    struct Recipe: Codable {
        enum Kind: String, Codable { case compute, render }
        let version: Int
        let driver: String
        let kind: Kind
        let function: Function
        let fragment: Function?
        let buffers: UInt32
        let icb: Bool
        let multiple: Bool?
        let render: Render?

        func validate(driver expected: String) throws {
            guard version == 1, driver == expected, function.valid, fragment?.valid != false else { throw Failure.invalid }
            switch kind {
            case .compute:
                guard multiple != nil, render == nil, fragment == nil else { throw Failure.invalid }
            case .render:
                guard render != nil, multiple == nil else { throw Failure.invalid }
            }
        }
    }

    /// Open relative to the pinned local directory. The only references in a
    /// recipe are content hashes; reject hard links, redirects and partial files.
    private static func read(_ key: String, ext: String, at fd: Int32) throws -> Data {
        guard isHex(key, length: 64) else { throw Failure.invalid }
        let file = openat(fd, key + ext, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard file >= 0 else { throw Failure.invalid }
        defer { close(file) }
        var st = stat()
        let limit = ext == ".dxmtrecipe" ? 16384 : 16 << 20
        guard fstat(file, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(),
              st.st_mode & 0o077 == 0, st.st_nlink == 1, st.st_size > 0, st.st_size <= limit,
              let data = try FileHandle(fileDescriptor: file).read(upToCount: Int(st.st_size) + 1),
              data.count == st.st_size, SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == key
        else { throw Failure.invalid }
        return data
    }

    static func readRecipe(_ key: String, at fd: Int32) throws -> (Data, Recipe) {
        let data = try read(key, ext: ".dxmtrecipe", at: fd)
        return (data, try JSONDecoder().decode(Recipe.self, from: data))
    }

    static func readLibrary(_ key: String, at fd: Int32) throws -> Data {
        let binary = try read(key, ext: ".metallib", at: fd)
        guard binary.starts(with: "MTLB".utf8) else { throw Failure.invalid }
        return binary
    }

    /// Reuse the existing preparer's stop/result contract. Invalid or incomplete
    /// records are never marked warm, and never block an independent pipeline.
    func visit(stop: () -> Bool, build: (Recipe, (String) throws -> Data) throws -> Bool) throws -> ShaderPreparer.Result {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unsafeDirectory }
        guard let stream = fdopendir(fd) else { close(fd); throw Failure.unsafeDirectory }
        defer { closedir(stream) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == getuid(), st.st_mode & 0o077 == 0 else { throw Failure.unsafeDirectory }
        var result = ShaderPreparer.Result()
        while true {
            if stop() { result.stopped = true; break }
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw Failure.unsafeDirectory }
                break
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(decoding: $0.prefix(length), as: UTF8.self) }
            let ext = ".dxmtrecipe"
            guard name.hasSuffix(ext) else { continue }
            do {
                let (_, recipe) = try Self.readRecipe(String(name.dropLast(ext.count)), at: fd)
                if recipe.driver != driver { result.skipped += 1; continue }
                try recipe.validate(driver: driver)
                let built = try build(recipe) { try Self.readLibrary($0, at: fd) }
                if built { result.built += 1 } else { result.skipped += 1 }
            } catch { result.failed += 1 }
        }
        return result
    }

    /// Prepare one local batch with the same Metal 3 descriptor family as 0022.
    /// The caller supplies the existing archive snapshot and publishes under
    /// its state lock. Reopen the new chunk and require archive-only hits for
    /// the recorded pipelines before handing it off. Never write KK warm keys.
    /// No driver cache redirects, user cache discovery or network calls here.
    public func prepare(device: MTLDevice, lookup: [MTLBinaryArchive], stop: () -> Bool,
                        publish: (URL) throws -> Void) throws -> ShaderPreparer.Result {
        guard !stop() else {
            var result = ShaderPreparer.Result(); result.stopped = true; return result
        }
        let output = try device.makeBinaryArchive(descriptor: MTLBinaryArchiveDescriptor())
        let libraries = ShaderReplayLibraries<MTLLibrary>()
        func replay(_ lookup: [MTLBinaryArchive], verify: Bool) throws -> ShaderPreparer.Result {
            try visit(stop: stop) { recipe, read in
                try autoreleasepool {
                    func function(_ item: Function) throws -> MTLFunction {
                        let library = libraries.library(for: item.library) {
                            guard let bytes = try? read(item.library) else { return nil }
                            return try? device.makeLibrary(data: bytes.withUnsafeBytes { DispatchData(bytes: $0) })
                        }
                        guard let function = library?.makeFunction(name: item.name) else { throw Failure.missingFunction }
                        return function
                    }
                    switch recipe.kind {
                    case .compute:
                        guard let multiple = recipe.multiple else { throw Failure.invalid }
                        let d = MTLComputePipelineDescriptor()
                        d.computeFunction = try function(recipe.function)
                        d.threadGroupSizeIsMultipleOfThreadExecutionWidth = multiple
                        d.supportIndirectCommandBuffers = recipe.icb
                        Self.immutable(recipe.buffers, d.buffers)
                        if !lookup.isEmpty {
                            d.binaryArchives = lookup
                            if (try? device.makeComputePipelineState(descriptor: d, options: .failOnBinaryArchiveMiss,
                                                                    reflection: nil)) != nil { return false }
                            d.binaryArchives = nil
                        }
                        guard !verify else { throw Failure.invalid }
                        try output.addComputePipelineFunctions(descriptor: d)
                    case .render:
                        guard let render = recipe.render else { throw Failure.invalid }
                        let d = MTLRenderPipelineDescriptor()
                        try render.apply(to: d)
                        d.vertexFunction = try function(recipe.function)
                        d.fragmentFunction = try recipe.fragment.map(function)
                        d.supportIndirectCommandBuffers = recipe.icb
                        Self.immutable(recipe.buffers, d.vertexBuffers)
                        if !lookup.isEmpty {
                            d.binaryArchives = lookup
                            if (try? device.makeRenderPipelineState(descriptor: d, options: .failOnBinaryArchiveMiss,
                                                                   reflection: nil)) != nil { return false }
                            d.binaryArchives = nil
                        }
                        guard !verify else { throw Failure.invalid }
                        try output.addRenderPipelineFunctions(descriptor: d)
                    }
                    return true
                }
            }
        }
        let result = try replay(lookup, verify: false)
        if result.stopped || stop() {
            var interrupted = result
            interrupted.stopped = true
            interrupted.built = 0
            return interrupted
        }
        if result.built > 0 {
            let name = UUID().uuidString + ".mtlarchive"
            let path = directory.appendingPathComponent(name, isDirectory: false)
            let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard folder >= 0 else { throw Failure.unsafeDirectory }
            defer { close(folder) }
            var st = stat()
            guard fstat(folder, &st) == 0, st.st_uid == getuid(), st.st_mode & 0o077 == 0,
                  fstatat(folder, name, &st, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
                throw Failure.unsafeDirectory
            }
            defer { unlinkat(folder, name, 0) }
            try output.serialize(to: path)
            guard fstatat(folder, name, &st, AT_SYMLINK_NOFOLLOW) == 0, st.st_mode & S_IFMT == S_IFREG,
                  st.st_uid == getuid(), st.st_nlink == 1, st.st_size > 0 else { throw Failure.invalid }
            let descriptor = MTLBinaryArchiveDescriptor()
            descriptor.url = path
            let reloaded = try device.makeBinaryArchive(descriptor: descriptor)
            let checked = try replay([reloaded] + lookup, verify: true)
            guard !checked.stopped, !stop(), checked.built == 0, checked.failed == result.failed,
                  checked.skipped == result.skipped + result.built else { throw Failure.invalid }
            try publish(path)
        }
        return result
    }
}

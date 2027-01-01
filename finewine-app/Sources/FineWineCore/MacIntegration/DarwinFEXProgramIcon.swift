// SPDX-License-Identifier: LGPL-2.1-or-later
import CryptoKit
import Darwin
import Foundation
import ImageIO

/// Program artwork and shortcut icons, not the icon of a live WSD window. Never resolve a
/// Windows path through the metadata folder's dosdevices or treat a saved Z: path as consent.
public struct DarwinFEXProgramIcon {
    private typealias Directory = DarwinFEXLocalDirectory
    private static let token = "fex-icon:"
    private static let pictures = "fex-program-icons"
    private static let imageLimit = 8 << 20
    private static let executableLimit = 64 << 20
    private static let programs = ["exe", "dll", "scr", "cpl", "ocx"]
    public static let supportedExtensions = ["png", "ico", "icns", "jpg", "jpeg", "tif", "tiff"] + programs

    /// Picker hint only. Do not probe or decode a file on the main thread.
    public static func canImport(_ url: URL) -> Bool {
        url.isFileURL && !url.hasDirectoryPath && ((url.host ?? "").isEmpty || url.host == "localhost") &&
            supportedExtensions.contains(url.pathExtension.lowercased())
    }

    /// Recognizes only the opaque key format, not whether the image exists or belongs to this prefix.
    public static func isToken(_ value: String?) -> Bool {
        guard let value, value.hasPrefix(token), value.hasSuffix(".png") else { return false }
        let name = value.dropFirst(token.count)
        return name.utf8.count == 68 && name.dropLast(4).utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private let root: URL

    init(environment: [String: String] = ProcessInfo.processInfo.environment,
         home: URL = FileManager.default.homeDirectoryForCurrentUser,
         isolated: Bool = FineWinePaths.isIsolatedDevelopment) {
        let base = FineWinePaths.developmentHome(environment: environment, home: home, isolated: isolated)
            ?? environment["HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? home
        root = base.appendingPathComponent("Library/Application Support/FineWine-FEX-Darwin", isDirectory: true)
    }

    /// The existing program editor calls this only after the user chooses a local file.
    /// Persist a bounded, re-encoded PNG in the metadata folder, never the source path.
    public static func importIcon(from url: URL, in prefix: Prefix) throws -> String {
        let metadata = try metadataDirectory(prefix)
        guard canImport(url) else { throw Directory.Failure.invalidData }
        let source = try Directory(url.deletingLastPathComponent())
        let png = try picture(in: source, name: url.lastPathComponent)
        let name = digest(png) + ".png"
        let folder = try metadata.directory(pictures, create: true)
        if try folder.exists(name) {
            guard try folder.read(name, limit: imageLimit) == png else { throw Directory.Failure.unsafe }
        } else {
            try folder.create(name, data: png)
        }
        return token + name
    }

    /// Return nil on refusal. The caller must not retry the ARM resolver on a runner prefix.
    public static func data(for program: Program, in prefix: Prefix) -> Data? {
        guard let png = DarwinFEXProgramIcon().picture(for: program, in: prefix) else { return nil }
        return ICNS.data(fromICO: png, macStyle: prefix.metadata.settings.macStyleIcons)
    }

    func picture(for program: Program, in prefix: Prefix) -> Data? {
        guard !program.isCommand, (program.runnerKey ?? "").isEmpty,
              let metadata = try? Self.metadataDirectory(prefix) else { return nil }
        if let path = program.iconPath, Self.isToken(path) {
            let name = String(path.dropFirst(Self.token.count))
            if let data = try? metadata.directory(Self.pictures).read(name, limit: Self.imageLimit),
               Self.digest(data) + ".png" == name, let image = try? Self.thumbnail(data) { return image }
        }
        guard let state = try? Directory(root).directory(prefix.id.uuidString.lowercased()),
              let owner = try? state.read("runner.owner", limit: 4096),
              let expected = try? Directory.path(prefix.directory), owner == Data(expected.utf8),
              let drive = try? state.directory("home").directory("prefix").directory("drive_c") else { return nil }
        if let path = program.iconPath, let image = try? Self.guestPicture(path, drive: drive) { return image }
        guard program.windowsPath.lowercased().hasSuffix(".exe") else { return nil }
        return try? Self.guestPicture(program.windowsPath, drive: drive)
    }

    private struct Identity: Decodable { let id: UUID; let runtimeID, runnerTarget: String }

    private static func metadataDirectory(_ prefix: Prefix) throws -> Directory {
        guard FEXProgramDraft.supports(prefix.metadata) else { throw Directory.Failure.unsafe }
        let folder = try Directory(prefix.directory)
        for name in ["drive_c", "system.reg", "dosdevices"] where try folder.exists(name) {
            throw Directory.Failure.unsafe
        }
        let data = try folder.read(PrefixStore.metadataName, limit: 16 << 20)
        let saved = try JSONDecoder().decode(Identity.self, from: data)
        guard saved.id == prefix.id, saved.runtimeID == RuntimeStore.fexRunnerID,
              saved.runnerTarget == RuntimeStore.fexTarget else { throw Directory.Failure.unsafe }
        return folder
    }

    private static func guestPicture(_ path: String, drive: Directory) throws -> Data {
        guard path.utf8.count <= 4096, path.hasPrefix(#"C:\"#) || path.hasPrefix(#"c:\"#) else {
            throw Directory.Failure.unsafe
        }
        var parts = String(path.dropFirst(3)).components(separatedBy: "\\")
        let forbidden = CharacterSet(charactersIn: #"/:*?"<>|"#).union(.controlCharacters)
        guard parts.count <= 64, parts.allSatisfy({ !$0.isEmpty && !$0.hasSuffix(".") && !$0.hasSuffix(" ") &&
            $0.rangeOfCharacter(from: forbidden) == nil }), let name = parts.popLast() else { throw Directory.Failure.unsafe }
        var folder = drive
        for part in parts { folder = try folder.directory(part) }
        return try picture(in: folder, name: name)
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func picture(in folder: Directory, name: String) throws -> Data {
        let ext = (name as NSString).pathExtension.lowercased()
        if programs.contains(ext) {
            let executable = try folder.read(name, limit: executableLimit)
            guard let ico = PEIcon.icoData(fromExecutable: executable), ico.count <= imageLimit else {
                throw Directory.Failure.invalidData
            }
            return try thumbnail(ico)
        }
        guard supportedExtensions.contains(ext) else { throw Directory.Failure.invalidData }
        return try thumbnail(folder.read(name, limit: imageLimit))
    }

    private static func thumbnail(_ bytes: Data) throws -> Data {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(bytes as CFData, options),
              let type = CGImageSourceGetType(source) as String?,
              ["public.png", "com.microsoft.ico", "com.apple.icns", "public.jpeg", "public.tiff"].contains(type),
              (1...64).contains(CGImageSourceGetCount(source)) else { throw Directory.Failure.invalidData }
        var best = 0, index = 0
        for i in 0..<CGImageSourceGetCount(source) {
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, i, options) as? [CFString: Any],
                  let w = properties[kCGImagePropertyPixelWidth] as? Int,
                  let h = properties[kCGImagePropertyPixelHeight] as? Int,
                  (1...8192).contains(w), (1...8192).contains(h), w * h <= 16_777_216 else { continue }
            if min(w, h) > best { best = min(w, h); index = i }
        }
        let imageOptions = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                            kCGImageSourceCreateThumbnailWithTransform: true,
                            kCGImageSourceThumbnailMaxPixelSize: 512] as CFDictionary
        let output = NSMutableData()
        guard best > 0, let image = CGImageSourceCreateThumbnailAtIndex(source, index, imageOptions),
              let writer = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil) else {
            throw Directory.Failure.invalidData
        }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer), output.length <= imageLimit else { throw Directory.Failure.invalidData }
        return output as Data
    }
}

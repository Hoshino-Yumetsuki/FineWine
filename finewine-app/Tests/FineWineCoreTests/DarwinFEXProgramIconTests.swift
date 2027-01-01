// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import ImageIO
import XCTest
@testable import FineWineCore

/// Synthetic PNG and PE resource fixtures. No application, icon panel or real runner state.
final class DarwinFEXProgramIconTests: XCTestCase {
    private let fm = FileManager.default
    private var home: URL!
    private var prefix: Prefix!
    private var icons: DarwinFEXProgramIcon!
    private var program = Program(name: "Example", windowsPath: #"C:\Apps\Demo.exe"#)
    private var source: URL { home.appendingPathComponent("selected.png") }
    private var metadata: URL { prefix.directory.appendingPathComponent(PrefixStore.metadataName) }
    private var copies: URL { prefix.directory.appendingPathComponent("fex-program-icons", isDirectory: true) }
    private var state: URL {
        home.appendingPathComponent("Library/Application Support/FineWine-FEX-Darwin/" + prefix.id.uuidString.lowercased())
    }
    private var drive: URL { state.appendingPathComponent("home/prefix/drive_c") }
    private var owner: URL { state.appendingPathComponent("runner.owner") }

    override func setUpWithError() throws {
        home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var info = PrefixMetadata(name: "Guest", runtimeID: RuntimeStore.fexRunnerID)
        info.runnerTarget = "x64"
        prefix = Prefix(metadata: info, directory: home.appendingPathComponent("Metadata", isDirectory: true))
        icons = DarwinFEXProgramIcon(environment: [:], home: home, isolated: false)
        try write(JSONEncoder().encode(info), to: metadata)
        try write(png(), to: source)
    }

    override func tearDownWithError() throws { if let home { try fm.removeItem(at: home) } }

    private func write(_ bytes: Data, to url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try bytes.write(to: url)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func png() throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.1, green: 0.4, blue: 0.7, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        let data = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        return data as Data
    }

    private func seedGuest() throws {
        try write(Data(try DarwinFEXLocalDirectory.path(prefix.directory).utf8), to: owner)
        try write(png(), to: drive.appendingPathComponent("Apps/Custom.png"))
    }

    func testPickerHintsAndOpaqueTokenSyntaxArePure() throws {
        for ext in ["PNG", "ICO", "ICNS", "jpeg", "jpg", "TIF", "tiff", "exe", "dll", "scr", "cpl", "ocx"] {
            XCTAssertTrue(DarwinFEXProgramIcon.canImport(home.appendingPathComponent("missing." + ext)))
        }
        XCTAssertFalse(DarwinFEXProgramIcon.canImport(home.appendingPathComponent("image.svg")))
        XCTAssertFalse(DarwinFEXProgramIcon.canImport(try XCTUnwrap(URL(string: "https://invalid.invalid/example.png"))))
        XCTAssertFalse(DarwinFEXProgramIcon.canImport(try XCTUnwrap(URL(string: "file://remote.invalid/example.png"))))
        XCTAssertFalse(DarwinFEXProgramIcon.canImport(home.appendingPathComponent("Folder.png", isDirectory: true)))
        let digest = String(repeating: "a0", count: 32)
        XCTAssertTrue(DarwinFEXProgramIcon.isToken("fex-icon:" + digest + ".png"))
        for bad in [nil, "", "fex-icon:../file.png", "fex-icon:" + digest.uppercased() + ".png",
                    "fex-icon:" + digest + "x.png", "fex-icon:" + digest + ".ico"] as [String?] {
            XCTAssertFalse(DarwinFEXProgramIcon.isToken(bad))
        }
        XCTAssertFalse(fm.fileExists(atPath: copies.path))
    }

    func testExplicitImportCopiesPixelsNotTheOriginalPathAndNeedsNoGuest() throws {
        let token = try DarwinFEXProgramIcon.importIcon(from: source, in: prefix)
        XCTAssertTrue(DarwinFEXProgramIcon.isToken(token))
        XCTAssertFalse(token.contains(home.path))
        XCTAssertFalse(token.contains("selected"))
        XCTAssertEqual(token, try DarwinFEXProgramIcon.importIcon(from: source, in: prefix))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: copies.path).count, 1)
        try fm.removeItem(at: source)
        program.iconPath = token
        let data = try XCTUnwrap(icons.picture(for: program, in: prefix))
        XCTAssertTrue(data.starts(with: [137, 80, 78, 71]))
        XCTAssertFalse(fm.fileExists(atPath: state.path))
        program.iconPath = nil
        XCTAssertNil(icons.picture(for: program, in: prefix))
    }

    func testTokenSurvivesMetadataRoundTripWithoutSourceAndResetIsPerProgram() throws {
        let token = try DarwinFEXProgramIcon.importIcon(from: source, in: prefix)
        program.iconPath = token
        let other = Program(name: "Other", windowsPath: #"C:\Apps\Other.exe"#, iconPath: token)
        prefix.metadata.programs = [program, other]
        let encoded = try JSONEncoder().encode(prefix.metadata)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("selected.png"))
        try write(encoded, to: metadata)
        try fm.removeItem(at: source)
        var saved = try JSONDecoder().decode(PrefixMetadata.self, from: Data(contentsOf: metadata))
        XCTAssertEqual(saved.programs, [program, other])
        saved.programs[0].iconPath = nil
        try write(JSONEncoder().encode(saved), to: metadata)
        let reloaded = Prefix(metadata: saved, directory: prefix.directory)
        XCTAssertNil(icons.picture(for: saved.programs[0], in: reloaded))
        XCTAssertNotNil(icons.picture(for: saved.programs[1], in: reloaded))
        program.isCommand = true
        XCTAssertNil(icons.picture(for: program, in: reloaded))
        program.isCommand = false
        program.runnerKey = "probe"
        XCTAssertNil(icons.picture(for: program, in: reloaded))
    }

    func testExplicitPEAndICNSImportsNeedNeitherGuestNorExecutableLaunch() throws {
        let pe = PEBuilder.make(images: [(32, 32, [UInt8](try png()))])
        let icns = try XCTUnwrap(ICNS.data(pngsByPixelSize: [32: try png()]))
        for (name, data) in [("sample.EXE", pe), ("sample.icns", icns)] {
            let selected = home.appendingPathComponent(name)
            try write(data, to: selected)
            program.iconPath = try DarwinFEXProgramIcon.importIcon(from: selected, in: prefix)
            try fm.removeItem(at: selected)
            XCTAssertTrue(DarwinFEXProgramIcon.isToken(program.iconPath))
            XCTAssertNotNil(icons.picture(for: program, in: prefix))
        }
        XCTAssertFalse(fm.fileExists(atPath: state.path))
    }

    func testWrongTargetMixedPrefixAndRedirectedSourceCannotPublish() throws {
        var wrong = prefix.metadata
        wrong.runnerTarget = "other"
        try write(JSONEncoder().encode(wrong), to: metadata)
        XCTAssertThrowsError(try DarwinFEXProgramIcon.importIcon(from: source, in: prefix))
        try write(JSONEncoder().encode(prefix.metadata), to: metadata)
        for name in ["drive_c", "system.reg", "dosdevices"] {
            let marker = prefix.directory.appendingPathComponent(name)
            try fm.createSymbolicLink(at: marker, withDestinationURL: home.appendingPathComponent("missing"))
            XCTAssertThrowsError(try DarwinFEXProgramIcon.importIcon(from: source, in: prefix))
            try fm.removeItem(at: marker)
        }
        let redirect = home.appendingPathComponent("redirect.png")
        try fm.createSymbolicLink(at: redirect, withDestinationURL: source)
        XCTAssertThrowsError(try DarwinFEXProgramIcon.importIcon(from: redirect, in: prefix))
        try fm.removeItem(at: redirect)
        try fm.linkItem(at: source, to: redirect)
        XCTAssertThrowsError(try DarwinFEXProgramIcon.importIcon(from: redirect, in: prefix))
        XCTAssertFalse(fm.fileExists(atPath: copies.path))
    }

    func testGuestPictureAndExecutableFallbackRequireTheCorrectOwner() throws {
        try seedGuest()
        program.iconPath = #"C:\Apps\Custom.png"#
        XCTAssertNotNil(icons.picture(for: program, in: prefix))
        program.iconPath = #"C:\Apps\Absent.png"#
        let fixture = PEBuilder.make(images: [(32, 32, [UInt8](try png()))])
        try write(fixture, to: drive.appendingPathComponent("Apps/Demo.exe"))
        XCTAssertNotNil(icons.picture(for: program, in: prefix))
        program.isCommand = true
        XCTAssertNil(icons.picture(for: program, in: prefix))
        program.isCommand = false
        try write(Data("different folder".utf8), to: owner)
        XCTAssertNil(icons.picture(for: program, in: prefix))
    }

    func testNoMacPathTraversalOrIndirectReadFromProgramMetadata() throws {
        try seedGuest()
        let external = home.appendingPathComponent("Outside", isDirectory: true)
        try write(png(), to: external.appendingPathComponent("Other.png"))
        try fm.createSymbolicLink(at: drive.appendingPathComponent("Alias"), withDestinationURL: external)
        try fm.linkItem(at: source, to: drive.appendingPathComponent("Apps/Hard.png"))
        try fm.createSymbolicLink(at: drive.appendingPathComponent("Apps/Link.png"), withDestinationURL: source)
        for name in [source.path, "Z:" + source.path.replacingOccurrences(of: "/", with: "\\"),
                     #"C:\Alias\Other.png"#, #"C:\Apps\Hard.png"#, #"C:\Apps\Link.png"#,
                     #"C:\Apps\..\Apps\Custom.png"#, #"C:\Apps\Custom.png:stream"#, #"C:/Apps/Custom.png"#,
                     #"\\host\share\file.png"#, "fex-icon:../selected.png", #"C:\Apps\Custom.png"# + "\0"] {
            program.iconPath = name
            XCTAssertNil(icons.picture(for: program, in: prefix))
        }
        program.iconPath = #"C:\Apps\Custom.png"#
        program.runnerKey = "probe"
        XCTAssertNil(icons.picture(for: program, in: prefix))
    }

    func testForeignMetadataAndTamperedOrRedirectedCopiesAreRejected() throws {
        program.iconPath = try DarwinFEXProgramIcon.importIcon(from: source, in: prefix)
        let stored = try XCTUnwrap(fm.contentsOfDirectory(at: copies, includingPropertiesForKeys: nil).first)
        try write(Data("not an image".utf8), to: stored)
        XCTAssertNil(icons.picture(for: program, in: prefix))
        XCTAssertThrowsError(try DarwinFEXProgramIcon.importIcon(from: source, in: prefix))
        try fm.removeItem(at: copies)
        try fm.createSymbolicLink(at: copies, withDestinationURL: home)
        XCTAssertThrowsError(try DarwinFEXProgramIcon.importIcon(from: source, in: prefix))
        try fm.removeItem(at: copies)
        var foreign = prefix.metadata
        foreign.id = UUID()
        try write(JSONEncoder().encode(foreign), to: metadata)
        XCTAssertThrowsError(try DarwinFEXProgramIcon.importIcon(from: source, in: prefix))
        prefix.metadata.runtimeID = "vm"
        XCTAssertThrowsError(try DarwinFEXProgramIcon.importIcon(from: source, in: prefix))
    }

    func testRejectsMalformedImagesAndOversizedFilesBeforeImport() throws {
        try write(Data("invalid".utf8), to: source)
        XCTAssertThrowsError(try DarwinFEXProgramIcon.importIcon(from: source, in: prefix))
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: 9 << 20)
        try handle.close()
        XCTAssertThrowsError(try DarwinFEXProgramIcon.importIcon(from: source, in: prefix))
        XCTAssertFalse(fm.fileExists(atPath: copies.path))
    }
}

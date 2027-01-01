// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import XCTest
@testable import FineWineCore

final class DarwinFEXDirectoryCleanupTests: XCTestCase {
    private typealias Directory = DarwinFEXLocalDirectory
    private let box = Sandbox()

    func testDiscardAfterPublicationUnlinksOnlyTheGuestNames() throws {
        let parent = try Directory(box.root)
        let outside = try parent.directory("outside", create: true)
        try outside.create("save", data: Data([7]))
        var stage = try DarwinFEXDuplicate.Stage(in: parent, id: "draft")
        let child = try stage.folder.directory("存档", create: true)
        try child.create(".hidden", data: Data([1]))
        XCTAssertEqual(symlinkat("../../outside", child.fd, "z:"), 0)
        XCTAssertEqual(symlinkat("missing", child.fd, "dangling"), 0)
        XCTAssertEqual(symlinkat("..", child.fd, "cycle"), 0)
        XCTAssertEqual(linkat(outside.fd, "save", child.fd, "hard-link", 0), 0)

        try stage.publish(as: "published")
        stage.discard()
        XCTAssertFalse(try parent.exists("published"))
        XCTAssertEqual(try outside.read("save", limit: 1), Data([7]))
    }

    func testDiscardRefusesAReplacementAndLeavesTheMovedOriginalAlone() throws {
        let parent = try Directory(box.root)
        let stage = try DarwinFEXDuplicate.Stage(in: parent, id: "draft")
        try stage.folder.create("original", data: Data([1]))
        XCTAssertEqual(renameat(parent.fd, stage.name, parent.fd, "moved"), 0)
        let replacement = try parent.directory(stage.name, create: true)
        try replacement.create("other", data: Data([2]))

        XCTAssertThrowsError(try parent.removeTree(stage.name, matching: stage.folder))
        stage.discard()
        XCTAssertTrue(try parent.directory(stage.name).exists("other"))
        XCTAssertTrue(try parent.directory("moved").exists("original"))
    }

    func testRawDescriptorsRejectNonLeavesAndLinksEvenToTheMatchingDirectory() throws {
        let parent = try Directory(box.root)
        let folder = try parent.directory("kept", create: true)
        try folder.create("file", data: Data([1]))
        XCTAssertEqual(symlinkat("kept", parent.fd, "alias"), 0)
        for name in ["", ".", "..", "./kept", "kept\0suffix", box.root.path + "/kept", "alias", "missing"] {
            XCTAssertThrowsError(try Directory.removeTree(parentFD: parent.fd, name: name, matchingFD: folder.fd), name)
        }
        XCTAssertTrue(try parent.exists("alias"))
        XCTAssertTrue(try parent.directory("kept").exists("file"))
    }

    func testSharedWineCleanupUsesTheOpenParentAndDoesNotRelaxFEXPermissions() throws {
        let root = try Directory(box.root)
        let parent = try root.directory("group", create: true)
        let archive = try parent.directory("archive", create: true)
        let child = try archive.directory("drive_c", create: true)
        try child.create("save", data: Data([1]))
        for folder in [parent, archive, child] { XCTAssertEqual(fchmod(folder.fd, 0o775), 0) }
        XCTAssertThrowsError(try parent.removeTree("archive", matching: archive))
        XCTAssertTrue(try child.exists("save"))

        XCTAssertEqual(renameat(root.fd, "group", root.fd, "moved"), 0)
        let replacement = try root.directory("group", create: true)
        _ = try replacement.directory("archive", create: true)
        try Directory.removeTree(parentFD: parent.fd, name: "archive", matchingFD: archive.fd)
        XCTAssertFalse(try parent.exists("archive"))
        XCTAssertTrue(try replacement.exists("archive"))
        var info = stat()
        XCTAssertEqual(fstat(archive.fd, &info), 0, "Cleanup borrows the caller's descriptor")
    }

    func testExcessiveDepthStopsBeforeDeletingTheLeaf() throws {
        let parent = try Directory(box.root)
        let folder = try parent.directory("tree", create: true)
        var leaf = folder
        for _ in 0..<130 { leaf = try leaf.directory("d", create: true) }
        try leaf.create("kept", data: Data([1]))
        XCTAssertThrowsError(try parent.removeTree("tree", matching: folder))
        XCTAssertTrue(try parent.exists("tree"))
        XCTAssertTrue(try leaf.exists("kept"))
    }
}

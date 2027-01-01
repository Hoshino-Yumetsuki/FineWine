// SPDX-License-Identifier: LGPL-2.1-or-later
import XCTest
@testable import FineWineCore

final class CopyVerificationProgressTests: XCTestCase {
    func testOnlyContentReadsDuringVerificationAdvanceTheStage() throws {
        let box = Sandbox()
        let size = (2 << 20) + 17
        box.write(Data(repeating: 7, count: size), to: box.root.appendingPathComponent("home/game.dat"))
        let root = try DarwinFEXLocalDirectory(box.root)
        let progress = CopyProgress()
        let tree = DarwinFEXTreeCopy(progress: progress)
        progress.beginStage(100)
        progress.finishFile(100)
        let digest = try tree.fingerprint("home", from: root)
        XCTAssertFalse(progress.stage.isVerifying)
        XCTAssertEqual(progress.stage.completedBytes, 100)

        progress.beginVerification(Int64(size * 2))
        _ = try tree.measureTree("home", from: root)
        _ = try tree.fingerprint("home", from: root, contents: false)
        XCTAssertTrue(progress.stage.isVerifying)
        XCTAssertEqual(progress.stage.fraction, 0)
        XCTAssertEqual(try tree.fingerprint("home", from: root), digest)
        XCTAssertEqual(progress.stage.completedBytes, Int64(size))
        XCTAssertEqual(progress.stage.fraction, 0.5)
        XCTAssertEqual(progress.copiedBytes, 100)
        XCTAssertEqual(progress.totalBytes, 100)
        progress.endVerification()
        XCTAssertFalse(progress.stage.isVerifying)
        XCTAssertEqual(progress.stage.fraction, 1)
    }

    func testPreflightResetsAndPreservesCancellationWithoutOverflow() {
        let progress = CopyProgress()
        progress.beginVerification(.max)
        progress.recordVerifiedBytes(1)
        progress.recordVerifiedBytes(.max)
        XCTAssertEqual(progress.stage.completedBytes, .max)
        progress.endVerification()
        XCTAssertNil(progress.stage.fraction)
        progress.cancel()
        progress.beginVerification(12)
        XCTAssertEqual(progress.stage.completedBytes, 0)
        XCTAssertThrowsError(try progress.checkFEXCancellation())
        progress.endVerification()
        XCTAssertTrue(progress.isCancelled)
        XCTAssertEqual(progress.copiedBytes, 0)
        XCTAssertEqual(progress.totalBytes, 0)
    }
}

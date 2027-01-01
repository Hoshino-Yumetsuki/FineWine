// SPDX-License-Identifier: LGPL-2.1-or-later
import XCTest
@testable import FineWine
@testable import FineWineCore

final class CopyVerificationPresentationTests: XCTestCase {
    @MainActor func testVerificationReplacesTheCopyLabelAndUsesItsOwnDenominator() async {
        let progress = CopyProgress()
        let label = tr("snapshot.status_verifying")
        let status = tr("snapshot.status_taking")
        progress.beginVerification(400)
        progress.recordVerifiedBytes(100)
        let format = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        XCTAssertEqual(AppModel.progressText(status, progress), tr("copy.progress", label, 25, format(100), format(400)))
        progress.endVerification()
        XCTAssertEqual(AppModel.progressText(status, progress), status)

        progress.beginStage(10)
        progress.finishFile(10)
        let copied = AppModel.progressText(status, progress)
        progress.beginVerification(0)
        XCTAssertNil(progress.stage.fraction)
        XCTAssertEqual(AppModel.progressText(status, progress), label)
        progress.endVerification()
        XCTAssertEqual(AppModel.progressText(status, progress), copied)
    }
}

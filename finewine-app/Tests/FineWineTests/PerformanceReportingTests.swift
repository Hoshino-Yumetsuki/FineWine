import XCTest
@testable import FineWine

final class PerformanceReportingTests: XCTestCase {
    func testReportUsesExactSchemaAndKeepsUnavailableFPSNull() throws {
        let report = PerformanceReport(
            schemaVersion: 1,
            fineWineVersion: "2.0",
            game: "Endfield",
            macModel: "Mac14,5",
            cpu: "Apple M3 Pro",
            gpu: "Apple M3 Pro",
            ramGB: 18,
            avgFps: nil,
            graphicsDriver: "DXMT",
            d3dLevel: "unavailable",
            durationSeconds: 60
        )

        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(report.json.utf8)) as? [String: Any])
        XCTAssertEqual(object["schemaVersion"] as? Int, 1)
        XCTAssertEqual(object["game"] as? String, "Endfield")
        XCTAssertTrue(object.keys.contains("avgFps"))
        XCTAssertTrue(object["avgFps"] is NSNull)
        XCTAssertFalse(report.json.contains("username"))
        XCTAssertFalse(report.json.contains("serial"))
        XCTAssertFalse(report.json.contains("path"))
    }

    func testEndpointIsConfiguredForSubmission() {
        XCTAssertEqual(PerformanceReporting.endpoint?.absoluteString,
                       "https://finewine-compatibility-api.zhouryan16.workers.dev/submitReport")
    }

    func testReportStoreRoundTripsByPrefixID() throws {
        let id = UUID()
        let report = PerformanceReport(schemaVersion: 1, fineWineVersion: "2.0", game: "Game",
                                       macModel: "Mac", cpu: "CPU", gpu: "GPU", ramGB: 16,
                                       avgFps: 58.5, graphicsDriver: "DXMT", d3dLevel: "D3D11",
                                       durationSeconds: 59)
        PerformanceReportStore.save(report, for: id)
        defer { UserDefaults.standard.removeObject(forKey: "FineWine.performance-report.\(id.uuidString)") }
        XCTAssertEqual(PerformanceReportStore.load(for: id), report)
    }
}

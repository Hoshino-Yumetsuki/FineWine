// SPDX-License-Identifier: LGPL-2.1-or-later
import XCTest
@testable import FineWineCore

final class DarwinFEXGraphicsTests: XCTestCase {
    private func projection(_ settings: PrefixSettings, global: String) throws -> [String: Any] {
        let graphics = try DarwinFEXGraphics(settings: settings, globalArchiveGiB: global)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(graphics)) as? [String: Any])
    }

    func testGlobalAndManualBudgetsAreIndependentOfMesa() throws {
        var settings = try JSONDecoder().decode(PrefixSettings.self, from: Data("{}".utf8))
        settings.mesaShaderLimit.input = "not used by DXMT"
        XCTAssertEqual(try projection(settings, global: "7")["pipelineArchiveMiB"] as? Int, 7168)
        XCTAssertEqual(try projection(settings, global: "0")["pipelineArchiveMiB"] as? Int, 0)
        settings.pipelineArchiveLimit = ShaderCacheLimit(gib: 3)
        XCTAssertEqual(try projection(settings, global: "0")["pipelineArchiveMiB"] as? Int, 3072)
        settings.pipelineArchiveLimit.unlimited = true
        XCTAssertEqual(try projection(settings, global: "7")["pipelineArchiveMiB"] as? Int, 0)
        settings.useGlobalPipelineArchiveLimit = true
        XCTAssertEqual(try projection(settings, global: "7")["pipelineArchiveMiB"] as? Int, 7168)
    }

    func testOffOmitsBudgetAndDiagnosticsRatherThanSelectingUnlimited() throws {
        var settings = PrefixSettings()
        settings.debugLogging = true
        settings.metalPipelineArchive = false
        let off = try projection(settings, global: "invalid")
        XCTAssertNil(off["pipelineArchiveMiB"])
        XCTAssertEqual(off["logArchive"] as? Bool, false)
        settings.metalPipelineArchive = true
        XCTAssertEqual(try projection(settings, global: "0")["logArchive"] as? Bool, true)
    }

    func testRejectMalformedOrOverflowingLimits() throws {
        var settings = PrefixSettings()
        let maxGiB = ShaderCacheLimit.maximumGiB
        XCTAssertEqual(try projection(settings, global: String(maxGiB))["pipelineArchiveMiB"] as? Int, maxGiB * 1024)
        for value in ["", "-1", "+1", "00", "2G", "8\n", "１", String(maxGiB + 1)] {
            XCTAssertThrowsError(try projection(settings, global: value), value)
        }
        settings.pipelineArchiveLimit.input = "0"
        XCTAssertThrowsError(try projection(settings, global: "2"))
        settings.pipelineArchiveLimit.unlimited = true
        XCTAssertThrowsError(try projection(settings, global: "2"))
    }

    func testWineD3DSelectsOnlyTheGuestMesaBudgetAndResetsToDXMT() throws {
        var settings = PrefixSettings()
        settings.metalPipelineArchive = false
        func selected(_ global: String?) throws -> DarwinFEXGraphics {
            try DarwinFEXGraphics(settings: settings, globalArchiveGiB: "bad", globalMesaGiB: global)
        }
        XCTAssertNil(try selected("bad").mesaShaderMiB)
        settings.graphicsBackend = .wined3d
        XCTAssertEqual(try selected("16").wineD3D, true)
        XCTAssertEqual(try selected("16").mesaShaderMiB, 16 * 1024)
        XCTAssertEqual(try selected("0").mesaShaderMiB, 0)
        XCTAssertNil(try selected("1").pipelineArchiveMiB)
        XCTAssertEqual(try selected(String(ShaderCacheLimit.maximumGiB)).mesaShaderMiB,
                       ShaderCacheLimit.maximumGiB * 1024)
        for bad in ["", "-2", "+4", "00", "1G", "１", String(ShaderCacheLimit.maximumGiB + 1)] {
            XCTAssertThrowsError(try selected(bad))
        }
        settings.mesaShaderLimit.input = "7"
        XCTAssertFalse(settings.useGlobalMesaShaderLimit)
        XCTAssertEqual(try selected("bad").mesaShaderMiB, 7 * 1024)
        settings.mesaShaderLimit.unlimited = true
        XCTAssertEqual(try selected("bad").mesaShaderMiB, 0)
        settings.mesaShaderLimit.input = "0"
        XCTAssertThrowsError(try selected("9"))
        for backend in [GraphicsBackend.dxmt, .dxvk] {
            settings.graphicsBackend = backend
            XCTAssertNil(try selected("bad").wineD3D)
            XCTAssertNil(try selected("bad").mesaShaderMiB)
        }
    }

    func testSelectionAndInactiveArchiveShareTheLaunchPolicy() throws {
        XCTAssertEqual(DarwinFEXGraphics.supportedBackends, [.dxmt, .wined3d])
        for selected in GraphicsBackend.allCases {
            XCTAssertEqual(DarwinFEXGraphics.effectiveBackend(for: selected, mesaAvailable: false), .dxmt)
            XCTAssertEqual(DarwinFEXGraphics.effectiveBackend(for: selected, mesaAvailable: true), selected == .wined3d ? .wined3d : .dxmt)
        }
        var settings = PrefixSettings()
        settings.graphicsBackend = .wined3d
        settings.debugLogging = true
        settings.pipelineArchiveLimit.input = "invalid"
        let mesa = try DarwinFEXGraphics(settings: settings, globalArchiveGiB: "invalid", globalMesaGiB: "3")
        XCTAssertNil(mesa.pipelineArchiveMiB)
        XCTAssertFalse(mesa.logArchive)
        XCTAssertEqual(mesa.mesaShaderMiB, 3072)
        settings.graphicsBackend = .dxmt
        XCTAssertThrowsError(try DarwinFEXGraphics(settings: settings))
    }

    func testNoBackendIdentityOrArbitraryEnvironmentCrossesTheBoundary() throws {
        var settings = PrefixSettings()
        settings.graphicsBackend = .dxvk
        settings.direct3D9Backend = .mtld3d
        settings.reportNvidiaGPU = true
        settings.dlssThroughMetalFX = true
        settings.environment = [EnvironmentVariable(name: "DXMT_CONFIG", value: "unexpected"),
                                EnvironmentVariable(name: "NPT_BACKEND", value: "unexpected"),
                                EnvironmentVariable(name: "FW_DXMT_PIPELINE_ARCHIVE_DIR", value: "/tmp/other"),
                                EnvironmentVariable(name: DarwinFEXGraphics.globalArchiveVariable, value: "0")]
        let plan = try projection(settings, global: "32")
        XCTAssertEqual(Set(plan.keys), ["pipelineArchiveMiB", "logArchive"])
        XCTAssertEqual(plan["pipelineArchiveMiB"] as? Int, 32768)
        XCTAssertEqual(plan["logArchive"] as? Bool, false)
    }
}

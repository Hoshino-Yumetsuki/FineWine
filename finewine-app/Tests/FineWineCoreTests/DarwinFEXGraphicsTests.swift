// SPDX-License-Identifier: LGPL-2.1-or-later
import XCTest
@testable import FineWineCore

final class DarwinFEXGraphicsTests: XCTestCase {
    private func projection(_ settings: PrefixSettings, global: String) throws -> [String: Any] {
        let graphics = try DarwinFEXGraphics(settings: settings, globalArchiveGiB: global)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(graphics)) as? [String: Any])
    }

    func testLegacyD3D9ChoicesSurviveSavingWithoutOptingIntoMesa() throws {
        let cases: [(String, Direct3D9Backend, Bool)] = [
            ("{}", .wined3d, true),
            (#"{"direct3D9Backend":"wined3d"}"#, .wined3d, true),
            (#"{"legacyDirect3DOnVulkan":true}"#, .dxvk, false),
            (#"{"direct3D9Backend":"dxvk"}"#, .dxvk, false),
            (#"{"direct3D9Backend":"mtld3d","legacyDirect3DOnVulkan":true}"#, .mtld3d, false),
            (#"{"direct3D9Backend":"dxvk","useDefaultD3D9":true}"#, .dxvk, true),
            (#"{"useDefaultD3D9":false}"#, .wined3d, true),
            (#"{"direct3D9Backend":"future","useDefaultD3D9":false}"#, .wined3d, true)
        ]
        for (json, backend, automatic) in cases {
            let settings = try JSONDecoder().decode(PrefixSettings.self, from: Data(json.utf8))
            let saved = try JSONDecoder().decode(PrefixSettings.self, from: JSONEncoder().encode(settings))
            XCTAssertEqual(saved.direct3D9Backend, backend, json)
            XCTAssertEqual(saved.legacyDirect3DOnVulkan, backend == .dxvk, json)
            XCTAssertEqual(saved.useDefaultD3D9, automatic, json)
            XCTAssertNil(try DarwinFEXGraphics(settings: saved, splitD3D9: true, globalArchiveGiB: "3",
                                               globalMesaGiB: "unused").wineD3D9, json)
        }
    }

    func testD3D9PickerRetainsUnavailableValuesAndCanReselectWineD3D() throws {
        var settings = try JSONDecoder().decode(PrefixSettings.self, from: Data(#"{"legacyDirect3DOnVulkan":true}"#.utf8))
        XCTAssertEqual(settings.fexD3D9Selection, .dxvk)
        XCTAssertFalse(DarwinFEXGraphics.separateD3D9(settings))
        settings.fexD3D9Selection = .mtld3d
        XCTAssertEqual(settings.fexD3D9Selection, .dxvk)
        settings.fexD3D9Selection = nil
        XCTAssertNil(settings.fexD3D9Selection)
        XCTAssertEqual(settings.direct3D9Backend, .dxvk)
        XCTAssertTrue(settings.legacyDirect3DOnVulkan)

        settings.fexD3D9Selection = .wined3d
        XCTAssertFalse(settings.legacyDirect3DOnVulkan)
        XCTAssertTrue(DarwinFEXGraphics.separateD3D9(settings))
        settings.graphicsBackend = .wined3d
        XCTAssertNil(settings.fexD3D9Selection)
        settings.fexD3D9Selection = nil
        settings.graphicsBackend = .dxmt
        XCTAssertEqual(settings.fexD3D9Selection, .wined3d)
        settings.fexD3D9Selection = nil
        XCTAssertFalse(DarwinFEXGraphics.separateD3D9(settings))
        settings.fexD3D9Selection = .wined3d
        let saved = try JSONDecoder().decode(PrefixSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertTrue(DarwinFEXGraphics.separateD3D9(saved))
    }

    func testExplicitD3D9UsesTheDXMTFallbackWithoutReplacingTheSavedPrimary() throws {
        var settings = PrefixSettings()
        settings.graphicsBackend = .dxvk
        settings.useDefaultD3D9 = false
        func plan(_ split: Bool) throws -> DarwinFEXGraphics {
            try DarwinFEXGraphics(settings: settings, splitD3D9: split, globalArchiveGiB: "2", globalMesaGiB: "3")
        }
        XCTAssertNil(try plan(false).mesaShaderMiB)
        let mixed = try plan(true)
        XCTAssertEqual(mixed.wineD3D9, true)
        XCTAssertNil(mixed.wineD3D)
        XCTAssertEqual(mixed.mesaShaderMiB, 3072)
        XCTAssertEqual(mixed.pipelineArchiveMiB, 2048)
        XCTAssertEqual(settings.graphicsBackend, .dxvk)
        settings.graphicsBackend = .wined3d
        XCTAssertNil(try plan(true).wineD3D9)
        XCTAssertEqual(try plan(true).wineD3D, true)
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

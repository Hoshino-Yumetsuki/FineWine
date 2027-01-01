// SPDX-License-Identifier: LGPL-2.1-or-later
import XCTest
@testable import FineWineCore

final class DarwinFEXInputTests: XCTestCase {
    func testLegacyDefaultsAndUnavailableDevice() throws {
        let settings = try JSONDecoder().decode(PrefixSettings.self, from: Data("{}".utf8))
        let input = DarwinFEXInput(settings: settings) { nil }
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(input)) as? [String: Bool])
        XCTAssertEqual(record, ["rawMouse": false, "leftOptionIsAlt": true, "rightOptionIsAlt": true])
    }

    func testIndependentSidesAndNoEnvironmentOrControllerPassThrough() throws {
        for raw in [true, false] {
            for left in [true, false] {
                for right in [true, false] {
                    var settings = PrefixSettings()
                    settings.rawMouse = raw
                    settings.leftOptionIsAlt = left
                    settings.rightOptionIsAlt = right
                    settings.dualSenseBluetoothAsWired = true
                    settings.dualSenseTriggerL2Strength = 8
                    settings.environment = [EnvironmentVariable(name: "FINEWINE_FEX_RENDER_PERIOD_100NS", value: "999999"),
                                            EnvironmentVariable(name: "FINEWINE_RAW_MOUSE", value: "1")]
                    let input = DarwinFEXInput(settings: settings) { (512, 44_100) }
                    let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(input)) as? [String: Any])
                    XCTAssertEqual(json.count, 4)
                    XCTAssertEqual(json["rawMouse"] as? Bool, raw)
                    XCTAssertEqual(json["leftOptionIsAlt"] as? Bool, left)
                    XCTAssertEqual(json["rightOptionIsAlt"] as? Bool, right)
                    XCTAssertEqual(json["audioPeriod100ns"] as? Int, 116_100)
                }
            }
        }
    }

    func testDisabledDoesNotQueryOutput() {
        var settings = PrefixSettings()
        settings.matchAudioDevicePeriod = false
        let input = DarwinFEXInput(settings: settings) {
            XCTFail("Audio opt-out must not query the device")
            return (1024, 48_000)
        }
        XCTAssertNil(input.audioPeriod100ns)
    }

    func testDeviceFrameDurationsAreBoundedBeforeIntegerConversion() {
        for rate: Double in [0, -1, .nan, .infinity, .leastNonzeroMagnitude, .greatestFiniteMagnitude] {
            XCTAssertNil(DarwinFEXInput.playbackPeriod(frames: 512, sampleRate: rate))
        }
        for frames: UInt32 in [0, 1, 479, 480, 4801, .max] {
            XCTAssertNil(DarwinFEXInput.playbackPeriod(frames: frames, sampleRate: 48_000))
        }
        XCTAssertEqual(DarwinFEXInput.playbackPeriod(frames: 481, sampleRate: 48_000), 100_208)
        XCTAssertEqual(DarwinFEXInput.playbackPeriod(frames: 512, sampleRate: 48_000), 106_667)
        XCTAssertEqual(DarwinFEXInput.playbackPeriod(frames: 4800, sampleRate: 48_000), 1_000_000)
    }
}

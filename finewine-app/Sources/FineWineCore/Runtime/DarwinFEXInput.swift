// SPDX-License-Identifier: LGPL-2.1-or-later
import CoreAudio

/// WSD consumes the three switches. Only the Obelisk shared playback driver needs
/// the optional duration; never pass an audio device identifier or a settings dictionary.
public struct DarwinFEXInput: Encodable, Equatable, Sendable {
    public let rawMouse: Bool
    public let leftOptionIsAlt: Bool
    public let rightOptionIsAlt: Bool
    public let audioPeriod100ns: Int?

    public init(settings: PrefixSettings) {
        self.init(settings: settings, outputTiming: Self.defaultOutputTiming)
    }

    init(settings: PrefixSettings, outputTiming: () -> (frames: UInt32, sampleRate: Double)?) {
        rawMouse = settings.rawMouse
        leftOptionIsAlt = settings.leftOptionIsAlt
        rightOptionIsAlt = settings.rightOptionIsAlt
        audioPeriod100ns = settings.matchAudioDevicePeriod ? outputTiming().flatMap {
            Self.playbackPeriod(frames: $0.frames, sampleRate: $0.sampleRate)
        } : nil
    }

    /// Obelisk already defaults to 10 ms. Limit the hint to its normal 100 ms ring
    /// horizon, and convert device frames to time, not to the game's frame count.
    static func playbackPeriod(frames: UInt32, sampleRate: Double) -> Int? {
        guard frames > 0, sampleRate.isFinite, sampleRate > 0 else { return nil }
        let ticks = (Double(frames) * 10_000_000 / sampleRate).rounded()
        guard ticks > 100_000, ticks <= 1_000_000 else { return nil }
        return Int(ticks)
    }

    // A read-only snapshot for this launch, not a listener or a request to resize the device.
    private static func defaultOutputTiming() -> (frames: UInt32, sampleRate: Double)? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var device = AudioDeviceID(kAudioObjectUnknown)
        var frames: UInt32 = 0
        var rate: Float64 = 0
        var current = AudioDeviceID(kAudioObjectUnknown)
        guard read(system, kAudioHardwarePropertyDefaultOutputDevice, into: &device),
              device != kAudioObjectUnknown,
              read(device, kAudioDevicePropertyBufferFrameSize, into: &frames),
              read(device, kAudioDevicePropertyNominalSampleRate, into: &rate),
              read(system, kAudioHardwarePropertyDefaultOutputDevice, into: &current),
              current == device else { return nil }
        return (frames, rate)
    }

    private static func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                into value: inout T) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutableBytes(of: &value) { bytes in
            guard let base = bytes.baseAddress else { return false }
            return AudioObjectGetPropertyData(object, &address, 0, nil, &size, base) == noErr && size == bytes.count
        }
    }
}

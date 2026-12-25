import Foundation

/// Keeps a launch log (`PrefixService.logFile`) from filling the disk. It takes everything the
/// programs of a launch print, and one that prints an error in a loop writes hundreds of
/// gigabytes in a few hours. App-wide, 100 MiB unless the user changes it.
public struct LaunchLogLimit: Sendable {
    public static let sizeKey = "LaunchLogLimitMiB"
    public static let unlimitedKey = "LaunchLogsUnlimited"
    public static let defaultMiB = 100
    public static let allowedMiB = 1...(1 << 20)

    let bytes: Int

    /// The user's limit, nil when they chose none.
    public init?(defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: Self.unlimitedKey) else { return nil }
        let mib = defaults.object(forKey: Self.sizeKey) as? Int ?? Self.defaultMiB
        bytes = min(max(mib, Self.allowedMiB.lowerBound), Self.allowedMiB.upperBound) << 20
    }

    init(bytes: Int) { self.bytes = bytes }

    /// Shortens every launch log in `logs` that is over the limit, also ones being written.
    public func apply(to logs: URL) {
        let fm = FileManager.default
        for folder in (try? fm.contentsOfDirectory(at: logs, includingPropertiesForKeys: nil)) ?? [] {
            for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where LogCollector.isLaunchLogName(name) {
                try? shorten(folder.appendingPathComponent(name))
            }
        }
    }

    /// Keeps the first half of the limit, which has the drivers and the first errors, and a
    /// tenth of it from the end, which has what came before a crash. In place: the programs
    /// writing the log have it open, and would go on writing to a file that was replaced.
    private func shorten(_ log: URL) throws {
        let fd = open(log.path, O_RDWR | O_APPEND | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let end = try file.seekToEnd()
        guard end > UInt64(bytes) else { return }
        try file.seek(toOffset: end - UInt64(bytes / 10))
        let tail = try file.read(upToCount: bytes / 10) ?? Data()
        try file.truncate(atOffset: UInt64(bytes / 2))
        try file.write(contentsOf: Data("\nFineWine: this log passed its size limit, so its middle was removed here\n".utf8) + tail)
    }
}

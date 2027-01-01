import Foundation

/// Moving prefixes between this Mac and drives, and snapshots: the parts that need Wine
/// stopped and shortcuts kept right.
extension PrefixService {
    /// A prefix's files can only be copied whole while nothing in it runs: Wine keeps the
    /// registry in memory and writes it out when the prefix shuts down. Programs that are
    /// still open stop the work; Wine's own background processes, which linger a few seconds
    /// after the last program closes, are ended.
    func prepareForCopy(_ prefix: Prefix, requireIdle: Bool = true) throws {
        // Check after the warm-up gate has drained, before looking up or stopping any process.
        // Deletion and duplication share the identity check but have their own shutdown policy.
        try prefixes.requireDirectoryOperation(prefix)
        guard let stored = prefixes.load(directory: prefix.directory), stored.id == prefix.id,
              stored.metadata.runtimeID == prefix.metadata.runtimeID,
              stored.metadata.runnerTarget == prefix.metadata.runnerTarget else {
            throw FineWineError(tr("error.destination_unavailable"))
        }
        guard requireIdle else { return }
        let names = runningProgramNames(in: prefix)
        guard names.isEmpty else {
            throw FineWineError(tr("move.err_running", prefix.name, names.joined(separator: ", ")))
        }
        if let plan = try? planner(for: prefix).killPlan() { _ = try? runner.run(plan) }
        var waited = 0
        while !findProcesses(prefix.directory).isEmpty, waited < 30 {
            Thread.sleep(forTimeInterval: 0.1)
            waited += 1
        }
        guard findProcesses(prefix.directory).isEmpty else {
            throw FineWineError(tr("move.err_running", prefix.name, "Wine"))
        }
    }

    public func movePrefix(_ prefix: Prefix, to place: PrefixPlace, progress: CopyProgress = CopyProgress()) throws -> Prefix {
        wineAheadGate.hold(prefix.id)
        defer { wineAheadGate.release(prefix.id) }
        if !prefix.isFEXMetadataPrefix { try prepareForCopy(prefix) }
        return try prefixes.move(prefix, to: place, progress: progress)
    }

    public func takeSnapshot(of prefix: Prefix, note: String = "", on place: PrefixPlace? = nil,
                             progress: CopyProgress = CopyProgress()) throws -> PrefixSnapshot {
        wineAheadGate.hold(prefix.id)
        defer { wineAheadGate.release(prefix.id) }
        if !prefix.isFEXMetadataPrefix { try prepareForCopy(prefix) }
        return try prefixes.takeSnapshot(of: prefix, note: note, on: place, progress: progress)
    }

    /// Puts the prefix back the way the snapshot has it. With `keepingCurrent`, the prefix as
    /// it is now is saved as a snapshot first (next to the one restored), so the restore can be
    /// undone. Shortcut apps follow the programs: a program that comes back keeps its shortcut,
    /// and the shortcut of one that is gone is removed.
    public func restoreSnapshot(_ snapshot: PrefixSnapshot, over prefix: Prefix, keepingCurrent: Bool,
                                progress: CopyProgress = CopyProgress(),
                                stage: (@Sendable (String) -> Void)? = nil) throws -> (prefix: Prefix, kept: PrefixSnapshot?) {
        wineAheadGate.hold(prefix.id)
        defer { wineAheadGate.release(prefix.id) }
        // Validate the actual backup, not just its listing, before stopping Wine or saving a rollback copy.
        guard snapshot.prefixID == prefix.id else { throw FineWineError(tr("snapshot.err_other_prefix")) }
        if prefix.isFEXMetadataPrefix {
            // Keep both the undo copy and replacement under one nonblocking runner lock.
            // Resolve shortcut paths locally, never from a portable backup.
            let existing = shortcuts.list().filter { $0.prefixID == prefix.id }
            let result = try prefixes.longOperation {
                try prefixes.restoreFEXSnapshot(snapshot, over: prefix, keepingCurrent: keepingCurrent,
                                                 progress: progress, stage: stage) { programID in
                    existing.first { $0.programID == programID }?.url.path
                }
            }
            let live = Set(result.prefix.metadata.programs.map(\.id))
            for shortcut in existing where !live.contains(shortcut.programID) {
                try? shortcuts.remove(programID: shortcut.programID)
            }
            return result
        }
        let saved = try prefixes.restorablePrefix(in: snapshot)
        guard saved.id == prefix.id, !saved.isFEXMetadataPrefix else {
            throw FineWineError(tr("snapshot.err_other_prefix"))
        }
        try prepareForCopy(prefix)
        var kept: PrefixSnapshot?
        if keepingCurrent {
            stage?(tr("snapshot.stage_keeping"))
            let place = prefixes.snapshotsFolder(for: snapshot.place) == nil ? prefix.place : snapshot.place
            kept = try prefixes.takeSnapshot(of: prefix, note: tr("snapshot.note_before_restore"), on: place,
                                             progress: CopyProgress())
        }
        stage?(tr("snapshot.stage_restoring"))
        var restored = try prefixes.restore(snapshot, over: prefix, progress: progress)
        let programIDs = Set(restored.metadata.programs.map(\.id))
        var shortcutOf: [UUID: String] = [:]
        for shortcut in shortcuts.list() where shortcut.prefixID == prefix.id {
            if programIDs.contains(shortcut.programID) {
                shortcutOf[shortcut.programID] = shortcut.url.path
            } else {
                try? shortcuts.remove(programID: shortcut.programID)
            }
        }
        for index in restored.metadata.programs.indices {
            restored.metadata.programs[index].shortcutPath = shortcutOf[restored.metadata.programs[index].id]
        }
        try prefixes.save(restored)
        return (restored, kept)
    }
}

/// Keeps Wine from being started ahead of time (`PrefixService.startWineAhead`) in a prefix
/// whose files are being copied, moved or deleted, or that is about to run a logged launch.
/// A start already under way finishes before the holder can proceed; new ones do nothing.
final class WineAheadGate: @unchecked Sendable {
    /// Taken for a whole start; a holder waits on it before working in the prefix.
    private let serial = NSLock()
    private let state = NSLock()
    private var held: [UUID: Int] = [:]

    func reserve(_ id: UUID) {
        state.lock(); held[id, default: 0] += 1; state.unlock()
    }

    func finishInFlightStart() {
        serial.lock(); serial.unlock()
    }

    func hold(_ id: UUID) {
        reserve(id)
        finishInFlightStart()
    }

    func release(_ id: UUID) {
        state.lock()
        if let n = held[id] { held[id] = n > 1 ? n - 1 : nil }
        state.unlock()
    }

    func isHeld(_ id: UUID) -> Bool {
        state.lock(); defer { state.unlock() }
        return held[id] != nil
    }

    /// Runs `body` unless the prefix is held; nil when it is.
    func whileNotHeld<T>(_ id: UUID, _ body: () throws -> T) rethrows -> T? {
        guard !isHeld(id) else { return nil }
        serial.lock(); defer { serial.unlock() }
        guard !isHeld(id) else { return nil }
        return try body()
    }
}

import AppKit
import CryptoKit
import Foundation
import FineWineCore

/// A place a prefix or snapshot can go: this Mac, a drive FineWine knows that is plugged in,
/// or a plugged-in drive it hasn't used yet (made ready when chosen).
struct PlaceChoice: Identifiable, Hashable {
    /// "" for this Mac, else the volume UUID: the same tags the drive pickers use.
    let id: String
    let name: String
    let symbol: String
    let freeBytes: Int64?
}

extension Prefix {
    /// A missing or unknown FEX target must not fall back to a directory copy.
    var supportsSnapshots: Bool { !isFEXMetadataPrefix || FEXProgramDraft.supports(metadata) }

    func idleSnapshotTarget(current: Prefix?, busy: Bool, running: Bool) -> Prefix? {
        guard !busy, !running, let current, current.supportsSnapshots,
              OpenedFilePresenter.sameTarget(self, current), current.place == place else { return nil }
        return current
    }
}

/// Use Core's listing, not the currently installed runtime or a probe of the guest files.
enum SnapshotKind {
    case directory, fex, incompleteFEX

    init(_ snapshot: PrefixSnapshot) {
        if snapshot.isFEXMetadataOnly { self = .incompleteFEX }
        else { self = snapshot.isFEXSnapshot ? .fex : .directory }
    }

    /// An offline or deleted prefix has no destination to match; its snapshot must still be complete.
    func matches(_ prefix: Prefix?) -> Bool {
        guard self != .incompleteFEX else { return false }
        guard let prefix else { return true }
        return prefix.supportsSnapshots && prefix.isFEXMetadataPrefix == (self == .fex)
    }

    /// A directory snapshot can still be restored as a separate prefix while Wine runs.
    func allowsActions(for source: Prefix?, busy: Bool, running: Bool) -> Bool {
        !busy && matches(source) && !(self == .fex && running)
    }
}

extension PrefixSnapshot {
    /// Finder copies keep snapshot.json's UUID. Rows and cancellable copies belong to
    /// one particular folder, not to every copy of that snapshot on other volumes.
    var copyKey: UUID {
        // A replacement volume can also occupy the same mount path after a disconnect.
        let volume = if case .drive(let uuid) = place { uuid } else { "" }
        let digest = SHA256.hash(data: Data("\(id.uuidString)\0\(volume)\0\(directory.absoluteString)".utf8))
        return UUID(uuid: digest.withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) })
    }
}

/// Only the live listing represents an overwrite target. Remembered drive entries
/// explain why the prefix is unavailable, but must not hide a reachable backup.
struct SnapshotRecoverySections {
    struct Offline {
        let snapshot: PrefixSnapshot
        let driveName: String
    }

    private(set) var offline: [Offline] = []
    private(set) var orphaned: [PrefixSnapshot] = []

    init(snapshots: [PrefixSnapshot], prefixes: [Prefix], disconnected: [(drive: PrefixDrive, prefix: KnownPrefix)]) {
        let live = Set(prefixes.map(\.id))
        let away = Dictionary(disconnected.map { ($0.prefix.id, $0.drive.name) }, uniquingKeysWith: { first, _ in first })
        for snapshot in snapshots where !live.contains(snapshot.prefixID) {
            if let drive = away[snapshot.prefixID] {
                offline.append(Offline(snapshot: snapshot, driveName: drive))
            } else {
                orphaned.append(snapshot)
            }
        }
    }
}

extension AppModel {
    // MARK: Places

    /// This Mac, then every plugged-in drive that can hold prefixes, by name.
    func placeChoices() -> [PlaceChoice] {
        let mac = service.prefixes.drives.volumes.volume(containing: service.paths.root)
        var out = [PlaceChoice(id: "", name: tr("drive.this_mac"), symbol: "desktopcomputer", freeBytes: mac?.availableBytes)]
        for entry in candidateVolumes() where entry.problem == nil {
            guard let uuid = entry.volume.uuid else { continue }
            out.append(PlaceChoice(id: uuid, name: entry.volume.name, symbol: "externaldrive",
                                   freeBytes: entry.volume.availableBytes))
        }
        return out
    }

    func choiceID(_ place: PrefixPlace) -> String {
        if case .drive(let uuid) = place { return uuid }
        return ""
    }

    /// The place a choice stands for. A drive not used yet is made ready first
    /// (`FineWine/Prefixes` on it) and remembered. Nil if that fails (the user is told).
    func resolve(_ choiceID: String) -> PrefixPlace? {
        if choiceID.isEmpty { return .thisMac }
        if drives.contains(where: { $0.uuid == choiceID }) { return .drive(choiceID) }
        guard let volume = candidateVolumes().first(where: { $0.volume.uuid == choiceID })?.volume else { return nil }
        return useDrive(volume)
    }

    // MARK: Copies

    /// Runs a long copy off the main thread: the prefix is marked busy with a percentage, the
    /// status window follows it, and the copy can be cancelled (`cancelCopy`). A cancel is not
    /// an error; anything else is shown.
    func copyWork<T: Sendable>(on key: UUID, title: String, _ status: String, failure: String,
                               _ body: @escaping @Sendable (PrefixService, CopyProgress, @escaping @Sendable (String) -> Void) throws -> T) async -> T? {
        guard busy[key] == nil, copies[key] == nil else { return nil }
        let progress = CopyProgress()
        copies[key] = progress
        busy[key] = status
        let token = StatusSplash.shared.show(title: title, message: status)
        let stage = StageBox(status)
        let ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(400))
                guard let self, self.copies[key] === progress else { return }
                let text = Self.progressText(stage.value, progress)
                self.busy[key] = text
                StatusSplash.shared.update(token, message: text)
            }
        }
        defer {
            ticker.cancel()
            copies[key] = nil
            busy[key] = nil
            StatusSplash.shared.hide(token)
        }
        let service = UncheckedBox(service)
        do {
            return try await Task.detached(priority: .userInitiated) {
                try body(service.value, progress) { stage.value = $0 }
            }.value
        } catch let error as FineWineError where error.message == FolderCopy.cancelledMessage {
            return nil
        } catch {
            show(error, title: failure)
            return nil
        }
    }

    static func progressText(_ status: String, _ progress: CopyProgress) -> String {
        let stage = progress.stage
        let label = stage.isVerifying ? tr("snapshot.status_verifying") : status
        guard let fraction = stage.fraction else { return label }
        let format = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        return tr("copy.progress", label, Int((fraction * 100).rounded(.down)),
                  format(stage.completedBytes), format(stage.totalBytes))
    }

    /// Stops a copy under way. What was copied so far is removed; the original is untouched.
    func cancelCopy(_ key: UUID) { copies[key]?.cancel() }

    // MARK: CrossOver bottles

    /// Makes a prefix from a copy of a CrossOver bottle. `key` is what the copy runs under:
    /// its progress is `busy[key]`, and `cancelCopy(key)` stops it.
    func importBottle(_ bottle: CrossOverBottle, name: String, runtime: WineRuntime, place: PrefixPlace, key: UUID) async -> Bool {
        let appearance = currentAppearance
        let made = await copyWork(on: key, title: name, tr("bottle.stage_copying"),
                                  failure: tr("bottle.err_title"), { service, progress, stage in
            try service.importBottle(bottle, name: name, runtime: runtime, place: place, appearance: appearance,
                                     progress: progress, stage: stage)
        })
        reload()
        if let made { selection = made.id }
        return made != nil
    }

    // MARK: Moving

    func canMove(_ prefix: Prefix) -> Bool {
        guard !isRunning(prefix), busy[prefix.id] == nil, copies[prefix.id] == nil else { return false }
        return !prefix.isFEXMetadataPrefix || (FEXProgramDraft.supports(prefix.metadata) && runtime(for: prefix)?.isRunner == true)
    }

    /// Moves a prefix to this Mac or a drive (see `PlaceChoice`). The runner
    /// receipt is checked off the UI thread, again at the point of use.
    func move(_ prefix: Prefix, toChoice choiceID: String) async {
        guard canMove(prefix), let current = self.prefix(prefix.id),
              OpenedFilePresenter.sameTarget(prefix, current), current.metadata == prefix.metadata else { return }
        let runtime = runtime(for: current)
        guard let place = resolve(choiceID) else { return }
        let destination = placeName(place)
        guard await copyWork(on: prefix.id, title: prefix.name, tr("move.status", destination),
                             failure: tr("move.err_title", prefix.name), { service, progress, _ in
            if prefix.isFEXMetadataPrefix {
                guard let hello = runtime?.runnerHello, hello.isDarwinFEX, hello.has("fex.move-prefix.v1") else {
                    throw FineWineError(tr("error.destination_unavailable"))
                }
            }
            return try service.movePrefix(prefix, to: place, progress: progress)
        }) != nil else { return reload() }
        if prefix.isFEXMetadataPrefix {
            // The local Downloads grant must not come back on a subsequent round trip.
            var privateCopy = prefix
            privateCopy.metadata.settings.keepFEXDownloadsInPrefix = true
            DarwinFEXDownloads.recordChoice(in: privateCopy)
            restoreRevisions[prefix.id, default: 0] += 1
        }
        reload()
        selection = prefix.id
    }

    // MARK: Snapshots

    private func snapshotTarget(_ prefix: Prefix) -> Prefix? {
        prefix.idleSnapshotTarget(current: self.prefix(prefix.id), busy: busy[prefix.id] != nil || copies[prefix.id] != nil,
                                  running: isRunning(prefix))
    }

    func canTakeSnapshot(_ prefix: Prefix) -> Bool { snapshotTarget(prefix) != nil }

    func snapshots(of prefix: Prefix) -> [PrefixSnapshot] {
        snapshots.filter { $0.prefixID == prefix.id && ($0.isFEXMetadataOnly || SnapshotKind($0).matches(prefix)) }
    }

    var snapshotRecovery: SnapshotRecoverySections {
        SnapshotRecoverySections(snapshots: snapshots, prefixes: prefixes, disconnected: disconnectedPrefixes)
    }

    func canUseSnapshot(_ snapshot: PrefixSnapshot) -> Bool {
        let source = prefix(snapshot.prefixID)
        let key = snapshot.copyKey
        let inUse = busy[key] != nil || copies[key] != nil || busy[snapshot.prefixID] != nil
        return SnapshotKind(snapshot).allowsActions(for: source, busy: inUse, running: source.map(isRunning) ?? false)
    }

    /// Modal panels run a nested event loop. Recheck the actual listing after confirmation.
    private func currentSnapshot(_ snapshot: PrefixSnapshot) -> Bool {
        canUseSnapshot(snapshot) && snapshots.contains(snapshot)
    }

    private func restoreTarget(_ snapshot: PrefixSnapshot, over prefix: Prefix) -> Prefix? {
        guard snapshot.prefixID == prefix.id, currentSnapshot(snapshot) else { return nil }
        return snapshotTarget(prefix)
    }

    @discardableResult
    func takeSnapshot(of prefix: Prefix, note: String = "", onChoice choiceID: String? = nil) async -> PrefixSnapshot? {
        guard canTakeSnapshot(prefix) else { return nil }
        var place: PrefixPlace?
        if let choiceID {
            guard let resolved = resolve(choiceID) else { return nil }
            place = resolved
        }
        // Preparing a new destination can reload the drives and change the listed target.
        guard let prefix = snapshotTarget(prefix) else { return nil }
        let destination = place
        let taken = await copyWork(on: prefix.id, title: prefix.name, tr("snapshot.status_taking"),
                                   failure: tr("snapshot.err_take_title"), { service, progress, _ in
            try service.takeSnapshot(of: prefix, note: note, on: destination, progress: progress)
        })
        reload()
        if let taken, let token = StatusSplash.shared.show(title: tr("snapshot.taken_title", prefix.name),
                                                           message: tr("snapshot.taken_msg", placeName(taken.place))) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { StatusSplash.shared.hide(token) }
        }
        return taken
    }

    /// Asks, then puts the prefix back the way the snapshot has it.
    func restore(_ snapshot: PrefixSnapshot, over prefix: Prefix) async {
        guard let current = restoreTarget(snapshot, over: prefix),
              let keepCurrent = Panels.confirmRestore(prefix: current.name, snapshot: snapshot),
              let prefix = restoreTarget(snapshot, over: current) else { return }
        let status = tr(keepCurrent ? "snapshot.stage_keeping" : "snapshot.stage_restoring")
        let restored = await copyWork(on: prefix.id, title: prefix.name, status,
                                      failure: tr("snapshot.err_restore_title"), { service, progress, stage in
            try service.restoreSnapshot(snapshot, over: prefix, keepingCurrent: keepCurrent, progress: progress, stage: stage)
        })
        // The undo snapshot may have been saved even if the replacement was cancelled.
        reload()
        guard let restored else { return }
        running[prefix.id] = nil
        alive.remove(prefix.id)
        restoreRevisions[prefix.id, default: 0] += 1
        selection = restored.prefix.id
        refreshAlive()
    }

    /// Makes a new prefix from a snapshot, named after the snapshot's prefix.
    func restoreAsNew(_ snapshot: PrefixSnapshot) async {
        guard currentSnapshot(snapshot) else { return }
        let taken = Set(prefixes.map { $0.name.lowercased() } + drives.flatMap(\.prefixes).map { $0.name.lowercased() })
        var name = tr("snapshot.restored_name", snapshot.prefixName)
        var counter = 2
        while taken.contains(name.lowercased()) {
            name = tr("snapshot.restored_name", snapshot.prefixName) + " \(counter)"
            counter += 1
        }
        if snapshot.isFEXSnapshot {
            guard let entered = Panels.askForName(title: tr("snapshot.restore_new"), current: name,
                                                  action: tr("snapshot.restore_new"), allowUnchanged: true,
                                                  message: tr("snapshot.fex_restore_new")),
                  currentSnapshot(snapshot) else { return }
            name = entered
        }
        let chosen = name
        // A live FEX prefix has a cancellable header. Other copies use their own row.
        let key = snapshot.isFEXSnapshot ? prefix(snapshot.prefixID)?.id ?? snapshot.copyKey : snapshot.copyKey
        let made = await copyWork(on: key, title: chosen, tr("snapshot.status_restoring_new"),
                                  failure: tr("snapshot.err_restore_title"), { service, progress, _ in
            try service.prefixes.restoreAsNew(snapshot, name: chosen, progress: progress)
        })
        reload()
        if let made {
            selection = made.id
            refreshAlive()
        }
    }

    func deleteSnapshot(_ snapshot: PrefixSnapshot) {
        guard currentSnapshot(snapshot) else { return }
        let described = snapshot.createdAt.formatted(date: .abbreviated, time: .shortened)
        guard Panels.confirm(title: tr("snapshot.delete_confirm_title", described),
                             message: tr("snapshot.delete_confirm_msg"),
                             action: tr("app.delete")), currentSnapshot(snapshot) else { return }
        do { try service.prefixes.deleteSnapshot(snapshot) } catch { show(error, title: tr("snapshot.err_delete_title")) }
        reload()
    }
}

/// The step a copy is at, set from the worker thread and read for the status line.
final class StageBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String
    init(_ value: String) { stored = value }
    var value: String {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

extension Panels {
    /// Asks before a restore. Nil when cancelled; otherwise whether to snapshot the prefix as
    /// it is now first (on unless unticked).
    @MainActor static func confirmRestore(prefix: String, snapshot: PrefixSnapshot) -> Bool? {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = tr("snapshot.restore_confirm_title", prefix,
                               snapshot.createdAt.formatted(date: .abbreviated, time: .shortened))
        alert.informativeText = tr("snapshot.restore_confirm_msg")
        if snapshot.isFEXSnapshot { alert.informativeText += "\n\n" + tr("snapshot.fex_detail") }
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = tr("snapshot.keep_current")
        alert.suppressionButton?.state = .on
        alert.addButton(withTitle: tr("snapshot.restore")).hasDestructiveAction = true
        alert.addButton(withTitle: tr("app.cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return alert.suppressionButton?.state == .on
    }
}

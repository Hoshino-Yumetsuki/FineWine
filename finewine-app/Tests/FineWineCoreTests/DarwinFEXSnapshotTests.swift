// SPDX-License-Identifier: LGPL-2.1-or-later
import XCTest
@testable import FineWineCore

/// Both the app's listing and the runner's HOME live under one disposable directory.
final class DarwinFEXSnapshotTests: XCTestCase {
    private let box = Sandbox()
    private let fm = FileManager.default
    private lazy var store = PrefixStore(paths: box.paths, volumes: FakeVolumes())
    private var states: DarwinFEXShaderCaches!
    private var source: Prefix!
    private var root: URL { box.root.appendingPathComponent(DarwinFEXShaderCaches.statePath) }
    private func state(_ prefix: Prefix) -> URL { root.appendingPathComponent(prefix.id.uuidString.lowercased()) }
    private var state: URL { state(source) }
    private var guest: URL { state.appendingPathComponent("home/prefix") }
    private var files: DarwinFEXGameFiles { DarwinFEXGameFiles(environment: [:], home: box.root, isolated: false) }
    private let savePath = "home/prefix/drive_c/游戏/slot.sav"
    private let save = Data(repeating: 0xAB, count: 32_768)
    private let later = Data("after snapshot".utf8)
    private let initial = Data("Mode=1\r\n".utf8)
    private let edited = Data("Mode=2\r\n".utf8)
    private let icons = ["fex-program-icons/saved.png", "runner-icons/probe.png"]
    private let userHive = #"""
    WINE REGISTRY Version 2
    [Software\\Wine]
    "Version"="win10"
    """#
    private let systemHive = #"""
    WINE REGISTRY Version 2
    [Software\\Microsoft\\Windows NT\\CurrentVersion]
    "CurrentBuild"="19045"
    """#

    override func setUpWithError() throws {
        states = try DarwinFEXShaderCaches(environment: [:], home: box.root, isolated: false)
        store.fexSnapshotStates = states
        store.fexCreationVolume = DarwinFEXCreationVolume(environment: [:], home: box.root, isolated: false,
                                                           capacity: { _ in .max })
        var prefix = try store.create(name: "Original", runtimeID: RuntimeStore.fexRunnerID)
        prefix.metadata.runnerTarget = RuntimeStore.fexTarget
        prefix.metadata.settings.dpi = 144
        prefix.metadata.appliedSettings = prefix.metadata.settings
        prefix.metadata.tagIDs = [UUID()]
        prefix.metadata.steamAppID = "42"
        prefix.metadata.programs = [
            Program(name: "Game", windowsPath: #"C:\游戏\Game.exe"#, arguments: ["-window"],
                    shortcutPath: box.paths.shortcuts.appendingPathComponent("Game.app").path),
            Program(name: "Probe", windowsPath: "", shortcutPath: box.paths.shortcuts.appendingPathComponent("Probe.app").path,
                    runnerKey: "probe")
        ]
        try store.save(prefix)
        source = prefix
        for icon in icons { box.write(icon, to: prefix.directory.appendingPathComponent(icon)) }
        let owner = state.appendingPathComponent("runner.owner")
        box.write(prefix.directory.path, to: owner)
        for folder in [root, state] { try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: owner.path)
        for file in [".finewine-ready", ".update-timestamp", "drive_c/windows/system32/kernel32.dll"] {
            box.write(file, to: guest.appendingPathComponent(file))
        }
        let devices = guest.appendingPathComponent("dosdevices")
        try fm.createDirectory(at: devices, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: devices.appendingPathComponent("c:").path, withDestinationPath: "../drive_c")
        try fm.createSymbolicLink(atPath: devices.appendingPathComponent("z:").path, withDestinationPath: "/")
        box.write(userHive, to: guest.appendingPathComponent("user.reg"))
        box.write(systemHive, to: guest.appendingPathComponent("system.reg"))
        box.write(save, to: state.appendingPathComponent(savePath))
        box.write(initial, to: guest.appendingPathComponent("drive_c/users/user/Documents/My Games/示例/video.ini"))
        box.write("private", to: state.appendingPathComponent("home/.config/game.ini"))
        box.write("cache", to: state.appendingPathComponent("dxmt-cache/cache"))
        box.write("request", to: state.appendingPathComponent("request-other/input.exe"))
    }

    private func openConfig(in prefix: Prefix) throws -> DarwinFEXGameFiles.Snapshot {
        let rows = try files.scan(.documents, in: prefix).flatMap(\.files)
        let file = try XCTUnwrap(rows.first { $0.url.lastPathComponent == "video.ini" })
        return try files.open(file, in: prefix)
    }

    // Make the grant visible to the ordinary isShared(in:) check without writing the app's defaults.
    private func shareDownloads() throws -> (Prefix, UserDefaults) {
        let suite = "FineWineTests.Downloads.\(source.id.uuidString)"
        let choices = try XCTUnwrap(UserDefaults(suiteName: suite))
        var shared = source!
        shared.metadata.settings.keepFEXDownloadsInPrefix = false
        shared.metadata.appliedSettings = shared.metadata.settings
        try store.save(shared)
        DarwinFEXDownloads.recordChoice(in: shared, defaults: choices)
        UserDefaults.standard.addSuite(named: suite)
        addTeardownBlock {
            UserDefaults.standard.removeSuite(named: suite)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        XCTAssertTrue(DarwinFEXDownloads.isShared(in: shared))
        return (shared, choices)
    }

    private func assertPayload(_ fex: URL, metadata: URL) throws {
        XCTAssertEqual(try Data(contentsOf: fex.appendingPathComponent(savePath)), save)
        XCTAssertEqual(try Data(contentsOf: fex.appendingPathComponent("home/.config/game.ini")), Data("private".utf8))
        let wine = fex.appendingPathComponent("home/prefix")
        XCTAssertEqual(try Data(contentsOf: wine.appendingPathComponent("user.reg")), Data(userHive.utf8))
        XCTAssertEqual(try Data(contentsOf: wine.appendingPathComponent("system.reg")), Data(systemHive.utf8))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: wine.appendingPathComponent("dosdevices/c:").path), "../drive_c")
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: wine.appendingPathComponent("dosdevices/z:").path), "/")
        for icon in icons { XCTAssertEqual(try Data(contentsOf: metadata.appendingPathComponent(icon)), Data(icon.utf8)) }
        XCTAssertFalse(fm.fileExists(atPath: metadata.appendingPathComponent("drive_c").path))
    }

    private func assertRestored(_ prefix: Prefix) throws {
        XCTAssertEqual(store.load(directory: prefix.directory), prefix)
        XCTAssertFalse(fm.fileExists(atPath: prefix.directory.appendingPathComponent(".finewine-snapshot").path))
        XCTAssertEqual(try Data(contentsOf: state(prefix).appendingPathComponent("runner.owner")), Data(prefix.directory.path.utf8))
        try assertPayload(state(prefix), metadata: prefix.directory)
        let registry = try XCTUnwrap(DarwinFEXRegistrySnapshot.read(for: prefix, caches: states))
        XCTAssertEqual(registry.windowsVersion, "win10")
        XCTAssertEqual(registry.windowsBuild, "19045")
    }

    func testSnapshotListsBothRootsButNotOwnerRequestsOrCaches() throws {
        _ = try files.save(edited, replacing: openConfig(in: source), in: source)
        var stale = source!
        stale.metadata.programs = []
        let snapshot = try store.takeSnapshot(of: stale, note: "  before update  ")
        XCTAssertTrue(snapshot.isFEXSnapshot)
        XCTAssertFalse(snapshot.isFEXMetadataOnly)
        XCTAssertEqual(store.snapshots().map(\.id), [snapshot.id])
        let listed = try XCTUnwrap(store.snapshots(of: source.id).first)
        XCTAssertTrue(listed.isFEXSnapshot)
        XCTAssertFalse(listed.isFEXMetadataOnly)
        XCTAssertEqual(listed.note, "before update")
        XCTAssertEqual(listed.prefixName, source.name)
        XCTAssertGreaterThanOrEqual(listed.bytes, Int64(save.count))
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: listed.directory.path)), ["snapshot.json", "Prefix", "FEX"])
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: listed.contents.path)),
                       [".finewine-snapshot", "finewine.json", "fex-program-icons", "runner-icons"])
        let fex = listed.directory.appendingPathComponent("FEX")
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: fex.path)), ["home", ".finewine-backups", "manifest.json"])
        try assertPayload(fex, metadata: listed.contents)
        let saved = try store.restorablePrefix(in: listed)
        XCTAssertEqual(saved.directory.path, listed.contents.path)
        XCTAssertEqual(saved.id, source.id)
        let portablePrograms = source.metadata.programs.map { program in
            var portable = program
            portable.shortcutPath = nil
            return portable
        }
        XCTAssertEqual(saved.metadata.programs, portablePrograms)
        XCTAssertEqual(store.load(directory: listed.contents)?.metadata.programs, portablePrograms)
        XCTAssertEqual(store.list(), [source])
    }

    func testSnapshotDuplicateAndRestoreDoNotTraverseLiveMesaCache() throws {
        let mesa = "home/.cache/mesa", other = "home/.cache/game/slot.sav"
        box.write(save, to: state.appendingPathComponent(other))
        let before = try store.takeSnapshot(of: source)
        let shader = state.appendingPathComponent(mesa + "/mesa_shader_cache/index")
        box.write("compiled", to: shader)
        try fm.createSymbolicLink(atPath: state.appendingPathComponent(mesa + "/stale").path, withDestinationPath: "missing")

        let snapshot = try store.takeSnapshot(of: source)
        XCTAssertEqual(snapshot.bytes, before.bytes)
        let duplicate = try store.duplicateFEX(source, as: "Copy", using: DarwinFEXDuplicate(states: states))
        let new = try store.restoreAsNew(snapshot, name: "Restored")
        XCTAssertEqual(try Data(contentsOf: shader), Data("compiled".utf8))
        let restored = try store.restore(snapshot, over: source)
        for root in [snapshot.directory.appendingPathComponent("FEX"), state(duplicate), state(new), state(restored)] {
            XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(mesa).path))
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(other)), save)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(savePath)), save)
        }
    }

    func testRestoreRejectsEvenAnEmptyUnrecordedMesaDirectory() throws {
        box.write("keep", to: state.appendingPathComponent("home/.cache/other"))
        let snapshot = try snapshotBeforeChanges()
        let added = snapshot.directory.appendingPathComponent("FEX/home/.cache/mesa")
        try fm.createDirectory(at: added, withIntermediateDirectories: false)
        try assertCannotRestore(snapshot)
    }

    func testVersionOneSnapshotStillVerifiesAndRestoresRecordedMesaCache() throws {
        // Recreate a pre-exclusion payload without changing the byte counts or snapshot header.
        let index = "home/.cache/mesa/mesa_shader_cache/index"
        box.write("compiled", to: state.appendingPathComponent("home/.cache/old/mesa_shader_cache/index"))
        let snapshot = try snapshotBeforeChanges()
        let archive = try DarwinFEXSnapshot.open(snapshot, store: store)
        let payload = snapshot.directory.appendingPathComponent("FEX"), cache = payload.appendingPathComponent("home/.cache")
        try fm.moveItem(at: cache.appendingPathComponent("old"), to: cache.appendingPathComponent("mesa"))
        let manifest = DarwinFEXSnapshot.Manifest(
            version: 1, snapshotID: snapshot.id, prefixID: source.id,
            metadataDigest: archive.manifest.metadataDigest, sizes: archive.manifest.sizes,
            digests: try archive.trees.fingerprints(progress: CopyProgress(), contents: true))
        try JSONEncoder().encode(manifest).write(to: payload.appendingPathComponent("manifest.json"))

        let file = payload.appendingPathComponent(index)
        try Data("tampered".utf8).write(to: file)
        try assertCannotRestore(snapshot)
        try Data("compiled".utf8).write(to: file)
        let copy = try store.restoreAsNew(snapshot, name: "Legacy")
        XCTAssertEqual(try Data(contentsOf: state(copy).appendingPathComponent(index)), Data("compiled".utf8))
    }

    func testRestoreAsNewRebindsOwnerProgramsAndCommittedEditorHistory() throws {
        let (original, _) = try shareDownloads()
        let before = try files.save(edited, replacing: openConfig(in: original), in: original)
        let backup = try XCTUnwrap(before.backups.first)
        // A pre-swap editor draft names the live inode. Neither copy may promote it to a backup.
        let inode = try XCTUnwrap(before.file.fexIdentity?.inode)
        let draft = backup.url.deletingLastPathComponent().appendingPathComponent("2222222222222222-\(inode)-\(UUID().uuidString).bak")
        box.write("partial", to: draft)
        let snapshot = try store.takeSnapshot(of: original)
        let copy = try store.restoreAsNew(snapshot, name: "Recovered")
        XCTAssertNotEqual(copy.id, original.id)
        XCTAssertNotEqual(copy.directory, original.directory)
        XCTAssertEqual(copy.name, "Recovered")
        XCTAssertNil(copy.metadata.steamAppID)
        XCTAssertTrue(copy.metadata.settings.keepFEXDownloadsInPrefix)
        XCTAssertNotEqual(copy.metadata.appliedSettings?.keepFEXDownloadsInPrefix, false)
        XCTAssertFalse(DarwinFEXDownloads.isShared(in: copy))
        XCTAssertTrue(DarwinFEXDownloads.isShared(in: original))
        let newIDs = Set(copy.metadata.programs.map(\.id))
        XCTAssertEqual(newIDs.count, original.metadata.programs.count)
        XCTAssertTrue(newIDs.isDisjoint(with: original.metadata.programs.map(\.id)))
        for (program, old) in zip(copy.metadata.programs, original.metadata.programs) {
            var expected = old
            expected.id = program.id
            expected.shortcutPath = nil
            XCTAssertEqual(program, expected)
        }
        try assertRestored(copy)
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: state(copy).path)), ["runner.owner", "home", ".finewine-backups"])
        let opened = try openConfig(in: copy)
        XCTAssertEqual(opened.data, edited)
        XCTAssertEqual(opened.backups.map(\.date), [backup.date])
        let copiedBackup = try XCTUnwrap(opened.backups.first)
        XCTAssertTrue(copiedBackup.url.path.hasPrefix(state(copy).appendingPathComponent(".finewine-backups").path + "/"))
        let changed = try files.save(Data("Mode=3\r\n".utf8), replacing: opened, in: copy)
        let rolledBack = try files.restore(copiedBackup, replacing: changed, in: copy)
        XCTAssertEqual(rolledBack.backups.count, 3)
        XCTAssertEqual(try openConfig(in: copy).data, initial)
        try later.write(to: state(copy).appendingPathComponent(savePath))
        try assertPayload(snapshot.directory.appendingPathComponent("FEX"), metadata: snapshot.contents)
        try assertRestored(original)
        XCTAssertEqual(try openConfig(in: original).data, edited)
        XCTAssertEqual(try openConfig(in: original).backups, [backup])
        XCTAssertEqual(try Data(contentsOf: backup.url), initial)
        XCTAssertEqual(try Data(contentsOf: draft), Data("partial".utf8))
    }

    func testRestoreOverStaleSelectionKeepsCurrentNameTagsAndDownloadsGrant() throws {
        let before = try files.save(edited, replacing: openConfig(in: source), in: source)
        let snapshot = try store.takeSnapshot(of: source)
        let (shared, _) = try shareDownloads()
        var current = try store.rename(shared, to: "Renamed")
        current.metadata.tagIDs = [UUID(), UUID()]
        current.metadata.programs = []
        current.metadata.settings.dpi = 192
        try store.save(current)
        _ = try files.save(Data("Mode=3\r\n".utf8), replacing: before, in: current)
        try later.write(to: state.appendingPathComponent(savePath))
        try later.write(to: guest.appendingPathComponent("user.reg"))
        try later.write(to: guest.appendingPathComponent("system.reg"))
        for icon in icons { try fm.removeItem(at: current.directory.appendingPathComponent(icon)) }
        let extra = guest.appendingPathComponent("drive_c/patch.dll")
        box.write("new", to: extra)

        let restored = try store.restore(snapshot, over: source)
        XCTAssertEqual(restored.id, current.id)
        XCTAssertEqual(restored.directory, current.directory)
        XCTAssertEqual(restored.name, current.name)
        XCTAssertEqual(restored.metadata.tagIDs, current.metadata.tagIDs)
        XCTAssertTrue(DarwinFEXDownloads.isShared(in: restored))
        XCTAssertEqual(restored.metadata.settings.dpi, source.metadata.settings.dpi)
        XCTAssertEqual(restored.metadata.programs.map(\.id), source.metadata.programs.map(\.id))
        XCTAssertFalse(fm.fileExists(atPath: extra.path))
        try assertRestored(restored)
        let opened = try openConfig(in: restored)
        XCTAssertEqual(opened.data, edited)
        XCTAssertEqual(opened.backups.map(\.date), before.backups.map(\.date))
        let backup = try XCTUnwrap(opened.backups.first)
        XCTAssertEqual(try files.restore(backup, replacing: opened, in: restored).data, initial)
    }

    func testRestorePreservesBothLocalFolderFieldsRatherThanSnapshotSharingState() throws {
        // Even with a still-valid grant for this path, the common folder list can veto sharing.
        let (shared, _) = try shareDownloads()
        let sharedSnapshot = try store.takeSnapshot(of: shared)
        var privatePrefix = shared
        privatePrefix.metadata.settings.foldersKeptInPrefix = [.documents, .downloads]
        privatePrefix.metadata.appliedSettings = privatePrefix.metadata.settings
        try store.save(privatePrefix)
        let privateSnapshot = try store.takeSnapshot(of: privatePrefix)
        let restored = try store.restore(sharedSnapshot, over: shared)
        XCTAssertFalse(restored.metadata.settings.keepFEXDownloadsInPrefix)
        XCTAssertTrue(restored.metadata.settings.keepsFEXDownloadsPrivate)
        XCTAssertEqual(restored.metadata.appliedSettings?.foldersKeptInPrefix, [.documents, .downloads])
        XCTAssertFalse(DarwinFEXDownloads.isShared(in: restored))

        try store.save(shared)
        let stillShared = try store.restore(privateSnapshot, over: restored)
        XCTAssertFalse(stillShared.metadata.settings.keepsFEXDownloadsPrivate)
        XCTAssertEqual(stillShared.metadata.appliedSettings?.keepsFEXDownloadsPrivate, false)
        XCTAssertTrue(DarwinFEXDownloads.isShared(in: stillShared))
    }

    func testSnapshotCannotReinstateRevokedDownloadsSharing() throws {
        let (shared, choices) = try shareDownloads()
        let snapshot = try store.takeSnapshot(of: shared)
        try store.save(source) // The current settings are private again, unlike the stale selection.
        DarwinFEXDownloads.recordChoice(in: source, defaults: choices)
        XCTAssertFalse(DarwinFEXDownloads.isShared(in: shared))
        let restored = try store.restore(snapshot, over: shared)
        XCTAssertTrue(restored.metadata.settings.keepFEXDownloadsInPrefix)
        XCTAssertNotEqual(restored.metadata.appliedSettings?.keepFEXDownloadsInPrefix, false)
        XCTAssertFalse(DarwinFEXDownloads.isShared(in: restored))
        XCTAssertFalse(DarwinFEXDownloads.isShared(in: shared), "Restore must not write a new grant for this UUID")
        XCTAssertEqual(store.load(directory: restored.directory), restored)
    }

    // Make a partial restore visible even if it changed only one of the two roots.
    private func snapshotBeforeChanges() throws -> PrefixSnapshot {
        let snapshot = try store.takeSnapshot(of: source)
        source.metadata.settings.dpi = 192
        try store.save(source)
        try later.write(to: state.appendingPathComponent(savePath))
        return snapshot
    }

    private func assertNoChanges(_ snapshot: PrefixSnapshot) throws {
        XCTAssertEqual(store.list(), [source])
        XCTAssertEqual(try Data(contentsOf: state.appendingPathComponent(savePath)), later)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), [source.id.uuidString.lowercased()])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: box.paths.prefixes.path), [source.directory.lastPathComponent])
        let group = snapshot.directory.deletingLastPathComponent()
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: group.path), [snapshot.directory.lastPathComponent])
    }

    private func assertCannotRestore(_ snapshot: PrefixSnapshot, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertThrowsError(try store.restore(snapshot, over: source), file: file, line: line)
        XCTAssertThrowsError(try store.restoreAsNew(snapshot, name: "Rejected"), file: file, line: line)
        try assertNoChanges(snapshot)
    }

    func testKeepingCurrentUsesOneUUIDClaimAndProducesAnUndoableSnapshot() throws {
        let first = try snapshotBeforeChanges()
        let steps = LockedBox<[String]>([])
        let progress = CopyProgress()
        let restored = try store.restoreFEXSnapshot(first, over: source, keepingCurrent: true, progress: progress, stage: { stage in
            steps.update { $0.append(stage) }
            do {
                _ = try self.states.withState(id: self.source.id, directory: self.source.directory,
                                              exclusive: true) { _, _, _, _ in XCTFail("Lost the UUID lock") }
                XCTFail("Expected the restore to hold its lock")
            } catch { XCTAssertEqual(error as? DarwinFEXShaderCaches.Failure, .busy) }
        })
        XCTAssertEqual(steps.get(), [tr("snapshot.stage_keeping"), tr("snapshot.stage_restoring")])
        XCTAssertEqual(progress.copiedBytes, progress.totalBytes)
        let kept = try XCTUnwrap(restored.kept)
        XCTAssertEqual(kept.note, tr("snapshot.note_before_restore"))
        XCTAssertEqual(kept.place, first.place)
        XCTAssertNotEqual(kept.directory, first.directory)
        XCTAssertEqual(try Data(contentsOf: state.appendingPathComponent(savePath)), save)
        XCTAssertEqual(restored.prefix.metadata.settings.dpi, 144)
        let undone = try store.restore(kept, over: restored.prefix)
        XCTAssertEqual(undone.metadata.settings.dpi, 192)
        XCTAssertEqual(try Data(contentsOf: state.appendingPathComponent(savePath)), later)
        XCTAssertEqual(Set(store.snapshots().map(\.id)), [first.id, kept.id])
    }

    func testCancelledSecondStageLeavesUndoAndOriginalAndCannotDeleteAnActiveSource() throws {
        let first = try snapshotBeforeChanges()
        let progress = CopyProgress()
        XCTAssertThrowsError(try store.restoreFEXSnapshot(first, over: source, keepingCurrent: true, progress: progress, stage: { status in
            if status == tr("snapshot.stage_restoring") {
                do { try self.store.deleteSnapshot(first); XCTFail("Deleted an active archive") }
                catch { XCTAssertEqual(error.localizedDescription, tr("runner.fex.busy")) }
                progress.cancel()
            }
        })) { XCTAssertEqual($0 as? FineWineError, FineWineError(FolderCopy.cancelledMessage)) }
        XCTAssertEqual(store.snapshots().count, 2)
        XCTAssertTrue(fm.fileExists(atPath: first.directory.path))
        XCTAssertEqual(try Data(contentsOf: state.appendingPathComponent(savePath)), later)
        XCTAssertEqual(store.list(), [source])
        XCTAssertFalse(fm.fileExists(atPath: state.appendingPathComponent(DarwinFEXRestoreTransaction.marker).path))
    }

    func testInvalidArchiveCannotCreateAnUndoSnapshotOrTouchOriginal() throws {
        let first = try snapshotBeforeChanges()
        try fm.removeItem(at: first.directory.appendingPathComponent("FEX/" + savePath))
        XCTAssertThrowsError(try store.restoreFEXSnapshot(first, over: source, keepingCurrent: true,
                                                         progress: CopyProgress(), stage: { _ in XCTFail("Invalid source") }))
        try assertNoChanges(first)
    }

    func testAStaleDeleteHandleCannotRemoveAReplacementOrFollowAGroupSymlink() throws {
        let first = try snapshotBeforeChanges()
        let other = try store.takeSnapshot(of: source)
        var forged = first
        forged.directory = other.directory
        XCTAssertThrowsError(try store.deleteSnapshot(forged))
        XCTAssertTrue(fm.fileExists(atPath: other.directory.path))
        let group = first.directory.deletingLastPathComponent()
        let outside = box.root.appendingPathComponent("disconnected", isDirectory: true)
        try fm.moveItem(at: group, to: outside)
        try fm.createSymbolicLink(at: group, withDestinationURL: outside)
        XCTAssertThrowsError(try store.deleteSnapshot(first))
        XCTAssertThrowsError(try store.restore(first, over: source))
        XCTAssertTrue(fm.fileExists(atPath: first.directory.path))
        XCTAssertEqual(try Data(contentsOf: state.appendingPathComponent(savePath)), later)
    }

    func testPortableArchiveRebindsHistoryAfterAnOrdinaryFinderCopy() throws {
        let before = try files.save(edited, replacing: openConfig(in: source), in: source)
        let snapshot = try store.takeSnapshot(of: source)
        let original = box.root.appendingPathComponent("original archive", isDirectory: true)
        try fm.moveItem(at: snapshot.directory, to: original)
        try fm.copyItem(at: original, to: snapshot.directory)
        let copied = try XCTUnwrap(store.snapshots().first)
        XCTAssertTrue(copied.isFEXSnapshot)
        let new = try store.restoreAsNew(copied, name: "From backup")
        let restored = try store.restore(copied, over: source)
        for prefix in [restored, new] {
            let current = try openConfig(in: prefix)
            XCTAssertEqual(current.backups.map(\.date), before.backups.map(\.date))
            XCTAssertEqual(try files.restore(XCTUnwrap(current.backups.first), replacing: current, in: prefix).data, initial)
        }
    }

    func testSameLengthReplacementIsCaughtBeforeAnyUndoOrOverwrite() throws {
        let snapshot = try snapshotBeforeChanges()
        let archivedFile = snapshot.directory.appendingPathComponent("FEX/" + savePath)
        try Data(repeating: 0xAC, count: save.count).write(to: archivedFile)
        XCTAssertThrowsError(try store.restoreFEXSnapshot(snapshot, over: source, keepingCurrent: true,
                                                         progress: CopyProgress(), stage: { _ in XCTFail("Unexpected backup") }))
        try assertCannotRestore(snapshot)
    }

    func testLiveFileChangedAfterTheUndoCopyAbortsReplacement() throws {
        let first = try snapshotBeforeChanges()
        let file = state.appendingPathComponent(savePath)
        let concurrent = Data("external writer".utf8)
        XCTAssertThrowsError(try store.restoreFEXSnapshot(first, over: source, keepingCurrent: true,
                                                         progress: CopyProgress(), stage: { stage in
            if stage == tr("snapshot.stage_restoring") {
                do { try concurrent.write(to: file) } catch { XCTFail(error.localizedDescription) }
            }
        }))
        XCTAssertEqual(try Data(contentsOf: file), concurrent)
        XCTAssertEqual(store.snapshots().count, 2)
        XCTAssertEqual(store.list(), [source])
    }

    func testSharedDownloadsConflictDoesNotShadowRecoveredFiles() throws {
        let file = guest.appendingPathComponent("drive_c/users/user/Downloads/installer.exe")
        box.write("private data", to: file)
        let snapshot = try store.takeSnapshot(of: source)
        try fm.removeItem(at: file)
        let (shared, _) = try shareDownloads()
        XCTAssertThrowsError(try store.restore(snapshot, over: shared)) {
            XCTAssertEqual($0 as? FineWineError, FineWineError(tr("snapshot.fex_downloads_conflict")))
        }
        XCTAssertFalse(fm.fileExists(atPath: file.path))
        let restored = try store.restoreAsNew(snapshot, name: "Downloads copy")
        XCTAssertFalse(DarwinFEXDownloads.isShared(in: restored))
        let local = state(restored).appendingPathComponent("home/prefix/drive_c/users/user/Downloads/installer.exe")
        XCTAssertEqual(try Data(contentsOf: local), Data("private data".utf8))
    }

    func testCancellationPublishesNeitherSnapshotsNorPartialRestores() throws {
        let snapshot = try snapshotBeforeChanges()
        let progress = CopyProgress()
        progress.cancel()
        XCTAssertThrowsError(try store.takeSnapshot(of: source, progress: progress)) {
            XCTAssertEqual(($0 as? FineWineError)?.message, FolderCopy.cancelledMessage)
        }
        XCTAssertThrowsError(try store.restore(snapshot, over: source, progress: progress)) {
            XCTAssertEqual(($0 as? FineWineError)?.message, FolderCopy.cancelledMessage)
        }
        XCTAssertThrowsError(try store.restoreAsNew(snapshot, name: "Cancelled", progress: progress)) {
            XCTAssertEqual(($0 as? FineWineError)?.message, FolderCopy.cancelledMessage)
        }
        try assertNoChanges(snapshot)
        XCTAssertEqual(store.snapshots().map(\.id), [snapshot.id])
        try assertPayload(snapshot.directory.appendingPathComponent("FEX"), metadata: snapshot.contents)
    }

    func testBusyOrForeignRunnerStateCannotBeCapturedOrReplaced() throws {
        let snapshot = try snapshotBeforeChanges()
        let locked = try states.withState(id: source.id, directory: source.directory, exclusive: true) { _, _, _, _ in
            XCTAssertThrowsError(try self.store.takeSnapshot(of: self.source)) {
                XCTAssertEqual($0.localizedDescription, tr("runner.fex.busy"))
            }
            XCTAssertThrowsError(try self.store.restore(snapshot, over: self.source)) {
                XCTAssertEqual($0.localizedDescription, tr("runner.fex.busy"))
            }
            return true
        }
        XCTAssertEqual(locked, true)
        try assertNoChanges(snapshot)
        let owner = state.appendingPathComponent("runner.owner")
        try Data("foreign".utf8).write(to: owner)
        XCTAssertThrowsError(try store.takeSnapshot(of: source))
        XCTAssertThrowsError(try store.restore(snapshot, over: source))
        XCTAssertEqual(try Data(contentsOf: owner), Data("foreign".utf8))
        try assertNoChanges(snapshot)
    }

    func testUntrustedLinksOnEitherSideNeverReachACompletedCopy() throws {
        let snapshot = try snapshotBeforeChanges()
        let outside = box.root.appendingPathComponent("outside.txt")
        box.write("untouched", to: outside)
        let live = guest.appendingPathComponent("drive_c/escape")
        let saved = snapshot.directory.appendingPathComponent("FEX/home/prefix/drive_c/escape")
        for link in [live, saved] {
            for hard in [false, true] {
                if hard { try fm.linkItem(at: outside, to: link) }
                else { try fm.createSymbolicLink(at: link, withDestinationURL: outside) }
                if link == live {
                    XCTAssertThrowsError(try store.takeSnapshot(of: source))
                    try assertNoChanges(snapshot)
                } else {
                    try assertCannotRestore(snapshot)
                }
                try fm.removeItem(at: link)
            }
        }
        let icons = snapshot.contents.appendingPathComponent("fex-program-icons")
        try fm.removeItem(at: icons)
        try fm.createSymbolicLink(at: icons, withDestinationURL: source.directory.appendingPathComponent("fex-program-icons"))
        try assertCannotRestore(snapshot)
        XCTAssertEqual(try Data(contentsOf: outside), Data("untouched".utf8))
    }

    func testHeaderAndSavedIdentityMustAgreeEvenAfterListing() throws {
        let snapshot = try snapshotBeforeChanges()
        var wrongPrefix = snapshot
        wrongPrefix.prefixID = UUID()
        var stale = snapshot
        stale.id = UUID()
        for header in [wrongPrefix, stale] {
            XCTAssertThrowsError(try store.restorablePrefix(in: header))
            try assertCannotRestore(header)
        }

        let metadata = snapshot.contents.appendingPathComponent("finewine.json")
        let original = try Data(contentsOf: metadata)
        let saved = try XCTUnwrap(store.load(directory: snapshot.contents))
        var other = saved
        other.metadata.id = UUID()
        var wine = saved
        wine.metadata.runtimeID = "wine"
        var wrongTarget = saved
        wrongTarget.metadata.runnerTarget = "other"
        for changed in [other, wine, wrongTarget] {
            try store.save(changed)
            XCTAssertThrowsError(try store.restorablePrefix(in: snapshot))
            try assertCannotRestore(snapshot)
        }
        try original.write(to: metadata)
        XCTAssertEqual(try store.restorablePrefix(in: snapshot).id, source.id)
    }

    func testDamagedManifestOrIncompleteGuestCannotFallBackToMetadata() throws {
        let snapshot = try snapshotBeforeChanges()
        let manifest = snapshot.directory.appendingPathComponent("FEX/manifest.json")
        let data = try Data(contentsOf: manifest)
        try Data("{".utf8).write(to: manifest)
        XCTAssertThrowsError(try store.restorablePrefix(in: snapshot))
        try assertCannotRestore(snapshot)
        try data.write(to: manifest)
        XCTAssertEqual(try store.restorablePrefix(in: snapshot).id, source.id)
        try fm.removeItem(at: snapshot.directory.appendingPathComponent("FEX/home/prefix/.finewine-ready"))
        try assertCannotRestore(snapshot)
    }

    func testLegacyHeaderAndMetadataOnlyCopyRemainVisibleButNotRestorable() throws {
        let snapshot = try snapshotBeforeChanges()
        // Write only the six fields that existed before full FEX snapshots.
        let old: [String: Any] = ["id": snapshot.id.uuidString, "prefixID": source.id.uuidString,
                                  "prefixName": source.name, "note": "legacy", "bytes": 100,
                                  "createdAt": ISO8601DateFormatter().string(from: snapshot.createdAt)]
        try JSONSerialization.data(withJSONObject: old).write(to: snapshot.directory.appendingPathComponent("snapshot.json"))
        try fm.removeItem(at: snapshot.directory.appendingPathComponent("FEX"))
        try fm.removeItem(at: snapshot.contents.appendingPathComponent(".finewine-snapshot"))
        let legacy = try XCTUnwrap(store.snapshots(of: source.id).first)
        XCTAssertEqual(legacy.note, "legacy")
        XCTAssertTrue(legacy.isFEXMetadataOnly)
        XCTAssertFalse(legacy.isFEXSnapshot)
        for handle in [legacy, snapshot] { // Neither the old header nor a stale full listing is authority.
            XCTAssertThrowsError(try store.restorablePrefix(in: handle))
            try assertCannotRestore(handle)
        }
    }

    func testRestoreAsNewDoesNotNeedEitherOriginalFolder() throws {
        let snapshot = try store.takeSnapshot(of: source)
        try fm.moveItem(at: state, to: box.root.appendingPathComponent("offline-guest"))
        try fm.moveItem(at: source.directory, to: box.root.appendingPathComponent("offline-metadata"))
        let listed = try XCTUnwrap(store.snapshots().first)
        XCTAssertEqual(listed.id, snapshot.id)
        let made = try store.restoreAsNew(listed, name: "Recovered")
        XCTAssertNotEqual(made.id, source.id)
        XCTAssertNil(made.metadata.steamAppID)
        XCTAssertEqual(store.list(), [made])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), [made.id.uuidString.lowercased()])
        try assertRestored(made)
    }

    func testDeletingSnapshotLeavesSiblingOriginalAndRestoredCopyIndependent() throws {
        let first = try snapshotBeforeChanges()
        let second = try store.takeSnapshot(of: source)
        let copy = try store.restoreAsNew(first, name: "Copy")
        try store.deleteSnapshot(first)
        XCTAssertFalse(fm.fileExists(atPath: first.directory.path))
        XCTAssertEqual(store.snapshots(of: source.id).map(\.id), [second.id])
        XCTAssertEqual(try Data(contentsOf: second.directory.appendingPathComponent("FEX/" + savePath)), later)
        try store.deleteSnapshot(second)
        XCTAssertTrue(store.snapshots().isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: second.directory.path))
        try assertRestored(copy)
        XCTAssertEqual(store.load(directory: source.directory), source)
        XCTAssertEqual(try Data(contentsOf: state.appendingPathComponent(savePath)), later)
        XCTAssertEqual(try openConfig(in: source).data, initial)
    }
}

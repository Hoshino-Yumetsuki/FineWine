import Foundation
import FineWineCore
import Synchronization

/// A UUID survives a move, restore and changes to the set of files we may count.
/// A rename, tag edit or program edit doesn't change that set.
struct PrefixSizeTarget: Hashable, Sendable {
    let id: UUID
    private let directory: URL
    private let place: PrefixPlace
    private let created: Date
    private let runtime, target: String?
    private let privateDownloads: Bool
    private let revision: Int

    init?(_ prefix: Prefix, onRunner: Bool, blocked: Bool, revision: Int) {
        if prefix.isFEXMetadataPrefix {
            guard !blocked, FEXProgramDraft.supports(prefix.metadata) else { return nil }
        } else if onRunner { return nil }
        id = prefix.id
        directory = prefix.directory
        place = prefix.place
        created = prefix.metadata.createdAt
        runtime = prefix.metadata.runtimeID
        target = prefix.metadata.runnerTarget
        privateDownloads = prefix.isFEXMetadataPrefix && prefix.metadata.settings.keepsFEXDownloadsPrivate
        self.revision = revision
    }
}

/// A root report supersedes any earlier sidebar scan. Folder reports never participate.
struct PrefixSizeCache {
    typealias Outcome = Result<Int64, DarwinFEXStorage.Failure>
    final class Request: Sendable {
        let target: PrefixSizeTarget
        private let cancelled = Atomic(false)
        init(_ target: PrefixSizeTarget) { self.target = target }
        var isCancelled: Bool { cancelled.load(ordering: .relaxed) }
        fileprivate func cancel() { cancelled.store(true, ordering: .relaxed) }
    }

    private struct Reading {
        let target: PrefixSizeTarget
        let outcome: Outcome
        let expires: ContinuousClock.Instant
    }
    private var readings: [UUID: Reading] = [:]
    private var requests: [UUID: Request] = [:]

    func bytes(for target: PrefixSizeTarget, now: ContinuousClock.Instant = .now) -> Int64? {
        guard let reading = readings[target.id], reading.target == target, now < reading.expires else { return nil }
        return try? reading.outcome.get()
    }

    /// Observe completed refreshes only. Starting another scan must not invalidate
    /// an open storage report or start a second walk of an unchanged tree.
    func lastResult(for target: PrefixSizeTarget) -> Outcome? {
        guard let reading = readings[target.id], reading.target == target else { return nil }
        return reading.outcome
    }

    func due(_ target: PrefixSizeTarget, now: ContinuousClock.Instant = .now) -> Bool {
        if requests[target.id]?.target == target { return false }
        guard let reading = readings[target.id], reading.target == target else { return true }
        return now >= reading.expires
    }

    func nextRefresh(for targets: [PrefixSizeTarget], now: ContinuousClock.Instant = .now) -> ContinuousClock.Instant {
        // A manual report or a cancelled view's last scan may still own a request.
        targets.reduce(now + .seconds(300)) { next, target in
            guard requests[target.id] == nil, let reading = readings[target.id], reading.target == target else {
                return min(next, now + .seconds(15))
            }
            return min(next, reading.expires)
        }
    }

    mutating func retain(_ targets: Set<PrefixSizeTarget>) {
        readings = readings.filter { targets.contains($0.value.target) }
        for (id, request) in requests where !targets.contains(request.target) {
            request.cancel()
            requests[id] = nil
        }
    }

    mutating func begin(_ target: PrefixSizeTarget) -> Request {
        let request = Request(target)
        // Opening Storage during a background walk frees the lock for the report
        // instead of finishing two full walks and throwing the first result away.
        requests.updateValue(request, forKey: target.id)?.cancel()
        return request
    }

    /// Cancellation doesn't turn a previous good reading into a failed measurement.
    mutating func finish(_ request: Request, _ outcome: Outcome, current: PrefixSizeTarget?,
                         now: ContinuousClock.Instant = .now) {
        let target = request.target
        guard requests[target.id] === request else { return }
        requests[target.id] = nil
        guard current == target else { readings[target.id] = nil; return }
        let lifetime: Duration
        switch outcome {
        case .failure(.cancelled): return
        case .failure(.busy): lifetime = .seconds(15)
        case .failure(.unavailable): lifetime = .seconds(60)
        case .success, .failure(.budgetExceeded): lifetime = .seconds(300)
        }
        readings[target.id] = Reading(target: target, outcome: outcome, expires: now + lifetime)
    }
}

extension AppModel {
    func sizeTarget(for prefix: Prefix) -> PrefixSizeTarget? {
        PrefixSizeTarget(prefix, onRunner: prefix.metadata.usesRunner(in: runtimes),
                         blocked: isRunning(prefix) || busy[prefix.id] != nil || copies[prefix.id] != nil,
                         revision: restoreRevisions[prefix.id, default: 0])
    }

    // Don't choose a winner between two listings for the same UUID.
    var prefixSizeTargets: [PrefixSizeTarget] {
        let counts = Dictionary(prefixes.map { ($0.id, 1) }, uniquingKeysWith: +)
        return listedPrefixes.compactMap { counts[$0.id] == 1 ? sizeTarget(for: $0) : nil }
    }

    func currentSizeTarget(_ id: UUID) -> PrefixSizeTarget? {
        let matches = prefixes.filter { $0.id == id }
        return matches.count == 1 ? sizeTarget(for: matches[0]) : nil
    }

    func sizeText(for prefix: Prefix) -> String? {
        guard let target = sizeTarget(for: prefix), let bytes = prefixSizes.bytes(for: target) else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// One utility task for the window, not one per row. Don't take a runner lock just
    /// because a menu-bar launch loaded AppModel. A target change cancels this pass.
    func measurePrefixSizes() async {
        guard !Task.isCancelled else { return }
        let targets = prefixSizeTargets
        prefixSizes.retain(Set(targets))
        guard !targets.isEmpty else { return }
        while !Task.isCancelled {
            for target in targets {
                guard !Task.isCancelled else { return }
                guard prefixSizes.due(target), let prefix = prefix(target.id),
                      currentSizeTarget(target.id) == target else { continue }
                let request = prefixSizes.begin(target)
                let result: PrefixSizeCache.Outcome
                if prefix.isFEXMetadataPrefix {
                    result = await FEXStorageIO.shared.size(of: prefix, request: request)
                } else {
                    let folder = prefix.directory
                    result = await Task.detached(priority: .utility) { () -> PrefixSizeCache.Outcome in
                        let bytes = FolderCopy.measure(folder).allocated
                        return FileManager.default.fileExists(atPath: folder.path) ? .success(bytes) : .failure(.unavailable)
                    }.value
                }
                prefixSizes.finish(request, Task.isCancelled ? .failure(.cancelled) : result,
                                   current: currentSizeTarget(target.id))
            }
            do { try await Task.sleep(until: prefixSizes.nextRefresh(for: targets), tolerance: .seconds(1), clock: .continuous) }
            catch { return }
        }
    }
}

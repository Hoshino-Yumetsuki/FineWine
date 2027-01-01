import FineWineCore
import SwiftUI

/// The display, not the launcher PID, owns the live MetalFX policy. A request must
/// target the same session that supplied the checkmark, even across a quick restart.
@MainActor
final class FEXUpscalingMenu: ObservableObject {
    struct Target: Equatable, Sendable {
        let prefix: Prefix
        let runtime: WineRuntime
        let launches: Set<Int32>

        init?(_ prefix: Prefix, runtime: WineRuntime?, launches: Set<Int32>) {
            guard FEXProgramDraft.supports(prefix.metadata), let runtime, runtime.isRunner,
                  runtime.id == RuntimeStore.fexRunnerID else { return nil }
            self.prefix = prefix
            self.runtime = runtime
            // Only a SwiftUI invalidation key. Never signal these process IDs.
            self.launches = launches
        }
    }

    struct Reading: Equatable, Sendable {
        let session: UUID
        let enabled: Bool
    }

    private let lookup: @Sendable (Target) -> UUID?
    private let current: @Sendable (UUID) -> Bool?
    private let send: @Sendable (Bool, UUID) -> Bool
    @Published private(set) var readings: [UUID: Reading] = [:]
    @Published private(set) var pending = Set<UUID>()

    init(lookup: @escaping @Sendable (Target) -> UUID? = { try? LiveUpscaling.fexSession(runtime: $0.runtime, prefix: $0.prefix) },
         current: @escaping @Sendable (UUID) -> Bool? = { LiveUpscaling.current(session: $0) },
         send: @escaping @Sendable (Bool, UUID) -> Bool = { LiveUpscaling.set($0, session: $1) }) {
        self.lookup = lookup
        self.current = current
        self.send = send
    }

    /// One lookup per active prefix on menu open or launch change, not per icon,
    /// not every frame, and never while the menu is closed.
    func load(_ targets: [Target]) async {
        readings = [:]
        let lookup = lookup, current = current
        let counts = Dictionary(grouping: targets, by: { $0.prefix.id })
        await withTaskGroup(of: (UUID, Reading)?.self) { group in
            for target in targets where counts[target.prefix.id]?.count == 1 {
                group.addTask {
                    guard !Task.isCancelled, let session = lookup(target) else { return nil }
                    // The supervisor can answer while AppKit is still starting.
                    for _ in 0..<20 {
                        guard !Task.isCancelled else { return nil }
                        if let value = current(session) { return (target.prefix.id, Reading(session: session, enabled: value)) }
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                    return nil
                }
            }
            for await result in group {
                if !Task.isCancelled, let (id, value) = result { readings[id] = value }
            }
        }
    }

    func toggle(_ shown: Reading, target: Target) async {
        let id = target.prefix.id
        guard readings[id] == shown, pending.insert(id).inserted else { return }
        defer { pending.remove(id) }
        let lookup = lookup, current = current, send = send
        let stillRunning = await Task.detached(priority: .userInitiated) { lookup(target) }.value
        guard readings[id] == shown else { return }
        guard stillRunning == shown.session, let value = current(shown.session) else {
            readings[id] = nil
            return
        }
        // Never toggle a change made elsewhere between display and click.
        if value == shown.enabled, send(!value, shown.session) {
            for _ in 0..<30 {
                if current(shown.session) != value { break }
                try? await Task.sleep(for: .milliseconds(25))
                guard !Task.isCancelled, readings[id] == shown else { return }
            }
        }
        // An unacknowledged request must not turn into a successful-looking checkmark.
        readings[id] = current(shown.session).map { Reading(session: shown.session, enabled: $0) }
    }
}

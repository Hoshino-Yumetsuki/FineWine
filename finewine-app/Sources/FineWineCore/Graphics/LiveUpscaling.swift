import Foundation
import notify

/// The switch for MetalFX upscaling in a running program.
///
/// DXMT and MoltenVK look, a few times a second, at the state of the Darwin notification
/// "finewine.metalfx.<process id>": 1 is on, 2 is off, 0 means nothing was said and the
/// program goes by how it was started. The program's own View menu sets the same state.
/// The system keeps the state only while something is registered for the name, which a
/// program is once it has drawn; one that has not yet is told again by the caller later.
public enum LiveUpscaling {
    public static func notificationName(processID: Int32) -> String { "finewine.metalfx.\(processID)" }

    /// What a state value means; nil for "not said".
    public static func meaning(ofState state: UInt64) -> Bool? {
        switch state { case 1: return true; case 2: return false; default: return nil }
    }

    public static func state(for on: Bool) -> UInt64 { on ? 1 : 2 }

    /// Switches upscaling in the given processes. Returns how many were told.
    @discardableResult
    public static func set(_ on: Bool, processIDs: [Int32]) -> Int {
        var told = 0
        for pid in processIDs {
            var token: Int32 = 0
            guard notify_register_check(notificationName(processID: pid), &token) == NOTIFY_STATUS_OK else { continue }
            if notify_set_state(token, state(for: on)) == NOTIFY_STATUS_OK { told += 1 }
            notify_cancel(token)
        }
        return told
    }

    /// What a process was last told, nil when nothing.
    public static func current(processID: Int32) -> Bool? {
        var token: Int32 = 0
        guard notify_register_check(notificationName(processID: processID), &token) == NOTIFY_STATUS_OK else { return nil }
        defer { notify_cancel(token) }
        var state: UInt64 = 0
        guard notify_get_state(token, &state) == NOTIFY_STATUS_OK else { return nil }
        return meaning(ofState: state)
    }
}

extension LiveUpscaling {
    /// Queries the runner synchronously; call off the main thread. Only a single launch
    /// identifies the prefix's WSD session, never a program name or a host PID.
    public static func fexSession(runtime: WineRuntime, prefix: Prefix) throws -> UUID? {
        guard FEXProgramDraft.supports(prefix.metadata), runtime.id == RuntimeStore.fexRunnerID,
              runtime.isRunner, runtime.isUsable, let display = runtime.runnerHello?.fexDisplayFeatures,
              display.contains(.metalFX), display.contains(.liveMetalFX),
              let running = try runtime.runnerClient?.running(prefix: prefix.directory),
              running.count == 1 else { return nil }

        // The runner issues canonical lowercase UUIDs with version 4 and RFC variant bits 10.
        let launch = running[0].launch
        guard let session = UUID(uuidString: launch), session.uuidString.lowercased() == launch,
              session.uuid.6 >> 4 == 4, session.uuid.8 & 0xc0 == 0x80 else { return nil }
        return session
    }

    private static func fexCommand(_ session: UUID) -> String {
        "finewine.metalfx.fex.\(session.uuidString.lowercased())"
    }

    /// Only WSD writes the applied state. A missing or unready session has no value.
    public static func current(session: UUID) -> Bool? {
        var token: Int32 = 0
        guard notify_register_check(fexCommand(session) + ".applied", &token) == NOTIFY_STATUS_OK else { return nil }
        defer { notify_cancel(token) }
        var state: UInt64 = 0
        guard notify_get_state(token, &state) == NOTIFY_STATUS_OK else { return nil }
        return meaning(ofState: state)
    }

    /// Success means the command was posted, not that WSD has applied it.
    @discardableResult
    public static func set(_ on: Bool, session: UUID) -> Bool {
        guard current(session: session) != nil else { return false }
        let command = fexCommand(session)
        var token: Int32 = 0
        guard notify_register_check(command, &token) == NOTIFY_STATUS_OK else { return false }
        defer { notify_cancel(token) }
        return notify_set_state(token, state(for: on)) == NOTIFY_STATUS_OK && notify_post(command) == NOTIFY_STATUS_OK
    }
}

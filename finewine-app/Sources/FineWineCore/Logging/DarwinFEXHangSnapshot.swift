// SPDX-License-Identifier: LGPL-2.1-or-later
import Darwin
import Foundation

/// macOS can sample the native translator; it cannot unwind the Windows threads
/// through Wine's guest tool. Never start a second Wine server in a running UUID.
struct DarwinFEXHangSnapshot {
    typealias Directory = DarwinFEXLocalDirectory
    typealias Sample = (Int32, Int, URL) -> Void
    struct Session: Equatable {
        let runner: Int32
        let launch: UUID
    }

    struct ProcessIdentity: Equatable {
        let pid, parent, group: Int32
        let birthSeconds, birthMicros: UInt64
    }
    struct Activity {
        let process: ProcessIdentity
        let rss, user, system: UInt64
        let threads, running, switches: Int32
    }
    struct Target {
        let runner: ProcessIdentity
        let leader: ProcessIdentity
        let engine: ProcessIdentity
    }

    let enginePath: String
    var activity: (Int32) -> Activity? = readProcess
    var executable: (Int32) -> String? = processPath
    var children: (Int32) -> [Int32] = childPIDs
    var pause: () -> Void = { Thread.sleep(forTimeInterval: Double(HangSnapshot.intervalMilliseconds) / 1000) }

    private static var unavailable: FineWineError { FineWineError(tr("error.hang_snapshot_not_running")) }

    /// `running` validates the owner under the selected runner's own HOME. A guest
    /// PID, command name or PID supplied by the result object is never a host PID.
    static func session(prefix: Prefix, client: RunnerClient) throws -> Session {
        struct Identity: Decodable { let id: UUID; let runtimeID, runnerTarget: String }
        let tracked = RunnerProcesses.shared.pids(prefix: prefix.directory)
        guard tracked.count == 1, tracked[0] > 1, FEXProgramDraft.supports(prefix.metadata),
              client.runtimeID == RuntimeStore.fexRunnerID else { throw unavailable }
        let entry = try Directory(prefix.directory)
        let data = try entry.read(PrefixStore.metadataName, limit: 16 << 20)
        let id = try JSONDecoder().decode(Identity.self, from: data)
        guard id.id == prefix.id, id.runtimeID == RuntimeStore.fexRunnerID,
              id.runnerTarget == RuntimeStore.fexTarget else { throw unavailable }
        let running = try client.running(prefix: prefix.directory)
        guard running.count == 1, let launch = UUID(uuidString: running[0].launch),
              launch.uuidString.lowercased() == running[0].launch, launch.uuid.6 >> 4 == 4, launch.uuid.8 & 0xc0 == 0x80,
              RunnerProcesses.shared.pids(prefix: prefix.directory) == tracked,
              try DarwinFEXDuplicate.same(entry, Directory(prefix.directory)),
              try entry.read(PrefixStore.metadataName, limit: 16 << 20) == data else { throw unavailable }
        return Session(runner: tracked[0], launch: launch)
    }

    /// Follow only this app's registered child, its run-fex session leader, then
    /// same-group Wine engine descendants. No process table, argv or environment.
    func select(runner pid: Int32) throws -> Target {
        guard pid > 1, let runner = activity(pid)?.process, runner.parent == getpid() else { throw Self.unavailable }
        let leaders = children(pid).compactMap { activity($0)?.process }.filter { $0.parent == pid && $0.group == $0.pid }
        guard leaders.count == 1 else { throw Self.unavailable }
        let leader = leaders[0]
        var pending = [leader.pid], seen = Set<Int32>(), largest: Activity?
        while let parent = pending.popLast() {
            guard seen.insert(parent).inserted, seen.count <= 128 else { throw Self.unavailable }
            for child in children(parent) where child > 1 {
                guard let candidate = activity(child), candidate.process.parent == parent,
                      candidate.process.group == leader.pid, executable(child) == enginePath else { continue }
                if largest.map({ candidate.rss > $0.rss }) ?? true { largest = candidate }
                pending.append(child)
            }
        }
        guard let engine = largest?.process else { throw Self.unavailable }
        return Target(runner: runner, leader: leader, engine: engine)
    }

    /// Recheck creation times too: a PID that vanished and was reused is not
    /// the program the user selected. The backend is the process group leader.
    private func verified(_ target: Target) throws -> Activity {
        guard activity(target.runner.pid)?.process == target.runner,
              activity(target.leader.pid)?.process == target.leader,
              executable(target.engine.pid) == enginePath,
              let frame = activity(target.engine.pid), frame.process == target.engine else { throw Self.unavailable }
        return frame
    }

    func capture(in folder: URL, at date: Date, session: () throws -> Session, sample: Sample) throws -> [URL] {
        let active = try session(), target = try select(runner: active.runner)
        let began = DispatchTime.now().uptimeNanoseconds
        var rows = ["FineWine Darwin FEX x64: native engine activity (not Windows stacks)",
                    "taken: \(ISO8601DateFormatter().string(from: date))",
                    "elapsed_ms rss_bytes threads running_threads user_ticks system_ticks context_switches"]
        for index in 0..<HangSnapshot.samples {
            if index > 0 { pause() }
            let frame = try verified(target)
            let elapsed = (DispatchTime.now().uptimeNanoseconds - began) / 1_000_000
            rows.append("\(elapsed) \(frame.rss) \(frame.threads) \(frame.running) \(frame.user) \(frame.system) \(frame.switches)")
        }
        guard try session() == active else { throw Self.unavailable }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard mkdir(try Directory.path(temp), 0o700) == 0 else { throw Directory.Failure.unsafe }
        defer { try? FileManager.default.removeItem(at: temp) }
        let staging = try Directory(temp), file = temp.appendingPathComponent("host.txt")
        _ = try verified(target)
        sample(target.engine.pid, HangSnapshot.macSampleSeconds, file)
        guard try session() == active else { throw Self.unavailable }
        _ = try verified(target)
        let raw = try? staging.read(file.lastPathComponent, limit: 16 << 20)
        let graph = raw.flatMap { Self.callGraph($0, pid: target.engine.pid) }
        let destination = try Directory.ensure(folder)
        let names = HangSnapshot.fileNames(at: date)
        guard try !destination.exists(names.report), try !destination.exists(names.macSample) else {
            throw Directory.Failure.unsafe
        }
        if graph == nil { rows.append("macOS call graph unavailable") }
        try destination.create(names.report, data: Data((rows.joined(separator: "\n") + "\n").utf8))
        var written = [folder.appendingPathComponent(names.report)]
        if let graph, (try? destination.create(names.macSample, data: graph)) != nil {
            written.append(folder.appendingPathComponent(names.macSample))
        }
        return written
    }

    /// Never publish the tool's headers, filesystem paths, thread labels, binary
    /// inventory or raw addresses. Only fixed-format native call graph rows survive.
    static func callGraph(_ data: Data, pid: Int32) -> Data? {
        let source = String(decoding: data, as: UTF8.self)
        guard source.hasPrefix("Analysis of sampling fexdarwin-run (pid \(pid)) "),
              let begin = source.range(of: "\nCall graph:\n")?.upperBound else { return nil }
        var result = Data("FineWine FEX native sample (call graph only)\n".utf8), count = 0
        for line in source[begin...].split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("Total number in stack") || line.hasPrefix("Binary Images:") { break }
            guard line.utf8.count < 4096 else { continue }
            let row = String(line)
            if row.range(of: #"^ +[0-9]+ Thread_[0-9]+"#, options: .regularExpression) != nil {
                result.append(Data("\nThread\n".utf8))
            } else if let range = row.range(of: #"^ [ +!:|]*[0-9]+ [A-Za-z0-9_.$?:<>~+()-]+ +\(in [A-Za-z0-9_.-]+\)(?: \+ [0-9]+)?"#,
                                            options: .regularExpression) {
                result.append(Data((row[range] + "\n").utf8))
                count += 1
            }
            if result.count >= 2 << 20 { break }
        }
        return count > 0 ? result : nil
    }

    static func readProcess(_ pid: Int32) -> Activity? {
        var info = proc_taskallinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard pid > 1, proc_pidinfo(pid, PROC_PIDTASKALLINFO, 0, &info, size) == size,
              info.pbsd.pbi_pid == UInt32(pid), info.pbsd.pbi_uid == getuid(), info.pbsd.pbi_ruid == getuid(),
              info.pbsd.pbi_flags & UInt32(PROC_FLAG_INEXIT) == 0,
              let parent = Int32(exactly: info.pbsd.pbi_ppid), let group = Int32(exactly: info.pbsd.pbi_pgid) else { return nil }
        let process = ProcessIdentity(pid: pid, parent: parent, group: group,
                                      birthSeconds: info.pbsd.pbi_start_tvsec, birthMicros: info.pbsd.pbi_start_tvusec)
        let task = info.ptinfo
        return Activity(process: process, rss: task.pti_resident_size, user: task.pti_total_user, system: task.pti_total_system,
                        threads: task.pti_threadnum, running: task.pti_numrunning, switches: task.pti_csw)
    }

    static func processPath(_ pid: Int32) -> String? {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard pid > 1, proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        return String(cString: path)
    }

    static func childPIDs(_ parent: Int32) -> [Int32] {
        var buffer = [Int32](repeating: 0, count: 129)
        let bytes = Int32(buffer.count * MemoryLayout<Int32>.stride)
        guard parent > 1 else { return [] }
        let n = Int(proc_listchildpids(parent, &buffer, bytes))
        return n > 0 && n < buffer.count ? Array(buffer.prefix(n)) : []
    }
}

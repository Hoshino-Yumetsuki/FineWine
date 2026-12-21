import FineWineCore
import Foundation

extension AppModel {
    func installWinetricks(_ names: Set<String>, in prefix: Prefix, log: URL) async throws {
        guard busy[prefix.id] == nil, !isRunning(prefix) else {
            throw FineWineError(tr("winetricks.running"))
        }
        busy[prefix.id] = "Winetricks"
        defer { busy[prefix.id] = nil }
        try await service.installWinetricks(names, in: prefix, log: log)
    }
}

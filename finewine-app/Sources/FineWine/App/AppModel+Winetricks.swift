import FineWineCore
import Foundation

extension AppModel {
    func installWinetricks(_ names: Set<String>, in prefix: Prefix, log: URL) async throws {
        guard let current = self.prefix(prefix.id), OpenedFilePresenter.sameTarget(prefix, current) else {
            throw FineWineError(tr("winetricks.unavailable"))
        }
        guard busy[prefix.id] == nil, copies[prefix.id] == nil, !isRunning(current) else {
            throw FineWineError(tr("winetricks.running"))
        }
        busy[prefix.id] = "Winetricks"
        defer { busy[prefix.id] = nil }
        try await service.installWinetricks(names, in: prefix, log: log)
    }
}

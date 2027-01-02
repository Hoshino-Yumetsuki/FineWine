// SPDX-License-Identifier: LGPL-2.1-or-later
import Foundation

extension LogDiagnostics {
    /// A successful guest CreateSwapChain, not a Present or a frame count. Several
    /// executables in one launch (and even one executable) can use different APIs.
    public struct Swapchain: Hashable, Sendable {
        public enum API: String, Sendable { case d3d11 = "D3D11", d3d12 = "D3D12" }
        public let executable: String
        public let api: API

        init?(_ line: Substring) {
            guard line.utf8.starts(with: "neptune: guest swapchain".utf8), line.utf8.count < 320,
                  let match = line.wholeMatch(of: #/neptune: guest swapchain(12)?: created api=(D3D11|D3D12) pid=0x([0-9a-f]{4,8}) exe=([a-zA-Z0-9._-]{1,96}) hwnd=0x([0-9a-f]{1,16}) size=([0-9]{1,10})x([0-9]{1,10}) fmt=([0-9]{1,10}) buffers=([0-9]{1,10})/#),
                  let api = API(rawValue: String(match.2)), (match.1 != nil) == (api == .d3d12),
                  let pid = UInt32(match.3, radix: 16), pid > 0,
                  let hwnd = UInt64(match.5, radix: 16), hwnd > 0,
                  let width = UInt32(match.6), width > 0, let height = UInt32(match.7), height > 0,
                  UInt32(match.8) != nil, let buffers = UInt32(match.9), buffers > 0 else { return nil }
            self.api = api
            executable = String(match.4)
        }
    }

    /// Use the launch timestamp, not the order in which overlapping processes exited.
    /// A new run without a creation record must never inherit the previous run's API.
    static func latestSwapchains(in logs: [(path: String, text: String)]) -> [Swapchain] {
        let launches = logs.filter { log in
            let name = log.path.dropFirst("finewine/".count)
            return log.path.hasPrefix("finewine/") && !name.contains("/") && LogCollector.isLaunchLogName(String(name))
        }.sorted { $0.path > $1.path }
        for log in launches {
            let head = String(decoding: log.text.utf8.prefix(65536), as: UTF8.self)
            guard let header = head.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("FineWine: Darwin FEX x64 ") }) else { return [] }
            if header == DarwinFEXLaunchLog.header(for: "tool") { continue }
            guard header == DarwinFEXLaunchLog.header(for: "launch") || header == DarwinFEXLaunchLog.header(for: "run-file") else { return [] }
            var chains: [Swapchain] = []
            log.text.enumerateLines { line, stop in
                guard let chain = Swapchain(line[...]), !chains.contains(chain) else { return }
                chains.append(chain)
                stop = chains.count == 16
            }
            return chains
        }
        return []
    }
}

extension LogCollector {
    /// Keep the request separate from runtime observations. In particular an imported
    /// profile may still contain DXVK, vkd3d and a Mach sync mode from ARM64EC Wine.
    struct ReportSettings {
        let graphics: String
        let settings: String
        let swapchains: String?

        init(_ prefix: Prefix, chains: [LogDiagnostics.Swapchain], markdown: Bool = false) {
            let s = prefix.metadata.settings
            let sync: String
            if prefix.isFEXMetadataPrefix {
                let software = DarwinFEXGraphics.effectiveBackend(for: s.graphicsBackend, mesaAvailable: true) == .wined3d
                graphics = "FEX x64 request: " + (software ? "WineD3D / Mesa" : "DXMT / Neptune")
                    + (DarwinFEXGraphics.separateD3D9(s) ? ", D3D9: WineD3D" : "")
                sync = (s.syncMode == .standard ? "standard" : "NTSync") + " (requested)"
                swapchains = chains.isEmpty ? "not observed" : chains.map { "\($0.executable): \($0.api.rawValue)" }.joined(separator: "; ")
            } else {
                graphics = markdown
                    ? "\(s.graphicsBackend.rawValue) / D3D9: \(s.direct3D9Backend.rawValue) / Vulkan: \(s.vulkanDriver.rawValue) / D3D12: \(s.direct3D12Backend.rawValue)"
                    : "\(s.graphicsBackend.rawValue), Direct3D 9: \(s.direct3D9Backend.rawValue), Vulkan driver: \(s.vulkanDriver.rawValue), Direct3D 12: \(s.direct3D12Backend.rawValue)"
                sync = s.syncMode.rawValue
                swapchains = nil
            }
            settings = "Windows \(s.windowsVersion.rawValue), Sync: \(sync), Retina: \(s.retinaMode ? "on" : "off"), MetalFX: \(s.metalFXUpscaling ? "on" : "off")"
        }
    }
}

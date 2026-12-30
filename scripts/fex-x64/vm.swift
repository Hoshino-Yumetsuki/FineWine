// SPDX-License-Identifier: LGPL-2.1-or-later
// Single-prefix Apple Silicon guest. The VM gets only the explicitly attached
// disks; no Rosetta share, host directory or clipboard. Networking is opt-in.
import AppKit
import Foundation
import Virtualization

#if !arch(arm64)
#error("The FEX virtual machine host must be built for arm64")
#endif

func fail(_ reason: String) -> Never {
    FileHandle.standardError.write(Data(("fex-linux-x64: failed vm: " + reason + "\n").utf8))
    exit(126)
}

final class Guest: NSObject, VZVirtualMachineDelegate, NSWindowDelegate {
    private var window: NSWindow?
    private func showDisplay() {
        NSApplication.shared.setActivationPolicy(.regular)
        let view = VZVirtualMachineView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800))
        view.virtualMachine = machine
        let window = NSWindow(contentRect: view.bounds, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "FineWine — FEX x64"
        window.delegate = self
        window.contentView = view
        window.contentAspectRatio = view.frame.size
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        NSApp.activate()
        self.window = window
    }
    func windowWillClose(_ notification: Notification) { stop() }
    private func stop() {
        guard machine.canStop else { exit(126) }
        machine.stop { _ in exit(126) }
    }
    var machine: VZVirtualMachine!
    private var signals: [DispatchSourceSignal] = []
    func run(_ args: [String]) throws {
        guard VZVirtualMachine.isSupported else { fail("hardware virtualization unavailable") }
        guard args.count == 8, ["console", "offscreen", "window"].contains(args[6]),
              ["off", "nat"].contains(args[7]) else {
            fail("expected kernel initrd runtime.raw state.raw request.raw result display-mode network")
        }
        let paths = args.prefix(6).map { URL(fileURLWithPath: $0) }
        let config = VZVirtualMachineConfiguration()
        let loader = VZLinuxBootLoader(kernelURL: paths[0])
        loader.initialRamdiskURL = paths[1]
        // VZ does not guarantee an RTC for the early Linux ramdisk. At Unix
        // epoch 0 Wine's first device cache lookup can return an empty cache.
        let now = Int(Date().timeIntervalSince1970)
        loader.commandLine = "console=hvc0 panic=-1 quiet loglevel=3 rdinit=/init fwtime=\(now)"
        config.bootLoader = loader
        config.cpuCount = min(4, VZVirtualMachineConfiguration.maximumAllowedCPUCount)
        config.memorySize = 4 * 1024 * 1024 * 1024
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        if args[7] == "nat" {
            let network = VZVirtioNetworkDeviceConfiguration()
            network.attachment = VZNATNetworkDeviceAttachment()
            config.networkDevices = [network]
            loader.commandLine += " fwnat=1"
        }
        if args[6] != "console" {
            let gpu = VZVirtioGraphicsDeviceConfiguration()
            gpu.scanouts = [VZVirtioGraphicsScanoutConfiguration(widthInPixels: 1280, heightInPixels: 800)]
            config.graphicsDevices = [gpu]
            config.keyboards = [VZUSBKeyboardConfiguration()]
            config.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
        }
        config.storageDevices = try [2, 3, 4].map { i in
            let attachment = try VZDiskImageStorageDeviceAttachment(url: paths[i], readOnly: i != 3)
            return VZVirtioBlockDeviceConfiguration(attachment: attachment)
        }
        // Only PID 1 in the guest writes to the final port. Never parse an
        // application's log as a VM result or truncate a DWORD to eight bits.
        let fd = open(paths[5].path, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY, 0o600)
        guard fd >= 0 else { fail("cannot create fresh result channel") }
        let result = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        config.serialPorts = [FileHandle.standardError, FileHandle.standardOutput, result].map { output in
            let port = VZVirtioConsoleDeviceSerialPortConfiguration()
            port.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil, fileHandleForWriting: output)
            return port
        }
        try config.validate()
        machine = VZVirtualMachine(configuration: config)
        machine.delegate = self
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in self?.stop() }
            source.resume()
            signals.append(source)
        }
        if args[6] == "window" { showDisplay() }
        machine.start { result in
            if case .failure(let error) = result { fail(error.localizedDescription) }
        }
    }
    func guestDidStop(_ virtualMachine: VZVirtualMachine) { exit(0) }
    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) { fail(error.localizedDescription) }
}

let guest = Guest()
do { try guest.run(Array(CommandLine.arguments.dropFirst())) }
catch { fail(error.localizedDescription) }
if CommandLine.arguments[7] == "window" { NSApplication.shared.run() }
else { dispatchMain() }

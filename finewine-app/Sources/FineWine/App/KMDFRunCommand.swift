import Foundation
import FineWineCore

/// Developer entry point. Use the caller's terminal, never create a menu bar app or
/// buffer the output of a whole game session (other processes can inherit stderr).
enum KMDFRunCommand {
    static func run(_ arguments: [String]) -> Int32 {
        guard let options = KMDFWorkspace.parseRunArguments(arguments) else {
            let usage = "usage: FineWine --kmdf-run [--trace [--expect-service-code <code> [--service-layout]] "
                + "[--trace-driver-io] [--trace-driver-notify] [--trace-service-api] [--trace-driver-path]] "
                + "<runtime> <workspace> <C:\\program.exe> [args...]\n"
                + "  <code>: three hyphen-separated groups of 1–10 ASCII digits each\n"
                + "  Options after --trace may appear in any order before <runtime>.\n"
                + "  --service-layout requires --expect-service-code and reports layout instead of comparing the code.\n"
            FileHandle.standardError.write(Data(usage.utf8))
            return 2
        }
        do {
            let args = options.operands
            let plan = try KMDFWorkspace.launchPlan(runtime: URL(fileURLWithPath: args[0], isDirectory: true),
                                                    workspace: URL(fileURLWithPath: args[1], isDirectory: true),
                                                    executable: args[2], arguments: Array(args.dropFirst(3)),
                                                    trace: options.trace, expectedServiceCode: options.expectedServiceCode,
                                                    traceDriverIO: options.traceDriverIO,
                                                    traceDriverNotify: options.traceDriverNotify,
                                                    traceServiceAPI: options.traceServiceAPI,
                                                    traceDriverPath: options.traceDriverPath,
                                                    serviceLayout: options.serviceLayout)
            let process = Process()
            process.executableURL = plan.executable
            process.arguments = plan.arguments
            process.currentDirectoryURL = plan.workingDirectory
            process.environment = plan.environment
            process.qualityOfService = .userInteractive
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        } catch {
            // File and process errors can include caller-supplied paths or arguments.
            FileHandle.standardError.write(Data("kmdf-run: could not validate the workspace or start Wine\n".utf8))
            return 1
        }
    }
}

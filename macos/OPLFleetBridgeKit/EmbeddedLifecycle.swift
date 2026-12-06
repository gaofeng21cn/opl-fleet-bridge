import AppKit
import Darwin
import Foundation

public enum EmbeddedLifecycle {
    public static var enabled: Bool {
        ProcessInfo.processInfo.environment["OPL_FLEET_BRIDGE_EMBEDDED"] == "1"
    }

    @MainActor
    public static func terminateApplicationOnSignal() -> DispatchSourceSignal {
        startParentWatchdogIfNeeded()
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        return source
    }

    @MainActor
    private static func startParentWatchdogIfNeeded() {
        guard enabled else { return }
        let environment = ProcessInfo.processInfo.environment
        guard let rawParent = environment["OPL_FLEET_BRIDGE_PARENT_PID"],
              let parentPID = Int32(rawParent), parentPID > 1 else { return }
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            let parentIsAlive = kill(parentPID, 0) == 0 || errno == EPERM
            if !parentIsAlive || getppid() == 1 {
                NSApp.terminate(nil)
            }
        }
    }

    /// Runs a short-lived child process while draining stdout and stderr concurrently
    /// before `waitUntilExit()` so outputs larger than macOS's 64 KB pipe buffer cannot deadlock.
    public static func captureProcessOutput(
        _ executableURL: URL,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        currentDirectoryURL: URL? = nil
    ) -> (terminationStatus: Int32, stdout: String, stderr: String)? {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        if let environment { process.environment = environment }
        if let currentDirectoryURL { process.currentDirectoryURL = currentDirectoryURL }

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let outBox = PipeDataBox()
        let errBox = PipeDataBox()
        let readers = DispatchGroup()
        readers.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
            readers.leave()
        }
        readers.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
            readers.leave()
        }

        do {
            try process.run()
        } catch {
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()
            readers.wait()
            return nil
        }

        readers.wait()
        process.waitUntilExit()
        return (
            process.terminationStatus,
            String(data: outBox.data, encoding: .utf8) ?? "",
            String(data: errBox.data, encoding: .utf8) ?? ""
        )
    }
}

private final class PipeDataBox: @unchecked Sendable {
    var data = Data()
}

import Darwin
import Foundation

public enum FleetBridgeRuntime {
    public static let installedBundlePath = "/Applications/OPL Fleet Bridge.app"
    public static let legacyHostPath = "/Applications/OPL Fleet Host.app/Contents/"

    public static func isOutdatedUpgradePath(_ path: String, bundlePath: String) -> Bool {
        guard !path.hasPrefix(legacyHostPath) else { return false }
        return path.contains(".opl-fleet-bridge.") || path.contains("/previous.app/")
            || (bundlePath == installedBundlePath && !path.hasPrefix(bundlePath + "/Contents/"))
    }

    public static func enclosingBridgeHelpersDirectory(for executableURL: URL) -> URL? {
        let directParent = executableURL.deletingLastPathComponent()
        if directParent.lastPathComponent == "Helpers",
           directParent.deletingLastPathComponent().lastPathComponent == "Contents" {
            return directParent
        }
        let appContents = directParent.deletingLastPathComponent()
        let appBundle = appContents.deletingLastPathComponent()
        let nestedHelpers = appBundle.deletingLastPathComponent()
        if directParent.lastPathComponent == "MacOS",
           appContents.lastPathComponent == "Contents",
           appBundle.pathExtension == "app",
           nestedHelpers.lastPathComponent == "Helpers",
           nestedHelpers.deletingLastPathComponent().lastPathComponent == "Contents" {
            return nestedHelpers
        }
        return nil
    }

    public static func isRecognizedHelperExecutablePath(
        _ path: String,
        executableName: String,
        helperBundleName: String
    ) -> Bool {
        path.hasSuffix("/Contents/Helpers/\(helperBundleName)/Contents/MacOS/\(executableName)")
            || path.hasSuffix("/Contents/Helpers/\(executableName)")
    }

    public static func geminiAppCandidatePaths(homeDirectory: String = NSHomeDirectory()) -> [String] {
        [
            "/Applications/Gemini.app",
            "\(homeDirectory)/Applications/Gemini.app",
        ]
    }

    public static func installedGeminiAppPath(
        homeDirectory: String = NSHomeDirectory(),
        candidatePaths: [String]? = nil,
        fileManager: FileManager = .default
    ) -> String? {
        let candidates = candidatePaths ?? geminiAppCandidatePaths(homeDirectory: homeDirectory)
        return candidates.first(where: { fileManager.fileExists(atPath: $0) })
    }

    public static func isGeminiAppInstalled(
        homeDirectory: String = NSHomeDirectory(),
        candidatePaths: [String]? = nil,
        fileManager: FileManager = .default
    ) -> Bool {
        installedGeminiAppPath(
            homeDirectory: homeDirectory,
            candidatePaths: candidatePaths,
            fileManager: fileManager
        ) != nil
    }

    public static func fdaWarningMessage(embedded: Bool = EmbeddedLifecycle.enabled) -> String {
        embedded
            ? "建议为 OPL Fleet Bridge 授予完全磁盘访问权限"
            : "建议为 OPL Fleet Host 授予完全磁盘访问权限"
    }

    public static func executablePath(pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return buffer.withUnsafeBufferPointer { String(validatingUTF8: $0.baseAddress!) }
    }

    // Read the kernel argument vector so paths with spaces retain their boundaries.
    public static func arguments(pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard pid > 0, sysctl(&mib, 3, nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size else { return [] }
        let count = buffer.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        guard count > 0 else { return [] }
        let data = buffer.prefix(size).dropFirst(MemoryLayout<Int32>.size)
        guard let endOfExecutable = data.firstIndex(of: 0),
              let firstArgument = data[endOfExecutable...].firstIndex(where: { $0 != 0 }) else { return [] }
        return data[firstArgument...].split(separator: 0, maxSplits: count, omittingEmptySubsequences: false)
            .prefix(count).map { String(decoding: $0, as: UTF8.self) }
    }

    public static func isJobActivelyRunning(status: String?, pid: Int32?, startedAt: String?) -> Bool {
        guard status == "running" else { return false }
        if let pid, pid > 0 { return FleetBridgeBus.isProcessAlive(pid) }

        // Codex app-server can take a short time to bind a turn and persist its PID.
        guard let startedAt else { return false }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = fractional.date(from: startedAt) ?? ISO8601DateFormatter().date(from: startedAt) else {
            return false
        }
        return Date().timeIntervalSince(date) <= 45
    }

    public static func fullDiskAccessProbePaths(homeDirectory: String = NSHomeDirectory()) -> [String] {
        [
            "/Library/Application Support/com.apple.TCC/TCC.db",
            "\(homeDirectory)/Library/Application Support/com.apple.TCC/TCC.db",
        ]
    }

    public static func hasFullDiskAccess(
        probePaths: [String] = fullDiskAccessProbePaths()
    ) -> Bool {
        for path in probePaths {
            let fd = open(path, O_RDONLY)
            if fd >= 0 {
                close(fd)
                return true
            }
        }
        return false
    }

    public static func managedNodePaths(home: String) -> [String] {
        let toolchain = "\(home)/.opl/toolchain"
        let versions = (try? FileManager.default.contentsOfDirectory(atPath: toolchain)) ?? []
        return [
            "\(home)/Library/Application Support/OPL/runtime/current/node/bin/node",
            "\(home)/Library/Application Support/opl-studio/runtime/current/node/bin/node",
        ] + versions.filter { $0.hasPrefix("node-v") }
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
            .map { "\(toolchain)/\($0)/bin/node" }
    }

    public static func runtimeBootstrapExecutable(
        executableURL: URL? = Bundle.main.executableURL,
        bundleURL: URL = Bundle.main.bundleURL,
        home: String = NSHomeDirectory()
    ) -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let executableURL, let helpers = enclosingBridgeHelpersDirectory(for: executableURL) {
            candidates.append(helpers.appendingPathComponent("opl-runtime-bootstrap"))
        }
        candidates.append(bundleURL.appendingPathComponent("Contents/Helpers/opl-runtime-bootstrap"))
        candidates.append(URL(fileURLWithPath: "\(home)/.local/bin/opl-runtime-bootstrap"))
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }

    /// Hydrates a single-arch SHA-256-verified Node runtime into `~/.opl/toolchain/node-v*` when no local
    /// compatible Node exists. Must only be invoked off `@MainActor`.
    public static func ensureManagedNodeIfMissing(
        minMajor: Int = 24,
        minMinor: Int = 0,
        executableURL: URL? = Bundle.main.executableURL,
        bundleURL: URL = Bundle.main.bundleURL,
        home: String = NSHomeDirectory()
    ) -> String? {
        guard let bootstrap = runtimeBootstrapExecutable(
            executableURL: executableURL,
            bundleURL: bundleURL,
            home: home
        ) else {
            return nil
        }
        guard let result = EmbeddedLifecycle.captureProcessOutput(
            bootstrap,
            arguments: ["ensure-node", "--min-major", "\(minMajor)", "--min-minor", "\(minMinor)"],
            timeoutSeconds: 260.0
        ), result.terminationStatus == 0 else {
            return nil
        }
        let path = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, FileManager.default.isExecutableFile(atPath: path) else {
            return nil
        }
        return path
    }
}

#if os(macOS)
import Foundation
import OPLMacMenuBarKit

/// Single shared updater typealias and configuration shim across all embedded Bridge targets.
public typealias AppUpdater = OPLAppUpdater

public enum AppUpdateConfiguration {
    public static let feedURLKey = OPLUpdateConfiguration.feedURLKey
    public static let publicEDKey = OPLUpdateConfiguration.publicEDKey
    public static let automaticChecksKey = OPLUpdateConfiguration.automaticChecksKey
    public static let scheduledCheckIntervalKey = OPLUpdateConfiguration.scheduledCheckIntervalKey
    public static let scheduledCheckIntervalSeconds = OPLUpdateConfiguration.scheduledCheckIntervalSeconds
    public static let canonicalFeedURL =
        "https://github.com/gaofeng21cn/opl-fleet-bridge/releases/latest/download/appcast.xml"

    public static func monotonicBuildNumber(forVersion version: String) -> String? {
        let parts = version.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 3, parts.allSatisfy({ $0 >= 0 }) else { return nil }
        return String(parts[0] * 1_000_000 + parts[1] * 10_000 + parts[2] * 100)
    }

    public static func canStartSparkle(
        bundle: Bundle = .main,
        processArguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        OPLUpdateConfiguration.canStartSparkle(
            bundle: bundle,
            processArguments: processArguments,
            environment: environment
        )
    }
}
#endif

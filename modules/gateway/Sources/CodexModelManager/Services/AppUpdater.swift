import Foundation
import OPLMacMenuBarKit

typealias AppUpdater = OPLAppUpdater

enum AppUpdateConfiguration {
    static let feedURLKey = OPLUpdateConfiguration.feedURLKey
    static let publicEDKey = OPLUpdateConfiguration.publicEDKey
    static let automaticChecksKey = OPLUpdateConfiguration.automaticChecksKey
    static let scheduledCheckIntervalKey = OPLUpdateConfiguration.scheduledCheckIntervalKey
    static let canonicalFeedURL =
        "https://github.com/gaofeng21cn/opl-gateway-companion/releases/latest/download/appcast.xml"
    static let canonicalPublicEDKey = "SR+6mkq8nrhuOn5fydmkWDw/DYPXHXOZkCeSqAYNw0o="
    static let scheduledCheckIntervalSeconds = 6 * 60 * 60

    static func canStartSparkle(
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        OPLUpdateConfiguration.canStartSparkle(bundle: bundle, environment: environment)
    }

    static func monotonicBuildNumber(forVersion version: String) -> String? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let major = Int(parts[0]),
              let minor = Int(parts[1]),
              let patch = Int(parts[2]),
              major >= 0, minor >= 0, patch >= 0,
              minor < 100, patch < 100
        else {
            return nil
        }
        return String(major * 10_000 + minor * 100 + patch)
    }
}

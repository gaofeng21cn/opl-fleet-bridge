import Foundation
import OPLMacMenuBarKit

enum AppUpdateConfiguration {
    static let feedURLKey = "SUFeedURL"
    static let publicEDKey = "SUPublicEDKey"
    static let automaticChecksKey = "SUEnableAutomaticChecks"
    static let scheduledCheckIntervalKey = "SUScheduledCheckInterval"
    static let canonicalFeedURL =
        "https://github.com/gaofeng21cn/opl-fleet-host/releases/latest/download/appcast.xml"
    static let canonicalPublicEDKey = "ld+WYSRTi+JAP18oQRPbtCXZRB4EwzWF1Qy80W0blFo="
    static let scheduledCheckIntervalSeconds = 6 * 60 * 60

    static func canStartSparkle(
        bundle: Bundle = .main,
        processArguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard environment["XCTestConfigurationFilePath"] == nil,
              !processArguments.contains("--preview-window")
        else {
            return false
        }

        guard bundle.bundleURL.pathExtension == "app" else {
            return false
        }

        guard
            let feedURLString = bundle.object(forInfoDictionaryKey: feedURLKey) as? String,
            let feedURL = URL(string: feedURLString),
            feedURL.scheme == "https",
            let host = feedURL.host,
            !host.isEmpty
        else {
            return false
        }

        guard
            let publicKey = bundle.object(forInfoDictionaryKey: publicEDKey) as? String,
            let decoded = Data(base64Encoded: publicKey.trimmingCharacters(in: .whitespacesAndNewlines)),
            decoded.count == 32
        else {
            return false
        }

        return true
    }

    static func monotonicBuildNumber(forVersion version: String) -> String? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let major = Int(parts[0]),
              let minor = Int(parts[1]),
              let patch = Int(parts[2]),
              major >= 0, minor >= 0, patch >= 0,
              minor < 100, patch < 10_000
        else {
            return nil
        }
        return String(major * 1_000_000 + minor * 10_000 + patch * 100)
    }
}

typealias AppUpdater = OPLAppUpdater

import BridgePanels
import Foundation
import Testing

@testable import GeminiCompanion

@Suite("Fleet Host Sparkle Info.plist Contract")
struct AppUpdaterTests {
    @MainActor
    @Test("Formats available update version and invokes check callback")
    func appUpdaterDisplayAndAction() {
        var triggered = 0
        let updater = AppUpdater(
            isConfigured: true,
            canCheckForUpdates: true,
            availableUpdateVersion: "0.2.1"
        ) {
            triggered += 1
        }

        #expect(updater.isConfigured)
        #expect(updater.canCheckForUpdates)
        #expect(updater.hasAvailableUpdate)
        #expect(updater.supportsGentleScheduledUpdateReminders)
        #expect(updater.availableUpdateDisplayLabel == "v0.2.1")
        #expect(updater.tooltip(base: "OPL Fleet Host") == "OPL Fleet Host · 发现新版本 v0.2.1")

        updater.checkForUpdates()
        #expect(triggered == 1)
    }

    @Test("Module Info.plist and package.json match Sparkle auto-update contract")
    func repositoryInfoPlistAndVersionManifestsMatchSparkleContract() throws {
        let moduleRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        let infoPlistURL = moduleRoot.appendingPathComponent("Resources/Info.plist")
        let plistData = try Data(contentsOf: infoPlistURL)
        let rawPlist = try PropertyListSerialization.propertyList(from: plistData, format: nil)
        let plist = try #require(rawPlist as? [String: Any])

        #expect(plist["CFBundleIdentifier"] as? String == "io.github.gaofeng21cn.opl-fleet-host")
        #expect(plist[AppUpdateConfiguration.feedURLKey] as? String == "https://github.com/gaofeng21cn/opl-fleet-host/releases/latest/download/appcast.xml")

        let publicKeyString = try #require(plist[AppUpdateConfiguration.publicEDKey] as? String)
        #expect(publicKeyString == "ld+WYSRTi+JAP18oQRPbtCXZRB4EwzWF1Qy80W0blFo=")
        let decodedKey = try #require(Data(base64Encoded: publicKeyString))
        #expect(decodedKey.count == 32)

        #expect(plist[AppUpdateConfiguration.automaticChecksKey] as? Bool == true)
        #expect(plist["SUAutomaticallyUpdate"] as? Bool == false)
        #expect(
            plist[AppUpdateConfiguration.scheduledCheckIntervalKey] as? Int
                == AppUpdateConfiguration.scheduledCheckIntervalSeconds
        )

        let packageData = try Data(contentsOf: moduleRoot.appendingPathComponent("package.json"))
        let packageJson = try #require(
            try JSONSerialization.jsonObject(with: packageData) as? [String: Any]
        )
        let expectedVersion = try #require(packageJson["version"] as? String)
        #expect(plist["CFBundleShortVersionString"] as? String == expectedVersion)
        #expect(
            plist["CFBundleVersion"] as? String
                == AppUpdateConfiguration.monotonicBuildNumber(forVersion: expectedVersion)
        )
    }
}

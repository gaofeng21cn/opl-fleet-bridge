#if os(macOS)
import BridgePanels
import Foundation
import Testing

@testable import OPLFleetLinkMenuBar

@Suite("Fleet Link Sparkle Info.plist Contract")
struct AppUpdaterTests {
    @MainActor
    @Test("Formats available update label and triggers update action")
    func appUpdaterDisplayAndAction() {
        var triggered = 0
        let updater = AppUpdater(
            isConfigured: true,
            canCheckForUpdates: true,
            availableUpdateVersion: "0.2.0"
        ) {
            triggered += 1
        }

        #expect(updater.isConfigured)
        #expect(updater.canCheckForUpdates)
        #expect(updater.supportsGentleScheduledUpdateReminders)
        #expect(updater.availableUpdateDisplayLabel == "v0.2.0")

        updater.checkForUpdates()
        #expect(triggered == 1)
    }

    @Test("Module Info.plist declares valid Sparkle auto-update contract")
    func repositoryInfoPlistDeclaresSparkleAutoUpdateContract() throws {
        let moduleRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let infoPlistURL = moduleRoot.appendingPathComponent("Resources/OPLFleetLinkMenuBar/Info.plist")
        let data = try Data(contentsOf: infoPlistURL)
        let raw = try PropertyListSerialization.propertyList(from: data, format: nil)
        let plist = try #require(raw as? [String: Any])

        #expect(plist[AppUpdateConfiguration.feedURLKey] as? String == "https://github.com/gaofeng21cn/opl-fleet-link/releases/latest/download/appcast.xml")

        let publicKeyString = try #require(plist[AppUpdateConfiguration.publicEDKey] as? String)
        let decodedKey = try #require(Data(base64Encoded: publicKeyString))
        #expect(decodedKey.count == 32)

        #expect(plist[AppUpdateConfiguration.automaticChecksKey] as? Bool == true)
        #expect(plist["SUAutomaticallyUpdate"] as? Bool == false)
        #expect(
            plist[AppUpdateConfiguration.scheduledCheckIntervalKey] as? Int
                == AppUpdateConfiguration.scheduledCheckIntervalSeconds
        )
    }
}
#endif

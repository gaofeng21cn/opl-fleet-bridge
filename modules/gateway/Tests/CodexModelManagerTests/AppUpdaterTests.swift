import Foundation
#if canImport(XCTest)
import XCTest
#endif

@testable import CodexModelManager
import BridgePanels

@MainActor
final class AppUpdaterTests: XCTestCase {
    func testCanStartSparkleValidatesAppBundleAndInfoPlistContract() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-models-updater-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let validBundle = try makeTestAppBundle(
            at: tempRoot.appendingPathComponent("Valid.app", isDirectory: true),
            feedURL: "https://github.com/gaofeng21cn/opl-gateway-companion/releases/latest/download/appcast.xml",
            publicEDKey: "3vD3O9sV0vV6xY7w2Q2kL9mN4pR8sT1uV2wX3yZ4aB8="
        )
        XCTAssertTrue(
            AppUpdateConfiguration.canStartSparkle(
                bundle: validBundle,
                environment: [:]
            )
        )

        XCTAssertFalse(
            AppUpdateConfiguration.canStartSparkle(
                bundle: validBundle,
                environment: ["XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration"]
            )
        )

        let nonAppBundle = try makeTestAppBundle(
            at: tempRoot.appendingPathComponent("BareDir", isDirectory: true),
            feedURL: "https://github.com/gaofeng21cn/opl-gateway-companion/releases/latest/download/appcast.xml",
            publicEDKey: "3vD3O9sV0vV6xY7w2Q2kL9mN4pR8sT1uV2wX3yZ4aB8="
        )
        XCTAssertFalse(
            AppUpdateConfiguration.canStartSparkle(
                bundle: nonAppBundle,
                environment: [:]
            )
        )

        let httpFeedBundle = try makeTestAppBundle(
            at: tempRoot.appendingPathComponent("Insecure.app", isDirectory: true),
            feedURL: "http://example.com/appcast.xml",
            publicEDKey: "3vD3O9sV0vV6xY7w2Q2kL9mN4pR8sT1uV2wX3yZ4aB8="
        )
        XCTAssertFalse(
            AppUpdateConfiguration.canStartSparkle(
                bundle: httpFeedBundle,
                environment: [:]
            )
        )

        let missingKeyBundle = try makeTestAppBundle(
            at: tempRoot.appendingPathComponent("MissingKey.app", isDirectory: true),
            feedURL: AppUpdateConfiguration.canonicalFeedURL,
            publicEDKey: nil
        )
        XCTAssertFalse(
            AppUpdateConfiguration.canStartSparkle(
                bundle: missingKeyBundle,
                environment: [:]
            )
        )
    }

    func testMonotonicBuildNumberNeverRegressesOnDoubleDigitMinorOrPatch() {
        XCTAssertEqual(AppUpdateConfiguration.monotonicBuildNumber(forVersion: "0.4.6"), "40600")
        XCTAssertEqual(AppUpdateConfiguration.monotonicBuildNumber(forVersion: "0.4.10"), "41000")
        XCTAssertEqual(AppUpdateConfiguration.monotonicBuildNumber(forVersion: "0.5.0"), "50000")
        XCTAssertLessThan(
            Int(AppUpdateConfiguration.monotonicBuildNumber(forVersion: "0.4.10")!)!,
            Int(AppUpdateConfiguration.monotonicBuildNumber(forVersion: "0.5.0")!)!
        )
        XCTAssertNil(AppUpdateConfiguration.monotonicBuildNumber(forVersion: "invalid"))
    }

    func testAppUpdaterFormatsVersionAndInvokesCheckAction() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-models-version-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let bundle = try makeTestAppBundle(
            at: tempRoot.appendingPathComponent("Sample.app", isDirectory: true),
            feedURL: "https://github.com/gaofeng21cn/opl-gateway-companion/releases/latest/download/appcast.xml",
            publicEDKey: "3vD3O9sV0vV6xY7w2Q2kL9mN4pR8sT1uV2wX3yZ4aB8="
        )

        var triggered = 0
        let updater = AppUpdater(
            isConfigured: true,
            canCheckForUpdates: true,
            availableUpdateVersion: "0.4.10",
            automaticallyChecksForUpdates: true,
            bundle: bundle
        ) {
            triggered += 1
        }

        XCTAssertTrue(updater.isConfigured)
        XCTAssertTrue(updater.canCheckForUpdates)
        XCTAssertTrue(updater.automaticallyChecksForUpdates)
        XCTAssertEqual(updater.currentVersionLabel, "v0.4.6")
        XCTAssertEqual(updater.availableUpdateDisplayLabel, "v0.4.10")

        updater.checkForUpdates()
        XCTAssertEqual(triggered, 1)

        updater.clearAvailableUpdate()
        XCTAssertNil(updater.availableUpdateDisplayLabel)

        let decodedKey = try XCTUnwrap(Data(base64Encoded: "3vD3O9sV0vV6xY7w2Q2kL9mN4pR8sT1uV2wX3yZ4aB8="))
        XCTAssertEqual(decodedKey.count, 32)
    }

    func testSidebarDestinationFlattenedGroupsAndLegacyMigration() {
        XCTAssertEqual(
            SidebarDestination.controlPlaneItems + SidebarDestination.codexCatalogItems + SidebarDestination.diagnosticItems,
            SidebarDestination.allCases
        )
        XCTAssertEqual(SidebarDestination.resolve("gateway"), .gateway)
        XCTAssertEqual(SidebarDestination.resolve("agents"), .agents)
        XCTAssertEqual(SidebarDestination.resolve("overview"), .codexOverview)
        XCTAssertEqual(SidebarDestination.resolve("allModels"), .codexAllModels)
        XCTAssertEqual(SidebarDestination.resolve("codexCatalog"), .codexAllModels)
        XCTAssertEqual(SidebarDestination.resolve("customModels"), .codexCustomModels)
        XCTAssertEqual(SidebarDestination.resolve("logs"), .codexSyncLogs)
        XCTAssertEqual(SidebarDestination.resolve("logsAndSettings"), .gatewayLogs)
        XCTAssertEqual(SidebarDestination.resolve("unknown-legacy-tab"), .gateway)
    }

    private func makeTestAppBundle(
        at bundleURL: URL,
        feedURL: String?,
        publicEDKey: String?
    ) throws -> Bundle {
        let contentsURL = bundleURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)

        var info: [String: Any] = [
            "CFBundleIdentifier": "com.onepersonlab.codex-model-manager.tests",
            "CFBundleName": "CodexModelManager",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "0.4.6",
            "CFBundleVersion": "406",
        ]
        if let feedURL {
            info[AppUpdateConfiguration.feedURLKey] = feedURL
        }
        if let publicEDKey {
            info[AppUpdateConfiguration.publicEDKey] = publicEDKey
        }

        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: contentsURL.appendingPathComponent("Info.plist"))
        return try XCTUnwrap(Bundle(url: bundleURL))
    }
}

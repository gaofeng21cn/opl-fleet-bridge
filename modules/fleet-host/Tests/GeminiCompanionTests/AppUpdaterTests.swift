import Foundation
import XCTest

@testable import GeminiCompanion

@MainActor
final class AppUpdaterTests: XCTestCase {
    func testCanStartSparkleValidatesAppBundleAndInfoPlistContract() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("opl-fleet-host-updater-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let validPublicKey = Data(repeating: 0x2A, count: 32).base64EncodedString()
        let validBundle = try makeTestAppBundle(
            at: tempRoot.appendingPathComponent("Valid.app", isDirectory: true),
            feedURL: AppUpdateConfiguration.canonicalFeedURL,
            publicEDKey: validPublicKey
        )
        XCTAssertTrue(
            AppUpdateConfiguration.canStartSparkle(
                bundle: validBundle,
                processArguments: ["GeminiCompanion"],
                environment: [:]
            )
        )

        // Preview mode and XCTest host must never launch Sparkle UI loops.
        XCTAssertFalse(
            AppUpdateConfiguration.canStartSparkle(
                bundle: validBundle,
                processArguments: ["GeminiCompanion", "--preview-window"],
                environment: [:]
            )
        )
        XCTAssertFalse(
            AppUpdateConfiguration.canStartSparkle(
                bundle: validBundle,
                processArguments: ["GeminiCompanion"],
                environment: ["XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration"]
            )
        )

        // Non-.app bundle must stay safely disabled.
        let nonAppBundle = try makeTestAppBundle(
            at: tempRoot.appendingPathComponent("BareDir", isDirectory: true),
            feedURL: AppUpdateConfiguration.canonicalFeedURL,
            publicEDKey: validPublicKey
        )
        XCTAssertFalse(
            AppUpdateConfiguration.canStartSparkle(
                bundle: nonAppBundle,
                processArguments: ["GeminiCompanion"],
                environment: [:]
            )
        )

        // Insecure feed URL, missing key, or invalid key length must be rejected.
        let httpFeedBundle = try makeTestAppBundle(
            at: tempRoot.appendingPathComponent("InsecureFeed.app", isDirectory: true),
            feedURL: "http://example.com/appcast.xml",
            publicEDKey: validPublicKey
        )
        XCTAssertFalse(
            AppUpdateConfiguration.canStartSparkle(
                bundle: httpFeedBundle,
                processArguments: ["GeminiCompanion"],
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
                processArguments: ["GeminiCompanion"],
                environment: [:]
            )
        )

        let shortKeyBundle = try makeTestAppBundle(
            at: tempRoot.appendingPathComponent("ShortKey.app", isDirectory: true),
            feedURL: AppUpdateConfiguration.canonicalFeedURL,
            publicEDKey: Data(repeating: 0x2A, count: 16).base64EncodedString()
        )
        XCTAssertFalse(
            AppUpdateConfiguration.canStartSparkle(
                bundle: shortKeyBundle,
                processArguments: ["GeminiCompanion"],
                environment: [:]
            )
        )
    }

    func testMonotonicBuildNumberComputation() {
        XCTAssertEqual(AppUpdateConfiguration.monotonicBuildNumber(forVersion: "0.2.0"), "20000")
        XCTAssertEqual(AppUpdateConfiguration.monotonicBuildNumber(forVersion: "1.4.12"), "1041200")
        XCTAssertNil(AppUpdateConfiguration.monotonicBuildNumber(forVersion: "0.2"))
        XCTAssertNil(AppUpdateConfiguration.monotonicBuildNumber(forVersion: "0.100.0"))
        XCTAssertNil(AppUpdateConfiguration.monotonicBuildNumber(forVersion: "v0.2.0"))
    }

    func testAppUpdaterFormatsAvailableVersionAndInvokesCheckAction() {
        var triggered = 0
        let updater = AppUpdater(
            isConfigured: true,
            canCheckForUpdates: true,
            availableUpdateVersion: "0.2.1"
        ) {
            triggered += 1
        }

        XCTAssertTrue(updater.isConfigured)
        XCTAssertTrue(updater.canCheckForUpdates)
        XCTAssertTrue(updater.hasAvailableUpdate)
        XCTAssertTrue(updater.supportsGentleScheduledUpdateReminders)
        XCTAssertEqual(updater.availableUpdateDisplayLabel, "v0.2.1")
        XCTAssertEqual(
            updater.tooltip(base: "OPL Fleet Host"),
            "OPL Fleet Host · 发现新版本 v0.2.1"
        )

        updater.checkForUpdates()
        XCTAssertEqual(triggered, 1)

        let prefixed = AppUpdater(
            isConfigured: true,
            canCheckForUpdates: true,
            availableUpdateVersion: "v0.2.2"
        )
        XCTAssertEqual(prefixed.availableUpdateDisplayLabel, "v0.2.2")

        let empty = AppUpdater(
            isConfigured: true,
            canCheckForUpdates: true,
            availableUpdateVersion: nil
        )
        XCTAssertFalse(empty.hasAvailableUpdate)
        XCTAssertNil(empty.availableUpdateDisplayLabel)
    }

    func testRepositoryInfoPlistAndVersionManifestsMatchSparkleContract() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        let infoPlistURL = repoRoot.appendingPathComponent("Resources/Info.plist")
        let plistData = try Data(contentsOf: infoPlistURL)
        let rawPlist = try PropertyListSerialization.propertyList(from: plistData, format: nil)
        let plist = try XCTUnwrap(rawPlist as? [String: Any])

        XCTAssertEqual(
            plist["CFBundleIdentifier"] as? String,
            "io.github.gaofeng21cn.opl-fleet-host"
        )
        XCTAssertEqual(
            plist[AppUpdateConfiguration.feedURLKey] as? String,
            AppUpdateConfiguration.canonicalFeedURL
        )

        let publicKeyString = try XCTUnwrap(plist[AppUpdateConfiguration.publicEDKey] as? String)
        XCTAssertEqual(publicKeyString, AppUpdateConfiguration.canonicalPublicEDKey)
        let decodedKey = try XCTUnwrap(Data(base64Encoded: publicKeyString))
        XCTAssertEqual(decodedKey.count, 32)

        XCTAssertEqual(plist[AppUpdateConfiguration.automaticChecksKey] as? Bool, true)
        XCTAssertEqual(plist["SUAutomaticallyUpdate"] as? Bool, false)
        XCTAssertEqual(
            plist[AppUpdateConfiguration.scheduledCheckIntervalKey] as? Int,
            AppUpdateConfiguration.scheduledCheckIntervalSeconds
        )

        let packageData = try Data(contentsOf: repoRoot.appendingPathComponent("package.json"))
        let packageJson = try XCTUnwrap(
            JSONSerialization.jsonObject(with: packageData) as? [String: Any]
        )
        let expectedVersion = try XCTUnwrap(packageJson["version"] as? String)
        XCTAssertEqual(plist["CFBundleShortVersionString"] as? String, expectedVersion)
        XCTAssertEqual(
            plist["CFBundleVersion"] as? String,
            AppUpdateConfiguration.monotonicBuildNumber(forVersion: expectedVersion)
        )
    }

    private func makeTestAppBundle(
        at bundleURL: URL,
        feedURL: String?,
        publicEDKey: String?
    ) throws -> Bundle {
        let contentsURL = bundleURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)

        var info: [String: Any] = [
            "CFBundleIdentifier": "io.github.gaofeng21cn.opl-fleet-host.tests",
            "CFBundleName": "OPL Fleet Host",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "0.2.0",
            "CFBundleVersion": "200",
        ]
        if let feedURL {
            info[AppUpdateConfiguration.feedURLKey] = feedURL
        }
        if let publicEDKey {
            info[AppUpdateConfiguration.publicEDKey] = publicEDKey
        }

        let plistData = try PropertyListSerialization.data(
            fromPropertyList: info,
            format: .xml,
            options: 0
        )
        try plistData.write(to: contentsURL.appendingPathComponent("Info.plist"))
        return try XCTUnwrap(Bundle(url: bundleURL))
    }
}

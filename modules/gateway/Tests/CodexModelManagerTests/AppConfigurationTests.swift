@testable import CodexModelCore
import Foundation
#if canImport(XCTest)
import XCTest
#endif
@testable import CodexModelManager

final class AppConfigurationTests: XCTestCase {
    func testLoadsTildePathsAndLaunchAgentLabel() throws {
        let home = URL(fileURLWithPath: "/tmp/codex-model-manager-home", isDirectory: true)
        let configurationURL = try makeConfiguration(
            customSourcePath: "~/.codex/custom-models.json"
        )
        defer { try? FileManager.default.removeItem(at: configurationURL.deletingLastPathComponent()) }

        let paths = try AppConfiguration.load(
            from: configurationURL,
            homeDirectory: home
        )

        XCTAssertEqual(
            paths.customSource.path,
            "/tmp/codex-model-manager-home/.codex/custom-models.json"
        )
        XCTAssertEqual(paths.mergedCatalog.path, "/var/tmp/models.json")
        XCTAssertEqual(paths.launchAgentLabel, "com.example.model-catalog-sync")
        XCTAssertEqual(paths.codexHome.path, "/tmp/codex-model-manager-home/.codex")
        XCTAssertEqual(paths.codexConfiguration.path, "/tmp/codex-model-manager-home/.codex/config.toml")
        XCTAssertTrue(paths.visibilityOverrides.isEmpty)
        XCTAssertTrue(paths.modelOverrides.isEmpty)
        XCTAssertEqual(
            paths.backupDirectory.path,
            "/tmp/codex-model-manager-home/.codex/backups/model-catalog"
        )
    }

    func testRejectsRelativePaths() throws {
        let configurationURL = try makeConfiguration(customSourcePath: "custom-models.json")
        defer { try? FileManager.default.removeItem(at: configurationURL.deletingLastPathComponent()) }

        XCTAssertThrowsError(try AppConfiguration.load(from: configurationURL)) { error in
            XCTAssertEqual(
                error.localizedDescription,
                "本机配置无效：customSourcePath 必须使用绝对路径或 ~/ 路径"
            )
        }
    }

    func testReportsMissingConfiguration() {
        let configurationURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("config.json")

        XCTAssertThrowsError(try AppConfiguration.load(from: configurationURL)) { error in
            XCTAssertTrue(error.localizedDescription.contains("尚未找到本机配置"))
        }
    }

    func testSettingsRoundTripPreservesSparseOverridesAndVisibility() throws {
        let url = try makeConfiguration(customSourcePath: "~/.codex/custom-models.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var configuration = try AppConfiguration.read(from: url)
        configuration.visibilityOverrides = ["official": .list]
        configuration.modelOverrides = ["official": ModelFieldOverrides(contextWindow: 393_216)]
        configuration.codexHomePath = "/tmp/selected-codex-home"
        let draft = ConfigurationDraft(configuration: configuration)
        try draft.configuration.save(to: url)
        XCTAssertEqual(try AppConfiguration.read(from: url), configuration)
        XCTAssertEqual(try AppConfiguration.load(from: url).codexHome.path, "/tmp/selected-codex-home")
        XCTAssertEqual(try AppConfiguration.load(from: url).modelOverrides, configuration.modelOverrides)
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        let overrides = root["modelOverrides"] as! [String: [String: Int]]
        XCTAssertEqual(overrides["official"], ["context_window": 393_216])
        let data = Data(#"{"context_window":12,"input_modalities":["image"],"priority":99}"#.utf8)
        let allowed = try JSONDecoder().decode(ModelFieldOverrides.self, from: data)
        XCTAssertEqual(allowed.fields, ["context_window": 12])
        XCTAssertThrowsError(try ModelFieldOverrides(contextWindow: -1).validate())
        XCTAssertThrowsError(try ModelFieldOverrides(contextWindow: 20, maxContextWindow: 10).validate())
    }

    func testDiscoversChatGptEmbeddedCodexRuntime() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = directory
            .appendingPathComponent("ChatGPT.app/Contents/Resources/codex-cli/bin/codex")
        try FileManager.default.createDirectory(
            at: runtime.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("#!/bin/sh\necho 'codex-cli 0.167.0'\n".utf8).write(to: runtime)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runtime.path)

        let runtimes = CodexRuntimeLocator.discover(applicationsDirectory: directory)

        XCTAssertTrue(runtimes.contains {
            $0.url.standardizedFileURL == runtime.standardizedFileURL
                && $0.version == "codex-cli 0.167.0"
        })
    }

    func testLaunchAgentUsesUserPackageManagerPath() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let configuration = AppConfiguration(
            codexRuntimePath: "/usr/bin/true",
            customSourcePath: directory.appendingPathComponent("custom.json").path,
            mergedCatalogPath: directory.appendingPathComponent("models.json").path,
            syncLogPath: directory.appendingPathComponent("sync.log").path,
            errorLogPath: directory.appendingPathComponent("error.log").path,
            launchAgentPlistPath: directory.appendingPathComponent("sync.plist").path,
            launchAgentLabel: "com.example.model-catalog-sync",
            backupDirectoryPath: directory.appendingPathComponent("Backups").path
        )
        let paths = try configuration.resolved(homeDirectory: directory)
        let plist = LaunchAgentInstaller.propertyList(
            paths: paths,
            helperURL: directory.appendingPathComponent("CodexModelSync"),
            configurationURL: directory.appendingPathComponent("config.json"),
            homeDirectory: directory
        )

        let environment = try XCTUnwrap(plist["EnvironmentVariables"] as? [String: String])
        XCTAssertEqual(
            environment["PATH"],
            [
                directory.appendingPathComponent(".local/bin").path,
                "/opt/homebrew/bin",
                "/usr/local/bin",
                "/usr/bin",
                "/bin",
                "/usr/sbin",
                "/sbin"
            ].joined(separator: ":")
        )
    }

    func testLaunchAgentDetectsBrokenOldAppBundleHelperPath() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let helperURL = directory.appendingPathComponent("OPL Gateway Companion.app/Contents/Helpers/CodexModelSync")
        try FileManager.default.createDirectory(at: helperURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helperURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helperURL.path)

        let existingOtherHelper = directory.appendingPathComponent("existing-helper")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: existingOtherHelper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: existingOtherHelper.path)

        let plistURL = directory.appendingPathComponent("com.onepersonlab.codex-model-manager.sync.plist")
        func writePlist(programPath: String) throws {
            let obj: [String: Any] = [
                "Label": "com.onepersonlab.codex-model-manager.sync",
                "ProgramArguments": [programPath, "--config", directory.appendingPathComponent("config.json").path]
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: obj, format: .xml, options: 0)
            try data.write(to: plistURL, options: .atomic)
        }

        // 1. Points to removed old CodexModelManager.app helper while current helper is executable -> needs repair
        try writePlist(programPath: directory.appendingPathComponent("CodexModelManager.app/Contents/Helpers/CodexModelSync").path)
        XCTAssertTrue(LaunchAgentInstaller.needsHelperPathRepair(plistURL: plistURL, currentHelperURL: helperURL))

        // 2. Already points to currentHelperURL -> does NOT need repair
        try writePlist(programPath: helperURL.path)
        XCTAssertFalse(LaunchAgentInstaller.needsHelperPathRepair(plistURL: plistURL, currentHelperURL: helperURL))

        // 3. Points to another existing executable -> does NOT need repair
        try writePlist(programPath: existingOtherHelper.path)
        XCTAssertFalse(LaunchAgentInstaller.needsHelperPathRepair(plistURL: plistURL, currentHelperURL: helperURL))

        // 4. Current helper running from /Volumes/... DMG mount -> does NOT repair
        try writePlist(programPath: directory.appendingPathComponent("missing-helper").path)
        let mountedHelper = URL(fileURLWithPath: "/Volumes/OPL Gateway Companion/OPL Gateway Companion.app/Contents/Helpers/CodexModelSync")
        XCTAssertFalse(LaunchAgentInstaller.needsHelperPathRepair(plistURL: plistURL, currentHelperURL: mountedHelper))
    }

    func testPackagedHelperURLSupportsMacOSAndLegacyHelpersLayouts() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let unifiedBundle = directory.appendingPathComponent("Unified.app", isDirectory: true)
        let macOSHelper = unifiedBundle.appendingPathComponent("Contents/MacOS/CodexModelSync")
        try FileManager.default.createDirectory(at: macOSHelper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: macOSHelper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: macOSHelper.path)
        XCTAssertEqual(LaunchAgentInstaller.packagedHelperURL(in: unifiedBundle), macOSHelper)

        let legacyBundle = directory.appendingPathComponent("Legacy.app", isDirectory: true)
        let legacyHelper = legacyBundle.appendingPathComponent("Contents/Helpers/CodexModelSync")
        try FileManager.default.createDirectory(at: legacyHelper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: legacyHelper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: legacyHelper.path)
        XCTAssertEqual(LaunchAgentInstaller.packagedHelperURL(in: legacyBundle), legacyHelper)

        let emptyBundle = directory.appendingPathComponent("Empty.app", isDirectory: true)
        XCTAssertEqual(
            LaunchAgentInstaller.packagedHelperURL(in: emptyBundle),
            emptyBundle.appendingPathComponent("Contents/MacOS/CodexModelSync")
        )
    }

    func testOPLPathsAdoptsLegacyCodexModelManagerAndMaintainsFallback() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("opl-fleet-bridge-adopt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let legacyDir = home.appendingPathComponent("Library/Application Support/CodexModelManager", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        try Data(#"{"legacy":true}"#.utf8).write(to: legacyDir.appendingPathComponent("config.json"))

        // Before migration, defaultSupportDirectory falls back losslessly to existing legacy directory
        XCTAssertEqual(
            AppConfiguration.defaultSupportDirectory(homeDirectory: home, environment: [:]).standardizedFileURL,
            legacyDir.standardizedFileURL
        )

        // Migration moves directory to OPL/config/opl-fleet-bridge and leaves compatibility symlink
        let receipt = try XCTUnwrap(
            AppConfiguration.adoptLegacySupportDirectoryIfNeeded(homeDirectory: home, environment: [:])
        )
        XCTAssertTrue(receipt.compatibilitySymlinkCreated)
        let canonicalDir = home.appendingPathComponent("Library/Application Support/OPL/config/opl-fleet-bridge", isDirectory: true)
        XCTAssertEqual(
            AppConfiguration.defaultSupportDirectory(homeDirectory: home, environment: [:]).standardizedFileURL,
            canonicalDir.standardizedFileURL
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: canonicalDir.appendingPathComponent("config.json").path))
        XCTAssertEqual(
            try String(contentsOf: legacyDir.appendingPathComponent("config.json"), encoding: .utf8),
            #"{"legacy":true}"#
        )
    }

    private func makeConfiguration(customSourcePath: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("config.json")
        let object: [String: Any] = [
            "backupDirectoryPath": "~/.codex/backups/model-catalog",
            "codexRuntimePath": "/usr/bin/true",
            "customSourcePath": customSourcePath,
            "errorLogPath": "/var/tmp/model-catalog-sync.error.log",
            "launchAgentLabel": "com.example.model-catalog-sync",
            "launchAgentPlistPath": "/var/tmp/com.example.model-catalog-sync.plist",
            "mergedCatalogPath": "/var/tmp/models.json",
            "syncLogPath": "/var/tmp/model-catalog-sync.log"
        ]
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted])
        try data.write(to: url, options: .atomic)
        return url
    }
}

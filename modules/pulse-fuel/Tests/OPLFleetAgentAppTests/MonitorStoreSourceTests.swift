import Foundation
import OPLFleetAgentCore
import OPLMacMenuBarKit
import XCTest

@testable import OPLFleetAgent

@MainActor
final class MonitorStoreSourceTests: XCTestCase {
  func testCombinesSourcesAndPersistsIndependentSourceToggles() async throws {
    let isolated = try OPLIsolatedTestDefaults(prefix: "opl-fleet-agent-app-tests")
    let defaults = isolated.defaults
    defer { isolated.cleanup() }

    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("opl-fleet-store-tests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let now = Date()
    let codexHome = root.appendingPathComponent("codex", isDirectory: true)
    let agyBrain = root.appendingPathComponent("agy/brain", isDirectory: true)
    try writeCodexLog(in: codexHome, now: now, total: 600)
    try writeAntigravityLog(
      in: agyBrain, now: now, uncachedInput: 400, cacheRead: 1_000, output: 400)

    let store = MonitorStore(
      codexHome: codexHome,
      antigravityBrainRoots: [agyBrain],
      userDefaults: defaults,
      enableGatewayIntegration: false
    )

    XCTAssertTrue(store.codexEnabled)
    XCTAssertTrue(store.antigravityEnabled)

    await store.refresh(now: now)
    // Combined: 600 + 1800 = 2400 tokens / 60s = 40.0 t/s
    XCTAssertEqual(store.snapshot.oneMinute.totalTokens, 2_400)
    XCTAssertEqual(store.menuBarTitle, "40 t/s")
    XCTAssertEqual(store.breakdown(for: .codex)?.snapshot.oneMinute.totalTokens, 600)
    XCTAssertEqual(store.breakdown(for: .antigravity)?.snapshot.oneMinute.totalTokens, 1_800)

    store.setSourceEnabled(false, for: .codex)
    try await Task.sleep(for: .milliseconds(150))
    XCTAssertFalse(store.codexEnabled)
    XCTAssertEqual(
      defaults.object(forKey: UsageSourceConfiguration.codexEnabledDefaultsKey) as? Bool,
      false
    )
    XCTAssertEqual(store.snapshot.oneMinute.totalTokens, 1_800)
    XCTAssertEqual(store.menuBarTitle, "30 t/s")

    store.setSourceEnabled(false, for: .antigravity)
    try await Task.sleep(for: .milliseconds(150))
    XCTAssertFalse(store.antigravityEnabled)
    XCTAssertEqual(store.menuBarTitle, "-- t/s")

    let reloaded = MonitorStore(
      codexHome: codexHome,
      antigravityBrainRoots: [agyBrain],
      userDefaults: defaults,
      enableGatewayIntegration: false
    )
    XCTAssertFalse(reloaded.codexEnabled)
    XCTAssertFalse(reloaded.antigravityEnabled)
  }

  func testMigratedHardwareFingerprintUpdatesMachineIDAndRotatesDeviceKey() throws {
    let isolated = try OPLIsolatedTestDefaults(prefix: "opl-fleet-agent-migration-tests")
    let defaults = isolated.defaults
    defer { isolated.cleanup() }

    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("opl-fleet-migration-tests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    defaults.set("gaofeng-mbp-m4max", forKey: AmbientOpsMachineIdentity.machineIDDefaultsKey)
    defaults.set(
      "old-mbp-fingerprint",
      forKey: AmbientOpsMachineIdentity.hardwareFingerprintDefaultsKey
    )
    defaults.set(false, forKey: "ambientOpsEnabled")

    let backend = MigrationFakeKeychainBackend()
    let keychain = AmbientOpsKeychain(backend: backend)

    let store = MonitorStore(
      codexHome: root.appendingPathComponent("codex", isDirectory: true),
      antigravityBrainRoots: [root.appendingPathComponent("agy/brain", isDirectory: true)],
      userDefaults: defaults,
      enableGatewayIntegration: true,
      hardwareFingerprint: "new-mini-fingerprint",
      hostNameProvider: { "Gaofeng-Mini" },
      ambientKeychain: keychain
    )

    XCTAssertEqual(store.ambientMachineID, "gaofeng-mini")
    XCTAssertEqual(
      defaults.string(forKey: AmbientOpsMachineIdentity.machineIDDefaultsKey),
      "gaofeng-mini"
    )
    XCTAssertEqual(
      defaults.string(forKey: AmbientOpsMachineIdentity.hardwareFingerprintDefaultsKey),
      "new-mini-fingerprint"
    )
    XCTAssertEqual(backend.deletedServices, [AmbientOpsKeychain.deviceKeyService])

    // Manual override followed by resetAmbientMachineID restores host-derived ID and rotates key.
    defaults.set("custom-alias", forKey: AmbientOpsMachineIdentity.machineIDDefaultsKey)
    let customStore = MonitorStore(
      codexHome: root.appendingPathComponent("codex", isDirectory: true),
      antigravityBrainRoots: [root.appendingPathComponent("agy/brain", isDirectory: true)],
      userDefaults: defaults,
      enableGatewayIntegration: true,
      hardwareFingerprint: "new-mini-fingerprint",
      hostNameProvider: { "Gaofeng-Mini" },
      ambientKeychain: keychain
    )
    XCTAssertEqual(customStore.ambientMachineID, "custom-alias")
    XCTAssertEqual(customStore.defaultAmbientMachineID, "gaofeng-mini")
    customStore.resetAmbientMachineID()
    XCTAssertEqual(customStore.ambientMachineID, "gaofeng-mini")
    XCTAssertEqual(
      defaults.string(forKey: AmbientOpsMachineIdentity.machineIDDefaultsKey),
      "gaofeng-mini"
    )
    XCTAssertEqual(
      backend.deletedServices,
      [AmbientOpsKeychain.deviceKeyService, AmbientOpsKeychain.deviceKeyService]
    )
  }

  func testMigratesLegacyStandaloneAgentCockpitPreferencesOnce() throws {
    let isolated = try OPLIsolatedTestDefaults(prefix: "opl-fleet-agent-migration-tests")
    let defaults = isolated.defaults
    defer { isolated.cleanup() }

    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("opl-fleet-legacy-cockpit-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let manualEndpoint = ["ht", "tp", "://", "192.168.1.170:8787"].joined()
    let legacyDomain: [String: Any] = [
      "ambientOpsEnabled": true,
      "ambientOpsAutoDiscover": false,
      "ambientOpsManualURL": manualEndpoint,
      "ambientOpsInstanceID": "ao-5fe778791a09f38c",
      "ambientOpsPet": "none",
    ]

    let store = MonitorStore(
      codexHome: root.appendingPathComponent("codex", isDirectory: true),
      antigravityBrainRoots: [root.appendingPathComponent("agy/brain", isDirectory: true)],
      userDefaults: defaults,
      legacyAmbientDefaults: legacyDomain,
      enableGatewayIntegration: false
    )

    XCTAssertTrue(store.ambientEnabled)
    XCTAssertFalse(store.ambientAutoDiscover)
    XCTAssertEqual(store.ambientManualURL, manualEndpoint)
    XCTAssertEqual(store.ambientPet, .none)

    store.setAmbientAutoDiscover(true)
    let reloaded = MonitorStore(
      codexHome: root.appendingPathComponent("codex", isDirectory: true),
      antigravityBrainRoots: [root.appendingPathComponent("agy/brain", isDirectory: true)],
      userDefaults: defaults,
      legacyAmbientDefaults: legacyDomain,
      enableGatewayIntegration: false
    )
    XCTAssertTrue(reloaded.ambientAutoDiscover)
  }

  func testLegacyMigrationRejectsFalseAutoDiscoverWhenManualURLIsEmpty() throws {
    let isolated = try OPLIsolatedTestDefaults(prefix: "opl-fleet-agent-migration-tests")
    let defaults = isolated.defaults
    defer { isolated.cleanup() }

    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("opl-fleet-legacy-empty-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let store = MonitorStore(
      codexHome: root.appendingPathComponent("codex", isDirectory: true),
      antigravityBrainRoots: [root.appendingPathComponent("agy/brain", isDirectory: true)],
      userDefaults: defaults,
      legacyAmbientDefaults: [
        "ambientOpsAutoDiscover": false,
        "ambientOpsManualURL": "   ",
      ],
      enableGatewayIntegration: false
    )

    XCTAssertTrue(store.ambientAutoDiscover)
    XCTAssertEqual(store.ambientManualURL, "")
  }

  func testForceRefreshInvalidatesFuelPluginCaches() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("monitor-store-force-refresh-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let codexHome = root.appendingPathComponent("codex", isDirectory: true)
    let agyBrain = root.appendingPathComponent("brain", isDirectory: true)
    let suiteName = "MonitorStoreForceRefresh-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    final class CountingQuotaPlugin: FuelQuotaPlugin, @unchecked Sendable {
      let pluginID = "counting-test"
      let supportedProviderIDs: Set<String> = [FuelProviderID.geminiApp]
      var invalidateCount = 0
      var fetchCount = 0

      func invalidateCache() {
        invalidateCount += 1
      }

      func fetchQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot? {
        fetchCount += 1
        return FuelQuotaPluginSnapshot(
          pluginID: pluginID,
          primaryWindow: SubscriptionRateWindow(
            label: "5h 会话窗口",
            usedPercent: 20,
            resetsAt: now.addingTimeInterval(3600),
            resetHint: "1h 0m 后重置"
          ),
          secondaryWindow: nil,
          observedAt: now,
          accountHint: nil
        )
      }
    }

    let plugin = CountingQuotaPlugin()
    let collector = DualTrackFuelCollector(
      homeDirectory: root,
      codexHome: codexHome,
      enableLiveAntigravityServerProbe: false,
      plugins: [plugin]
    )
    let store = MonitorStore(
      codexHome: codexHome,
      antigravityBrainRoots: [agyBrain],
      userDefaults: defaults,
      legacyAmbientDefaults: [:],
      enableGatewayIntegration: false,
      fuelCollector: collector
    )

    let now = Date(timeIntervalSince1970: 1_798_350_000)
    await store.refresh(now: now)
    XCTAssertEqual(plugin.invalidateCount, 0)
    XCTAssertGreaterThanOrEqual(plugin.fetchCount, 1)

    await store.forceRefresh(now: now.addingTimeInterval(5))
    XCTAssertEqual(plugin.invalidateCount, 1)
    XCTAssertGreaterThanOrEqual(plugin.fetchCount, 2)
  }

  private func writeCodexLog(in codexHome: URL, now: Date, total: Int64) throws {
    let sessions = codexHome.appendingPathComponent("sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    let ts = now.addingTimeInterval(-5).formatted(.iso8601)
    let input = total - 100
    let output: Int64 = 100
    let content =
      [
        #"{"timestamp":"\#(ts)","type":"session_meta","payload":{"id":"codex-store","model_provider":"openai"}}"#,
        #"{"timestamp":"\#(ts)","type":"turn_context","payload":{"model":"gpt-5"}}"#,
        #"{"timestamp":"\#(ts)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\#(input),"output_tokens":\#(output),"total_tokens":\#(total)},"last_token_usage":{"input_tokens":\#(input),"output_tokens":\#(output),"total_tokens":\#(total)}}}}"#,
      ].joined(separator: "\n") + "\n"
    let logURL = sessions.appendingPathComponent("rollout-store.jsonl")
    try Data(content.utf8).write(to: logURL)
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: logURL.path)
  }

  private func writeAntigravityLog(
    in brainRoot: URL,
    now: Date,
    uncachedInput: Int64,
    cacheRead: Int64,
    output: Int64
  ) throws {
    let logs = brainRoot.appendingPathComponent(
      "conv-store/.system_generated/logs", isDirectory: true)
    try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
    let ts = now.addingTimeInterval(-5).formatted(.iso8601)
    let line =
      #"{"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"\#(ts)","model":"gemini-4-neon-xhigh","input_tokens":\#(uncachedInput),"cache_read_tokens":\#(cacheRead),"output_tokens":\#(output)}"#
      + "\n"
    let transcript = logs.appendingPathComponent("transcript.jsonl")
    try Data(line.utf8).write(to: transcript)
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: transcript.path)
  }
}

private final class MigrationFakeKeychainBackend: AmbientOpsKeychainBackend, @unchecked Sendable {
  private(set) var deletedServices: [String] = []

  func read(service: String, account: String) -> AmbientOpsKeychainRead {
    AmbientOpsKeychainRead(status: errSecItemNotFound, data: nil)
  }

  func add(service: String, account: String, data: Data) -> OSStatus {
    errSecSuccess
  }

  func delete(service: String, account: String) -> OSStatus {
    deletedServices.append(service)
    return errSecSuccess
  }
}

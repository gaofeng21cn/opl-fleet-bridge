import Foundation
import OPLFleetAgentCore
import XCTest

final class DualTrackFuelCollectorTests: XCTestCase {
  func testGatewayActiveOverridesLocalSubscriptionAndMarksBackupAvailable() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("dual-track-fuel-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let codexHome = root.appendingPathComponent(".codex", isDirectory: true)
    let claudeHome = root.appendingPathComponent(".claude", isDirectory: true)
    let oplGatewayCreds = root.appendingPathComponent(".opl/state/gateway", isDirectory: true)
    let agySubDir = root.appendingPathComponent(".gemini/antigravity", isDirectory: true)

    try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: claudeHome, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: oplGatewayCreds, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: agySubDir, withIntermediateDirectories: true)

    // Local ChatGPT subscription session exists, AND config.toml points to 模型网关.
    try Data(#"{"tokens":{"access_token":"sub-jwt-placeholder"}}"#.utf8)
      .write(to: codexHome.appendingPathComponent("auth.json"))
    let codexConfig = """
      model_provider = "opl"

      [model_providers.opl]
      base_url = "https://gateway.medopl.com/v1"
      """
    try Data(codexConfig.utf8).write(to: codexHome.appendingPathComponent("config.toml"))

    // Claude has local subscription credentials, AND Gateway routing override is active.
    try Data(#"{"claudeAiOauth":true}"#.utf8)
      .write(to: claudeHome.appendingPathComponent(".credentials.json"))

    // AGY has 模型网关 gemini-credentials.json AND local antigravity dir.
    try Data(#"{"group":"gemini"}"#.utf8)
      .write(to: oplGatewayCreds.appendingPathComponent("gemini-credentials.json"))

    let collector = DualTrackFuelCollector(
      homeDirectory: root,
      codexHome: codexHome,
      claudeHome: claudeHome,
      enableLiveAntigravityServerProbe: false
    )

    let statuses = collector.collect(
      gatewayRoutingModes: ["claude": "gateway_active"],
      gatewayOriginHost: "gateway.medopl.com"
    )

    let codex = try XCTUnwrap(statuses.first { $0.providerID == FuelProviderID.codex })
    XCTAssertEqual(codex.displayName, "Codex")
    XCTAssertEqual(codex.billingMode, .oplGatewayAPIKey)
    XCTAssertEqual(codex.accountOrEndpointLabel, "模型网关")
    XCTAssertEqual(codex.gatewayGroupSlug, "codex")
    XCTAssertTrue(codex.backupSubscriptionAvailable)
    XCTAssertNil(codex.primaryWindow)

    let claude = try XCTUnwrap(statuses.first { $0.providerID == FuelProviderID.claude })
    XCTAssertEqual(claude.billingMode, .oplGatewayAPIKey)
    XCTAssertEqual(claude.accountOrEndpointLabel, "模型网关")
    XCTAssertEqual(claude.gatewayGroupSlug, "claude")
    XCTAssertTrue(claude.backupSubscriptionAvailable)

    let agyCLI = try XCTUnwrap(statuses.first { $0.providerID == FuelProviderID.antigravityCLI })
    XCTAssertEqual(agyCLI.displayName, "Antigravity CLI")
    XCTAssertEqual(agyCLI.billingMode, .oplGatewayAPIKey)
    XCTAssertEqual(agyCLI.accountOrEndpointLabel, "模型网关")
    XCTAssertEqual(agyCLI.gatewayGroupSlug, "gemini")
    XCTAssertFalse(agyCLI.backupSubscriptionAvailable)
    XCTAssertNil(statuses.first { $0.providerID == FuelProviderID.antigravity })
    XCTAssertNil(statuses.first { $0.providerID == FuelProviderID.geminiApp })
  }

  func testOfficialSubscriptionParsesNativeCodexSessionRateLimitsAndCountdowns() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("dual-track-sub-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let codexHome = root.appendingPathComponent(".codex", isDirectory: true)
    let sessionsDir = codexHome.appendingPathComponent("sessions/2026/12/05", isDirectory: true)
    try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)

    let now = Date(timeIntervalSince1970: 1_765_000_000)
    let reset5h = Int(now.addingTimeInterval(2 * 3600 + 15 * 60).timeIntervalSince1970)
    let reset7d = Int(now.addingTimeInterval(3 * 86400 + 4 * 3600).timeIntervalSince1970)
    let sessionLog = """
      {"type":"session_meta","payload":{"id":"s1"}}
      {"type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":34.0,"window_minutes":300,"resets_at":\(reset5h)},"secondary":{"used_percent":18.5,"window_minutes":10080,"resets_at":\(reset7d)}}}}
      """
    let logFile = sessionsDir.appendingPathComponent("rollout-test.jsonl")
    try Data(sessionLog.utf8).write(to: logFile)
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: logFile.path)

    let collector = DualTrackFuelCollector(
      homeDirectory: root,
      codexHome: codexHome,
      enableLiveAntigravityServerProbe: false
    )
    let statuses = collector.collect(now: now)

    let codex = try XCTUnwrap(statuses.first { $0.providerID == FuelProviderID.codex })
    XCTAssertEqual(codex.billingMode, .officialSubscription)
    XCTAssertEqual(codex.sourcePluginID, "codex-session-jsonl")
    let primary = try XCTUnwrap(codex.primaryWindow)
    XCTAssertEqual(primary.label, "5h 会话窗口")
    XCTAssertEqual(primary.usedPercent, 34.0, accuracy: 0.01)
    XCTAssertEqual(primary.remainingPercent, 66.0, accuracy: 0.01)
    XCTAssertEqual(primary.resetHint, "2h 15m 后重置")

    let secondary = try XCTUnwrap(codex.secondaryWindow)
    XCTAssertEqual(secondary.label, "7d 周限额")
    XCTAssertEqual(secondary.remainingPercent, 81.5, accuracy: 0.01)
    XCTAssertEqual(secondary.resetHint, "3d 4h 后重置")
  }

  func testCustomThirdPartyEndpointResolvesToCustomAPIKey() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("dual-track-custom-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let codexHome = root.appendingPathComponent(".codex", isDirectory: true)
    let claudeHome = root.appendingPathComponent(".claude", isDirectory: true)
    try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: claudeHome, withIntermediateDirectories: true)

    let codexConfig = """
      model_provider = "openrouter"

      [model_providers.openrouter]
      base_url = "https://openrouter.ai/api/v1"
      """
    try Data(codexConfig.utf8).write(to: codexHome.appendingPathComponent("config.toml"))
    try Data(#"{"env":{"ANTHROPIC_BASE_URL":"https://api.deepseek.com/anthropic"}}"#.utf8)
      .write(to: claudeHome.appendingPathComponent("settings.json"))

    let collector = DualTrackFuelCollector(
      homeDirectory: root,
      codexHome: codexHome,
      claudeHome: claudeHome,
      enableLiveAntigravityServerProbe: false
    )
    let statuses = collector.collect()

    let codex = try XCTUnwrap(statuses.first { $0.providerID == FuelProviderID.codex })
    XCTAssertEqual(codex.displayName, "Codex")
    XCTAssertEqual(codex.billingMode, .customAPIKey)
    XCTAssertEqual(codex.accountOrEndpointLabel, "API")

    let claude = try XCTUnwrap(statuses.first { $0.providerID == FuelProviderID.claude })
    XCTAssertEqual(claude.billingMode, .customAPIKey)
    XCTAssertEqual(claude.accountOrEndpointLabel, "API")
  }

  func testSeparatesCodexAntigravityAndGeminiAppQuotasAndRejectsLegacyGeminiCLI() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("dual-track-three-pools-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let now = Date(timeIntervalSince1970: 1_765_000_000)
    let iso = ISO8601DateFormatter()
    let nowISO = iso.string(from: now.addingTimeInterval(-60))
    let reset5hISO = iso.string(from: now.addingTimeInterval(3 * 3600))
    let reset7dISO = iso.string(from: now.addingTimeInterval(5 * 86400))

    // 1. Codex native JSONL session rate limits (used 20% / 10%)
    let codexHome = root.appendingPathComponent(".codex", isDirectory: true)
    let sessionsDir = codexHome.appendingPathComponent("sessions/2026/12/05", isDirectory: true)
    try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
    let reset5hEpoch = Int(now.addingTimeInterval(4 * 3600).timeIntervalSince1970)
    let reset7dEpoch = Int(now.addingTimeInterval(6 * 86400).timeIntervalSince1970)
    let codexLog = """
      {"type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":20.0,"window_minutes":300,"resets_at":\(reset5hEpoch)},"secondary":{"used_percent":10.0,"window_minutes":10080,"resets_at":\(reset7dEpoch)}}}}
      """
    let logURL = sessionsDir.appendingPathComponent("rollout-1.jsonl")
    try Data(codexLog.utf8).write(to: logURL)
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: logURL.path)

    // 2. Antigravity local language_server RetrieveUserQuotaSummary response (remaining 72% 5h / 85% weekly -> used 28% / 15%)
    let agyServerJSON = """
      {
        "response": {
          "groups": [
            {
              "displayName": "Gemini Models",
              "buckets": [
                { "bucketId": "gemini-5h", "displayName": "Five Hour Limit", "window": "5h", "remainingFraction": 0.72, "resetTime": "\(reset5hISO)" },
                { "bucketId": "gemini-weekly", "displayName": "Weekly Limit", "window": "weekly", "remainingFraction": 0.85, "resetTime": "\(reset7dISO)" }
              ]
            }
          ]
        }
      }
      """
    let agySnap = try XCTUnwrap(
      AntigravityLocalServerQuotaPlugin.parseQuotaResponseData(
        Data(agyServerJSON.utf8),
        now: now
      )
    )

    // 3. CodexBar widget-snapshot.json providing Gemini App (`source: "web"`) AND Antigravity backup (verify Antigravity does NOT overwrite Gemini App)
    let codexBarURL = root.appendingPathComponent("widget-snapshot.json")
    let widgetJSON = """
      {
        "generatedAt": "\(nowISO)",
        "enabledProviders": ["gemini", "antigravity"],
        "entries": [
          {
            "provider": "gemini",
            "source": "web",
            "primary": { "usedPercent": 12.0, "resetsAt": "\(reset5hISO)" },
            "secondary": { "usedPercent": 39.0, "resetsAt": "\(reset7dISO)" }
          },
          {
            "provider": "antigravity",
            "primary": { "usedPercent": 55.0, "resetsAt": "\(reset5hISO)" },
            "secondary": { "usedPercent": 60.0, "resetsAt": "\(reset7dISO)" }
          }
        ]
      }
      """
    try Data(widgetJSON.utf8).write(to: codexBarURL)

    let collector = DualTrackFuelCollector(
      homeDirectory: root,
      codexHome: codexHome,
      codexBarCacheURL: codexBarURL,
      plugins: [
        AntigravityLocalServerQuotaPlugin(enableLiveProcessProbe: false) { _ in agySnap },
        CodexBarQuotaPlugin(homeDirectory: root, explicitCacheURL: codexBarURL),
        CodexSessionQuotaPlugin(codexHome: codexHome),
      ]
    )

    let statuses = collector.collect(now: now)
    XCTAssertEqual(statuses.map(\.providerID), ["codex", "antigravity", "gemini_app"])

    let codex = try XCTUnwrap(statuses.first { $0.providerID == "codex" })
    XCTAssertEqual(try XCTUnwrap(codex.primaryWindow?.remainingPercent), 80.0, accuracy: 0.01)

    let antigravity = try XCTUnwrap(statuses.first { $0.providerID == "antigravity" })
    XCTAssertEqual(antigravity.displayName, "Antigravity")
    XCTAssertEqual(antigravity.sourcePluginID, "antigravity-local-server")
    XCTAssertEqual(try XCTUnwrap(antigravity.primaryWindow?.remainingPercent), 72.0, accuracy: 0.01)
    XCTAssertEqual(
      try XCTUnwrap(antigravity.secondaryWindow?.remainingPercent), 85.0, accuracy: 0.01)

    let geminiApp = try XCTUnwrap(statuses.first { $0.providerID == "gemini_app" })
    XCTAssertEqual(geminiApp.displayName, "Gemini App")
    XCTAssertEqual(geminiApp.sourcePluginID, "codexbar")
    XCTAssertEqual(try XCTUnwrap(geminiApp.primaryWindow?.remainingPercent), 88.0, accuracy: 0.01)
    XCTAssertEqual(
      try XCTUnwrap(geminiApp.secondaryWindow?.remainingPercent), 61.0, accuracy: 0.01)

    // Verify legacy `gemini` CLI source (`source: "cli"`) is strictly rejected rather than masquerading as Gemini App.
    let cliOnlyJSON = """
      {
        "generatedAt": "\(nowISO)",
        "entries": [
          {
            "provider": "gemini",
            "source": "cli",
            "primary": { "usedPercent": 50.0, "resetsAt": "\(reset5hISO)" }
          }
        ]
      }
      """
    let cliParsed = CodexBarQuotaPlugin.parseSnapshotData(Data(cliOnlyJSON.utf8), now: now)
    XCTAssertNil(cliParsed[FuelProviderID.geminiApp])
  }

  func testFailOpenHidesUnavailableOrStalePluginQuotasWithoutErrors() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("dual-track-fail-open-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let now = Date(timeIntervalSince1970: 1_765_000_000)
    let iso = ISO8601DateFormatter()

    // Simulate CodexBar stopped 3 hours ago (snapshot older than 45m TTL) + Antigravity local dirs present but app closed.
    let agyDir = root.appendingPathComponent(".gemini/antigravity", isDirectory: true)
    try FileManager.default.createDirectory(at: agyDir, withIntermediateDirectories: true)

    let staleURL = root.appendingPathComponent("stale-widget-snapshot.json")
    let staleISO = iso.string(from: now.addingTimeInterval(-3 * 3600))
    let resetISO = iso.string(from: now.addingTimeInterval(2 * 3600))
    let staleJSON = """
      {
        "generatedAt": "\(staleISO)",
        "entries": [
          { "provider": "gemini", "source": "web", "primary": { "usedPercent": 15.0, "resetsAt": "\(resetISO)" } },
          { "provider": "antigravity", "primary": { "usedPercent": 25.0, "resetsAt": "\(resetISO)" } }
        ]
      }
      """
    try Data(staleJSON.utf8).write(to: staleURL)

    let collector = DualTrackFuelCollector(
      homeDirectory: root,
      codexBarCacheURL: staleURL,
      enableLiveAntigravityServerProbe: false,
      snapshotTTL: 45 * 60
    )

    // Both stale CodexBar entries and closed Antigravity server fail open cleanly -> empty list, zero crash/error.
    let statuses = collector.collect(now: now)
    XCTAssertTrue(statuses.isEmpty)

    // Corrupted JSON file also fails open silently.
    try Data("{broken-json".utf8).write(to: staleURL)
    XCTAssertTrue(collector.collect(now: now).isEmpty)
  }

  func testSidecarPluginParsesGeminiAppGXUPoolsAndTaskCounterFailsOpen() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("dual-track-gxu-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let now = Date(timeIntervalSince1970: 1_765_000_000)
    let iso = ISO8601DateFormatter()
    let nowISO = iso.string(from: now.addingTimeInterval(-30))
    let r5h = iso.string(from: now.addingTimeInterval(90 * 60))
    let r7d = iso.string(from: now.addingTimeInterval(2 * 86400))

    let sidecarDir = root.appendingPathComponent("fuel-plugins", isDirectory: true)
    try FileManager.default.createDirectory(at: sidecarDir, withIntermediateDirectories: true)
    let gxuPayload = """
      {
        "updatedAt": "\(nowISO)",
        "data": {
          "viewer": {
            "rpcs": {
              "getUsageInfo": {
                "pools": [
                  { "budgetPoolType": "GXU_FIVE_HOURLY", "percentageUsed": 0.25, "gxu": { "windowRefreshesAt": "\(r5h)" } },
                  { "budgetPoolType": "GXU_WEEKLY", "percentageUsed": 0.40, "gxu": { "windowRefreshesAt": "\(r7d)" } }
                ]
              }
            }
          }
        }
      }
      """
    try Data(gxuPayload.utf8).write(to: sidecarDir.appendingPathComponent("gemini_app.json"))

    let collector = DualTrackFuelCollector(
      homeDirectory: root,
      sidecarDirectoryURL: sidecarDir,
      enableLiveAntigravityServerProbe: false
    )
    let statuses = collector.collect(now: now)
    let gemini = try XCTUnwrap(statuses.first { $0.providerID == FuelProviderID.geminiApp })
    XCTAssertEqual(gemini.sourcePluginID, "opl-fuel-sidecar")
    XCTAssertEqual(try XCTUnwrap(gemini.primaryWindow?.remainingPercent), 75.0, accuracy: 0.01)
    XCTAssertEqual(gemini.primaryWindow?.resetHint, "1h 30m 后重置")
    XCTAssertEqual(try XCTUnwrap(gemini.secondaryWindow?.remainingPercent), 60.0, accuracy: 0.01)

    // Verify GeminiAppTaskSessionCounter counts only active (< 2m) task workspaces and fails open on missing root.
    let missingCounter = GeminiAppTaskSessionCounter(
      tasksRootURL: root.appendingPathComponent("missing-tasks", isDirectory: true)
    )
    XCTAssertEqual(missingCounter.activeSessionCount(now: now), 0)

    let tasksRoot = root.appendingPathComponent(".gemini/tasks", isDirectory: true)
    let activeWS = tasksRoot.appendingPathComponent("c_active1/workspace", isDirectory: true)
    let idleWS = tasksRoot.appendingPathComponent("c_idle2/workspace", isDirectory: true)
    try FileManager.default.createDirectory(at: activeWS, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: idleWS, withIntermediateDirectories: true)
    try FileManager.default.setAttributes(
      [.modificationDate: now.addingTimeInterval(-30)],
      ofItemAtPath: activeWS.path
    )
    try FileManager.default.setAttributes(
      [.modificationDate: now.addingTimeInterval(-600)],
      ofItemAtPath: idleWS.deletingLastPathComponent().path
    )
    try FileManager.default.setAttributes(
      [.modificationDate: now.addingTimeInterval(-600)],
      ofItemAtPath: idleWS.path
    )

    let counter = GeminiAppTaskSessionCounter(tasksRootURL: tasksRoot)
    XCTAssertEqual(counter.activeSessionCount(now: now), 1)
  }

  func testGatewayActiveRetainsOfficialSubscriptionWindowsAndNormalizesCodexBarQuirks() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("dual-track-codexbar-cli-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let now = Date(timeIntervalSince1970: 1_796_478_000)
    let iso = ISO8601DateFormatter()
    let reset5hISO = iso.string(from: now.addingTimeInterval(3 * 3600))
    let reset7dISO = iso.string(from: now.addingTimeInterval(3 * 86_400))

    let codexHome = root.appendingPathComponent(".codex", isDirectory: true)
    try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
    try Data(#"{"tokens":{"access_token":"sub-jwt-placeholder"}}"#.utf8)
      .write(to: codexHome.appendingPathComponent("auth.json"))
    let codexConfig = """
      model_provider = "opl"

      [model_providers.opl]
      base_url = "https://gateway.medopl.com/v1"
      """
    try Data(codexConfig.utf8).write(to: codexHome.appendingPathComponent("config.toml"))

    // Exact live `codexbar usage --format json` array shape:
    // - antigravity reports 10080m weekly in `primary` and 300m 5h in `secondary` with sentinel `1970-01-01T00:00:00Z`
    // - gemini reports `"source": "Gemini app"`
    // - codex reports `"source": "oauth"`
    let liveCLIJSON = """
      [
        {
          "provider": "antigravity",
          "source": "cli",
          "error": null,
          "primary": { "windowMinutes": 10080, "resetsAt": "\(reset7dISO)", "usedPercent": 79.5 },
          "secondary": { "windowMinutes": 300, "resetsAt": "1970-01-01T00:00:00Z", "usedPercent": 0 }
        },
        {
          "provider": "gemini",
          "source": "Gemini app",
          "error": null,
          "primary": { "windowMinutes": 300, "resetsAt": "\(reset5hISO)", "usedPercent": 16.0 },
          "secondary": { "windowMinutes": 10080, "resetsAt": "\(reset7dISO)", "usedPercent": 35.0 }
        },
        {
          "provider": "codex",
          "source": "oauth",
          "error": null,
          "primary": { "windowMinutes": 300, "resetsAt": "\(reset5hISO)", "usedPercent": 5.0 },
          "secondary": { "windowMinutes": 10080, "resetsAt": "\(reset7dISO)", "usedPercent": 12.0 }
        }
      ]
      """

    let cliPlugin = CodexBarQuotaPlugin(
      homeDirectory: root,
      customCLIRunner: { Data(liveCLIJSON.utf8) }
    )
    // Verify zero TCC-sensitive cross-app container paths are ever probed.
    for path in cliPlugin.nonTCCSnapshotCandidatePaths() {
      XCTAssertFalse(path.contains("Group Containers"))
      XCTAssertFalse(path.contains("Application Support/CodexBar"))
    }

    let collector = DualTrackFuelCollector(
      homeDirectory: root,
      codexHome: codexHome,
      plugins: [cliPlugin]
    )

    let statuses = collector.collect(
      gatewayRoutingModes: ["codex": "gateway_active", "agy": "gateway_active"],
      gatewayOriginHost: "gateway.medopl.com",
      now: now
    )

    let codex = try XCTUnwrap(statuses.first { $0.providerID == FuelProviderID.codex })
    XCTAssertEqual(codex.displayName, "Codex")
    XCTAssertEqual(codex.billingMode, .oplGatewayAPIKey)
    XCTAssertEqual(codex.accountOrEndpointLabel, "模型网关")
    XCTAssertEqual(try XCTUnwrap(codex.primaryWindow?.remainingPercent), 95.0, accuracy: 0.01)
    XCTAssertEqual(try XCTUnwrap(codex.secondaryWindow?.remainingPercent), 88.0, accuracy: 0.01)

    let agy = try XCTUnwrap(statuses.first { $0.providerID == FuelProviderID.antigravity })
    XCTAssertEqual(agy.displayName, "Antigravity")
    XCTAssertEqual(agy.billingMode, .officialSubscription)
    XCTAssertEqual(agy.accountOrEndpointLabel, "Google AI 订阅")
    // Normalized: 5h window in primaryWindow (100% remaining, idle sentinel hint), 7d weekly in secondaryWindow (20.5% remaining).
    XCTAssertEqual(agy.primaryWindow?.label, "5h 会话窗口")
    XCTAssertEqual(try XCTUnwrap(agy.primaryWindow?.remainingPercent), 100.0, accuracy: 0.01)
    XCTAssertNil(agy.primaryWindow?.resetsAt)
    XCTAssertEqual(agy.primaryWindow?.resetHint, "未消耗 · 按需起算")
    XCTAssertEqual(agy.secondaryWindow?.label, "7d 周限额")
    XCTAssertEqual(try XCTUnwrap(agy.secondaryWindow?.remainingPercent), 20.5, accuracy: 0.01)

    let agyCLI = try XCTUnwrap(statuses.first { $0.providerID == FuelProviderID.antigravityCLI })
    XCTAssertEqual(agyCLI.displayName, "Antigravity CLI")
    XCTAssertEqual(agyCLI.billingMode, .oplGatewayAPIKey)
    XCTAssertEqual(agyCLI.accountOrEndpointLabel, "模型网关")
    XCTAssertNil(agyCLI.primaryWindow)
    XCTAssertFalse(agyCLI.backupSubscriptionAvailable)

    let geminiApp = try XCTUnwrap(statuses.first { $0.providerID == FuelProviderID.geminiApp })
    XCTAssertEqual(geminiApp.billingMode, .officialSubscription)
    XCTAssertEqual(geminiApp.accountOrEndpointLabel, "Google AI 订阅")
    XCTAssertEqual(try XCTUnwrap(geminiApp.primaryWindow?.remainingPercent), 84.0, accuracy: 0.01)
    XCTAssertEqual(try XCTUnwrap(geminiApp.secondaryWindow?.remainingPercent), 65.0, accuracy: 0.01)

    // Verify `extraRateWindows` selects active Gemini 5-hour bucket over idle Claude/GPT secondary bucket.
    let extraWindowsJSON = """
      [
        {
          "provider": "antigravity",
          "source": "cli",
          "usage": {
            "primary": { "windowMinutes": 10080, "resetsAt": "\(reset7dISO)", "usedPercent": 80.0 },
            "secondary": { "windowMinutes": 300, "resetsAt": "1970-01-01T00:00:00Z", "usedPercent": 0 },
            "extraRateWindows": [
              { "id": "antigravity-quota-summary-gemini-5h", "title": "Gemini 5-hour", "window": { "windowMinutes": 300, "resetsAt": "\(reset5hISO)", "usedPercent": 2.0 } },
              { "id": "antigravity-quota-summary-3p-5h", "title": "Claude/GPT 5-hour", "window": { "windowMinutes": 300, "resetsAt": "1970-01-01T00:00:00Z", "usedPercent": 0 } }
            ]
          }
        }
      ]
      """
    let parsedExtra = CodexBarQuotaPlugin.parseSnapshotData(Data(extraWindowsJSON.utf8), now: now)
    let agyExtra = try XCTUnwrap(parsedExtra[FuelProviderID.antigravity])
    XCTAssertEqual(try XCTUnwrap(agyExtra.primaryWindow?.remainingPercent), 98.0, accuracy: 0.01)
    XCTAssertEqual(try XCTUnwrap(agyExtra.secondaryWindow?.remainingPercent), 20.0, accuracy: 0.01)
  }

  func testSplitsAntigravityDesktopSubscriptionAndCLIGatewayIndependently() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("dual-track-agy-split-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let now = Date(timeIntervalSince1970: 1_796_480_000)
    let iso = ISO8601DateFormatter()
    let reset5hISO = iso.string(from: now.addingTimeInterval(2 * 3600))
    let reset7dISO = iso.string(from: now.addingTimeInterval(5 * 86_400))

    let crommaBin = root.appendingPathComponent(".crommacode/bin", isDirectory: true)
    let crommaKeys = root.appendingPathComponent(".crommacode/keys", isDirectory: true)
    try FileManager.default.createDirectory(at: crommaBin, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: crommaKeys, withIntermediateDirectories: true)
    let wrapper = crommaBin.appendingPathComponent("agy-opl-gateway")
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: wrapper)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
    try Data("sk-test".utf8).write(
      to: crommaKeys.appendingPathComponent("agent.antigravity-opl-gateway.apiKey.key"))

    let agySnap = FuelQuotaPluginSnapshot(
      pluginID: "antigravity-local-server",
      primaryWindow: SubscriptionRateWindow(
        label: "5h 会话窗口",
        usedPercent: 11.0,
        resetsAt: iso.date(from: reset5hISO),
        resetHint: "2h 0m 后重置"
      ),
      secondaryWindow: SubscriptionRateWindow(
        label: "7d 周限额",
        usedPercent: 4.0,
        resetsAt: iso.date(from: reset7dISO),
        resetHint: "5d 0h 后重置"
      )
    )

    let collector = DualTrackFuelCollector(
      homeDirectory: root,
      plugins: [AntigravityLocalServerQuotaPlugin(enableLiveProcessProbe: false) { _ in agySnap }]
    )
    let statuses = collector.collect(gatewayRoutingModes: ["agy": "gateway_active"], now: now)

    let desktop = try XCTUnwrap(statuses.first { $0.providerID == FuelProviderID.antigravity })
    XCTAssertEqual(desktop.displayName, "Antigravity")
    XCTAssertEqual(desktop.billingMode, .officialSubscription)
    XCTAssertEqual(desktop.accountOrEndpointLabel, "Google AI 订阅")
    XCTAssertEqual(try XCTUnwrap(desktop.primaryWindow?.remainingPercent), 89.0, accuracy: 0.01)

    let cli = try XCTUnwrap(statuses.first { $0.providerID == FuelProviderID.antigravityCLI })
    XCTAssertEqual(cli.displayName, "Antigravity CLI")
    XCTAssertEqual(cli.billingMode, .oplGatewayAPIKey)
    XCTAssertEqual(cli.accountOrEndpointLabel, "模型网关")
    XCTAssertNil(cli.primaryWindow)
    XCTAssertFalse(cli.backupSubscriptionAvailable)
  }

  func testCodexBarFreshCacheMissDoesNotInvokeFallbackOrClobberGeminiApp() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("dual-track-no-clobber-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let now = Date(timeIntervalSince1970: 1_796_481_000)
    let iso = ISO8601DateFormatter()
    let reset5hISO = iso.string(from: now.addingTimeInterval(2 * 3600))
    let reset7dISO = iso.string(from: now.addingTimeInterval(4 * 86_400))

    let cacheDir = root.appendingPathComponent(".local/state/opl-fleet/fuel-plugins", isDirectory: true)
    try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    let hostCacheURL = cacheDir.appendingPathComponent(".codexbar-cli-cache.json")
    let hostWrittenJSON = """
      [
        {
          "provider": "codex",
          "source": "oauth",
          "primary": { "windowMinutes": 300, "resetsAt": "\(reset5hISO)", "usedPercent": 0.0 }
        },
        {
          "provider": "gemini",
          "source": "Gemini app",
          "primary": { "windowMinutes": 300, "resetsAt": "\(reset5hISO)", "usedPercent": 98.0 },
          "secondary": { "windowMinutes": 10080, "resetsAt": "\(reset7dISO)", "usedPercent": 42.0 }
        }
      ]
      """
    try Data(hostWrittenJSON.utf8).write(to: hostCacheURL)
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: hostCacheURL.path)

    final class CounterBox: @unchecked Sendable {
      var calls = 0
    }
    let counter = CounterBox()
    let plugin = CodexBarQuotaPlugin(
      homeDirectory: root,
      customCLIRunner: {
        counter.calls += 1
        return Data(#"[{"provider":"codex","source":"oauth"}]"#.utf8)
      }
    )

    XCTAssertNil(plugin.fetchQuota(for: FuelProviderID.claude, now: now))
    XCTAssertEqual(counter.calls, 0)
    let gemini = try XCTUnwrap(plugin.fetchQuota(for: FuelProviderID.geminiApp, now: now))
    XCTAssertEqual(try XCTUnwrap(gemini.primaryWindow?.remainingPercent), 2.0, accuracy: 0.01)
  }

  func testMultiSourceScannerSeparatesAntigravityDesktopAndCLISnapshots() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("multi-source-agy-split-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let now = Date()
    let ts = now.addingTimeInterval(-5).formatted(.iso8601)
    let desktopBrain = root.appendingPathComponent(".gemini/antigravity/brain", isDirectory: true)
    let cliBrain = root.appendingPathComponent(".gemini/antigravity-cli/brain", isDirectory: true)
    let desktopLog = desktopBrain.appendingPathComponent("c1/.system_generated/logs", isDirectory: true)
    let cliLog = cliBrain.appendingPathComponent("c2/.system_generated/logs", isDirectory: true)
    try FileManager.default.createDirectory(at: desktopLog, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: cliLog, withIntermediateDirectories: true)

    let desktopLine =
      #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"\#(ts)","model":"gemini-4-neon","input_tokens":600,"cache_read_tokens":600,"output_tokens":0}"#
      + "\n"
    let cliLine =
      #"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"\#(ts)","model":"gemini-4-neon","input_tokens":300,"cache_read_tokens":300,"output_tokens":0}"#
      + "\n"
    let dFile = desktopLog.appendingPathComponent("transcript.jsonl")
    let cFile = cliLog.appendingPathComponent("transcript.jsonl")
    try Data(desktopLine.utf8).write(to: dFile)
    try Data(cliLine.utf8).write(to: cFile)
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: dFile.path)
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: cFile.path)

    let scanner = MultiSourceSessionScanner(
      configuration: UsageSourceConfiguration(
        codexEnabled: false,
        antigravityEnabled: true,
        codexHome: root.appendingPathComponent(".codex", isDirectory: true),
        antigravityBrainRoots: [desktopBrain, cliBrain]
      )
    )
    let multi = await scanner.refresh(now: now)
    XCTAssertEqual(multi.antigravityDesktop?.oneMinute.totalTokens, 1_200)
    XCTAssertEqual(multi.antigravityDesktop?.activeSessions, 1)
    XCTAssertEqual(multi.antigravityCLI?.oneMinute.totalTokens, 600)
    XCTAssertEqual(multi.antigravityCLI?.activeSessions, 1)
    XCTAssertEqual(multi.breakdown(for: .antigravity)?.snapshot.oneMinute.totalTokens, 1_800)
    XCTAssertEqual(multi.breakdown(for: .antigravity)?.snapshot.activeSessions, 2)
  }

  func testDiscoversLiveAntigravityDaemonHubCandidatesAndParsesAgyUsageJSON() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("dual-track-agy-hub-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let now = Date(timeIntervalSince1970: 1_796_632_000)
    let daemonDir = root.appendingPathComponent(".gemini/antigravity/daemon", isDirectory: true)
    try FileManager.default.createDirectory(at: daemonDir, withIntermediateDirectories: true)

    let deadHub = daemonDir.appendingPathComponent("hub_1111.json")
    try Data(#"{"pid":1111,"httpsPort":11110,"httpPort":11111,"csrfToken":"dead-csrf"}"#.utf8)
      .write(to: deadHub)

    let olderHub = daemonDir.appendingPathComponent("hub_2222.json")
    try Data(#"{"pid":2222,"httpsPort":22220,"httpPort":22221,"csrfToken":"old-csrf"}"#.utf8)
      .write(to: olderHub)
    try FileManager.default.setAttributes(
      [.modificationDate: now.addingTimeInterval(-120)],
      ofItemAtPath: olderHub.path
    )

    let newestHub = daemonDir.appendingPathComponent("hub_3333.json")
    try Data(#"{"pid":3333,"httpsPort":33330,"httpPort":33331,"csrfToken":"new-csrf"}"#.utf8)
      .write(to: newestHub)
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: newestHub.path)

    let candidates = AntigravityLocalServerQuotaPlugin.discoverDaemonHubCandidates(
      homeDirectory: root,
      pidChecker: { $0 == 2222 || $0 == 3333 }
    )
    XCTAssertEqual(candidates.count, 2)
    XCTAssertEqual(candidates[0].pid, 3333)
    XCTAssertEqual(candidates[0].ports, [33330, 33331])
    XCTAssertEqual(candidates[0].csrfToken, "new-csrf")
    XCTAssertEqual(candidates[0].extensionServerPort, 33331)

    let iso = ISO8601DateFormatter()
    let reset5hISO = iso.string(from: now.addingTimeInterval(2 * 3600 + 30 * 60))
    let reset7dISO = iso.string(from: now.addingTimeInterval(5 * 86_400))
    let agyCLIJSON = """
      {
        "status": "SUCCESS",
        "command": {
          "name": "usage",
          "data": {
            "groups": [
              {
                "name": "Gemini Models",
                "buckets": [
                  { "id": "gemini-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 0.675, "reset_time": "\(reset7dISO)" },
                  { "id": "gemini-5h", "name": "Five Hour Limit Remaining", "window": "5h", "remaining_fraction": 0.835, "reset_time": "\(reset5hISO)" }
                ]
              }
            ]
          }
        }
      }
      """
    let agyPlugin = AntigravityLocalServerQuotaPlugin(
      homeDirectory: root,
      enableLiveProcessProbe: false,
      customAgyCLIRunner: { Data(agyCLIJSON.utf8) }
    )
    let collector = DualTrackFuelCollector(homeDirectory: root, plugins: [agyPlugin])
    let statuses = collector.collect(now: now)
    let agy = try XCTUnwrap(statuses.first { $0.providerID == FuelProviderID.antigravity })
    XCTAssertEqual(agy.sourcePluginID, "agy-cli")
    XCTAssertEqual(try XCTUnwrap(agy.primaryWindow?.remainingPercent), 83.5, accuracy: 0.01)
    XCTAssertEqual(try XCTUnwrap(agy.secondaryWindow?.remainingPercent), 67.5, accuracy: 0.01)

    // Verify sentinel 1970-01-01T00:00:00Z renders as idle rather than "已重置"
    let idleCLIJSON = """
      {
        "command": {
          "name": "usage",
          "data": {
            "groups": [
              {
                "name": "Gemini Models",
                "buckets": [
                  { "id": "gemini-5h", "window": "5h", "remaining_fraction": 1.0, "reset_time": "1970-01-01T00:00:00Z" }
                ]
              }
            ]
          }
        }
      }
      """
    let idleSnap = try XCTUnwrap(
      AntigravityLocalServerQuotaPlugin.parseQuotaResponseData(Data(idleCLIJSON.utf8), now: now)
    )
    XCTAssertNil(idleSnap.primaryWindow?.resetsAt)
    XCTAssertEqual(idleSnap.primaryWindow?.resetHint, "未消耗 · 按需起算")
  }

  func testCodexOAuthPluginCacheInvalidationSessionFallbackAndSidecarNullError() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("dual-track-codex-oauth-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let now = Date(timeIntervalSince1970: 1_796_632_000)
    let codexHome = root.appendingPathComponent(".codex", isDirectory: true)
    let sessionsDir = codexHome.appendingPathComponent("sessions/2026/12/07", isDirectory: true)
    try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)

    let authURL = codexHome.appendingPathComponent("auth.json")
    try Data(#"{"tokens":{"access_token":"tok-1","account_id":"acct-1"}}"#.utf8).write(to: authURL)
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: authURL.path)

    let reset5hEpoch = Int(now.addingTimeInterval(3 * 3600).timeIntervalSince1970)
    let reset7dEpoch = Int(now.addingTimeInterval(6 * 86_400).timeIntervalSince1970)
    let whamJSON = """
      {
        "plan_type": "plus",
        "rate_limit": {
          "primary_window": { "used_percent": 15, "limit_window_seconds": 18000, "reset_after_seconds": 10800, "reset_at": \(reset5hEpoch) },
          "secondary_window": { "used_percent": 22, "limit_window_seconds": 604800, "reset_after_seconds": 518400, "reset_at": \(reset7dEpoch) }
        }
      }
      """

    final class FetchRecorder: @unchecked Sendable {
      var tokens: [(String, String?)] = []
    }
    let recorder = FetchRecorder()
    let oauthPlugin = CodexOAuthQuotaPlugin(
      codexHome: codexHome,
      refreshInterval: 180,
      enableLiveNetworkProbe: false,
      customFetcher: { token, acct in
        recorder.tokens.append((token, acct))
        return Data(whamJSON.utf8)
      }
    )

    let snap1 = try XCTUnwrap(oauthPlugin.fetchQuota(for: FuelProviderID.codex, now: now))
    XCTAssertEqual(recorder.tokens.count, 1)
    XCTAssertEqual(recorder.tokens[0].0, "tok-1")
    XCTAssertEqual(recorder.tokens[0].1, "acct-1")
    XCTAssertEqual(snap1.primaryWindow?.label, "5h 会话窗口")
    XCTAssertEqual(try XCTUnwrap(snap1.primaryWindow?.remainingPercent), 85.0, accuracy: 0.01)
    XCTAssertEqual(snap1.secondaryWindow?.label, "7d 周限额")
    XCTAssertEqual(try XCTUnwrap(snap1.secondaryWindow?.remainingPercent), 78.0, accuracy: 0.01)

    // Warm cache hit within refreshInterval
    _ = oauthPlugin.fetchQuota(for: FuelProviderID.codex, now: now.addingTimeInterval(10))
    XCTAssertEqual(recorder.tokens.count, 1)

    // Rotating auth.json mtime invalidates memo cache immediately
    try Data(#"{"tokens":{"access_token":"tok-2","account_id":"acct-1"}}"#.utf8).write(to: authURL)
    try FileManager.default.setAttributes(
      [.modificationDate: now.addingTimeInterval(11)],
      ofItemAtPath: authURL.path
    )
    _ = oauthPlugin.fetchQuota(for: FuelProviderID.codex, now: now.addingTimeInterval(12))
    XCTAssertEqual(recorder.tokens.count, 2)
    XCTAssertEqual(recorder.tokens[1].0, "tok-2")

    // CodexSessionQuotaPlugin skips newer gateway rollout with null limits and reads older rollout
    let nullGatewayLog = sessionsDir.appendingPathComponent("rollout-null.jsonl")
    try Data(
      #"{"type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":null,"secondary":null}}}"#
        .utf8
    ).write(to: nullGatewayLog)
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: nullGatewayLog.path)

    let validOAuthLog = sessionsDir.appendingPathComponent("rollout-valid.jsonl")
    try Data(
      #"{"type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":42.0,"window_minutes":300,"resets_at":\#(reset5hEpoch)}}}}"#
        .utf8
    ).write(to: validOAuthLog)
    try FileManager.default.setAttributes(
      [.modificationDate: now.addingTimeInterval(-30)],
      ofItemAtPath: validOAuthLog.path
    )
    let sessionSnap = try XCTUnwrap(
      CodexSessionQuotaPlugin(codexHome: codexHome).fetchQuota(for: FuelProviderID.codex, now: now)
    )
    XCTAssertEqual(try XCTUnwrap(sessionSnap.primaryWindow?.remainingPercent), 58.0, accuracy: 0.01)

    // SidecarDirectoryQuotaPlugin tolerates explicit `"error": null`
    let sidecarDir = root.appendingPathComponent("fuel-plugins", isDirectory: true)
    try FileManager.default.createDirectory(at: sidecarDir, withIntermediateDirectories: true)
    let nowISO = ISO8601DateFormatter().string(from: now)
    let r5hISO = ISO8601DateFormatter().string(from: now.addingTimeInterval(3600))
    let sidecarWithNullError = """
      {
        "error": null,
        "updatedAt": "\(nowISO)",
        "primary": { "windowMinutes": 300, "usedPercent": 19.0, "resetsAt": "\(r5hISO)" }
      }
      """
    try Data(sidecarWithNullError.utf8).write(to: sidecarDir.appendingPathComponent("gemini_app.json"))
    let sidecarSnap = try XCTUnwrap(
      SidecarDirectoryQuotaPlugin(directoryURL: sidecarDir).fetchQuota(
        for: FuelProviderID.geminiApp,
        now: now
      )
    )
    XCTAssertEqual(try XCTUnwrap(sidecarSnap.primaryWindow?.remainingPercent), 81.0, accuracy: 0.01)

    // SidecarDirectoryQuotaPlugin also parses raw GEMINI_WEB_GRAPHQL `poolType` entries
    let poolTypePayload = """
      {
        "updatedAt": "\(nowISO)",
        "pools": [
          { "poolType": "GXU_FIVE_HOURLY", "percentageUsed": 0.24, "gxu": { "windowRefreshesAt": "\(r5hISO)" } },
          { "poolType": "GXU_WEEKLY", "percentageUsed": 0.45, "gxu": { "windowRefreshesAt": "\(r5hISO)" } }
        ]
      }
      """
    try Data(poolTypePayload.utf8).write(to: sidecarDir.appendingPathComponent("gemini_app.json"))
    let poolTypeSnap = try XCTUnwrap(
      SidecarDirectoryQuotaPlugin(directoryURL: sidecarDir).fetchQuota(
        for: FuelProviderID.geminiApp,
        now: now
      )
    )
    XCTAssertEqual(try XCTUnwrap(poolTypeSnap.primaryWindow?.remainingPercent), 76.0, accuracy: 0.01)
    XCTAssertEqual(try XCTUnwrap(poolTypeSnap.secondaryWindow?.remainingPercent), 55.0, accuracy: 0.01)
  }

  func testGeminiWebQuotaPluginParsesSafariCookiesAndHandlesMultiAccountGraphQL() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("dual-track-gemini-web-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let now = Date(timeIntervalSince1970: 1_796_632_000)
    let macEpochOffset = 978_307_200.0

    func appendU32BE(_ v: UInt32, to buf: inout Data) {
      var be = v.bigEndian
      buf.append(Data(bytes: &be, count: 4))
    }
    func appendU32LE(_ v: UInt32, to buf: inout Data) {
      var le = v.littleEndian
      buf.append(Data(bytes: &le, count: 4))
    }
    func appendF64LE(_ v: Double, to buf: inout Data) {
      var le = v.bitPattern.littleEndian
      buf.append(Data(bytes: &le, count: 8))
    }
    func buildCookieRecord(
      domain: String,
      name: String,
      value: String,
      path: String = "/",
      expUnix: TimeInterval? = nil,
      createdUnix: TimeInterval? = nil
    ) -> Data {
      let domainData = Data((domain + "\0").utf8)
      let nameData = Data((name + "\0").utf8)
      let pathData = Data((path + "\0").utf8)
      let valData = Data((value + "\0").utf8)
      let urlOff: UInt32 = 56
      let nameOff = urlOff + UInt32(domainData.count)
      let pathOff = nameOff + UInt32(nameData.count)
      let valOff = pathOff + UInt32(pathData.count)
      let totalSize = valOff + UInt32(valData.count)

      var rec = Data()
      appendU32LE(totalSize, to: &rec)
      appendU32LE(0, to: &rec)
      appendU32LE(0, to: &rec)
      appendU32LE(0, to: &rec)
      appendU32LE(urlOff, to: &rec)
      appendU32LE(nameOff, to: &rec)
      appendU32LE(pathOff, to: &rec)
      appendU32LE(valOff, to: &rec)
      appendF64LE(0, to: &rec)  // 32..40
      appendF64LE(expUnix.map { $0 - macEpochOffset } ?? 0, to: &rec)  // 40..48
      appendF64LE(createdUnix.map { $0 - macEpochOffset } ?? 0, to: &rec)  // 48..56
      rec.append(domainData)
      rec.append(nameData)
      rec.append(pathData)
      rec.append(valData)
      return rec
    }

    let records = [
      buildCookieRecord(
        domain: ".google.com",
        name: "SID",
        value: "sid-old",
        expUnix: now.timeIntervalSince1970 + 3600,
        createdUnix: now.timeIntervalSince1970 - 200
      ),
      buildCookieRecord(
        domain: ".google.com",
        name: "SID",
        value: "sid-fresh",
        expUnix: now.timeIntervalSince1970 + 3600,
        createdUnix: now.timeIntervalSince1970 - 50
      ),
      buildCookieRecord(
        domain: ".google.com",
        name: "SID",
        value: "sid-expired",
        expUnix: now.timeIntervalSince1970 - 10,
        createdUnix: now.timeIntervalSince1970 + 100
      ),
      buildCookieRecord(
        domain: ".google.com",
        name: "SID",
        value: "sid-accounts",
        path: "/accounts",
        expUnix: now.timeIntervalSince1970 + 3600,
        createdUnix: now.timeIntervalSince1970 + 200
      ),
      buildCookieRecord(
        domain: "accounts.google.com",
        name: "SID",
        value: "sid-foreign-accounts",
        expUnix: now.timeIntervalSince1970 + 3600,
        createdUnix: now.timeIntervalSince1970 + 300
      ),
      buildCookieRecord(
        domain: "mail.google.com",
        name: "OSID",
        value: "osid-mail",
        expUnix: now.timeIntervalSince1970 + 3600,
        createdUnix: now.timeIntervalSince1970 + 300
      ),
      buildCookieRecord(
        domain: "console.cloud.google.com",
        name: "__Secure-1PSID",
        value: "psid-console",
        expUnix: now.timeIntervalSince1970 + 3600,
        createdUnix: now.timeIntervalSince1970 + 300
      ),
      buildCookieRecord(
        domain: "gemini.google.com",
        name: "__Secure-1PSID",
        value: "psid-ok",
        path: "/usage"
      ),
      buildCookieRecord(domain: ".example.com", name: "OTHER", value: "skip"),
    ]
    var page = Data()
    appendU32BE(0x0000_0100, to: &page)
    appendU32LE(UInt32(records.count), to: &page)
    var offset = 8 + records.count * 4
    for r in records {
      appendU32LE(UInt32(offset), to: &page)
      offset += r.count
    }
    for r in records { page.append(r) }
    appendU32LE(0, to: &page)

    var binaryCookies = Data("cook".utf8)
    appendU32BE(1, to: &binaryCookies)
    appendU32BE(UInt32(page.count), to: &binaryCookies)
    binaryCookies.append(page)

    let cookieHeader = try XCTUnwrap(
      GeminiWebQuotaPlugin.parseSafariBinaryCookies(binaryCookies, now: now)
    )
    XCTAssertEqual(cookieHeader, "SID=sid-fresh; __Secure-1PSID=psid-ok")

    // Verify signed_out outcome
    let signedOutData = Data(")]}'\n[{\"data\":{\"viewer\":null}}]".utf8)
    XCTAssertEqual(
      GeminiWebQuotaPlugin.parseGraphQLResponseData(signedOutData, now: now),
      .signedOut
    )

    // Verify retry_next_account on gRPC status 7 then success on /u/1
    let configDir = root.appendingPathComponent(".config/opl-fleet", isDirectory: true)
    try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
    try Data(cookieHeader.utf8).write(to: configDir.appendingPathComponent("gemini-app-header.txt"))

    let iso = ISO8601DateFormatter()
    let r5hISO = iso.string(from: now.addingTimeInterval(2 * 3600))
    let r7dISO = iso.string(from: now.addingTimeInterval(4 * 86_400))
    let retryBody = Data(
      """
      )]}'
      [{"data":{"viewer":{"rpcs":{"getUsageInfo":null}}},"errors":[{"path":["viewer","rpcs","getUsageInfo"],"extensions":{"status":{"code":7}}}]}]
      """.utf8
    )
    let okBody = Data(
      """
      )]}'
      [
        {
          "data": {
            "viewer": {
              "rpcs": {
                "getUsageInfo": {
                  "subscriptionTier": "TIER1",
                  "pools": [
                    { "poolType": "GXU_FIVE_HOURLY", "percentageUsed": 0.24, "gxu": { "windowRefreshesAt": "\(r5hISO)" } },
                    { "poolType": "GXU_WEEKLY", "percentageUsed": 0.54, "gxu": { "windowRefreshesAt": "\(r7dISO)" } }
                  ]
                }
              }
            }
          }
        }
      ]
      """.utf8
    )

    final class AttemptRecorder: @unchecked Sendable {
      var prefixes: [String] = []
    }
    let recorder = AttemptRecorder()
    let plugin = GeminiWebQuotaPlugin(
      homeDirectory: root,
      enableLiveNetworkProbe: false,
      customFetcher: { prefix, cookie in
        recorder.prefixes.append(prefix)
        XCTAssertEqual(cookie, "SID=sid-fresh; __Secure-1PSID=psid-ok")
        if prefix.isEmpty {
          return (200, nil, retryBody)
        }
        return (200, nil, okBody)
      }
    )

    let collector = DualTrackFuelCollector(homeDirectory: root, plugins: [plugin])
    let statuses = collector.collect(now: now)
    XCTAssertEqual(recorder.prefixes, ["", "/u/1"])
    let gemini = try XCTUnwrap(statuses.first { $0.providerID == FuelProviderID.geminiApp })
    XCTAssertEqual(gemini.sourcePluginID, "gemini-web")
    XCTAssertEqual(try XCTUnwrap(gemini.primaryWindow?.remainingPercent), 76.0, accuracy: 0.01)
    XCTAssertEqual(try XCTUnwrap(gemini.secondaryWindow?.remainingPercent), 46.0, accuracy: 0.01)
  }

  func testGeminiWebQuotaPluginPreservesStaleSnapshotOnRateLimitAndNetworkFailure() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("dual-track-gemini-backoff-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let configDir = root.appendingPathComponent(".config/opl-fleet", isDirectory: true)
    try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
    try Data("SID=sid-ok; __Secure-1PSID=psid-ok".utf8)
      .write(to: configDir.appendingPathComponent("gemini-app-header.txt"))

    let now = Date(timeIntervalSince1970: 1_796_700_000)
    let iso = ISO8601DateFormatter()
    let r5hISO = iso.string(from: now.addingTimeInterval(2 * 3600))
    let r7dISO = iso.string(from: now.addingTimeInterval(4 * 86_400))
    let okBody = Data(
      """
      )]}'
      [
        {
          "data": {
            "viewer": {
              "rpcs": {
                "getUsageInfo": {
                  "subscriptionTier": "TIER1",
                  "pools": [
                    { "poolType": "GXU_FIVE_HOURLY", "percentageUsed": 0.24, "gxu": { "windowRefreshesAt": "\(r5hISO)" } },
                    { "poolType": "GXU_WEEKLY", "percentageUsed": 0.54, "gxu": { "windowRefreshesAt": "\(r7dISO)" } }
                  ]
                }
              }
            }
          }
        }
      ]
      """.utf8
    )

    final class MockState: @unchecked Sendable {
      var mode: String = "ok"
      var fetchCalls = 0
    }
    let state = MockState()
    let plugin = GeminiWebQuotaPlugin(
      homeDirectory: root,
      refreshInterval: 180,
      enableLiveNetworkProbe: false,
      customFetcher: { _, _ in
        state.fetchCalls += 1
        switch state.mode {
        case "ok":
          return (200, nil, okBody)
        case "rate_limit":
          return (429, nil, Data())
        case "timeout":
          return nil
        default:
          return (302, "https://accounts.google.com/ServiceLogin", Data())
        }
      }
    )

    let fresh = try XCTUnwrap(plugin.fetchQuota(for: FuelProviderID.geminiApp, now: now))
    XCTAssertFalse(fresh.isStale)
    XCTAssertEqual(state.fetchCalls, 1)

    // 1. After refreshInterval expires, HTTP 429 triggers 15m backoff and retains stale lastGoodSnapshot
    state.mode = "rate_limit"
    let t429 = now.addingTimeInterval(200)
    let staleOn429 = try XCTUnwrap(plugin.fetchQuota(for: FuelProviderID.geminiApp, now: t429))
    XCTAssertTrue(staleOn429.isStale)
    XCTAssertEqual(state.fetchCalls, 2)
    XCTAssertEqual(try XCTUnwrap(staleOn429.primaryWindow?.remainingPercent), 76.0, accuracy: 0.01)

    // 2. Subsequent call within 15m cooldown skips network fetch and still returns stale snapshot
    let tWithinCooldown = t429.addingTimeInterval(10 * 60)
    let staleCooldown = try XCTUnwrap(
      plugin.fetchQuota(for: FuelProviderID.geminiApp, now: tWithinCooldown)
    )
    XCTAssertTrue(staleCooldown.isStale)
    XCTAssertEqual(state.fetchCalls, 2)

    // 3. Explicit signed-out redirect clears stale cache after cooldown expires
    state.mode = "signed_out"
    let tAfterCooldown = t429.addingTimeInterval(16 * 60)
    XCTAssertNil(plugin.fetchQuota(for: FuelProviderID.geminiApp, now: tAfterCooldown))
    XCTAssertEqual(state.fetchCalls, 3)
    XCTAssertNil(plugin.fetchStaleQuota(for: FuelProviderID.geminiApp, now: tAfterCooldown))

    // 4. Network timeout (nil response) also retains lastGoodSnapshot on a fresh root
    let rootTimeout = FileManager.default.temporaryDirectory
      .appendingPathComponent("dual-track-gemini-timeout-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: rootTimeout) }
    let cfg2 = rootTimeout.appendingPathComponent(".config/opl-fleet", isDirectory: true)
    try FileManager.default.createDirectory(at: cfg2, withIntermediateDirectories: true)
    try Data("SID=sid-ok; __Secure-1PSID=psid-ok".utf8)
      .write(to: cfg2.appendingPathComponent("gemini-app-header.txt"))

    state.mode = "ok"
    state.fetchCalls = 0
    let timeoutPlugin = GeminiWebQuotaPlugin(
      homeDirectory: rootTimeout,
      refreshInterval: 180,
      enableLiveNetworkProbe: false,
      customFetcher: { _, _ in
        state.fetchCalls += 1
        return state.mode == "ok" ? (200, nil, okBody) : nil
      }
    )
    _ = try XCTUnwrap(timeoutPlugin.fetchQuota(for: FuelProviderID.geminiApp, now: now))
    state.mode = "timeout"
    let staleOnTimeout = try XCTUnwrap(
      timeoutPlugin.fetchQuota(for: FuelProviderID.geminiApp, now: now.addingTimeInterval(200))
    )
    XCTAssertTrue(staleOnTimeout.isStale)
    XCTAssertEqual(try XCTUnwrap(staleOnTimeout.secondaryWindow?.remainingPercent), 46.0, accuracy: 0.01)
  }

  func testDualTrackFuelCollectorKeepsGeminiAppOnStaleSidecarOrLocalPresence() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("dual-track-gemini-resilient-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let now = Date(timeIntervalSince1970: 1_796_700_000)
    let iso = ISO8601DateFormatter()
    let staleUpdatedISO = iso.string(from: now.addingTimeInterval(-3 * 3600))
    let expired5hResetISO = iso.string(from: now.addingTimeInterval(-10 * 60))
    let future7dResetISO = iso.string(from: now.addingTimeInterval(2 * 86_400))

    let sidecarDir = root.appendingPathComponent(".local/state/opl-fleet/fuel-plugins", isDirectory: true)
    try FileManager.default.createDirectory(at: sidecarDir, withIntermediateDirectories: true)
    let sidecarFile = sidecarDir.appendingPathComponent("gemini_app.json")
    let stalePayload = """
      {
        "schema": "opl.fleet.fuel.sidecar.v1",
        "provider": "gemini_app",
        "updatedAt": "\(staleUpdatedISO)",
        "primary": { "windowMinutes": 300, "usedPercent": 40.0, "resetsAt": "\(expired5hResetISO)" },
        "secondary": { "windowMinutes": 10080, "usedPercent": 55.0, "resetsAt": "\(future7dResetISO)" }
      }
      """
    try Data(stalePayload.utf8).write(to: sidecarFile)

    let collector = DualTrackFuelCollector(
      homeDirectory: root,
      enableLiveAntigravityServerProbe: false,
      snapshotTTL: 45 * 60
    )
    let staleStatuses = collector.collect(now: now)
    let staleGemini = try XCTUnwrap(staleStatuses.first { $0.providerID == FuelProviderID.geminiApp })
    XCTAssertEqual(staleGemini.accountOrEndpointLabel, "Google AI 订阅 · 缓存")
    XCTAssertEqual(try XCTUnwrap(staleGemini.primaryWindow?.remainingPercent), 100.0, accuracy: 0.01)
    XCTAssertEqual(staleGemini.primaryWindow?.resetHint, "已重置")
    XCTAssertEqual(try XCTUnwrap(staleGemini.secondaryWindow?.remainingPercent), 45.0, accuracy: 0.01)

    // Even with no quota snapshot at all, local Gemini tasks presence keeps Gemini App visible
    try FileManager.default.removeItem(at: sidecarFile)
    let tasksDir = root.appendingPathComponent(".gemini/tasks/task-1", isDirectory: true)
    try FileManager.default.createDirectory(at: tasksDir, withIntermediateDirectories: true)

    let presenceStatuses = collector.collect(now: now)
    let presentGemini = try XCTUnwrap(presenceStatuses.first { $0.providerID == FuelProviderID.geminiApp })
    XCTAssertEqual(presentGemini.displayName, "Gemini App")
    XCTAssertEqual(presentGemini.billingMode, .officialSubscription)
    XCTAssertEqual(presentGemini.accountOrEndpointLabel, "Google AI 订阅 · 待刷新")
    XCTAssertNil(presentGemini.primaryWindow)
    XCTAssertNil(presentGemini.secondaryWindow)
  }

  func testGeminiWebGraphQLV2DeferProtocolAndAllExpiredStaleCacheFallsBackToPendingRefresh() throws {
    // 1. Verify updated query signature and variables include `includeUsageLimits: true`
    XCTAssertEqual(
      GeminiWebQuotaPlugin.querySignature,
      "2/5lDNmBrHIZkSoin7wYb4bP/STTnKMgWgTsrorauoKeg="
    )
    let varsData = try XCTUnwrap(GeminiWebQuotaPlugin.queryVariablesJSON.data(using: .utf8))
    let varsObj = try XCTUnwrap(
      try JSONSerialization.jsonObject(with: varsData) as? [String: Any]
    )
    XCTAssertEqual(varsObj["includeUsageLimits"] as? Bool, true)

    let now = Date(timeIntervalSince1970: 1_796_900_000)
    let iso = ISO8601DateFormatter()
    let r5hISO = iso.string(from: now.addingTimeInterval(3 * 3600))
    let r7dISO = iso.string(from: now.addingTimeInterval(5 * 86_400))

    // 2. Parse new `viewer.if_can_see_usage_limits.rpcs` + `@defer` chunked response
    let deferredV2Body = Data(
      """
      )]}'
      [
        {
          "data": {
            "viewer": {
              "if_can_see_usage_limits": {
                "rpcs": {
                  "id": "ViewerRpcs__viewer_rpcs_v1"
                }
              }
            }
          },
          "path": []
        },
        {
          "data": {
            "__typename": "ViewerRpcs",
            "getUsageInfo": {
              "subscriptionTier": "TIER1",
              "pools": [
                { "poolType": "GXU_FIVE_HOURLY", "percentageUsed": 0.31, "gxu": { "windowRefreshesAt": "\(r5hISO)" } },
                { "poolType": "GXU_WEEKLY", "percentageUsed": 0.48, "gxu": { "windowRefreshesAt": "\(r7dISO)" } }
              ]
            }
          },
          "path": ["viewer", "if_can_see_usage_limits", "rpcs", "__defer__:0:UsagePage_usageLimitsViewer$defer$UsageLimitsSection_rpcs"]
        }
      ]
      """.utf8
    )
    switch GeminiWebQuotaPlugin.parseGraphQLResponseData(deferredV2Body, now: now) {
    case .ok(let snap):
      XCTAssertEqual(try XCTUnwrap(snap.primaryWindow?.remainingPercent), 69.0, accuracy: 0.01)
      XCTAssertEqual(try XCTUnwrap(snap.secondaryWindow?.remainingPercent), 52.0, accuracy: 0.01)
    default:
      XCTFail("Expected .ok outcome for @defer v2 GraphQL response")
    }

    // 3. New error path (`if_can_see_usage_limits.rpcs.getUsageInfo`) & `if_can_see_usage_limits: null` return `.retryNextAccount`
    let v2PermErrBody = Data(
      """
      [
        {
          "data": {
            "viewer": {
              "if_can_see_usage_limits": {
                "rpcs": { "getUsageInfo": null },
                "if_extra_usage_enabled": { "rpcs": { "getUsageInfo": null } }
              }
            }
          },
          "errors": [
            { "path": ["viewer", "if_can_see_usage_limits", "rpcs", "getUsageInfo"], "extensions": { "status": { "code": 7 } } },
            { "path": ["viewer", "if_can_see_usage_limits", "if_extra_usage_enabled", "rpcs", "getUsageInfo"], "extensions": { "status": { "code": 7 } } }
          ],
          "path": []
        }
      ]
      """.utf8
    )
    XCTAssertEqual(
      GeminiWebQuotaPlugin.parseGraphQLResponseData(v2PermErrBody, now: now),
      .retryNextAccount
    )

    let dasherNullLimits = Data(
      #"[{"data":{"viewer":{"if_can_see_usage_limits":null}},"path":[]}]"#.utf8
    )
    XCTAssertEqual(
      GeminiWebQuotaPlugin.parseGraphQLResponseData(dasherNullLimits, now: now),
      .retryNextAccount
    )

    // 4. Stale `.codexbar-cli-cache.json` and stale `gemini_app.json` whose windows have ALL expired
    //    must fall back to `"Google AI 订阅 · 待刷新"` instead of fake 100% `"已重置"`.
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("dual-track-all-expired-stale-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let staleDir = root.appendingPathComponent(".local/state/opl-fleet/fuel-plugins", isDirectory: true)
    try FileManager.default.createDirectory(at: staleDir, withIntermediateDirectories: true)

    let staleCacheTime = now.addingTimeInterval(-2 * 86_400)
    let staleUpdatedISO = iso.string(from: staleCacheTime)
    let expired5hISO = iso.string(from: now.addingTimeInterval(-40 * 3600))
    let expired7dISO = iso.string(from: now.addingTimeInterval(-12 * 3600))

    // Case A: Stale `.codexbar-cli-cache.json` (reproducing 12-07 stale cache on 12-10)
    let cliCacheURL = staleDir.appendingPathComponent(".codexbar-cli-cache.json")
    let staleCliCacheJSON = """
      [
        {
          "source": "Gemini app",
          "provider": "gemini",
          "usage": {
            "updatedAt": "\(staleUpdatedISO)",
            "primary": { "windowMinutes": 300, "usedPercent": 24.0, "resetsAt": "\(expired5hISO)" },
            "secondary": { "windowMinutes": 10080, "usedPercent": 54.73, "resetsAt": "\(expired7dISO)" }
          }
        }
      ]
      """
    try Data(staleCliCacheJSON.utf8).write(to: cliCacheURL)
    try FileManager.default.setAttributes(
      [.modificationDate: staleCacheTime],
      ofItemAtPath: cliCacheURL.path
    )

    let collector = DualTrackFuelCollector(
      homeDirectory: root,
      enableLiveAntigravityServerProbe: false,
      snapshotTTL: 45 * 60
    )
    let fromExpiredCliCache = collector.collect(now: now)
    let pendingFromCliCache = try XCTUnwrap(
      fromExpiredCliCache.first { $0.providerID == FuelProviderID.geminiApp }
    )
    XCTAssertEqual(pendingFromCliCache.accountOrEndpointLabel, "Google AI 订阅 · 待刷新")
    XCTAssertNil(pendingFromCliCache.primaryWindow)
    XCTAssertNil(pendingFromCliCache.secondaryWindow)

    // Case B: Stale `gemini_app.json` sidecar with all windows expired also falls back to pending refresh
    let sidecarURL = staleDir.appendingPathComponent("gemini_app.json")
    let staleSidecarJSON = """
      {
        "schema": "opl.fleet.fuel.sidecar.v1",
        "provider": "gemini_app",
        "updatedAt": "\(staleUpdatedISO)",
        "primary": { "windowMinutes": 300, "usedPercent": 35.0, "resetsAt": "\(expired5hISO)" },
        "secondary": { "windowMinutes": 10080, "usedPercent": 62.0, "resetsAt": "\(expired7dISO)" }
      }
      """
    try Data(staleSidecarJSON.utf8).write(to: sidecarURL)
    let fromExpiredSidecar = collector.collect(now: now)
    let pendingFromSidecar = try XCTUnwrap(
      fromExpiredSidecar.first { $0.providerID == FuelProviderID.geminiApp }
    )
    XCTAssertEqual(pendingFromSidecar.accountOrEndpointLabel, "Google AI 订阅 · 待刷新")
    XCTAssertNil(pendingFromSidecar.primaryWindow)
    XCTAssertNil(pendingFromSidecar.secondaryWindow)

    // Case C: In-memory `GeminiWebQuotaPlugin` backoff memo cache also drops lastGood once all windows expire
    let cfgDir = root.appendingPathComponent(".config/opl-fleet", isDirectory: true)
    try FileManager.default.createDirectory(at: cfgDir, withIntermediateDirectories: true)
    try Data("SID=sid-ok; __Secure-1PSID=psid-ok".utf8)
      .write(to: cfgDir.appendingPathComponent("gemini-app-header.txt"))
    try FileManager.default.removeItem(at: sidecarURL)
    try FileManager.default.removeItem(at: cliCacheURL)

    final class ModeBox: @unchecked Sendable {
      var succeed = true
    }
    let mode = ModeBox()
    let short5hISO = iso.string(from: now.addingTimeInterval(600))
    let short7dISO = iso.string(from: now.addingTimeInterval(1200))
    let shortOkBody = Data(
      """
      [{"data":{"viewer":{"if_can_see_usage_limits":{"rpcs":{"getUsageInfo":{"pools":[
        {"poolType":"GXU_FIVE_HOURLY","percentageUsed":0.2,"gxu":{"windowRefreshesAt":"\(short5hISO)"}},
        {"poolType":"GXU_WEEKLY","percentageUsed":0.5,"gxu":{"windowRefreshesAt":"\(short7dISO)"}}
      ]}}}}},"path":[]}]
      """.utf8
    )
    let webPlugin = GeminiWebQuotaPlugin(
      homeDirectory: root,
      refreshInterval: 60,
      enableLiveNetworkProbe: false,
      customFetcher: { _, _ in
        mode.succeed ? (200, nil, shortOkBody) : nil
      }
    )
    let initialSnap = try XCTUnwrap(webPlugin.fetchQuota(for: FuelProviderID.geminiApp, now: now))
    XCTAssertFalse(initialSnap.isStale)
    mode.succeed = false
    // At +900s: 5h expired (600s), 7d still valid (1200s) -> stale snapshot retained
    let partialStale = try XCTUnwrap(
      webPlugin.fetchQuota(for: FuelProviderID.geminiApp, now: now.addingTimeInterval(900))
    )
    XCTAssertTrue(partialStale.isStale)
    XCTAssertEqual(partialStale.primaryWindow?.resetHint, "已重置")
    XCTAssertEqual(try XCTUnwrap(partialStale.secondaryWindow?.remainingPercent), 50.0, accuracy: 0.01)
    // At +1800s: both 5h and 7d expired -> nil instead of fake 100%
    XCTAssertNil(
      webPlugin.fetchQuota(for: FuelProviderID.geminiApp, now: now.addingTimeInterval(1800))
    )
  }

  func testGeminiWebQuotaPluginInvalidatesBackoffOnCookieMtimeChangeAndExplicitCacheReset() throws {
    let now = Date(timeIntervalSince1970: 1_798_350_000)
    let iso = ISO8601DateFormatter()
    let resets5h = iso.string(from: now.addingTimeInterval(3 * 3600))
    let resets7d = iso.string(from: now.addingTimeInterval(5 * 86_400))

    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("gemini-web-mtime-reset-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let cfgDir = root.appendingPathComponent(".config/opl-fleet", isDirectory: true)
    try FileManager.default.createDirectory(at: cfgDir, withIntermediateDirectories: true)
    let headerURL = cfgDir.appendingPathComponent("gemini-app-header.txt")
    try Data("SID=expired; __Secure-1PSID=expired".utf8).write(to: headerURL)
    try FileManager.default.setAttributes(
      [.modificationDate: now.addingTimeInterval(-600)],
      ofItemAtPath: headerURL.path
    )

    final class ProbeState: @unchecked Sendable {
      var calls = 0
      var mode = "signed_out"
    }
    let state = ProbeState()

    let webPlugin = GeminiWebQuotaPlugin(
      homeDirectory: root,
      refreshInterval: 180,
      enableLiveNetworkProbe: false,
      customFetcher: { _, _ in
        state.calls += 1
        if state.mode == "signed_out" {
          return (200, nil, Data(#"[{"data":{"viewer":null},"path":[]}]"#.utf8))
        }
        let pct5h = state.mode == "forced" ? 0.10 : 0.25
        let pct7d = state.mode == "forced" ? 0.20 : 0.30
        let body = """
          [{"data":{"viewer":{"if_can_see_usage_limits":{"rpcs":{"getUsageInfo":{"pools":[
            {"poolType":"GXU_FIVE_HOURLY","percentageUsed":\(pct5h),"gxu":{"windowRefreshesAt":"\(resets5h)"}},
            {"poolType":"GXU_WEEKLY","percentageUsed":\(pct7d),"gxu":{"windowRefreshesAt":"\(resets7d)"}}
          ]}}}}},"path":[]}]
          """
        return (200, nil, Data(body.utf8))
      }
    )

    // 1. Signed-out response enters 5m backoff; retry 10s later with unchanged header mtime skips network
    XCTAssertNil(webPlugin.fetchQuota(for: FuelProviderID.geminiApp, now: now))
    XCTAssertEqual(state.calls, 1)
    XCTAssertNil(webPlugin.fetchQuota(for: FuelProviderID.geminiApp, now: now.addingTimeInterval(10)))
    XCTAssertEqual(state.calls, 1)

    // 2. Updating header file mtime/size immediately invalidates backoff without waiting 5m
    state.mode = "ok"
    try Data("SID=fresh; __Secure-1PSID=fresh; __Secure-1PSIDTS=ts-new".utf8).write(to: headerURL)
    try FileManager.default.setAttributes(
      [.modificationDate: now.addingTimeInterval(15)],
      ofItemAtPath: headerURL.path
    )
    let afterLogin = try XCTUnwrap(
      webPlugin.fetchQuota(for: FuelProviderID.geminiApp, now: now.addingTimeInterval(15))
    )
    XCTAssertEqual(state.calls, 2)
    XCTAssertEqual(try XCTUnwrap(afterLogin.primaryWindow?.remainingPercent), 75.0, accuracy: 0.01)
    XCTAssertEqual(try XCTUnwrap(afterLogin.secondaryWindow?.remainingPercent), 70.0, accuracy: 0.01)

    // 3. Within refreshInterval, routine collection hits memo cache; invalidateQuotaCaches() forces live re-probe
    let collector = DualTrackFuelCollector(
      homeDirectory: root,
      enableLiveAntigravityServerProbe: false,
      plugins: [webPlugin]
    )
    state.mode = "forced"
    let cachedResult = try XCTUnwrap(
      collector.resolvePluginQuota(for: FuelProviderID.geminiApp, now: now.addingTimeInterval(20))
    )
    XCTAssertEqual(state.calls, 2)
    XCTAssertEqual(try XCTUnwrap(cachedResult.primaryWindow?.remainingPercent), 75.0, accuracy: 0.01)

    collector.invalidateQuotaCaches()
    let forcedResult = try XCTUnwrap(
      collector.resolvePluginQuota(for: FuelProviderID.geminiApp, now: now.addingTimeInterval(21))
    )
    XCTAssertEqual(state.calls, 3)
    XCTAssertEqual(try XCTUnwrap(forcedResult.primaryWindow?.remainingPercent), 90.0, accuracy: 0.01)
    XCTAssertEqual(try XCTUnwrap(forcedResult.secondaryWindow?.remainingPercent), 80.0, accuracy: 0.01)
  }
}

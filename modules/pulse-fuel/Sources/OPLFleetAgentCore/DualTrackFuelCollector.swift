import Foundation

public enum DetectedFuelBillingMode: String, Codable, Equatable, Sendable {
  case oplGatewayAPIKey = "opl_gateway_apikey"
  case officialSubscription = "official_subscription"
  case customAPIKey = "custom_apikey"
  case unconfigured = "unconfigured"
}

public struct SubscriptionRateWindow: Codable, Equatable, Sendable {
  public let label: String
  public let usedPercent: Double
  public let resetsAt: Date?
  public let resetHint: String?

  public var remainingPercent: Double { max(0, 100 - min(100, max(0, usedPercent))) }

  public init(label: String, usedPercent: Double, resetsAt: Date? = nil, resetHint: String? = nil) {
    self.label = label
    self.usedPercent = min(100, max(0, usedPercent))
    self.resetsAt = resetsAt
    self.resetHint = resetHint
  }
}

public struct AgentFuelStatus: Codable, Equatable, Identifiable, Sendable {
  public var id: String { providerID }
  public let providerID: String
  public let displayName: String
  public let billingMode: DetectedFuelBillingMode
  public let gatewayGroupSlug: String?
  public let accountOrEndpointLabel: String?
  public let primaryWindow: SubscriptionRateWindow?
  public let secondaryWindow: SubscriptionRateWindow?
  public let backupSubscriptionAvailable: Bool
  public let sourcePluginID: String?

  public init(
    providerID: String,
    displayName: String,
    billingMode: DetectedFuelBillingMode,
    gatewayGroupSlug: String? = nil,
    accountOrEndpointLabel: String? = nil,
    primaryWindow: SubscriptionRateWindow? = nil,
    secondaryWindow: SubscriptionRateWindow? = nil,
    backupSubscriptionAvailable: Bool = false,
    sourcePluginID: String? = nil
  ) {
    self.providerID = providerID
    self.displayName = displayName
    self.billingMode = billingMode
    self.gatewayGroupSlug = gatewayGroupSlug
    self.accountOrEndpointLabel = accountOrEndpointLabel
    self.primaryWindow = primaryWindow
    self.secondaryWindow = secondaryWindow
    self.backupSubscriptionAvailable = backupSubscriptionAvailable
    self.sourcePluginID = sourcePluginID
  }
}

/// Inspects local configurations, pluggable fail-open quota plugins (`FuelQuotaPlugin`),
/// and gateway routing metadata across independent pools.
public struct DualTrackFuelCollector: Sendable {
  public let homeDirectory: URL
  public let codexHome: URL
  public let claudeHome: URL
  public let codexBarCacheURL: URL?
  public let sidecarDirectoryURL: URL
  public let isDefaultUserHome: Bool
  public let plugins: [any FuelQuotaPlugin]

  public init(
    homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
    codexHome: URL? = nil,
    claudeHome: URL? = nil,
    codexBarCacheURL: URL? = nil,
    sidecarDirectoryURL: URL? = nil,
    enableLiveAntigravityServerProbe: Bool = true,
    snapshotTTL: TimeInterval = 45 * 60,
    plugins: [any FuelQuotaPlugin]? = nil
  ) {
    let resolvedCodex = codexHome ?? homeDirectory.appendingPathComponent(".codex", isDirectory: true)
    let resolvedClaude = claudeHome ?? homeDirectory.appendingPathComponent(".claude", isDirectory: true)
    let resolvedSidecar = sidecarDirectoryURL ?? SidecarDirectoryQuotaPlugin.defaultDirectoryURL(homeDirectory: homeDirectory)
    let isDefault = homeDirectory.standardizedFileURL == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
    self.homeDirectory = homeDirectory
    self.codexHome = resolvedCodex
    self.claudeHome = resolvedClaude
    self.codexBarCacheURL = codexBarCacheURL
    self.sidecarDirectoryURL = resolvedSidecar
    self.isDefaultUserHome = isDefault
    self.plugins = plugins ?? [
      SidecarDirectoryQuotaPlugin(directoryURL: resolvedSidecar, snapshotTTL: snapshotTTL),
      AntigravityLocalServerQuotaPlugin(homeDirectory: homeDirectory, enableLiveProcessProbe: enableLiveAntigravityServerProbe),
      CodexOAuthQuotaPlugin(codexHome: resolvedCodex, enableLiveNetworkProbe: enableLiveAntigravityServerProbe && isDefault),
      GeminiWebQuotaPlugin(homeDirectory: homeDirectory, enableLiveNetworkProbe: enableLiveAntigravityServerProbe && isDefault),
      CodexBarQuotaPlugin(homeDirectory: homeDirectory, explicitCacheURL: codexBarCacheURL, snapshotTTL: snapshotTTL),
      CodexSessionQuotaPlugin(codexHome: resolvedCodex),
    ]
  }

  public func collect(
    gatewayRoutingModes: [String: String] = [:],
    gatewayOriginHost: String = "gateway.medopl.com",
    now: Date = Date()
  ) -> [AgentFuelStatus] {
    var results: [AgentFuelStatus] = []
    if let s = collectCodexFuel(routing: gatewayRoutingModes[FuelProviderID.codex], origin: gatewayOriginHost, snap: resolvePluginQuota(for: FuelProviderID.codex, now: now)) {
      results.append(s)
    }
    if let s = collectAntigravityFuel(routing: gatewayRoutingModes[FuelProviderID.antigravity], snap: resolvePluginQuota(for: FuelProviderID.antigravity, now: now)) {
      results.append(s)
    }
    if let s = collectAntigravityCLIFuel(routing: gatewayRoutingModes[FuelProviderID.antigravityCLI] ?? gatewayRoutingModes["agy"]) {
      results.append(s)
    }
    if let s = collectGeminiAppFuel(snap: resolvePluginQuota(for: FuelProviderID.geminiApp, now: now)) {
      results.append(s)
    }
    if let s = collectClaudeFuel(routing: gatewayRoutingModes[FuelProviderID.claude], origin: gatewayOriginHost, snap: resolvePluginQuota(for: FuelProviderID.claude, now: now)) {
      results.append(s)
    }
    return results
  }

  public func resolvePluginQuota(for providerID: String, now: Date = Date()) -> FuelQuotaPluginSnapshot? {
    let matching = plugins.filter { $0.supportedProviderIDs.contains(providerID) }
    for plugin in matching {
      if let snap = plugin.fetchQuota(for: providerID, now: now), snap.hasWindows, !(snap.isStale && snap.hasAllWindowsExpired(at: now)) {
        return snap
      }
    }
    for plugin in matching {
      if let stale = plugin.fetchStaleQuota(for: providerID, now: now), stale.hasWindows, !stale.hasAllWindowsExpired(at: now) {
        return stale
      }
    }
    return nil
  }

  public func invalidateQuotaCaches() { plugins.forEach { $0.invalidateCache() } }

  private func resolvePooledStatus(
    providerID: String,
    displayName: String,
    slug: String,
    officialLabel: String,
    routing: String?,
    activeHost: String?,
    gatewayOrigin: String,
    officialHosts: [String],
    hasSubCreds: Bool,
    hasExplicitAPIKey: Bool,
    allowNilHostSubscription: Bool,
    snap: FuelQuotaPluginSnapshot?
  ) -> AgentFuelStatus? {
    let lowerOrigin = gatewayOrigin.lowercased()
    let lowerHost = activeHost?.lowercased()
    if routing == "gateway_active" || (lowerHost?.contains(lowerOrigin) == true) {
      return AgentFuelStatus(
        providerID: providerID, displayName: displayName, billingMode: .oplGatewayAPIKey,
        gatewayGroupSlug: slug, accountOrEndpointLabel: "模型网关",
        primaryWindow: snap?.primaryWindow, secondaryWindow: snap?.secondaryWindow,
        backupSubscriptionAvailable: hasSubCreds || (snap?.hasWindows == true), sourcePluginID: snap?.pluginID
      )
    }
    if let lowerHost, !officialHosts.contains(where: lowerHost.contains) {
      return AgentFuelStatus(
        providerID: providerID, displayName: displayName, billingMode: .customAPIKey,
        accountOrEndpointLabel: "API", primaryWindow: snap?.primaryWindow, secondaryWindow: snap?.secondaryWindow,
        backupSubscriptionAvailable: hasSubCreds || (snap?.hasWindows == true), sourcePluginID: snap?.pluginID
      )
    }
    if let snap, snap.hasWindows, hasSubCreds || routing == "official_subscription" || (allowNilHostSubscription && activeHost == nil) {
      return AgentFuelStatus(
        providerID: providerID, displayName: displayName, billingMode: .officialSubscription,
        accountOrEndpointLabel: officialLabel, primaryWindow: snap.primaryWindow, secondaryWindow: snap.secondaryWindow,
        sourcePluginID: snap.pluginID
      )
    }
    if hasExplicitAPIKey {
      return AgentFuelStatus(providerID: providerID, displayName: displayName, billingMode: .customAPIKey, accountOrEndpointLabel: "API")
    }
    return nil
  }

  private func collectCodexFuel(routing: String?, origin: String, snap: FuelQuotaPluginSnapshot?) -> AgentFuelStatus? {
    let configText = (try? String(contentsOf: codexHome.appendingPathComponent("config.toml"), encoding: .utf8)) ?? ""
    let authObj = Self.readJSONDictionary(at: codexHome.appendingPathComponent("auth.json"))
    let access = (authObj?["tokens"] as? [String: Any])?["access_token"] as? String
    let apiKey = (authObj?["OPENAI_API_KEY"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    return resolvePooledStatus(
      providerID: FuelProviderID.codex, displayName: "Codex", slug: "codex", officialLabel: "ChatGPT 官方订阅",
      routing: routing, activeHost: Self.extractActiveBaseURLHost(fromCodexTOML: configText), gatewayOrigin: origin,
      officialHosts: ["openai.com", "chatgpt.com"],
      hasSubCreds: !(access?.isEmpty ?? true), hasExplicitAPIKey: !(apiKey?.isEmpty ?? true),
      allowNilHostSubscription: true, snap: snap
    )
  }

  private func collectClaudeFuel(routing: String?, origin: String, snap: FuelQuotaPluginSnapshot?) -> AgentFuelStatus? {
    guard FileManager.default.fileExists(atPath: claudeHome.path) || routing != nil || snap != nil else { return nil }
    let envObj = Self.readJSONDictionary(at: claudeHome.appendingPathComponent("settings.json"))?["env"] as? [String: Any]
    let baseRaw = (envObj?["ANTHROPIC_BASE_URL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let baseHost = baseRaw.isEmpty ? nil : URL(string: baseRaw)?.host
    let hasCreds = FileManager.default.fileExists(atPath: claudeHome.appendingPathComponent(".credentials.json").path) || snap != nil
    return resolvePooledStatus(
      providerID: FuelProviderID.claude, displayName: "Claude Code", slug: "claude", officialLabel: "Claude 官方订阅",
      routing: routing, activeHost: baseHost, gatewayOrigin: origin, officialHosts: ["anthropic.com"],
      hasSubCreds: hasCreds, hasExplicitAPIKey: envObj?["ANTHROPIC_API_KEY"] != nil || envObj?["ANTHROPIC_AUTH_TOKEN"] != nil,
      allowNilHostSubscription: false, snap: snap
    )
  }

  private func collectAntigravityFuel(routing: String?, snap: FuelQuotaPluginSnapshot?) -> AgentFuelStatus? {
    let hasLocal = FileManager.default.fileExists(atPath: homeDirectory.appendingPathComponent(".gemini/antigravity", isDirectory: true).path)
    if routing == "gateway_active" {
      return AgentFuelStatus(
        providerID: FuelProviderID.antigravity, displayName: "Antigravity", billingMode: .oplGatewayAPIKey,
        gatewayGroupSlug: "gemini", accountOrEndpointLabel: "模型网关",
        primaryWindow: snap?.primaryWindow, secondaryWindow: snap?.secondaryWindow,
        backupSubscriptionAvailable: hasLocal || (snap?.hasWindows == true), sourcePluginID: snap?.pluginID
      )
    }
    guard let snap, snap.hasWindows else { return nil }
    return AgentFuelStatus(
      providerID: FuelProviderID.antigravity, displayName: "Antigravity", billingMode: .officialSubscription,
      accountOrEndpointLabel: "Google AI 订阅", primaryWindow: snap.primaryWindow, secondaryWindow: snap.secondaryWindow,
      sourcePluginID: snap.pluginID
    )
  }

  private func collectAntigravityCLIFuel(routing: String?) -> AgentFuelStatus? {
    let fm = FileManager.default
    let hasWrapper = fm.fileExists(atPath: homeDirectory.appendingPathComponent(".opl/state/gateway/gemini-credentials.json").path)
      || (fm.isExecutableFile(atPath: homeDirectory.appendingPathComponent(".crommacode/bin/agy-opl-gateway").path)
        && fm.fileExists(atPath: homeDirectory.appendingPathComponent(".crommacode/keys/agent.antigravity-opl-gateway.apiKey.key").path))
    if routing == "gateway_active" || hasWrapper {
      return AgentFuelStatus(
        providerID: FuelProviderID.antigravityCLI, displayName: "Antigravity CLI",
        billingMode: .oplGatewayAPIKey, gatewayGroupSlug: "gemini", accountOrEndpointLabel: "模型网关"
      )
    }
    if routing == "custom_apikey" {
      return AgentFuelStatus(providerID: FuelProviderID.antigravityCLI, displayName: "Antigravity CLI", billingMode: .customAPIKey, accountOrEndpointLabel: "API")
    }
    return nil
  }

  private func hasLocalGeminiAppPresence() -> Bool {
    let fm = FileManager.default
    if fm.fileExists(atPath: homeDirectory.appendingPathComponent("Applications/Gemini.app").path)
      || (isDefaultUserHome && fm.fileExists(atPath: "/Applications/Gemini.app")) {
      return true
    }
    if isDefaultUserHome, let envHeader = ProcessInfo.processInfo.environment["OPL_GEMINI_APP_HEADER_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines), !envHeader.isEmpty {
      if fm.fileExists(atPath: NSString(string: envHeader).expandingTildeInPath) { return true }
    } else if fm.fileExists(atPath: homeDirectory.appendingPathComponent(".config/opl-fleet/gemini-app-header.txt").path) {
      return true
    }
    let tasksRoot = isDefaultUserHome ? GeminiAppTaskSessionCounter.defaultTasksRootURL(homeDirectory: homeDirectory) : homeDirectory.appendingPathComponent(".gemini/tasks")
    var isDir: ObjCBool = false
    if fm.fileExists(atPath: tasksRoot.path, isDirectory: &isDir), isDir.boolValue { return true }
    if ["gemini_app.json", "gemini-app.json"].contains(where: { fm.fileExists(atPath: sidecarDirectoryURL.appendingPathComponent($0).path) }) { return true }
    let cacheURL = sidecarDirectoryURL.appendingPathComponent(".codexbar-cli-cache.json")
    guard let data = try? Data(contentsOf: cacheURL, options: [.mappedIfSafe]), data.count <= 2_097_152,
          let entries = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return false }
    return entries.contains { entry in
      guard let raw = (entry["provider"] as? String) ?? (entry["providerID"] as? String) ?? (entry["id"] as? String) else { return false }
      return CodexBarQuotaPlugin.canonicalProviderID(rawProvider: raw, rawSource: entry["source"] as? String) == FuelProviderID.geminiApp
    }
  }

  private func collectGeminiAppFuel(snap: FuelQuotaPluginSnapshot?) -> AgentFuelStatus? {
    if let snap, snap.hasWindows {
      return AgentFuelStatus(
        providerID: FuelProviderID.geminiApp, displayName: "Gemini App", billingMode: .officialSubscription,
        accountOrEndpointLabel: snap.isStale ? "Google AI 订阅 · 缓存" : "Google AI 订阅",
        primaryWindow: snap.primaryWindow, secondaryWindow: snap.secondaryWindow, sourcePluginID: snap.pluginID
      )
    }
    guard hasLocalGeminiAppPresence() else { return nil }
    return AgentFuelStatus(
      providerID: FuelProviderID.geminiApp, displayName: "Gemini App",
      billingMode: .officialSubscription, accountOrEndpointLabel: "Google AI 订阅 · 待刷新"
    )
  }

  public static func parseRateWindow(_ dict: [String: Any]?, defaultLabel: String, now: Date) -> SubscriptionRateWindow? {
    guard let dict, let used = ((dict["used_percent"] ?? dict["usedPercent"]) as? NSNumber)?.doubleValue, used.isFinite else { return nil }
    let wm = ((dict["window_minutes"] ?? dict["windowMinutes"]) as? NSNumber)?.intValue
      ?? (((dict["limit_window_seconds"] ?? dict["limitWindowSeconds"]) as? NSNumber)?.intValue).map { max(1, $0 / 60) }
    let label: String
    if let explicit = dict["label"] as? String, !explicit.isEmpty, !["primary", "secondary"].contains(explicit.lowercased()) {
      label = explicit
    } else if let wm {
      label = wm <= 360 ? "\(max(1, wm / 60))h 会话窗口" : (wm >= 10_000 ? "7d 周限额" : defaultLabel)
    } else {
      label = defaultLabel
    }

    let resetKeys = ["resets_at", "resetsAt", "reset_at", "resetAt"]
    var resetRaw: Any?
    for key in resetKeys {
      if let value = dict[key], !(value is NSNull) { resetRaw = value; break }
    }
    var resetsDate: Date?
    if let epoch = (resetRaw as? NSNumber)?.doubleValue {
      resetsDate = Date(timeIntervalSince1970: epoch > 10_000_000_000 ? epoch / 1000.0 : epoch)
    } else if let iso = resetRaw as? String {
      let frac = ISO8601DateFormatter()
      frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
      resetsDate = frac.date(from: iso) ?? ISO8601DateFormatter().date(from: iso)
    } else if let sec = ((dict["resets_in_seconds"] ?? dict["reset_after_seconds"] ?? dict["resetAfterSeconds"]) as? NSNumber)?.doubleValue {
      resetsDate = now.addingTimeInterval(sec)
    }

    let explicitHint = (dict["resetHint"] ?? dict["reset_hint"]) as? String
    if let resetsDate, resetsDate.timeIntervalSince1970 <= 86_400 {
      return SubscriptionRateWindow(label: label, usedPercent: used, resetsAt: nil, resetHint: explicitHint ?? (used <= 0.001 ? "未消耗 · 按需起算" : nil))
    }
    if let resetsDate, resetsDate <= now {
      return SubscriptionRateWindow(label: label, usedPercent: 0, resetsAt: resetsDate, resetHint: "已重置")
    }
    return SubscriptionRateWindow(label: label, usedPercent: used, resetsAt: resetsDate, resetHint: explicitHint ?? resetsDate.map { formatCountdown(to: $0, from: now) })
  }

  public static func formatCountdown(to target: Date, from now: Date) -> String {
    let rem = Int(max(0, target.timeIntervalSince(now)))
    if rem < 60 { return "即将重置" }
    let h = rem / 3600, m = (rem % 3600) / 60
    return h >= 24 ? "\(h / 24)d \(h % 24)h 后重置" : (h > 0 ? "\(h)h \(m)m 后重置" : "\(m)m 后重置")
  }

  private static func readJSONDictionary(at url: URL) -> [String: Any]? {
    (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
  }

  private static func extractActiveBaseURLHost(fromCodexTOML text: String) -> String? {
    guard !text.isEmpty else { return nil }
    var rootProvider: String?, currentSection: String?, rootBaseURL: String?, providerURLs: [String: String] = [:]
    for rawLine in text.split(whereSeparator: \.isNewline) {
      let line = rawLine.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0].trimmingCharacters(in: .whitespaces)
      if line.isEmpty { continue }
      if line.hasPrefix("[") && line.hasSuffix("]") {
        currentSection = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        continue
      }
      let parts = line.split(separator: "=", maxSplits: 1)
      guard parts.count == 2 else { continue }
      let key = parts[0].trimmingCharacters(in: .whitespaces)
      let val = parts[1].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
      if currentSection == nil {
        if key == "model_provider" { rootProvider = val }
        if key == "openai_base_url" || key == "base_url" { rootBaseURL = val }
      } else if let sec = currentSection, sec.hasPrefix("model_providers."), key == "base_url" {
        providerURLs[String(sec.dropFirst("model_providers.".count)).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))] = val
      }
    }
    return (rootProvider.flatMap { providerURLs[$0] } ?? (rootProvider == nil ? rootBaseURL : nil)).flatMap { URL(string: $0)?.host }
  }
}

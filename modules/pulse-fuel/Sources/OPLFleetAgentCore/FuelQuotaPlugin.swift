import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

public enum FuelProviderID {
  public static let codex = "codex"
  public static let antigravity = "antigravity"
  public static let antigravityCLI = "antigravity_cli"
  public static let geminiApp = "gemini_app"
  public static let claude = "claude"
}

public struct FuelQuotaPluginSnapshot: Codable, Equatable, Sendable {
  public let pluginID: String
  public let primaryWindow: SubscriptionRateWindow?
  public let secondaryWindow: SubscriptionRateWindow?
  public let observedAt: Date?
  public let accountHint: String?
  public let isStale: Bool

  public var hasWindows: Bool {
    primaryWindow != nil || secondaryWindow != nil
  }

  public init(
    pluginID: String,
    primaryWindow: SubscriptionRateWindow? = nil,
    secondaryWindow: SubscriptionRateWindow? = nil,
    observedAt: Date? = nil,
    accountHint: String? = nil,
    isStale: Bool = false
  ) {
    self.pluginID = pluginID
    self.primaryWindow = primaryWindow
    self.secondaryWindow = secondaryWindow
    self.observedAt = observedAt
    self.accountHint = accountHint
    self.isStale = isStale
  }

  private enum CodingKeys: String, CodingKey {
    case pluginID
    case primaryWindow
    case secondaryWindow
    case observedAt
    case accountHint
    case isStale
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    pluginID = try c.decode(String.self, forKey: .pluginID)
    primaryWindow = try c.decodeIfPresent(SubscriptionRateWindow.self, forKey: .primaryWindow)
    secondaryWindow = try c.decodeIfPresent(SubscriptionRateWindow.self, forKey: .secondaryWindow)
    observedAt = try c.decodeIfPresent(Date.self, forKey: .observedAt)
    accountHint = try c.decodeIfPresent(String.self, forKey: .accountHint)
    isStale = try c.decodeIfPresent(Bool.self, forKey: .isStale) ?? false
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(pluginID, forKey: .pluginID)
    try c.encodeIfPresent(primaryWindow, forKey: .primaryWindow)
    try c.encodeIfPresent(secondaryWindow, forKey: .secondaryWindow)
    try c.encodeIfPresent(observedAt, forKey: .observedAt)
    try c.encodeIfPresent(accountHint, forKey: .accountHint)
    if isStale {
      try c.encode(isStale, forKey: .isStale)
    }
  }

  /// Returns `true` when at least one rate window carries a concrete `resetsAt` timestamp
  /// and every concrete `resetsAt` across present windows is already at or before `now`.
  public func hasAllWindowsExpired(at now: Date) -> Bool {
    let windows = [primaryWindow, secondaryWindow].compactMap { $0 }
    guard !windows.isEmpty else { return false }
    let resetDates = windows.compactMap(\.resetsAt)
    guard !resetDates.isEmpty else { return false }
    return resetDates.allSatisfy { $0 <= now }
  }

  public func withStaleState(isStale: Bool, now: Date) -> FuelQuotaPluginSnapshot {
    func refreshWindow(_ win: SubscriptionRateWindow?) -> SubscriptionRateWindow? {
      guard let win else { return nil }
      guard let resetsAt = win.resetsAt else { return win }
      if resetsAt <= now {
        return SubscriptionRateWindow(
          label: win.label,
          usedPercent: 0,
          resetsAt: resetsAt,
          resetHint: "已重置"
        )
      }
      return SubscriptionRateWindow(
        label: win.label,
        usedPercent: win.usedPercent,
        resetsAt: resetsAt,
        resetHint: DualTrackFuelCollector.formatCountdown(to: resetsAt, from: now)
      )
    }
    return FuelQuotaPluginSnapshot(
      pluginID: pluginID,
      primaryWindow: refreshWindow(primaryWindow),
      secondaryWindow: refreshWindow(secondaryWindow),
      observedAt: observedAt,
      accountHint: accountHint,
      isStale: isStale
    )
  }
}

private let maxStaleSnapshotAgeSeconds: TimeInterval = 7 * 24 * 3600

/// Pluggable, strictly fail-open quota source contract (modeled after OPL App / Cloud plugins).
/// Implementations MUST swallow all I/O, process, timeout, or schema errors and return `nil`
/// whenever the backing tool (such as CodexBar or a local language server) is not running or unavailable.
public protocol FuelQuotaPlugin: Sendable {
  var pluginID: String { get }
  var supportedProviderIDs: Set<String> { get }
  func fetchQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot?
  func fetchStaleQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot?
  func invalidateCache()
}

public extension FuelQuotaPlugin {
  func fetchStaleQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot? {
    nil
  }

  func invalidateCache() {}
}

// MARK: - 1. Native Codex Session JSONL Plugin (Zero External Dependencies)

public struct CodexSessionQuotaPlugin: FuelQuotaPlugin {
  public let pluginID = "codex-session-jsonl"
  public let supportedProviderIDs: Set<String> = [FuelProviderID.codex]
  public let codexHome: URL
  public let snapshotTTL: TimeInterval

  public init(codexHome: URL, snapshotTTL: TimeInterval = 12 * 3600) {
    self.codexHome = codexHome
    self.snapshotTTL = max(60, snapshotTTL)
  }

  public func fetchQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot? {
    guard providerID == FuelProviderID.codex else { return nil }
    let sessionsRoot = codexHome.appendingPathComponent("sessions", isDirectory: true)
    guard
      let enumerator = FileManager.default.enumerator(
        at: sessionsRoot,
        includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
        options: [.skipsHiddenFiles]
      )
    else {
      return nil
    }

    var recentFiles: [(url: URL, mtime: Date)] = []
    for case let fileURL as URL in enumerator where fileURL.pathExtension == "jsonl" {
      guard
        let vals = try? fileURL.resourceValues(forKeys: [
          .contentModificationDateKey, .isRegularFileKey,
        ]),
        vals.isRegularFile == true,
        let mtime = vals.contentModificationDate,
        now.timeIntervalSince(mtime) <= snapshotTTL
      else {
        continue
      }
      recentFiles.append((fileURL, mtime))
    }

    recentFiles.sort { $0.mtime > $1.mtime }
    for candidate in recentFiles.prefix(12) {
      if let snap = readRateLimits(from: candidate.url, mtime: candidate.mtime, now: now) {
        return snap
      }
    }
    return nil
  }

  private func readRateLimits(
    from fileURL: URL,
    mtime: Date,
    now: Date
  ) -> FuelQuotaPluginSnapshot? {
    guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
      return nil
    }
    defer { try? handle.close() }

    let fileSize = (try? handle.seekToEnd()) ?? 0
    let tailBytes: UInt64 = min(fileSize, 98_304)
    if fileSize > tailBytes {
      try? handle.seek(toOffset: fileSize - tailBytes)
    } else {
      try? handle.seek(toOffset: 0)
    }
    guard let chunk = try? handle.readToEnd(),
      let text = String(data: chunk, encoding: .utf8)
    else {
      return nil
    }

    for line in text.split(whereSeparator: \.isNewline).reversed() {
      guard line.contains("\"rate_limits\""),
        let lineData = String(line).data(using: .utf8),
        let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any],
        let payload = obj["payload"] as? [String: Any]
      else {
        continue
      }
      let rateLimits =
        (payload["rate_limits"] as? [String: Any])
        ?? ((payload["info"] as? [String: Any])?["rate_limits"] as? [String: Any])
      guard let rateLimits else { continue }

      let primary = DualTrackFuelCollector.parseRateWindow(
        rateLimits["primary"] as? [String: Any],
        defaultLabel: "5h 会话窗口",
        now: now
      )
      let secondary = DualTrackFuelCollector.parseRateWindow(
        rateLimits["secondary"] as? [String: Any],
        defaultLabel: "7d 周限额",
        now: now
      )
      if primary != nil || secondary != nil {
        return FuelQuotaPluginSnapshot(
          pluginID: pluginID,
          primaryWindow: primary,
          secondaryWindow: secondary,
          observedAt: mtime
        )
      }
    }
    return nil
  }
}

// MARK: - 2. Native Antigravity Local Language-Server Loopback Plugin (Fail-Open)

public struct AntigravityLocalServerCandidate: Equatable, Sendable {
  public let pid: Int32
  public let ports: [Int]
  public let csrfToken: String?
  public let extensionServerPort: Int?
  public let extensionCsrfToken: String?

  public init(
    pid: Int32,
    ports: [Int],
    csrfToken: String? = nil,
    extensionServerPort: Int? = nil,
    extensionCsrfToken: String? = nil
  ) {
    self.pid = pid
    self.ports = ports
    self.csrfToken = csrfToken
    self.extensionServerPort = extensionServerPort
    self.extensionCsrfToken = extensionCsrfToken
  }
}

public struct AntigravityLocalServerQuotaPlugin: FuelQuotaPlugin {
  public let pluginID = "antigravity-local-server"
  public let supportedProviderIDs: Set<String> = [FuelProviderID.antigravity]

  public let homeDirectory: URL
  private let customProbe: (@Sendable (Date) -> FuelQuotaPluginSnapshot?)?
  private let customAgyCLIRunner: (@Sendable () -> Data?)?
  private let enableLiveProcessProbe: Bool
  private let cache = ProbeMemoCache()

  public init(
    homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
    enableLiveProcessProbe: Bool = true,
    customAgyCLIRunner: (@Sendable () -> Data?)? = nil,
    customProbe: (@Sendable (Date) -> FuelQuotaPluginSnapshot?)? = nil
  ) {
    self.homeDirectory = homeDirectory
    self.enableLiveProcessProbe = enableLiveProcessProbe
    self.customAgyCLIRunner = customAgyCLIRunner
    self.customProbe = customProbe
  }

  public func fetchQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot? {
    guard providerID == FuelProviderID.antigravity else { return nil }
    if let customProbe {
      return customProbe(now)
    }
    if let customAgyCLIRunner {
      guard let data = customAgyCLIRunner() else { return nil }
      return Self.parseQuotaResponseData(data, pluginID: "agy-cli", now: now)
    }
    guard enableLiveProcessProbe else { return nil }
    if let cached = cache.lookup(now: now) {
      return cached.snapshot
    }
    let probed = Self.probeRunningLocalServers(homeDirectory: homeDirectory, now: now)
    cache.store(snapshot: probed, now: now)
    return probed
  }

  public func invalidateCache() {
    cache.invalidate()
  }

  public func fetchStaleQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot? {
    guard providerID == FuelProviderID.antigravity else { return nil }
    return cache.lookupStale(now: now)
  }

  // MARK: Pure Parsers (RetrieveUserQuotaSummary & GetUserStatus)

  public static func parseQuotaResponseData(
    _ data: Data,
    pluginID: String = "antigravity-local-server",
    now: Date = Date()
  ) -> FuelQuotaPluginSnapshot? {
    guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
      return nil
    }
    if let summary = parseRetrieveUserQuotaSummary(root, pluginID: pluginID, now: now) {
      return summary
    }
    return parseGetUserStatusFallback(root, pluginID: pluginID, now: now)
  }

  static func parseRetrieveUserQuotaSummary(
    _ root: [String: Any],
    pluginID: String,
    now: Date
  ) -> FuelQuotaPluginSnapshot? {
    let container =
      (root["response"] as? [String: Any])
      ?? ((root["command"] as? [String: Any])?["data"] as? [String: Any])
      ?? root
    guard let groups = container["groups"] as? [[String: Any]], !groups.isEmpty else {
      return nil
    }

    struct ParsedBucket {
      let groupName: String
      let bucketID: String
      let displayName: String
      let cadence: String
      let usedPercent: Double
      let resetsAt: Date?
    }

    var buckets: [ParsedBucket] = []
    for group in groups {
      let groupName = (group["displayName"] as? String) ?? (group["name"] as? String) ?? ""
      guard let rawBuckets = group["buckets"] as? [[String: Any]] else { continue }
      for b in rawBuckets {
        let fraction =
          (b["remainingFraction"] as? NSNumber)?.doubleValue
          ?? (b["remaining_fraction"] as? NSNumber)?.doubleValue
          ?? ((b["remaining"] as? [String: Any])?["remainingFraction"] as? NSNumber)?.doubleValue
          ?? ((b["remaining"] as? [String: Any])?["remaining_fraction"] as? NSNumber)?.doubleValue
        guard let fraction, fraction.isFinite else { continue }
        let clampedRemaining = min(1.0, max(0.0, fraction))
        let usedPercent = min(100.0, max(0.0, (1.0 - clampedRemaining) * 100.0))

        let bucketID = ((b["bucketId"] as? String) ?? (b["id"] as? String) ?? "").lowercased()
        let display = (b["displayName"] as? String) ?? (b["name"] as? String) ?? ""
        let rawWindow = ((b["window"] as? String) ?? "").lowercased()
        let resetsAt = parseTimestamp(
          b["resetTime"] ?? b["reset_time"] ?? b["resetsAt"] ?? b["resets_at"])

        let cadence: String
        if rawWindow == "5h" || rawWindow == "five_hour" || bucketID.contains("5h")
          || display.localizedCaseInsensitiveContains("five hour")
          || display.localizedCaseInsensitiveContains("5 hour")
          || display.localizedCaseInsensitiveContains("session")
        {
          cadence = "5h"
        } else if rawWindow == "weekly" || rawWindow == "7d" || bucketID.contains("weekly")
          || display.localizedCaseInsensitiveContains("weekly")
        {
          cadence = "weekly"
        } else {
          cadence = rawWindow
        }

        buckets.append(
          ParsedBucket(
            groupName: groupName,
            bucketID: bucketID,
            displayName: display,
            cadence: cadence,
            usedPercent: usedPercent,
            resetsAt: resetsAt
          )
        )
      }
    }

    guard !buckets.isEmpty else { return nil }

    func selectRepresentative(cadence: String, preferredID: String) -> ParsedBucket? {
      let matching = buckets.filter { $0.cadence == cadence }
      guard !matching.isEmpty else { return nil }
      if let exact = matching.first(where: { $0.bucketID == preferredID }) {
        return exact
      }
      let geminiFamily = matching.filter {
        $0.groupName.localizedCaseInsensitiveContains("gemini")
          || $0.bucketID.contains("gemini")
      }
      if let mostConstrainedGemini = geminiFamily.max(by: { $0.usedPercent < $1.usedPercent }) {
        return mostConstrainedGemini
      }
      return matching.max(by: { $0.usedPercent < $1.usedPercent })
    }

    let fiveHour = selectRepresentative(cadence: "5h", preferredID: "gemini-5h")
    let weekly = selectRepresentative(cadence: "weekly", preferredID: "gemini-weekly")

    let primary = fiveHour.map { b in
      makeWindow(label: "5h 会话窗口", usedPercent: b.usedPercent, resetsAt: b.resetsAt, now: now)
    }
    let secondary = weekly.map { b in
      makeWindow(label: "7d 周限额", usedPercent: b.usedPercent, resetsAt: b.resetsAt, now: now)
    }
    guard primary != nil || secondary != nil else { return nil }

    return FuelQuotaPluginSnapshot(
      pluginID: pluginID,
      primaryWindow: primary,
      secondaryWindow: secondary,
      observedAt: now
    )
  }

  static func parseGetUserStatusFallback(
    _ root: [String: Any],
    pluginID: String,
    now: Date
  ) -> FuelQuotaPluginSnapshot? {
    let userStatus = (root["userStatus"] as? [String: Any]) ?? root
    guard
      let cascade = userStatus["cascadeModelConfigData"] as? [String: Any],
      let configs = cascade["clientModelConfigs"] as? [[String: Any]],
      !configs.isEmpty
    else {
      return nil
    }

    var worstUsed: Double?
    var worstReset: Date?
    for cfg in configs {
      let label = ((cfg["label"] as? String) ?? "").lowercased()
      if label.contains("lite") || label.contains("autocomplete") {
        continue
      }
      guard let quotaInfo = cfg["quotaInfo"] as? [String: Any],
        let rem = (quotaInfo["remainingFraction"] as? NSNumber)?.doubleValue,
        rem.isFinite
      else {
        continue
      }
      let used = min(100.0, max(0.0, (1.0 - min(1.0, max(0.0, rem))) * 100.0))
      if worstUsed == nil || used > worstUsed! {
        worstUsed = used
        worstReset = parseTimestamp(quotaInfo["resetTime"] ?? quotaInfo["resetsAt"])
      }
    }

    guard let worstUsed else { return nil }
    let primary = makeWindow(
      label: "模型配额窗口",
      usedPercent: worstUsed,
      resetsAt: worstReset,
      now: now
    )
    return FuelQuotaPluginSnapshot(
      pluginID: pluginID,
      primaryWindow: primary,
      secondaryWindow: nil,
      observedAt: now
    )
  }

  static func parseProcessList(_ psOutput: String) -> [AntigravityLocalServerCandidate] {
    var candidates: [AntigravityLocalServerCandidate] = []
    for rawLine in psOutput.split(whereSeparator: \.isNewline) {
      let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
      guard !trimmed.isEmpty else { continue }
      let parts = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace)
      guard parts.count == 2, let pid = Int32(parts[0]) else { continue }
      let command = String(parts[1])
      let lower = command.lowercased()

      let isLanguageServer =
        (lower.contains("language_server") || lower.contains("language-server"))
        && lower.contains("antigravity")
      let isAgyCLI =
        command == "agy" || command.hasSuffix("/agy") || command.contains("/agy ")
        || lower.contains("antigravity-cli") || lower.contains("antigravity_cli")
      guard isLanguageServer || isAgyCLI else { continue }

      let csrf = extractFlag("--csrf_token", from: command)
      let extPort = extractFlag("--extension_server_port", from: command).flatMap(Int.init)
      let extCsrf = extractFlag("--extension_server_csrf_token", from: command)
      if isLanguageServer && !isAgyCLI && csrf == nil && extCsrf == nil {
        continue
      }
      candidates.append(
        AntigravityLocalServerCandidate(
          pid: pid,
          ports: [],
          csrfToken: csrf,
          extensionServerPort: extPort,
          extensionCsrfToken: extCsrf
        )
      )
    }
    return candidates
  }

  static func parseListeningLoopbackPorts(_ lsofOutput: String) -> [Int] {
    var ports: [Int] = []
    var seen: Set<Int> = []
    for rawLine in lsofOutput.split(whereSeparator: \.isNewline) {
      let line = String(rawLine)
      guard line.contains("LISTEN") else { continue }
      for marker in ["127.0.0.1:", "[::1]:", "localhost:"] {
        guard let range = line.range(of: marker) else { continue }
        let suffix = line[range.upperBound...]
        let digits = suffix.prefix(while: \.isNumber)
        if let port = Int(digits), port > 0, port <= 65_535, seen.insert(port).inserted {
          ports.append(port)
        }
      }
    }
    return ports
  }

  // MARK: Daemon Hub Discovery & Private Best-Effort Local Probe

  public static func isProcessAlive(_ pid: Int32) -> Bool {
    guard pid > 0 else { return false }
    if kill(pid, 0) == 0 { return true }
    return errno == EPERM
  }

  public static func discoverDaemonHubCandidates(
    homeDirectory: URL,
    pidChecker: (Int32) -> Bool = Self.isProcessAlive
  ) -> [AntigravityLocalServerCandidate] {
    let dirs = [
      homeDirectory.appendingPathComponent(".gemini/antigravity/daemon", isDirectory: true),
      homeDirectory.appendingPathComponent(".gemini/antigravity-ide/daemon", isDirectory: true),
    ]
    var hubFiles: [(url: URL, mtime: Date)] = []
    for dir in dirs {
      guard
        let entries = try? FileManager.default.contentsOfDirectory(
          at: dir,
          includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
          options: [.skipsHiddenFiles]
        )
      else {
        continue
      }
      for fileURL in entries {
        let name = fileURL.lastPathComponent
        guard name.hasPrefix("hub_"), name.hasSuffix(".json"),
          let vals = try? fileURL.resourceValues(forKeys: [
            .isRegularFileKey, .contentModificationDateKey, .fileSizeKey,
          ]),
          vals.isRegularFile == true,
          (vals.fileSize ?? 0) <= 65_536
        else {
          continue
        }
        hubFiles.append((fileURL, vals.contentModificationDate ?? .distantPast))
      }
    }

    hubFiles.sort { $0.mtime > $1.mtime }
    var candidates: [AntigravityLocalServerCandidate] = []
    for entry in hubFiles {
      guard let data = try? Data(contentsOf: entry.url, options: [.mappedIfSafe]),
        data.count <= 65_536,
        let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
        let pidVal = (dict["pid"] as? NSNumber)?.int32Value,
        pidVal > 0,
        pidChecker(pidVal)
      else {
        continue
      }

      let httpsPort = (dict["httpsPort"] as? NSNumber)?.intValue
      let httpPort = (dict["httpPort"] as? NSNumber)?.intValue
      var ports: [Int] = []
      if let httpsPort, (1...65_535).contains(httpsPort) {
        ports.append(httpsPort)
      }
      if let httpPort, (1...65_535).contains(httpPort), !ports.contains(httpPort) {
        ports.append(httpPort)
      }
      guard !ports.isEmpty else { continue }

      let rawCsrf = (dict["csrfToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      let csrf = (rawCsrf?.isEmpty == false) ? rawCsrf : nil
      let extPort = (httpPort.flatMap { (1...65_535).contains($0) ? $0 : nil })
      candidates.append(
        AntigravityLocalServerCandidate(
          pid: pidVal,
          ports: ports,
          csrfToken: csrf,
          extensionServerPort: extPort,
          extensionCsrfToken: csrf
        )
      )
    }
    return candidates
  }

  private static func probeCandidatePorts(
    _ candidates: [AntigravityLocalServerCandidate],
    session: URLSession,
    useLsofFallback: Bool,
    now: Date
  ) -> FuelQuotaPluginSnapshot? {
    #if os(macOS)
      for candidate in candidates.prefix(4) {
        var ports = candidate.ports
        if ports.isEmpty && useLsofFallback {
          if let lsofOut = runBoundedCommand(
            "/usr/sbin/lsof",
            arguments: ["-Pan", "-p", "\(candidate.pid)", "-iTCP", "-sTCP:LISTEN"]
          ) {
            ports.append(contentsOf: parseListeningLoopbackPorts(lsofOut))
          }
          if let extPort = candidate.extensionServerPort, !ports.contains(extPort) {
            ports.append(extPort)
          }
        }
        for port in ports.prefix(4) {
          let schemes = (port == candidate.extensionServerPort) ? ["http", "https"] : ["https", "http"]
          for scheme in schemes {
            let token =
              (scheme == "http" ? (candidate.extensionCsrfToken ?? candidate.csrfToken) : candidate.csrfToken)
            if let snap = queryLoopbackEndpoint(
              session: session,
              scheme: scheme,
              port: port,
              methodPath: "/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary",
              csrfToken: token,
              now: now
            ) {
              return snap
            }
            if let fallbackSnap = queryLoopbackEndpoint(
              session: session,
              scheme: scheme,
              port: port,
              methodPath: "/exa.language_server_pb.LanguageServerService/GetUserStatus",
              csrfToken: token,
              now: now
            ) {
              return fallbackSnap
            }
          }
        }
      }
      return nil
    #else
      return nil
    #endif
  }

  private static func invokeAgyCLI(homeDirectory: URL) -> Data? {
    #if os(macOS)
      let appRoot = "/" + "Applications"
      let candidates = [
        homeDirectory.appendingPathComponent(".local/bin/agy").path,
        "/opt/homebrew/bin/agy",
        "/usr/local/bin/agy",
        "\(appRoot)/Antigravity.app/Contents/Resources/app/bin/agy",
      ]
      guard let executable = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
        return nil
      }

      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: executable)
      proc.arguments = ["usage", "--json"]
      var env = ProcessInfo.processInfo.environment
      env["HOME"] = homeDirectory.path
      env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
      let existingPath = env["PATH"] ?? "/usr/bin:/bin"
      if !existingPath.contains("/opt/homebrew/bin") {
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(existingPath)"
      }
      proc.environment = env

      let outPipe = Pipe()
      proc.standardOutput = outPipe
      proc.standardError = FileHandle.nullDevice

      let outBox = DataResultBox()
      let readGroup = DispatchGroup()
      readGroup.enter()
      DispatchQueue.global(qos: .utility).async {
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        if !data.isEmpty, data.count <= 1_048_576 {
          outBox.store(data)
        }
        readGroup.leave()
      }

      let termSema = DispatchSemaphore(value: 0)
      proc.terminationHandler = { _ in termSema.signal() }
      do {
        try proc.run()
      } catch {
        try? outPipe.fileHandleForReading.close()
        return nil
      }

      if termSema.wait(timeout: .now() + 6.0) == .timedOut {
        proc.terminate()
        _ = readGroup.wait(timeout: .now() + 0.5)
        return nil
      }
      _ = readGroup.wait(timeout: .now() + 1.0)
      guard proc.terminationStatus == 0 else { return nil }
      return outBox.load()
    #else
      return nil
    #endif
  }

  private static func probeRunningLocalServers(
    homeDirectory: URL,
    now: Date
  ) -> FuelQuotaPluginSnapshot? {
    #if os(macOS)
      let session = makeLoopbackSession()
      defer { session.finishTasksAndInvalidate() }

      // 1. Antigravity 2.38+ daemon hub metadata (`~/.gemini/antigravity*/daemon/hub_*.json`)
      let hubCandidates = discoverDaemonHubCandidates(homeDirectory: homeDirectory)
      if !hubCandidates.isEmpty,
        let hubSnap = probeCandidatePorts(hubCandidates, session: session, useLsofFallback: false, now: now)
      {
        return hubSnap
      }

      // 2. Legacy language_server `--csrf_token` + `lsof` fallback
      if let psOut = runBoundedCommand("/bin/ps", arguments: ["-ax", "-o", "pid=,command="]) {
        let initial = parseProcessList(psOut)
        if !initial.isEmpty,
          let psSnap = probeCandidatePorts(initial, session: session, useLsofFallback: true, now: now)
        {
          return psSnap
        }
      }

      // 3. Official `agy usage --json` CLI fallback
      if let agyData = invokeAgyCLI(homeDirectory: homeDirectory),
        let cliSnap = parseQuotaResponseData(agyData, pluginID: "agy-cli", now: now)
      {
        return cliSnap
      }

      return nil
    #else
      return nil
    #endif
  }

  #if os(macOS)
    private static func queryLoopbackEndpoint(
      session: URLSession,
      scheme: String,
      port: Int,
      methodPath: String,
      csrfToken: String?,
      now: Date
    ) -> FuelQuotaPluginSnapshot? {
      guard let url = URL(string: "\(scheme)://127.0.0.1:\(port)\(methodPath)") else {
        return nil
      }
      var request = URLRequest(url: url, timeoutInterval: 1.2)
      request.httpMethod = "POST"
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
      if let csrfToken, !csrfToken.isEmpty {
        request.setValue(csrfToken, forHTTPHeaderField: "X-Codeium-Csrf-Token")
      }
      request.httpBody = Data(
        #"{"metadata":{"ideName":"antigravity","extensionName":"antigravity","locale":"en"}}"#
          .utf8
      )

      let box = DataResultBox()
      let sema = DispatchSemaphore(value: 0)
      let task = session.dataTask(with: request) { data, response, _ in
        if let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
          let data
        {
          box.store(data)
        }
        sema.signal()
      }
      task.resume()
      if sema.wait(timeout: .now() + 1.3) == .timedOut {
        task.cancel()
        return nil
      }
      guard let data = box.load() else { return nil }
      return parseQuotaResponseData(data, now: now)
    }

    private static func makeLoopbackSession() -> URLSession {
      let config = URLSessionConfiguration.ephemeral
      config.timeoutIntervalForRequest = 1.2
      config.timeoutIntervalForResource = 1.3
      config.waitsForConnectivity = false
      return URLSession(configuration: config, delegate: LoopbackTLSDelegate(), delegateQueue: nil)
    }

    private static func runBoundedCommand(_ launchPath: String, arguments: [String]) -> String? {
      guard FileManager.default.isExecutableFile(atPath: launchPath) else { return nil }
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: launchPath)
      proc.arguments = arguments
      let outPipe = Pipe()
      proc.standardOutput = outPipe
      proc.standardError = FileHandle.nullDevice
      do {
        try proc.run()
      } catch {
        return nil
      }
      let sema = DispatchSemaphore(value: 0)
      proc.terminationHandler = { _ in sema.signal() }
      if sema.wait(timeout: .now() + 1.2) == .timedOut {
        proc.terminate()
        return nil
      }
      guard proc.terminationStatus == 0 else { return nil }
      let data = outPipe.fileHandleForReading.readDataToEndOfFile()
      return String(data: data, encoding: .utf8)
    }
  #endif

  private static func extractFlag(_ flag: String, from command: String) -> String? {
    let tokens = command.split(whereSeparator: \.isWhitespace).map(String.init)
    for (idx, tok) in tokens.enumerated() {
      if tok == flag, idx + 1 < tokens.count {
        return tokens[idx + 1]
      }
      if tok.hasPrefix("\(flag)=") {
        return String(tok.dropFirst(flag.count + 1))
      }
    }
    return nil
  }

  private static func makeWindow(
    label: String,
    usedPercent: Double,
    resetsAt: Date?,
    now: Date
  ) -> SubscriptionRateWindow {
    if let resetsAt, resetsAt.timeIntervalSince1970 <= 86_400 {
      return SubscriptionRateWindow(
        label: label,
        usedPercent: usedPercent,
        resetsAt: nil,
        resetHint: usedPercent <= 0.001 ? "未消耗 · 按需起算" : nil
      )
    }
    if let resetsAt, resetsAt <= now {
      return SubscriptionRateWindow(
        label: label, usedPercent: 0, resetsAt: resetsAt, resetHint: "已重置")
    }
    let hint = resetsAt.map { DualTrackFuelCollector.formatCountdown(to: $0, from: now) }
    return SubscriptionRateWindow(
      label: label,
      usedPercent: usedPercent,
      resetsAt: resetsAt,
      resetHint: hint
    )
  }

  fileprivate static func parseTimestamp(_ raw: Any?) -> Date? {
    if let num = (raw as? NSNumber)?.doubleValue, num > 0 {
      return Date(timeIntervalSince1970: num > 10_000_000_000 ? num / 1000.0 : num)
    }
    if let str = raw as? String, !str.isEmpty {
      let frac = ISO8601DateFormatter()
      frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
      if let d = frac.date(from: str) { return d }
      return ISO8601DateFormatter().date(from: str)
    }
    return nil
  }
}

private final class DataResultBox: @unchecked Sendable {
  private let lock = NSLock()
  private var data: Data?

  func store(_ value: Data) {
    lock.lock()
    data = value
    lock.unlock()
  }

  func load() -> Data? {
    lock.lock()
    defer { lock.unlock() }
    return data
  }
}

private final class LoopbackTLSDelegate: NSObject, URLSessionDelegate, Sendable {
  func urlSession(
    _ session: URLSession,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    let host = challenge.protectionSpace.host
    if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
      host == "127.0.0.1" || host == "localhost",
      let trust = challenge.protectionSpace.serverTrust
    {
      completionHandler(.useCredential, URLCredential(trust: trust))
      return
    }
    completionHandler(.performDefaultHandling, nil)
  }
}

private final class ProbeMemoCache: @unchecked Sendable {
  struct Entry {
    let snapshot: FuelQuotaPluginSnapshot?
    let expiresAt: Date
  }

  private let lock = NSLock()
  private var entry: Entry?
  private var lastGood: (snapshot: FuelQuotaPluginSnapshot, observedAt: Date)?

  func lookup(now: Date) -> Entry? {
    lock.lock()
    defer { lock.unlock() }
    guard let entry, now < entry.expiresAt else { return nil }
    return entry
  }

  func store(snapshot: FuelQuotaPluginSnapshot?, now: Date) {
    let ttl: TimeInterval = snapshot == nil ? 30 : 45
    lock.lock()
    entry = Entry(snapshot: snapshot, expiresAt: now.addingTimeInterval(ttl))
    if let snapshot, snapshot.hasWindows {
      lastGood = (snapshot, now)
    }
    lock.unlock()
  }

  func lookupStale(now: Date, maxAge: TimeInterval = maxStaleSnapshotAgeSeconds) -> FuelQuotaPluginSnapshot? {
    lock.lock()
    defer { lock.unlock() }
    guard let lastGood else { return nil }
    guard now.timeIntervalSince(lastGood.observedAt) <= maxAge else { return nil }
    guard !lastGood.snapshot.hasAllWindowsExpired(at: now) else { return nil }
    return lastGood.snapshot.withStaleState(isStale: true, now: now)
  }

  func invalidate() {
    lock.lock()
    entry = nil
    lock.unlock()
  }
}

// MARK: - 3. CodexBar CLI & Non-TCC Snapshot Plugin (Optional, Strictly Separated, Fail-Open)

/// Queries CodexBar quota snapshots in a strictly fail-open, zero-TCC manner:
/// 1. Never touches `~/Library/Group Containers` or `~/Library/Application Support/CodexBar`
///    (avoiding macOS `kTCCServiceAppData` cross-app privacy prompts).
/// 2. Reads user-owned state files (`explicitCacheURL`, `~/.local/state/codexbar/quota.json`,
///    or `~/.local/state/opl-fleet/fuel-plugins/.codexbar-cli-cache.json`).
/// 3. Falls back to running `codexbar usage --format json` (with `AGY_CLI_DISABLE_AUTO_UPDATE=true`,
///    bounded timeout, and 180s shared memo/disk cache) when installed.
/// 4. Strictly separates `antigravity` from `gemini_app`, normalizes `5h` vs `7d` window ordering,
///    and rejects deprecated `gemini-cli` entries.
public struct CodexBarQuotaPlugin: FuelQuotaPlugin {
  public let pluginID = "codexbar"
  public let supportedProviderIDs: Set<String> = [
    FuelProviderID.codex,
    FuelProviderID.antigravity,
    FuelProviderID.geminiApp,
    FuelProviderID.claude,
  ]

  public let homeDirectory: URL
  public let explicitCacheURL: URL?
  public let snapshotTTL: TimeInterval
  public let cliRefreshInterval: TimeInterval
  public let enableLiveCLIProbe: Bool
  private let customCLIRunner: (@Sendable () -> Data?)?

  public init(
    homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
    explicitCacheURL: URL? = nil,
    snapshotTTL: TimeInterval = 45 * 60,
    cliRefreshInterval: TimeInterval = 180,
    enableLiveCLIProbe: Bool? = nil,
    customCLIRunner: (@Sendable () -> Data?)? = nil
  ) {
    self.homeDirectory = homeDirectory
    self.explicitCacheURL = explicitCacheURL
    self.snapshotTTL = max(60, snapshotTTL)
    self.cliRefreshInterval = max(30, cliRefreshInterval)
    let isDefaultUserHome =
      homeDirectory.standardizedFileURL
      == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
    self.enableLiveCLIProbe =
      enableLiveCLIProbe ?? (explicitCacheURL == nil && isDefaultUserHome)
    self.customCLIRunner = customCLIRunner
  }

  public func fetchQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot? {
    guard supportedProviderIDs.contains(providerID) else { return nil }

    // 1. Check explicit or external non-TCC state files first.
    var sawFreshValidCache = false
    for (url, isExplicit, maxAge) in candidateURLs() {
      guard FileManager.default.fileExists(atPath: url.path),
        let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
        data.count <= 2_097_152
      else {
        continue
      }
      if !isExplicit {
        if let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
          let mtime = vals.contentModificationDate,
          now.timeIntervalSince(mtime) > maxAge
        {
          continue
        }
      }
      let parsed = Self.parseSnapshotData(
        data,
        snapshotTTL: snapshotTTL,
        now: now
      )
      if !parsed.isEmpty {
        sawFreshValidCache = true
      }
      if let matched = parsed[providerID], matched.hasWindows {
        return matched
      }
    }

    // 2. Fail-open CLI probe (`codexbar usage --format json`) with shared 180s memo + disk cache.
    if let customCLIRunner {
      if sawFreshValidCache {
        return nil
      }
      guard let data = customCLIRunner() else { return nil }
      let parsed = Self.parseSnapshotData(data, snapshotTTL: snapshotTTL, now: now)
      return parsed[providerID]?.hasWindows == true ? parsed[providerID] : nil
    }

    // Never overwrite a fresh Host-written cache (which includes `gemini_app`) just because an
    // unrelated provider like `claude` is absent, and only probe providers supported by CLI fallback.
    if sawFreshValidCache {
      return nil
    }
    guard providerID == FuelProviderID.codex || providerID == FuelProviderID.antigravity else {
      return nil
    }

    guard enableLiveCLIProbe else { return nil }
    let cacheKey = homeDirectory.standardizedFileURL.path
    if let memoHit = CodexBarCLIMemoCache.shared.lookup(key: cacheKey, now: now) {
      return memoHit[providerID]
    }

    let cliData = Self.invokeCodexBarCLI(homeDirectory: homeDirectory)
    let parsedMap =
      cliData.map { Self.parseSnapshotData($0, snapshotTTL: snapshotTTL, now: now) } ?? [:]
    CodexBarCLIMemoCache.shared.store(
      key: cacheKey,
      snapshots: parsedMap,
      ttl: parsedMap.isEmpty ? 60 : cliRefreshInterval,
      now: now
    )
    if let cliData, !parsedMap.isEmpty {
      Self.persistCLICacheAtomically(cliData, to: cliCacheFileURL())
    }
    return parsedMap[providerID]?.hasWindows == true ? parsedMap[providerID] : nil
  }

  public func invalidateCache() {
    CodexBarCLIMemoCache.shared.invalidate(key: homeDirectory.standardizedFileURL.path)
  }

  public func fetchStaleQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot? {
    guard supportedProviderIDs.contains(providerID) else { return nil }
    for (url, isExplicit, _) in candidateURLs() where !isExplicit {
      guard FileManager.default.fileExists(atPath: url.path),
        let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
        let mtime = vals.contentModificationDate,
        now.timeIntervalSince(mtime) <= maxStaleSnapshotAgeSeconds,
        let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
        data.count <= 2_097_152
      else {
        continue
      }
      let parsed = Self.parseSnapshotData(
        data,
        snapshotTTL: maxStaleSnapshotAgeSeconds,
        now: now
      )
      if let matched = parsed[providerID], matched.hasWindows,
        !matched.hasAllWindowsExpired(at: now)
      {
        return matched.withStaleState(isStale: true, now: now)
      }
    }
    return nil
  }

  public static func parseSnapshotData(
    _ data: Data,
    pluginID: String = "codexbar",
    snapshotTTL: TimeInterval = 45 * 60,
    now: Date = Date()
  ) -> [String: FuelQuotaPluginSnapshot] {
    guard let json = try? JSONSerialization.jsonObject(with: data) else {
      return [:]
    }

    // Top-level array (`codexbar usage --format json` output)
    if let array = json as? [[String: Any]] {
      return parseEntriesArray(
        array,
        enabledSet: nil,
        outerDate: nil,
        pluginID: pluginID,
        snapshotTTL: snapshotTTL,
        now: now
      )
    }

    guard let root = json as? [String: Any] else {
      return [:]
    }

    let outerDate = AntigravityLocalServerQuotaPlugin.parseTimestamp(
      root["generatedAt"] ?? root["updatedAt"]
    )
    if let outerDate, now.timeIntervalSince(outerDate) > snapshotTTL {
      return [:]
    }

    // Schema A: `entries: [...]`
    if let entries = root["entries"] as? [[String: Any]] {
      let enabledProviders = (root["enabledProviders"] as? [String]).map { list in
        Set(list.map { $0.lowercased() })
      }
      return parseEntriesArray(
        entries,
        enabledSet: enabledProviders,
        outerDate: outerDate,
        pluginID: pluginID,
        snapshotTTL: snapshotTTL,
        now: now
      )
    }

    // Schema B: Keyed `providers: { "<id>": { "primary": ..., "secondary": ... } }`
    if let providers = root["providers"] as? [String: Any] {
      var result: [String: FuelQuotaPluginSnapshot] = [:]
      for (rawKey, rawVal) in providers {
        guard let dict = rawVal as? [String: Any],
          hasNoProviderError(dict),
          let canonical = canonicalProviderID(
            rawProvider: rawKey, rawSource: dict["source"] as? String)
        else {
          continue
        }
        let itemDate =
          AntigravityLocalServerQuotaPlugin.parseTimestamp(
            dict["updatedAt"] ?? dict["generatedAt"])
          ?? outerDate
        if let itemDate, now.timeIntervalSince(itemDate) > snapshotTTL {
          continue
        }
        if let snap = parseWindowPair(dict, pluginID: pluginID, observedAt: itemDate, now: now) {
          result[canonical] = snap
        }
      }
      return result
    }

    return [:]
  }

  fileprivate static func hasNoProviderError(_ dict: [String: Any]) -> Bool {
    guard let err = dict["error"] else { return true }
    if err is NSNull { return true }
    if let str = err as? String, str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return true
    }
    return false
  }

  private static func parseEntriesArray(
    _ entries: [[String: Any]],
    enabledSet: Set<String>?,
    outerDate: Date?,
    pluginID: String,
    snapshotTTL: TimeInterval,
    now: Date
  ) -> [String: FuelQuotaPluginSnapshot] {
    var result: [String: FuelQuotaPluginSnapshot] = [:]
    for entry in entries {
      guard hasNoProviderError(entry) else { continue }
      let rawProvider =
        (entry["provider"] as? String)
        ?? (entry["providerID"] as? String)
        ?? (entry["id"] as? String)
      guard let rawProvider else { continue }
      if let enabledSet, !enabledSet.contains(rawProvider.lowercased()) {
        continue
      }
      let rawSource = entry["source"] as? String
      guard let canonical = canonicalProviderID(rawProvider: rawProvider, rawSource: rawSource)
      else {
        continue
      }
      let container = (entry["usage"] as? [String: Any]) ?? entry
      let entryDate =
        AntigravityLocalServerQuotaPlugin.parseTimestamp(
          entry["updatedAt"] ?? entry["generatedAt"]
            ?? container["updatedAt"] ?? container["generatedAt"])
        ?? outerDate
      if let entryDate, now.timeIntervalSince(entryDate) > snapshotTTL {
        continue
      }
      if let snap = parseWindowPair(container, pluginID: pluginID, observedAt: entryDate, now: now)
      {
        result[canonical] = snap
      }
    }
    return result
  }

  /// Maps external provider keys strictly to `codex`, `antigravity`, `gemini_app`, or `claude`.
  /// Never merges `gemini` with `antigravity`, and explicitly drops deprecated `gemini-cli` sources.
  static func canonicalProviderID(rawProvider: String, rawSource: String?) -> String? {
    let key = rawProvider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let source = rawSource?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

    switch key {
    case "codex", "openai-codex":
      return FuelProviderID.codex
    case "antigravity", "agy":
      return FuelProviderID.antigravity
    case "gemini_app", "gemini-app", "geminiapp":
      return FuelProviderID.geminiApp
    case "gemini":
      if let source,
        source == "cli" || source == "gemini-cli" || source == "oauth" || source == "api"
      {
        return nil
      }
      return FuelProviderID.geminiApp
    case "claude", "claude-code":
      return FuelProviderID.claude
    default:
      return nil
    }
  }

  fileprivate static func parseWindowPair(
    _ dict: [String: Any],
    pluginID: String,
    observedAt: Date?,
    now: Date
  ) -> FuelQuotaPluginSnapshot? {
    let rawPrimary = dict["primary"] as? [String: Any]
    let rawSecondary = dict["secondary"] as? [String: Any]

    let pMins =
      (rawPrimary?["windowMinutes"] as? NSNumber)?.intValue
      ?? (rawPrimary?["window_minutes"] as? NSNumber)?.intValue
    let sMins =
      (rawSecondary?["windowMinutes"] as? NSNumber)?.intValue
      ?? (rawSecondary?["window_minutes"] as? NSNumber)?.intValue

    // Normalize window order when a provider (such as Antigravity CLI) reports 7d (10080m) in `primary`
    // and 5h (300m) in `secondary`, so `primaryWindow` is consistently the 5h session window.
    var orderedPrimary: [String: Any]?
    var orderedSecondary: [String: Any]?
    if let pMins, pMins >= 1_440, let sMins, sMins <= 720 {
      orderedPrimary = rawSecondary
      orderedSecondary = rawPrimary
    } else if rawSecondary == nil, let pMins, pMins >= 1_440 {
      orderedPrimary = nil
      orderedSecondary = rawPrimary
    } else {
      orderedPrimary = rawPrimary
      orderedSecondary = rawSecondary
    }

    // Prefer concrete Gemini/primary model buckets in `extraRateWindows` (used by CodexBar 0.17+ for Antigravity)
    // so an unused 3rd-party `Claude/GPT` secondary bucket does not mask an active `Gemini 5-hour` window.
    if let extras = dict["extraRateWindows"] as? [[String: Any]], !extras.isEmpty {
      struct ExtraCandidate {
        let isGemini: Bool
        let minutes: Int
        let used: Double
        let dict: [String: Any]
      }
      var candidates: [ExtraCandidate] = []
      for item in extras {
        guard let win = item["window"] as? [String: Any] else { continue }
        let mins =
          (win["windowMinutes"] as? NSNumber)?.intValue
          ?? (win["window_minutes"] as? NSNumber)?.intValue ?? 0
        let used =
          (win["usedPercent"] as? NSNumber)?.doubleValue
          ?? (win["used_percent"] as? NSNumber)?.doubleValue ?? 0
        let tag = "\((item["id"] as? String) ?? "") \((item["title"] as? String) ?? "")"
          .lowercased()
        candidates.append(
          ExtraCandidate(
            isGemini: tag.contains("gemini"),
            minutes: mins,
            used: used,
            dict: win
          )
        )
      }
      func pickBest(_ pool: [ExtraCandidate]) -> [String: Any]? {
        guard !pool.isEmpty else { return nil }
        let geminiPool = pool.filter(\.isGemini)
        let target = geminiPool.isEmpty ? pool : geminiPool
        return target.max(by: { $0.used < $1.used })?.dict
      }
      if let best5h = pickBest(candidates.filter { $0.minutes > 0 && $0.minutes <= 720 }) {
        orderedPrimary = best5h
      }
      if let best7d = pickBest(candidates.filter { $0.minutes >= 1_440 }) {
        orderedSecondary = best7d
      }
    }

    let primary = DualTrackFuelCollector.parseRateWindow(
      orderedPrimary,
      defaultLabel: "5h 会话窗口",
      now: now
    )
    let secondary = DualTrackFuelCollector.parseRateWindow(
      orderedSecondary,
      defaultLabel: "7d 周限额",
      now: now
    )
    guard primary != nil || secondary != nil else { return nil }
    return FuelQuotaPluginSnapshot(
      pluginID: pluginID,
      primaryWindow: primary,
      secondaryWindow: secondary,
      observedAt: observedAt
    )
  }

  private func cliCacheFileURL() -> URL {
    homeDirectory.appendingPathComponent(
      ".local/state/opl-fleet/fuel-plugins/.codexbar-cli-cache.json")
  }

  /// Strictly limited to non-TCC user dotfiles (`~/.local/state/...`); NEVER touches `~/Library/Group Containers`
  /// or `~/Library/Application Support/CodexBar`.
  public func nonTCCSnapshotCandidatePaths() -> [String] {
    candidateURLs().map { $0.0.path }
  }

  private func candidateURLs() -> [(URL, Bool, TimeInterval)] {
    var urls: [(URL, Bool, TimeInterval)] = []
    if let explicitCacheURL {
      urls.append((explicitCacheURL, true, snapshotTTL))
    }
    urls.append(
      (
        homeDirectory.appendingPathComponent(".local/state/codexbar/quota.json"),
        false,
        snapshotTTL
      )
    )
    // Read `.codexbar-cli-cache.json` refreshed by privileged `OPL Fleet Host` (`com.opl.agent-daemon`)
    // up to `snapshotTTL` (45m) so unprivileged `OPLFleetAgent.app` never triggers browser/container TCC prompts.
    urls.append((cliCacheFileURL(), false, snapshotTTL))
    return urls
  }

  private static func resolveCLIExecutable(homeDirectory: URL) -> String? {
    let appRoot = "/" + "Applications"
    let candidates = [
      "/opt/homebrew/bin/codexbar",
      "/usr/local/bin/codexbar",
      homeDirectory.appendingPathComponent(".local/bin/codexbar").path,
      "\(appRoot)/CodexBar.app/Contents/Helpers/CodexBarCLI",
    ]
    for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
      return path
    }
    return nil
  }

  /// Standalone fallback (only reached when `OPL Fleet Host` cache is absent): queries ONLY non-browser
  /// CLI/OAuth providers (`codex`, `antigravity`) so unprivileged `OPLFleetAgent.app` NEVER triggers
  /// macOS cross-app browser profile TCC prompts.
  private static func invokeCodexBarCLI(homeDirectory: URL) -> Data? {
    #if os(macOS)
      guard let executable = resolveCLIExecutable(homeDirectory: homeDirectory) else {
        return nil
      }
      var mergedEntries: [[String: Any]] = []
      for safeProvider in ["codex", "antigravity"] {
        guard
          let data = runSingleSafeProviderCLI(
            executable: executable,
            provider: safeProvider,
            homeDirectory: homeDirectory
          ),
          let parsed = try? JSONSerialization.jsonObject(with: data)
        else {
          continue
        }
        if let arr = parsed as? [[String: Any]] {
          mergedEntries.append(contentsOf: arr)
        } else if let obj = parsed as? [String: Any] {
          mergedEntries.append(obj)
        }
      }
      guard !mergedEntries.isEmpty else { return nil }
      return try? JSONSerialization.data(withJSONObject: mergedEntries)
    #else
      return nil
    #endif
  }

  #if os(macOS)
    private static func runSingleSafeProviderCLI(
      executable: String,
      provider: String,
      homeDirectory: URL
    ) -> Data? {
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: executable)
      proc.arguments = ["usage", "--format", "json", "--provider", provider]
      var env = ProcessInfo.processInfo.environment
      env["HOME"] = homeDirectory.path
      env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
      let existingPath = env["PATH"] ?? "/usr/bin:/bin"
      if !existingPath.contains("/opt/homebrew/bin") {
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(existingPath)"
      }
      proc.environment = env

      let outPipe = Pipe()
      proc.standardOutput = outPipe
      proc.standardError = FileHandle.nullDevice

      let outBox = DataResultBox()
      let readGroup = DispatchGroup()
      readGroup.enter()
      DispatchQueue.global(qos: .utility).async {
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        if !data.isEmpty, data.count <= 1_048_576 {
          outBox.store(data)
        }
        readGroup.leave()
      }

      let termSema = DispatchSemaphore(value: 0)
      proc.terminationHandler = { _ in termSema.signal() }
      do {
        try proc.run()
      } catch {
        try? outPipe.fileHandleForReading.close()
        return nil
      }

      if termSema.wait(timeout: .now() + 6.0) == .timedOut {
        proc.terminate()
        _ = readGroup.wait(timeout: .now() + 0.5)
        return nil
      }
      _ = readGroup.wait(timeout: .now() + 1.0)
      return outBox.load()
    }
  #endif

  private static func persistCLICacheAtomically(_ data: Data, to targetURL: URL) {
    let dir = targetURL.deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let tmp = dir.appendingPathComponent(".codexbar-cli-cache.\(UUID().uuidString).tmp")
    guard (try? data.write(to: tmp, options: [.atomic])) != nil else { return }
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
    if FileManager.default.fileExists(atPath: targetURL.path) {
      _ = try? FileManager.default.replaceItemAt(targetURL, withItemAt: tmp)
    } else {
      try? FileManager.default.moveItem(at: tmp, to: targetURL)
    }
  }
}

private final class CodexBarCLIMemoCache: @unchecked Sendable {
  static let shared = CodexBarCLIMemoCache()

  private struct Entry {
    let snapshots: [String: FuelQuotaPluginSnapshot]
    let expiresAt: Date
  }

  private let lock = NSLock()
  private var entries: [String: Entry] = [:]

  func lookup(key: String, now: Date) -> [String: FuelQuotaPluginSnapshot]? {
    lock.lock()
    defer { lock.unlock() }
    guard let entry = entries[key], now < entry.expiresAt else { return nil }
    return entry.snapshots
  }

  func store(
    key: String,
    snapshots: [String: FuelQuotaPluginSnapshot],
    ttl: TimeInterval,
    now: Date
  ) {
    lock.lock()
    entries[key] = Entry(snapshots: snapshots, expiresAt: now.addingTimeInterval(ttl))
    lock.unlock()
  }

  func invalidate(key: String) {
    lock.lock()
    entries.removeValue(forKey: key)
    lock.unlock()
  }
}

// MARK: - 3B. Native Codex OAuth Usage Plugin (Read-Only auth.json -> wham/usage, Fail-Open)

public struct CodexOAuthQuotaPlugin: FuelQuotaPlugin {
  public let pluginID = "codex-oauth"
  public let supportedProviderIDs: Set<String> = [FuelProviderID.codex]

  public let codexHome: URL
  public let refreshInterval: TimeInterval
  public let enableLiveNetworkProbe: Bool
  private let customFetcher: (@Sendable (_ accessToken: String, _ accountID: String?) -> Data?)?

  public init(
    codexHome: URL,
    refreshInterval: TimeInterval = 180,
    enableLiveNetworkProbe: Bool? = nil,
    customFetcher: (@Sendable (_ accessToken: String, _ accountID: String?) -> Data?)? = nil
  ) {
    self.codexHome = codexHome
    self.refreshInterval = max(30, refreshInterval)
    let defaultCodexHome = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".codex", isDirectory: true)
      .standardizedFileURL
    self.enableLiveNetworkProbe =
      enableLiveNetworkProbe ?? (codexHome.standardizedFileURL == defaultCodexHome)
    self.customFetcher = customFetcher
  }

  public func invalidateCache() {
    CodexOAuthMemoCache.shared.invalidate(homeKey: codexHome.standardizedFileURL.path)
  }

  public func fetchQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot? {
    guard providerID == FuelProviderID.codex else { return nil }
    guard customFetcher != nil || enableLiveNetworkProbe else { return nil }

    let authURL = codexHome.appendingPathComponent("auth.json", isDirectory: false)
    guard FileManager.default.fileExists(atPath: authURL.path),
      let authData = try? Data(contentsOf: authURL, options: [.mappedIfSafe]),
      authData.count <= 262_144,
      let authDict = (try? JSONSerialization.jsonObject(with: authData)) as? [String: Any],
      let tokens = authDict["tokens"] as? [String: Any],
      let rawAccess = (tokens["access_token"] as? String)?
        .trimmingCharacters(in: .whitespacesAndNewlines),
      !rawAccess.isEmpty
    else {
      return nil
    }

    let rawAccountID = (tokens["account_id"] as? String)?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let accountID = (rawAccountID?.isEmpty == false) ? rawAccountID : nil

    let mtimeEpoch =
      (try? authURL.resourceValues(forKeys: [.contentModificationDateKey]))?
      .contentModificationDate?.timeIntervalSince1970 ?? 0
    let cacheKey = "\(codexHome.standardizedFileURL.path)#\(mtimeEpoch)"

    if let cached = CodexOAuthMemoCache.shared.lookup(key: cacheKey, now: now) {
      return cached.snapshot
    }

    let responseData: Data?
    if let customFetcher {
      responseData = customFetcher(rawAccess, accountID)
    } else {
      responseData = Self.fetchWhamUsage(accessToken: rawAccess, accountID: accountID)
    }

    let snapshot = responseData.flatMap {
      Self.parseUsageResponseData($0, pluginID: pluginID, now: now)
    }
    let homeKey = codexHome.standardizedFileURL.path
    CodexOAuthMemoCache.shared.store(
      key: cacheKey,
      homeKey: homeKey,
      snapshot: snapshot,
      ttl: (snapshot?.hasWindows == true) ? refreshInterval : 60,
      now: now
    )
    return snapshot
  }

  public func fetchStaleQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot? {
    guard providerID == FuelProviderID.codex else { return nil }
    let homeKey = codexHome.standardizedFileURL.path
    return CodexOAuthMemoCache.shared.lookupLastGood(homeKey: homeKey, now: now)
  }

  public static func parseUsageResponseData(
    _ data: Data,
    pluginID: String = "codex-oauth",
    now: Date = Date()
  ) -> FuelQuotaPluginSnapshot? {
    guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      CodexBarQuotaPlugin.hasNoProviderError(root)
    else {
      return nil
    }

    let rateLimit =
      (root["rate_limit"] as? [String: Any])
      ?? (root["rateLimit"] as? [String: Any])
      ?? root

    let rawPrimary =
      (rateLimit["primary_window"] as? [String: Any])
      ?? (rateLimit["primaryWindow"] as? [String: Any])
      ?? (rateLimit["primary"] as? [String: Any])
    let rawSecondary =
      (rateLimit["secondary_window"] as? [String: Any])
      ?? (rateLimit["secondaryWindow"] as? [String: Any])
      ?? (rateLimit["secondary"] as? [String: Any])

    let primary = DualTrackFuelCollector.parseRateWindow(
      rawPrimary,
      defaultLabel: "5h 会话窗口",
      now: now
    )
    let secondary = DualTrackFuelCollector.parseRateWindow(
      rawSecondary,
      defaultLabel: "7d 周限额",
      now: now
    )
    guard primary != nil || secondary != nil else { return nil }

    return FuelQuotaPluginSnapshot(
      pluginID: pluginID,
      primaryWindow: primary,
      secondaryWindow: secondary,
      observedAt: now,
      accountHint: (root["plan_type"] as? String) ?? (root["planType"] as? String)
    )
  }

  private static func fetchWhamUsage(accessToken: String, accountID: String?) -> Data? {
    #if os(macOS)
      guard let url = URL(string: "https://chatgpt.com/backend-api/wham/usage") else {
        return nil
      }
      var request = URLRequest(url: url, timeoutInterval: 4.0)
      request.httpMethod = "GET"
      request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
      request.setValue("application/json", forHTTPHeaderField: "Accept")
      request.setValue("codex-cli", forHTTPHeaderField: "User-Agent")
      if let accountID, !accountID.isEmpty {
        request.setValue(accountID, forHTTPHeaderField: "ChatGPT-Account-Id")
      }

      let config = URLSessionConfiguration.ephemeral
      config.timeoutIntervalForRequest = 4.0
      config.timeoutIntervalForResource = 4.5
      config.waitsForConnectivity = false
      let session = URLSession(configuration: config)
      defer { session.finishTasksAndInvalidate() }

      let box = DataResultBox()
      let sema = DispatchSemaphore(value: 0)
      let task = session.dataTask(with: request) { data, response, _ in
        if let http = response as? HTTPURLResponse,
          (200...299).contains(http.statusCode),
          let data,
          !data.isEmpty,
          data.count <= 1_048_576
        {
          box.store(data)
        }
        sema.signal()
      }
      task.resume()
      if sema.wait(timeout: .now() + 4.5) == .timedOut {
        task.cancel()
        return nil
      }
      return box.load()
    #else
      return nil
    #endif
  }
}

private final class CodexOAuthMemoCache: @unchecked Sendable {
  static let shared = CodexOAuthMemoCache()

  private struct Entry {
    let snapshot: FuelQuotaPluginSnapshot?
    let expiresAt: Date
  }

  private let lock = NSLock()
  private var entries: [String: Entry] = [:]
  private var lastGoodByHome: [String: (snapshot: FuelQuotaPluginSnapshot, observedAt: Date)] = [:]

  func lookup(key: String, now: Date) -> (snapshot: FuelQuotaPluginSnapshot?, hit: Bool)? {
    lock.lock()
    defer { lock.unlock() }
    guard let entry = entries[key], now < entry.expiresAt else { return nil }
    return (entry.snapshot, true)
  }

  func store(
    key: String,
    homeKey: String,
    snapshot: FuelQuotaPluginSnapshot?,
    ttl: TimeInterval,
    now: Date
  ) {
    lock.lock()
    entries[key] = Entry(snapshot: snapshot, expiresAt: now.addingTimeInterval(ttl))
    if let snapshot, snapshot.hasWindows {
      lastGoodByHome[homeKey] = (snapshot, now)
    }
    lock.unlock()
  }

  func lookupLastGood(
    homeKey: String,
    now: Date,
    maxAge: TimeInterval = maxStaleSnapshotAgeSeconds
  ) -> FuelQuotaPluginSnapshot? {
    lock.lock()
    defer { lock.unlock() }
    guard let entry = lastGoodByHome[homeKey] else { return nil }
    guard now.timeIntervalSince(entry.observedAt) <= maxAge else { return nil }
    guard !entry.snapshot.hasAllWindowsExpired(at: now) else { return nil }
    return entry.snapshot.withStaleState(isStale: true, now: now)
  }

  func invalidate(homeKey: String) {
    let prefix = homeKey + "#"
    lock.lock()
    entries = entries.filter { !$0.key.hasPrefix(prefix) && $0.key != homeKey }
    lock.unlock()
  }
}

// MARK: - 3C. Native Gemini App Web Quota Plugin (Safari / Optional Header -> GEMINI_WEB_GRAPHQL)

public struct GeminiWebQuotaPlugin: FuelQuotaPlugin {
  public static let querySignature = "2/5lDNmBrHIZkSoin7wYb4bP/STTnKMgWgTsrorauoKeg="
  public static let queryVariablesJSON =
    #"{"includeUsageLimits":true,"g1Request":{"entrypoints":["GEMINI_USAGE_SETTINGS_UPGRADE_BANNER"]},"workspaceRequest":{"recommendationsForSurfaceRequests":[]}}"#

  public enum GraphQLParseOutcome: Equatable, Sendable {
    case ok(FuelQuotaPluginSnapshot)
    case retryNextAccount
    case signedOut
    case invalid
  }

  public let pluginID = "gemini-web"
  public let supportedProviderIDs: Set<String> = [FuelProviderID.geminiApp]

  public let homeDirectory: URL
  public let refreshInterval: TimeInterval
  public let enableLiveNetworkProbe: Bool
  private let customFetcher:
    (@Sendable (_ prefix: String, _ cookieHeader: String) -> (
      statusCode: Int, location: String?, body: Data
    )?)?

  public init(
    homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
    refreshInterval: TimeInterval = 180,
    enableLiveNetworkProbe: Bool? = nil,
    customFetcher: (
      @Sendable (_ prefix: String, _ cookieHeader: String) -> (
        statusCode: Int, location: String?, body: Data
      )?
    )? = nil
  ) {
    self.homeDirectory = homeDirectory
    self.refreshInterval = max(30, refreshInterval)
    let isDefaultHome =
      homeDirectory.standardizedFileURL
      == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
    self.enableLiveNetworkProbe = enableLiveNetworkProbe ?? isDefaultHome
    self.customFetcher = customFetcher
  }

  public func invalidateCache() {
    GeminiWebMemoCache.shared.invalidate(homeKey: homeDirectory.standardizedFileURL.path)
  }

  public func fetchQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot? {
    guard providerID == FuelProviderID.geminiApp else { return nil }
    guard customFetcher != nil || enableLiveNetworkProbe else { return nil }

    let homeKey = homeDirectory.standardizedFileURL.path
    let cookieFingerprint = resolveCookieSourceFingerprint()
    let cacheKey = "\(homeKey)#\(cookieFingerprint)"
    if let cached = GeminiWebMemoCache.shared.lookup(key: cacheKey, now: now) {
      if let snap = cached.snapshot, snap.hasWindows {
        return snap.withStaleState(isStale: snap.isStale, now: now)
      }
      if !cached.signedOut,
        let stale = GeminiWebMemoCache.shared.lookupLastGood(homeKey: homeKey, now: now)
      {
        return stale
      }
      return nil
    }

    guard let cookieHeader = resolveCookieHeader() else {
      return nil
    }

    var resolved: FuelQuotaPluginSnapshot?
    var explicitSignedOut = false
    var backoffSeconds: TimeInterval = 5 * 60

    for prefix in ["", "/u/1", "/u/2", "/u/3"] {
      let response: (statusCode: Int, location: String?, body: Data)?
      if let customFetcher {
        response = customFetcher(prefix, cookieHeader)
      } else {
        response = Self.fetchUsageGraphQL(prefix: prefix, cookieHeader: cookieHeader)
      }
      guard let response else { break }

      if (300...399).contains(response.statusCode) {
        let loc = (response.location ?? "").lowercased()
        if loc.contains("google.com/sorry") {
          backoffSeconds = 15 * 60
          NSLog("[fuel-sync] gemini_app: %@", "verification_required")
        } else if loc.contains("accounts.google.com") {
          explicitSignedOut = true
          NSLog("[fuel-sync] gemini_app: %@", "signed_out_redirect")
        } else {
          NSLog("[fuel-sync] gemini_app: http_%ld", response.statusCode)
        }
        break
      }

      if response.statusCode == 429 {
        backoffSeconds = 15 * 60
        NSLog("[fuel-sync] gemini_app: http_%ld", response.statusCode)
        break
      }

      guard response.statusCode == 200 else {
        NSLog("[fuel-sync] gemini_app: http_%ld", response.statusCode)
        break
      }

      if let text = String(data: response.body, encoding: .utf8),
        text.drop(while: \.isWhitespace).first == "<"
      {
        NSLog("[fuel-sync] gemini_app: %@", "html_login_page")
        break
      }

      switch Self.parseGraphQLResponseData(response.body, pluginID: pluginID, now: now) {
      case .ok(let snap):
        resolved = snap
      case .retryNextAccount:
        continue
      case .signedOut:
        explicitSignedOut = true
        NSLog("[fuel-sync] gemini_app: %@", "viewer_null")
      case .invalid:
        NSLog("[fuel-sync] gemini_app: %@", "no_pools")
      }
      break
    }

    if let resolved, resolved.hasWindows {
      GeminiWebMemoCache.shared.storeSuccess(
        key: cacheKey,
        homeKey: homeKey,
        snapshot: resolved,
        ttl: refreshInterval,
        now: now
      )
      if customFetcher == nil {
        Self.persistSidecarAtomically(snapshot: resolved, homeDirectory: homeDirectory, now: now)
      }
      return resolved
    }

    if explicitSignedOut {
      GeminiWebMemoCache.shared.clearLastGood(
        key: cacheKey,
        homeKey: homeKey,
        ttl: backoffSeconds,
        now: now
      )
      return nil
    }

    GeminiWebMemoCache.shared.storeFailureBackoff(key: cacheKey, ttl: backoffSeconds, now: now)
    return GeminiWebMemoCache.shared.lookupLastGood(homeKey: homeKey, now: now)
  }

  public func fetchStaleQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot? {
    guard providerID == FuelProviderID.geminiApp else { return nil }
    let homeKey = homeDirectory.standardizedFileURL.path
    return GeminiWebMemoCache.shared.lookupLastGood(homeKey: homeKey, now: now)
  }

  private static func persistSidecarAtomically(
    snapshot: FuelQuotaPluginSnapshot,
    homeDirectory: URL,
    now: Date
  ) {
    let dir = SidecarDirectoryQuotaPlugin.defaultDirectoryURL(homeDirectory: homeDirectory)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

    let iso = ISO8601DateFormatter()
    func encodeWindow(_ win: SubscriptionRateWindow?, defaultMinutes: Int) -> [String: Any]? {
      guard let win else { return nil }
      var obj: [String: Any] = [
        "windowMinutes": defaultMinutes,
        "usedPercent": win.usedPercent,
      ]
      if let resetsAt = win.resetsAt {
        obj["resetsAt"] = iso.string(from: resetsAt)
      }
      return obj
    }

    var payload: [String: Any] = [
      "schema": "opl.fleet.fuel.sidecar.v1",
      "provider": FuelProviderID.geminiApp,
      "updatedAt": iso.string(from: snapshot.observedAt ?? now),
    ]
    if let p = encodeWindow(snapshot.primaryWindow, defaultMinutes: 300) {
      payload["primary"] = p
    }
    if let s = encodeWindow(snapshot.secondaryWindow, defaultMinutes: 10_080) {
      payload["secondary"] = s
    }

    guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
    let targetURL = dir.appendingPathComponent("gemini_app.json")
    let tmpURL = dir.appendingPathComponent(".gemini_app.\(UUID().uuidString).tmp")
    guard (try? data.write(to: tmpURL, options: [.atomic])) != nil else { return }
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmpURL.path)
    if FileManager.default.fileExists(atPath: targetURL.path) {
      _ = try? FileManager.default.replaceItemAt(targetURL, withItemAt: tmpURL)
    } else {
      try? FileManager.default.moveItem(at: tmpURL, to: targetURL)
    }
  }

  private func resolvedHeaderFileURL() -> URL {
    let envHeader = ProcessInfo.processInfo.environment["OPL_GEMINI_APP_HEADER_FILE"]?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if let envHeader, !envHeader.isEmpty {
      return URL(fileURLWithPath: NSString(string: envHeader).expandingTildeInPath)
    }
    return homeDirectory.appendingPathComponent(".config/opl-fleet/gemini-app-header.txt")
  }

  private func resolveCookieSourceFingerprint() -> String {
    let headerURL = resolvedHeaderFileURL()
    if FileManager.default.fileExists(atPath: headerURL.path),
      let vals = try? headerURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
      let size = vals.fileSize,
      size > 0
    {
      let mtime = vals.contentModificationDate?.timeIntervalSince1970 ?? 0
      return "header:\(mtime):\(size)"
    }

    if Self.hasSilentFullDiskAccess(homeDirectory: homeDirectory) {
      let safariCookiesURL = homeDirectory.appendingPathComponent(
        "Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies"
      )
      if FileManager.default.fileExists(atPath: safariCookiesURL.path),
        let vals = try? safariCookiesURL.resourceValues(
          forKeys: [.contentModificationDateKey, .fileSizeKey]
        ),
        let size = vals.fileSize,
        size > 0,
        size <= 16 * 1024 * 1024
      {
        let mtime = vals.contentModificationDate?.timeIntervalSince1970 ?? 0
        return "safari:\(mtime):\(size)"
      }
    }
    return "none"
  }

  private func resolveCookieHeader() -> String? {
    let headerURL = resolvedHeaderFileURL()
    if FileManager.default.fileExists(atPath: headerURL.path),
      let text = (try? String(contentsOf: headerURL, encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines),
      !text.isEmpty
    {
      return text
    }

    guard Self.hasSilentFullDiskAccess(homeDirectory: homeDirectory) else {
      return nil
    }
    let safariCookiesURL = homeDirectory.appendingPathComponent(
      "Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies"
    )
    guard FileManager.default.fileExists(atPath: safariCookiesURL.path),
      let vals = try? safariCookiesURL.resourceValues(forKeys: [.fileSizeKey]),
      (vals.fileSize ?? 0) <= 16 * 1024 * 1024,
      let cookieData = try? Data(contentsOf: safariCookiesURL, options: [.mappedIfSafe])
    else {
      return nil
    }
    let extracted = Self.parseSafariBinaryCookies(cookieData)
    if extracted == nil {
      NSLog("[fuel-sync] gemini_app: %@", "no_safari_google_session")
    }
    return extracted
  }

  public static func hasSilentFullDiskAccess(
    homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
  ) -> Bool {
    #if os(macOS)
      let candidates = [
        "/Library/Application Support/com.apple.TCC/TCC.db",
        homeDirectory.appendingPathComponent("Library/Application Support/com.apple.TCC/TCC.db")
          .path,
      ]
      for path in candidates {
        let fd = open(path, O_RDONLY)
        if fd >= 0 {
          close(fd)
          return true
        }
      }
      return false
    #else
      return false
    #endif
  }

  public static func parseSafariBinaryCookies(
    _ data: Data,
    domainSuffixes: [String] = ["google.com", "gemini.google.com"],
    now: Date = Date()
  ) -> String? {
    let bytes = [UInt8](data)
    guard bytes.count >= 8,
      bytes[0] == 0x63, bytes[1] == 0x6F, bytes[2] == 0x6F, bytes[3] == 0x6B  // "cook"
    else {
      return nil
    }

    @inline(__always)
    func u32BE(_ off: Int) -> Int? {
      guard off >= 0, off + 4 <= bytes.count else { return nil }
      let v =
        (UInt32(bytes[off]) << 24)
        | (UInt32(bytes[off + 1]) << 16)
        | (UInt32(bytes[off + 2]) << 8)
        | UInt32(bytes[off + 3])
      return Int(exactly: v)
    }

    @inline(__always)
    func u32LE(_ off: Int) -> Int? {
      guard off >= 0, off + 4 <= bytes.count else { return nil }
      let v =
        UInt32(bytes[off])
        | (UInt32(bytes[off + 1]) << 8)
        | (UInt32(bytes[off + 2]) << 16)
        | (UInt32(bytes[off + 3]) << 24)
      return Int(exactly: v)
    }

    @inline(__always)
    func f64LE(_ off: Int) -> Double? {
      guard off >= 0, off + 8 <= bytes.count else { return nil }
      var raw: UInt64 = 0
      for i in 0..<8 {
        raw |= UInt64(bytes[off + i]) << (8 * i)
      }
      return Double(bitPattern: raw)
    }

    @inline(__always)
    func cString(_ start: Int, limit: Int) -> String? {
      guard start >= 0, start < limit, limit <= bytes.count else { return nil }
      var end = start
      while end < limit && bytes[end] != 0 {
        end += 1
      }
      return String(bytes: bytes[start..<end], encoding: .utf8)
    }

    guard let numPages = u32BE(4),
      numPages > 0, numPages <= 4096,
      8 + numPages * 4 <= bytes.count
    else {
      return nil
    }

    let suffixes: [String] = domainSuffixes.compactMap { raw in
      var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      while trimmed.hasPrefix(".") { trimmed.removeFirst() }
      return trimmed.isEmpty ? nil : trimmed
    }
    guard !suffixes.isEmpty else { return nil }

    let allowedDomains = Set(suffixes)
    func domainMatchScore(_ rawDomain: String) -> Int? {
      var norm = rawDomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      while norm.hasPrefix(".") { norm.removeFirst() }
      guard !norm.isEmpty, allowedDomains.contains(norm) else { return nil }
      return norm.count
    }

    let macEpochOffsetSec = 978_307_200.0
    let nowUnix = now.timeIntervalSince1970
    var order: [String] = []
    var selected: [String: (score: Int, createdMac: Double, value: String)] = [:]
    var cursor = 8 + numPages * 4

    for p in 0..<numPages {
      guard let pageSize = u32BE(8 + p * 4) else { return nil }
      let pageStart = cursor
      let pageEnd = pageStart + pageSize
      cursor = pageEnd
      guard pageSize >= 8, pageEnd <= bytes.count else { return nil }
      guard let numCookies = u32LE(pageStart + 4),
        numCookies <= 8192,
        8 + numCookies * 4 <= pageSize
      else {
        continue
      }

      for c in 0..<numCookies {
        guard let relOffset = u32LE(pageStart + 8 + c * 4) else { continue }
        let co = pageStart + relOffset
        guard co >= pageStart, co + 56 <= pageEnd else { continue }

        let cookieSize = u32LE(co) ?? 0
        let cookieEnd = (cookieSize >= 56 && co + cookieSize <= pageEnd) ? co + cookieSize : pageEnd

        if let expMac = f64LE(co + 40),
          expMac.isFinite, expMac > 0, expMac + macEpochOffsetSec < nowUnix
        {
          continue
        }
        let createdMac: Double
        if let rawCre = f64LE(co + 48), rawCre.isFinite, rawCre > 0 {
          createdMac = rawCre
        } else {
          createdMac = 0
        }

        guard let relURL = u32LE(co + 16),
          let relName = u32LE(co + 20),
          let relPath = u32LE(co + 24),
          let relVal = u32LE(co + 28),
          let domain = cString(co + relURL, limit: cookieEnd),
          let score = domainMatchScore(domain)
        else {
          continue
        }

        let cookiePath: String
        if relPath >= 56, co + relPath < cookieEnd {
          cookiePath = (cString(co + relPath, limit: cookieEnd) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
          cookiePath = ""
        }
        if !cookiePath.isEmpty,
          cookiePath != "/",
          !cookiePath.hasPrefix("/_"),
          !cookiePath.hasPrefix("/usage")
        {
          continue
        }

        guard let rawName = cString(co + relName, limit: cookieEnd),
          let value = cString(co + relVal, limit: cookieEnd)
        else {
          continue
        }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty,
          !name.contains(where: { $0 == "\r" || $0 == "\n" || $0 == ";" || $0 == "=" }),
          !value.contains(where: { $0 == "\r" || $0 == "\n" || $0 == ";" })
        else {
          continue
        }

        if let prev = selected[name] {
          if score > prev.score || (score == prev.score && createdMac >= prev.createdMac) {
            selected[name] = (score, createdMac, value)
          }
        } else {
          order.append(name)
          selected[name] = (score, createdMac, value)
        }
      }
    }

    guard selected["__Secure-1PSID"] != nil || selected["SID"] != nil else {
      return nil
    }
    return order.compactMap { name in
      selected[name].map { "\(name)=\($0.value)" }
    }.joined(separator: "; ")
  }

  fileprivate static func extractBalancedJSONObjects(from raw: String) -> [Any] {
    let chars = Array(raw)
    let count = chars.count
    var results: [Any] = []
    var i = 0
    while i < count {
      let ch = chars[i]
      guard ch == "{" || ch == "[" else {
        i += 1
        continue
      }
      var depth = 0
      var inString = false
      var escaped = false
      var endIdx: Int?
      for j in i..<count {
        let c = chars[j]
        if inString {
          if escaped {
            escaped = false
          } else if c == "\\" {
            escaped = true
          } else if c == "\"" {
            inString = false
          }
          continue
        }
        if c == "\"" {
          inString = true
        } else if c == "{" || c == "[" {
          depth += 1
        } else if c == "}" || c == "]" {
          depth -= 1
          if depth == 0 {
            endIdx = j + 1
            break
          }
        }
      }
      guard let endIdx else { break }
      let slice = String(chars[i..<endIdx])
      if let parsed = try? JSONSerialization.jsonObject(with: Data(slice.utf8)) {
        results.append(parsed)
        i = endIdx
      } else {
        i += 1
      }
    }
    return results
  }

  fileprivate static func extractGraphQLChunks(from text: String) -> [[String: Any]] {
    var cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if cleaned.hasPrefix(")]}'") {
      cleaned = String(cleaned.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    guard !cleaned.isEmpty else { return [] }

    var topValues: [Any] = []
    if let single = try? JSONSerialization.jsonObject(with: Data(cleaned.utf8)) {
      topValues.append(single)
    } else {
      let strippedLines = cleaned
        .components(separatedBy: .newlines)
        .map { line -> String in
          let trimmed = line.trimmingCharacters(in: .whitespaces)
          if trimmed.hasPrefix(")]}'") {
            return String(trimmed.dropFirst(4))
          }
          return line
        }
        .joined(separator: "\n")
      topValues.append(contentsOf: extractBalancedJSONObjects(from: strippedLines))
    }

    var chunks: [[String: Any]] = []
    func appendChunk(_ raw: Any) {
      guard let dict = raw as? [String: Any] else { return }
      chunks.append(dict)
      if let incremental = dict["incremental"] as? [[String: Any]] {
        chunks.append(contentsOf: incremental)
      }
    }
    for value in topValues {
      if let arr = value as? [Any] {
        for item in arr { appendChunk(item) }
      } else {
        appendChunk(value)
      }
    }
    return chunks
  }

  public static func parseGraphQLResponseData(
    _ data: Data,
    pluginID: String = "gemini-web",
    now: Date = Date()
  ) -> GraphQLParseOutcome {
    guard let text = String(data: data, encoding: .utf8) else {
      return .invalid
    }
    let chunks = extractGraphQLChunks(from: text)
    guard !chunks.isEmpty else {
      return .invalid
    }

    let viewerChunks = chunks.filter {
      ($0["data"] as? [String: Any])?.keys.contains("viewer") == true
    }
    let hasDeferredViewerPath = chunks.contains { chunk in
      guard let path = chunk["path"] as? [Any], let first = path.first as? String else {
        return false
      }
      return first == "viewer"
    }
    guard !viewerChunks.isEmpty || hasDeferredViewerPath else {
      return .invalid
    }

    var viewers: [[String: Any]] = []
    for vc in viewerChunks {
      guard let dataObj = vc["data"] as? [String: Any] else { continue }
      if dataObj["viewer"] is NSNull {
        return .signedOut
      }
      guard let viewer = dataObj["viewer"] as? [String: Any] else {
        return .invalid
      }
      viewers.append(viewer)
    }

    var rawPools: [[String: Any]] = []
    for chunk in chunks {
      if let dataObj = chunk["data"] as? [String: Any] {
        SidecarDirectoryQuotaPlugin.collectGeminiUsagePools(from: dataObj, into: &rawPools)
        if let path = chunk["path"] as? [Any],
          path.contains(where: { ($0 as? String) == "getUsageInfo" }),
          let directPools = dataObj["pools"] as? [[String: Any]]
        {
          rawPools.append(contentsOf: directPools)
        }
      }
    }

    if !rawPools.isEmpty,
      let snap = SidecarDirectoryQuotaPlugin.parseGeminiAppPoolArray(
        rawPools,
        pluginID: pluginID,
        observedAt: now,
        now: now
      )
    {
      return .ok(snap)
    }

    var usageErrors: [[String: Any]] = []
    for chunk in chunks {
      guard let errors = chunk["errors"] as? [[String: Any]] else { continue }
      for err in errors {
        if let path = err["path"] as? [Any],
          path.contains(where: { ($0 as? String) == "getUsageInfo" })
        {
          usageErrors.append(err)
        }
      }
    }
    if !usageErrors.isEmpty,
      usageErrors.allSatisfy({ err in
        let code =
          ((err["extensions"] as? [String: Any])?["status"] as? [String: Any])?["code"]
          as? NSNumber
        return code?.intValue == 7 || code?.intValue == 16
      })
    {
      return .retryNextAccount
    }

    if !viewers.isEmpty,
      viewers.allSatisfy({ v in
        v.keys.contains("if_can_see_usage_limits")
          && (v["if_can_see_usage_limits"] is NSNull)
          && v["rpcs"] == nil
      })
    {
      return .retryNextAccount
    }

    return .invalid
  }

  private static func fetchUsageGraphQL(
    prefix: String,
    cookieHeader: String
  ) -> (statusCode: Int, location: String?, body: Data)? {
    #if os(macOS)
      let signature = Self.querySignature
      let variables = Self.queryVariablesJSON
      var components = URLComponents()
      components.scheme = "https"
      components.host = "gemini.google.com"
      components.path = "\(prefix)/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery"
      components.queryItems = [
        URLQueryItem(name: "query_signature", value: signature),
        URLQueryItem(name: "variables", value: variables),
      ]
      guard let url = components.url else { return nil }

      var request = URLRequest(url: url, timeoutInterval: 8.0)
      request.httpMethod = "GET"
      request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
      request.setValue("application/json", forHTTPHeaderField: "Accept")
      request.setValue("https://gemini.google.com", forHTTPHeaderField: "Origin")
      request.setValue("https://gemini.google.com/usage", forHTTPHeaderField: "Referer")
      request.setValue(
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
        forHTTPHeaderField: "User-Agent"
      )

      let config = URLSessionConfiguration.ephemeral
      config.timeoutIntervalForRequest = 8.0
      config.timeoutIntervalForResource = 9.0
      config.waitsForConnectivity = false
      let delegate = NoRedirectSessionDelegate()
      let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
      defer { session.finishTasksAndInvalidate() }

      let box = HTTPFetchResultBox()
      let sema = DispatchSemaphore(value: 0)
      let task = session.dataTask(with: request) { data, response, error in
        if error == nil, let http = response as? HTTPURLResponse {
          let payload = (data ?? Data())
          if payload.count <= 2_097_152 {
            box.store(
              statusCode: http.statusCode,
              location: http.value(forHTTPHeaderField: "Location"),
              body: payload
            )
          }
        }
        sema.signal()
      }
      task.resume()
      if sema.wait(timeout: .now() + 9.0) == .timedOut {
        task.cancel()
        return nil
      }
      return box.load()
    #else
      return nil
    #endif
  }
}

private final class HTTPFetchResultBox: @unchecked Sendable {
  private let lock = NSLock()
  private var result: (statusCode: Int, location: String?, body: Data)?

  func store(statusCode: Int, location: String?, body: Data) {
    lock.lock()
    result = (statusCode, location, body)
    lock.unlock()
  }

  func load() -> (statusCode: Int, location: String?, body: Data)? {
    lock.lock()
    defer { lock.unlock() }
    return result
  }
}

private final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

private final class GeminiWebMemoCache: @unchecked Sendable {
  static let shared = GeminiWebMemoCache()

  private struct Entry {
    let snapshot: FuelQuotaPluginSnapshot?
    let signedOut: Bool
    let expiresAt: Date
  }

  private let lock = NSLock()
  private var entries: [String: Entry] = [:]
  private var lastGoodByHome: [String: (snapshot: FuelQuotaPluginSnapshot, observedAt: Date)] = [:]

  func lookup(key: String, now: Date) -> (snapshot: FuelQuotaPluginSnapshot?, signedOut: Bool)? {
    lock.lock()
    defer { lock.unlock() }
    guard let entry = entries[key], now < entry.expiresAt else { return nil }
    return (entry.snapshot, entry.signedOut)
  }

  func storeSuccess(
    key: String,
    homeKey: String,
    snapshot: FuelQuotaPluginSnapshot,
    ttl: TimeInterval,
    now: Date
  ) {
    lock.lock()
    entries[key] = Entry(snapshot: snapshot, signedOut: false, expiresAt: now.addingTimeInterval(ttl))
    lastGoodByHome[homeKey] = (snapshot, now)
    lock.unlock()
  }

  func storeFailureBackoff(
    key: String,
    ttl: TimeInterval,
    now: Date
  ) {
    lock.lock()
    entries[key] = Entry(snapshot: nil, signedOut: false, expiresAt: now.addingTimeInterval(ttl))
    lock.unlock()
  }

  func clearLastGood(
    key: String,
    homeKey: String,
    ttl: TimeInterval,
    now: Date
  ) {
    lock.lock()
    lastGoodByHome.removeValue(forKey: homeKey)
    entries[key] = Entry(snapshot: nil, signedOut: true, expiresAt: now.addingTimeInterval(ttl))
    lock.unlock()
  }

  func lookupLastGood(
    homeKey: String,
    now: Date,
    maxAge: TimeInterval = maxStaleSnapshotAgeSeconds
  ) -> FuelQuotaPluginSnapshot? {
    lock.lock()
    defer { lock.unlock() }
    guard let entry = lastGoodByHome[homeKey] else { return nil }
    guard now.timeIntervalSince(entry.observedAt) <= maxAge else { return nil }
    guard !entry.snapshot.hasAllWindowsExpired(at: now) else { return nil }
    return entry.snapshot.withStaleState(isStale: true, now: now)
  }

  func invalidate(homeKey: String) {
    let prefix = homeKey + "#"
    lock.lock()
    entries = entries.filter { !$0.key.hasPrefix(prefix) && $0.key != homeKey }
    lock.unlock()
  }
}

// MARK: - 4. OPL Sidecar Fuel Plugin Directory (`~/.local/state/opl-fleet/fuel-plugins/*.json`)

/// Reads optional per-provider sidecar quota files (including raw Gemini App `GXU_FIVE_HOURLY` / `GXU_WEEKLY` pools).
/// Fails open (`nil`) whenever files are absent, expired, or invalid.
public struct SidecarDirectoryQuotaPlugin: FuelQuotaPlugin {
  public let pluginID = "opl-fuel-sidecar"
  public let supportedProviderIDs: Set<String> = [
    FuelProviderID.codex,
    FuelProviderID.antigravity,
    FuelProviderID.geminiApp,
    FuelProviderID.claude,
  ]

  public let directoryURL: URL
  public let snapshotTTL: TimeInterval

  public init(
    directoryURL: URL,
    snapshotTTL: TimeInterval = 45 * 60
  ) {
    self.directoryURL = directoryURL
    self.snapshotTTL = max(60, snapshotTTL)
  }

  public static func defaultDirectoryURL(
    homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> URL {
    if let raw = environment["OPL_FLEET_FUEL_PLUGIN_DIR"]?
      .trimmingCharacters(in: .whitespacesAndNewlines),
      !raw.isEmpty
    {
      return URL(fileURLWithPath: NSString(string: raw).expandingTildeInPath, isDirectory: true)
    }
    return homeDirectory.appendingPathComponent(".local/state/opl-fleet/fuel-plugins", isDirectory: true)
  }

  public func fetchQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot? {
    loadSidecar(for: providerID, maxAge: snapshotTTL, isStale: false, now: now)
  }

  public func fetchStaleQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot? {
    loadSidecar(
      for: providerID,
      maxAge: max(snapshotTTL, maxStaleSnapshotAgeSeconds),
      isStale: true,
      now: now
    )
  }

  private func loadSidecar(
    for providerID: String,
    maxAge: TimeInterval,
    isStale: Bool,
    now: Date
  ) -> FuelQuotaPluginSnapshot? {
    guard supportedProviderIDs.contains(providerID) else { return nil }
    let filenames: [String]
    if providerID == FuelProviderID.geminiApp {
      filenames = ["gemini_app.json", "gemini-app.json"]
    } else {
      filenames = ["\(providerID).json"]
    }

    for name in filenames {
      let fileURL = directoryURL.appendingPathComponent(name)
      guard FileManager.default.fileExists(atPath: fileURL.path),
        let data = try? Data(contentsOf: fileURL, options: [.mappedIfSafe]),
        data.count <= 524_288
      else {
        continue
      }
      if let snap = Self.parseSidecarData(
        data,
        for: providerID,
        pluginID: pluginID,
        snapshotTTL: maxAge,
        now: now
      ) {
        if isStale {
          if snap.hasAllWindowsExpired(at: now) {
            continue
          }
          return snap.withStaleState(isStale: true, now: now)
        }
        return snap
      }
    }
    return nil
  }

  public static func parseSidecarData(
    _ data: Data,
    for providerID: String,
    pluginID: String = "opl-fuel-sidecar",
    snapshotTTL: TimeInterval = 45 * 60,
    now: Date = Date()
  ) -> FuelQuotaPluginSnapshot? {
    guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      CodexBarQuotaPlugin.hasNoProviderError(root)
    else {
      return nil
    }
    let observedAt = AntigravityLocalServerQuotaPlugin.parseTimestamp(
      root["updatedAt"] ?? root["generatedAt"]
    )
    if let observedAt, now.timeIntervalSince(observedAt) > snapshotTTL {
      return nil
    }

    if let direct = CodexBarQuotaPlugin.parseWindowPair(
      root, pluginID: pluginID, observedAt: observedAt, now: now)
    {
      return direct
    }

    if providerID == FuelProviderID.geminiApp {
      return parseGeminiAppPools(root, pluginID: pluginID, observedAt: observedAt, now: now)
    }
    if providerID == FuelProviderID.antigravity {
      return AntigravityLocalServerQuotaPlugin.parseQuotaResponseData(
        data, pluginID: pluginID, now: now)
    }
    if providerID == FuelProviderID.codex {
      return CodexOAuthQuotaPlugin.parseUsageResponseData(
        data, pluginID: pluginID, now: now)
    }
    return nil
  }

  fileprivate static func collectGeminiUsagePools(
    from node: [String: Any],
    into sink: inout [[String: Any]],
    depth: Int = 0
  ) {
    guard depth <= 8 else { return }
    if let usageInfo = node["getUsageInfo"] as? [String: Any],
      let pools = usageInfo["pools"] as? [[String: Any]]
    {
      sink.append(contentsOf: pools)
    }
    for (key, value) in node {
      if key == "pools" || key == "errors" { continue }
      if let child = value as? [String: Any] {
        collectGeminiUsagePools(from: child, into: &sink, depth: depth + 1)
      }
    }
  }

  /// Parses Gemini App (`gemini.google.com/usage`) `GXU_FIVE_HOURLY` & `GXU_WEEKLY` budget pools.
  public static func parseGeminiAppPools(
    _ root: [String: Any],
    pluginID: String = "opl-fuel-sidecar",
    observedAt: Date? = nil,
    now: Date = Date()
  ) -> FuelQuotaPluginSnapshot? {
    var collected: [[String: Any]] = []
    if let directPools = root["pools"] as? [[String: Any]] {
      collected.append(contentsOf: directPools)
    }
    collectGeminiUsagePools(from: root, into: &collected)
    if let chunks = root["incremental"] as? [[String: Any]] {
      for chunk in chunks {
        collectGeminiUsagePools(from: chunk, into: &collected)
      }
    }
    guard !collected.isEmpty else { return nil }
    return parseGeminiAppPoolArray(
      collected,
      pluginID: pluginID,
      observedAt: observedAt,
      now: now
    )
  }

  fileprivate static func parseGeminiAppPoolArray(
    _ pools: [[String: Any]],
    pluginID: String,
    observedAt: Date?,
    now: Date
  ) -> FuelQuotaPluginSnapshot? {
    guard !pools.isEmpty else { return nil }

    var primary: SubscriptionRateWindow?
    var secondary: SubscriptionRateWindow?

    for pool in pools {
      let poolType =
        ((pool["poolType"] as? String)
          ?? (pool["pool_type"] as? String)
          ?? (pool["budgetPoolType"] as? String)
          ?? (pool["budget_pool_type"] as? String)
          ?? (pool["type"] as? String)
          ?? "").uppercased()

      let rawPct: Double?
      if let directPct = (pool["usedPercent"] as? NSNumber)?.doubleValue
        ?? (pool["used_percent"] as? NSNumber)?.doubleValue
      {
        rawPct = directPct
      } else if let fracOrPct = (pool["percentageUsed"] as? NSNumber)?.doubleValue
        ?? (pool["pct_used"] as? NSNumber)?.doubleValue
      {
        // `GEMINI_WEB_GRAPHQL` `percentageUsed` is a 0...1 fraction; values > 1 are already whole percents.
        rawPct = (fracOrPct > 0 && fracOrPct <= 1.0) ? (fracOrPct * 100.0) : fracOrPct
      } else {
        rawPct = nil
      }
      guard let usedPercent = rawPct, usedPercent.isFinite else { continue }

      let gxu = pool["gxu"] as? [String: Any]
      let resetsAt = AntigravityLocalServerQuotaPlugin.parseTimestamp(
        gxu?["windowRefreshesAt"]
          ?? gxu?["window_refreshes_at"]
          ?? pool["windowRefreshesAt"]
          ?? pool["window_refreshes_at"]
          ?? pool["resetsAt"]
          ?? pool["resets_at"]
      )

      let makeWin = { (label: String) -> SubscriptionRateWindow in
        if let resetsAt, resetsAt <= now {
          return SubscriptionRateWindow(
            label: label, usedPercent: 0, resetsAt: resetsAt, resetHint: "已重置")
        }
        let hint = resetsAt.map { DualTrackFuelCollector.formatCountdown(to: $0, from: now) }
        return SubscriptionRateWindow(
          label: label,
          usedPercent: usedPercent,
          resetsAt: resetsAt,
          resetHint: hint
        )
      }

      if primary == nil && (poolType.contains("GXU_FIVE_HOURLY") || poolType.contains("5H")) {
        primary = makeWin("5h 会话窗口")
      } else if secondary == nil && (poolType.contains("GXU_WEEKLY") || poolType.contains("WEEKLY")) {
        secondary = makeWin("7d 周限额")
      }
    }

    guard primary != nil || secondary != nil else { return nil }
    return FuelQuotaPluginSnapshot(
      pluginID: pluginID,
      primaryWindow: primary,
      secondaryWindow: secondary,
      observedAt: observedAt
    )
  }
}

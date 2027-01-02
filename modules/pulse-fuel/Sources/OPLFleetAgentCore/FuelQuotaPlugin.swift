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

private func firstDictValue(_ dict: [String: Any]?, keys: [String]) -> Any? {
  guard let dict else { return nil }
  for key in keys {
    if let value = dict[key], !(value is NSNull) { return value }
  }
  return nil
}

private func firstDictDouble(_ dict: [String: Any], keys: [String]) -> Double? {
  for key in keys {
    if let num = dict[key] as? NSNumber { return num.doubleValue }
  }
  return nil
}

private func firstDictString(_ dict: [String: Any], keys: [String]) -> String? {
  for key in keys {
    if let str = dict[key] as? String { return str }
  }
  return nil
}

public struct FuelQuotaPluginSnapshot: Codable, Equatable, Sendable {
  public let pluginID: String
  public let primaryWindow: SubscriptionRateWindow?
  public let secondaryWindow: SubscriptionRateWindow?
  public let observedAt: Date?
  public let accountHint: String?
  public let isStale: Bool

  public var hasWindows: Bool { primaryWindow != nil || secondaryWindow != nil }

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
    case pluginID, primaryWindow, secondaryWindow, observedAt, accountHint, isStale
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
    if isStale { try c.encode(isStale, forKey: .isStale) }
  }

  public func hasAllWindowsExpired(at now: Date) -> Bool {
    let resetDates = [primaryWindow, secondaryWindow].compactMap { $0?.resetsAt }
    return !resetDates.isEmpty && resetDates.allSatisfy { $0 <= now }
  }

  public func withStaleState(isStale: Bool, now: Date) -> FuelQuotaPluginSnapshot {
    func refresh(_ win: SubscriptionRateWindow?) -> SubscriptionRateWindow? {
      guard let win, let resetsAt = win.resetsAt else { return win }
      return resetsAt <= now
        ? SubscriptionRateWindow(label: win.label, usedPercent: 0, resetsAt: resetsAt, resetHint: "已重置")
        : SubscriptionRateWindow(label: win.label, usedPercent: win.usedPercent, resetsAt: resetsAt, resetHint: DualTrackFuelCollector.formatCountdown(to: resetsAt, from: now))
    }
    return FuelQuotaPluginSnapshot(pluginID: pluginID, primaryWindow: refresh(primaryWindow), secondaryWindow: refresh(secondaryWindow), observedAt: observedAt, accountHint: accountHint, isStale: isStale)
  }
}

private let maxStaleSnapshotAgeSeconds: TimeInterval = 7 * 24 * 3600

public protocol FuelQuotaPlugin: Sendable {
  var pluginID: String { get }
  var supportedProviderIDs: Set<String> { get }
  func fetchQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot?
  func fetchStaleQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot?
  func invalidateCache()
}

public extension FuelQuotaPlugin {
  func fetchStaleQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot? { nil }
  func invalidateCache() {}
}

// MARK: - Shared Primitive Helpers (replaces 4 duplicate caches, 2 result boxes & duplicated process/IO code)

private final class LockedBox<T>: @unchecked Sendable {
  private let lock = NSLock()
  private var value: T?
  func store(_ next: T) { lock.lock(); value = next; lock.unlock() }
  func load() -> T? { lock.lock(); defer { lock.unlock() }; return value }
}

private final class QuotaMemoCache<Value>: @unchecked Sendable {
  private struct Entry { let value: Value; let signedOut: Bool; let expiresAt: Date }
  private let lock = NSLock()
  private var entries: [String: Entry] = [:]
  private var lastGood: [String: (snapshot: FuelQuotaPluginSnapshot, observedAt: Date)] = [:]

  func lookup(key: String, now: Date) -> (value: Value, signedOut: Bool)? {
    lock.lock(); defer { lock.unlock() }
    guard let entry = entries[key], now < entry.expiresAt else { return nil }
    return (entry.value, entry.signedOut)
  }

  func store(key: String, value: Value, ttl: TimeInterval, now: Date, signedOut: Bool = false, homeKey: String? = nil, goodSnapshot: FuelQuotaPluginSnapshot? = nil) {
    lock.lock()
    entries[key] = Entry(value: value, signedOut: signedOut, expiresAt: now.addingTimeInterval(ttl))
    if let homeKey {
      if signedOut { lastGood.removeValue(forKey: homeKey) }
      else if let goodSnapshot, goodSnapshot.hasWindows { lastGood[homeKey] = (goodSnapshot, now) }
    }
    lock.unlock()
  }

  func lookupLastGood(homeKey: String, now: Date, maxAge: TimeInterval = maxStaleSnapshotAgeSeconds) -> FuelQuotaPluginSnapshot? {
    lock.lock(); defer { lock.unlock() }
    guard let entry = lastGood[homeKey], now.timeIntervalSince(entry.observedAt) <= maxAge, !entry.snapshot.hasAllWindowsExpired(at: now) else { return nil }
    return entry.snapshot.withStaleState(isStale: true, now: now)
  }

  func invalidate(key: String? = nil, homePrefix: String? = nil) {
    lock.lock()
    if let key { entries.removeValue(forKey: key) }
    if let homePrefix {
      let prefix = homePrefix + "#"
      entries = entries.filter { !$0.key.hasPrefix(prefix) && $0.key != homePrefix }
    }
    lock.unlock()
  }
}

private final class LoopbackTLSDelegate: NSObject, URLSessionDelegate, Sendable {
  func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
    let host = challenge.protectionSpace.host
    if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
       host == "127.0.0.1" || host == "localhost", let trust = challenge.protectionSpace.serverTrust {
      return completionHandler(.useCredential, URLCredential(trust: trust))
    }
    completionHandler(.performDefaultHandling, nil)
  }
}

private final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
    completionHandler(nil)
  }
}

private func writeAtomicFile0600(_ data: Data, to targetURL: URL) {
  let fm = FileManager.default
  let dir = targetURL.deletingLastPathComponent()
  try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
  try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
  let tmp = dir.appendingPathComponent(".\(targetURL.lastPathComponent).\(UUID().uuidString).tmp")
  guard (try? data.write(to: tmp, options: [.atomic])) != nil else { return }
  try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
  if fm.fileExists(atPath: targetURL.path) { _ = try? fm.replaceItemAt(targetURL, withItemAt: tmp) }
  else { try? fm.moveItem(at: tmp, to: targetURL) }
}

#if os(macOS)
private func runBoundedProcess(executable: String, arguments: [String], homeDirectory: URL? = nil, timeout: TimeInterval, requireZeroExit: Bool = false, maxBytes: Int = 1_048_576) -> Data? {
  guard FileManager.default.isExecutableFile(atPath: executable) else { return nil }
  let proc = Process()
  proc.executableURL = URL(fileURLWithPath: executable)
  proc.arguments = arguments
  if let homeDirectory {
    var env = ProcessInfo.processInfo.environment
    env["HOME"] = homeDirectory.path
    env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
    let existing = env["PATH"] ?? "/usr/bin:/bin"
    if !existing.contains("/opt/homebrew/bin") { env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(existing)" }
    proc.environment = env
  }
  let outPipe = Pipe()
  proc.standardOutput = outPipe
  proc.standardError = FileHandle.nullDevice
  let box = LockedBox<Data>()
  let readGroup = DispatchGroup()
  readGroup.enter()
  DispatchQueue.global(qos: .utility).async {
    let data = outPipe.fileHandleForReading.readDataToEndOfFile()
    if !data.isEmpty, data.count <= maxBytes { box.store(data) }
    readGroup.leave()
  }
  let sema = DispatchSemaphore(value: 0)
  proc.terminationHandler = { _ in sema.signal() }
  do { try proc.run() } catch { try? outPipe.fileHandleForReading.close(); return nil }
  if sema.wait(timeout: .now() + timeout) == .timedOut {
    proc.terminate()
    _ = readGroup.wait(timeout: .now() + 0.5)
    return nil
  }
  _ = readGroup.wait(timeout: .now() + 1.0)
  return (!requireZeroExit || proc.terminationStatus == 0) ? box.load() : nil
}

private func syncHTTPFetch(request: URLRequest, timeout: TimeInterval, delegate: URLSessionDelegate? = nil, maxBytes: Int = 1_048_576) -> (statusCode: Int, location: String?, body: Data)? {
  let config = URLSessionConfiguration.ephemeral
  config.timeoutIntervalForRequest = timeout
  config.timeoutIntervalForResource = timeout + 1.0
  config.waitsForConnectivity = false
  let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
  defer { session.finishTasksAndInvalidate() }
  let box = LockedBox<(Int, String?, Data)>()
  let sema = DispatchSemaphore(value: 0)
  let task = session.dataTask(with: request) { data, response, error in
    if error == nil, let http = response as? HTTPURLResponse {
      let payload = data ?? Data()
      if payload.count <= maxBytes { box.store((http.statusCode, http.value(forHTTPHeaderField: "Location"), payload)) }
    }
    sema.signal()
  }
  task.resume()
  if sema.wait(timeout: .now() + timeout + 1.0) == .timedOut { task.cancel(); return nil }
  return box.load()
}
#endif

private func makeRateWindow(label: String, usedPercent: Double, resetsAt: Date?, now: Date) -> SubscriptionRateWindow {
  if let resetsAt, resetsAt.timeIntervalSince1970 <= 86_400 {
    return SubscriptionRateWindow(label: label, usedPercent: usedPercent, resetsAt: nil, resetHint: usedPercent <= 0.001 ? "未消耗 · 按需起算" : nil)
  }
  if let resetsAt, resetsAt <= now {
    return SubscriptionRateWindow(label: label, usedPercent: 0, resetsAt: resetsAt, resetHint: "已重置")
  }
  return SubscriptionRateWindow(label: label, usedPercent: usedPercent, resetsAt: resetsAt, resetHint: resetsAt.map { DualTrackFuelCollector.formatCountdown(to: $0, from: now) })
}

// MARK: - 1. Native Codex Session JSONL Plugin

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
    guard providerID == FuelProviderID.codex,
          let enumerator = FileManager.default.enumerator(at: codexHome.appendingPathComponent("sessions", isDirectory: true), includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey], options: [.skipsHiddenFiles]) else { return nil }
    var recent: [(url: URL, mtime: Date)] = []
    for case let url as URL in enumerator where url.pathExtension == "jsonl" {
      guard let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
            vals.isRegularFile == true, let mtime = vals.contentModificationDate,
            now.timeIntervalSince(mtime) <= snapshotTTL else { continue }
      recent.append((url, mtime))
    }
    for item in recent.sorted(by: { $0.mtime > $1.mtime }).prefix(12) {
      if let snap = readRateLimits(from: item.url, mtime: item.mtime, now: now) { return snap }
    }
    return nil
  }

  private func readRateLimits(from fileURL: URL, mtime: Date, now: Date) -> FuelQuotaPluginSnapshot? {
    guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
    defer { try? handle.close() }
    let size = (try? handle.seekToEnd()) ?? 0
    try? handle.seek(toOffset: size > 98_304 ? size - 98_304 : 0)
    guard let chunk = try? handle.readToEnd(), let text = String(data: chunk, encoding: .utf8) else { return nil }
    for line in text.split(whereSeparator: \.isNewline).reversed() where line.contains("\"rate_limits\"") {
      guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
            let payload = obj["payload"] as? [String: Any],
            let rl = (payload["rate_limits"] as? [String: Any]) ?? ((payload["info"] as? [String: Any])?["rate_limits"] as? [String: Any]) else { continue }
      let p = DualTrackFuelCollector.parseRateWindow(rl["primary"] as? [String: Any], defaultLabel: "5h 会话窗口", now: now)
      let s = DualTrackFuelCollector.parseRateWindow(rl["secondary"] as? [String: Any], defaultLabel: "7d 周限额", now: now)
      if p != nil || s != nil { return FuelQuotaPluginSnapshot(pluginID: pluginID, primaryWindow: p, secondaryWindow: s, observedAt: mtime) }
    }
    return nil
  }
}

// MARK: - 2. Native Antigravity Local Language-Server Loopback Plugin

public struct AntigravityLocalServerCandidate: Equatable, Sendable {
  public let pid: Int32
  public let ports: [Int]
  public let csrfToken: String?
  public let extensionServerPort: Int?
  public let extensionCsrfToken: String?

  public init(pid: Int32, ports: [Int], csrfToken: String? = nil, extensionServerPort: Int? = nil, extensionCsrfToken: String? = nil) {
    self.pid = pid; self.ports = ports; self.csrfToken = csrfToken
    self.extensionServerPort = extensionServerPort; self.extensionCsrfToken = extensionCsrfToken
  }
}

public struct AntigravityLocalServerQuotaPlugin: FuelQuotaPlugin {
  public let pluginID = "antigravity-local-server"
  public let supportedProviderIDs: Set<String> = [FuelProviderID.antigravity]
  public let homeDirectory: URL
  private let customProbe: (@Sendable (Date) -> FuelQuotaPluginSnapshot?)?
  private let customAgyCLIRunner: (@Sendable () -> Data?)?
  private let enableLiveProcessProbe: Bool
  private let cache = QuotaMemoCache<FuelQuotaPluginSnapshot?>()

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
    if let customProbe { return customProbe(now) }
    if let customAgyCLIRunner {
      return customAgyCLIRunner().flatMap { Self.parseQuotaResponseData($0, pluginID: "agy-cli", now: now) }
    }
    guard enableLiveProcessProbe else { return nil }
    if let cached = cache.lookup(key: "local", now: now) { return cached.value }
    let probed = Self.probeRunningLocalServers(homeDirectory: homeDirectory, now: now)
    cache.store(key: "local", value: probed, ttl: probed == nil ? 30 : 45, now: now, homeKey: "local", goodSnapshot: probed)
    return probed
  }

  public func invalidateCache() { cache.invalidate(key: "local") }
  public func fetchStaleQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot? {
    providerID == FuelProviderID.antigravity ? cache.lookupLastGood(homeKey: "local", now: now) : nil
  }

  public static func parseQuotaResponseData(_ data: Data, pluginID: String = "antigravity-local-server", now: Date = Date()) -> FuelQuotaPluginSnapshot? {
    guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    return parseRetrieveUserQuotaSummary(root, pluginID: pluginID, now: now)
      ?? parseGetUserStatusFallback(root, pluginID: pluginID, now: now)
  }

  static func parseRetrieveUserQuotaSummary(_ root: [String: Any], pluginID: String, now: Date) -> FuelQuotaPluginSnapshot? {
    let container = (root["response"] as? [String: Any]) ?? ((root["command"] as? [String: Any])?["data"] as? [String: Any]) ?? root
    guard let groups = container["groups"] as? [[String: Any]], !groups.isEmpty else { return nil }
    var buckets: [(group: String, id: String, cadence: String, used: Double, resetsAt: Date?)] = []
    for group in groups {
      let gName = (group["displayName"] as? String) ?? (group["name"] as? String) ?? ""
      for b in (group["buckets"] as? [[String: Any]]) ?? [] {
        let remDict = b["remaining"] as? [String: Any]
        let rem = firstDictDouble(b, keys: ["remainingFraction", "remaining_fraction"])
          ?? remDict.flatMap { firstDictDouble($0, keys: ["remainingFraction", "remaining_fraction"]) }
        guard let rem, rem.isFinite else { continue }
        let bid = (firstDictString(b, keys: ["bucketId", "id"]) ?? "").lowercased()
        let disp = (firstDictString(b, keys: ["displayName", "name"]) ?? "").lowercased()
        let rawWin = ((b["window"] as? String) ?? "").lowercased()
        let cadence = (rawWin == "5h" || rawWin == "five_hour" || bid.contains("5h") || disp.contains("five hour") || disp.contains("5 hour") || disp.contains("session")) ? "5h"
          : (rawWin == "weekly" || rawWin == "7d" || bid.contains("weekly") || disp.contains("weekly")) ? "weekly" : rawWin
        let usedPct = min(100, max(0, (1 - min(1, max(0, rem))) * 100))
        let resetRaw = firstDictValue(b, keys: ["resetTime", "reset_time", "resetsAt", "resets_at"])
        buckets.append((gName, bid, cadence, usedPct, parseTimestamp(resetRaw)))
      }
    }
    func pick(_ cadence: String, _ pref: String, _ label: String) -> SubscriptionRateWindow? {
      let m = buckets.filter { $0.cadence == cadence }
      guard !m.isEmpty else { return nil }
      let gem = m.filter { $0.group.localizedCaseInsensitiveContains("gemini") || $0.id.contains("gemini") }
      guard let best = m.first(where: { $0.id == pref }) ?? gem.max(by: { $0.used < $1.used }) ?? m.max(by: { $0.used < $1.used }) else { return nil }
      return makeRateWindow(label: label, usedPercent: best.used, resetsAt: best.resetsAt, now: now)
    }
    let p = pick("5h", "gemini-5h", "5h 会话窗口"), s = pick("weekly", "gemini-weekly", "7d 周限额")
    return (p != nil || s != nil) ? FuelQuotaPluginSnapshot(pluginID: pluginID, primaryWindow: p, secondaryWindow: s, observedAt: now) : nil
  }

  static func parseGetUserStatusFallback(_ root: [String: Any], pluginID: String, now: Date) -> FuelQuotaPluginSnapshot? {
    let us = (root["userStatus"] as? [String: Any]) ?? root
    guard let configs = (us["cascadeModelConfigData"] as? [String: Any])?["clientModelConfigs"] as? [[String: Any]] else { return nil }
    var worst: (used: Double, reset: Date?)?
    for cfg in configs {
      let label = ((cfg["label"] as? String) ?? "").lowercased()
      if label.contains("lite") || label.contains("autocomplete") { continue }
      guard let qi = cfg["quotaInfo"] as? [String: Any], let rem = (qi["remainingFraction"] as? NSNumber)?.doubleValue, rem.isFinite else { continue }
      let used = min(100, max(0, (1 - min(1, max(0, rem))) * 100))
      if worst == nil || used > worst!.used { worst = (used, parseTimestamp(qi["resetTime"] ?? qi["resetsAt"])) }
    }
    guard let worst else { return nil }
    return FuelQuotaPluginSnapshot(pluginID: pluginID, primaryWindow: makeRateWindow(label: "模型配额窗口", usedPercent: worst.used, resetsAt: worst.reset, now: now), observedAt: now)
  }

  static func parseProcessList(_ psOutput: String) -> [AntigravityLocalServerCandidate] {
    psOutput.split(whereSeparator: \.isNewline).compactMap { raw in
      let parts = raw.trimmingCharacters(in: .whitespaces).split(maxSplits: 1, whereSeparator: \.isWhitespace)
      guard parts.count == 2, let pid = Int32(parts[0]) else { return nil }
      let cmd = String(parts[1]), lower = cmd.lowercased()
      let isLS = (lower.contains("language_server") || lower.contains("language-server")) && lower.contains("antigravity")
      let isCLI = cmd == "agy" || cmd.hasSuffix("/agy") || cmd.contains("/agy ") || lower.contains("antigravity-cli") || lower.contains("antigravity_cli")
      guard isLS || isCLI else { return nil }
      let csrf = extractFlag("--csrf_token", from: cmd), extCsrf = extractFlag("--extension_server_csrf_token", from: cmd)
      if isLS && !isCLI && csrf == nil && extCsrf == nil { return nil }
      return AntigravityLocalServerCandidate(pid: pid, ports: [], csrfToken: csrf, extensionServerPort: extractFlag("--extension_server_port", from: cmd).flatMap(Int.init), extensionCsrfToken: extCsrf)
    }
  }

  static func parseListeningLoopbackPorts(_ lsofOutput: String) -> [Int] {
    var ports: [Int] = [], seen: Set<Int> = []
    for line in lsofOutput.split(whereSeparator: \.isNewline) where line.contains("LISTEN") {
      for marker in ["127.0.0.1:", "[::1]:", "localhost:"] {
        if let range = line.range(of: marker), let port = Int(line[range.upperBound...].prefix(while: \.isNumber)), (1...65_535).contains(port), seen.insert(port).inserted {
          ports.append(port)
        }
      }
    }
    return ports
  }

  public static func isProcessAlive(_ pid: Int32) -> Bool { pid > 0 && (kill(pid, 0) == 0 || errno == EPERM) }

  public static func discoverDaemonHubCandidates(homeDirectory: URL, pidChecker: (Int32) -> Bool = Self.isProcessAlive) -> [AntigravityLocalServerCandidate] {
    let fm = FileManager.default
    var hubFiles: [(url: URL, mtime: Date)] = []
    for rel in [".gemini/antigravity/daemon", ".gemini/antigravity-ide/daemon"] {
      for url in (try? fm.contentsOfDirectory(at: homeDirectory.appendingPathComponent(rel), includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey], options: [.skipsHiddenFiles])) ?? [] {
        guard url.lastPathComponent.hasPrefix("hub_"), url.lastPathComponent.hasSuffix(".json"),
              let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]),
              vals.isRegularFile == true, (vals.fileSize ?? 0) <= 65_536 else { continue }
        hubFiles.append((url, vals.contentModificationDate ?? .distantPast))
      }
    }
    return hubFiles.sorted { $0.mtime > $1.mtime }.compactMap { entry -> AntigravityLocalServerCandidate? in
      guard let data = try? Data(contentsOf: entry.url, options: [.mappedIfSafe]), data.count <= 65_536,
            let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let pid = (dict["pid"] as? NSNumber)?.int32Value, pid > 0, pidChecker(pid) else { return nil }
      let ports = [(dict["httpsPort"] as? NSNumber)?.intValue, (dict["httpPort"] as? NSNumber)?.intValue]
        .compactMap { $0 }.filter { (1...65_535).contains($0) }.reduce(into: [Int]()) { if !$0.contains($1) { $0.append($1) } }
      guard !ports.isEmpty else { return nil }
      let rawCsrf = (dict["csrfToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      let csrf = (rawCsrf?.isEmpty == false) ? rawCsrf : nil
      let httpPort = (dict["httpPort"] as? NSNumber).flatMap { (1...65_535).contains($0.intValue) ? $0.intValue : nil }
      return AntigravityLocalServerCandidate(pid: pid, ports: ports, csrfToken: csrf, extensionServerPort: httpPort, extensionCsrfToken: csrf)
    }
  }

  private static func probeRunningLocalServers(homeDirectory: URL, now: Date) -> FuelQuotaPluginSnapshot? {
    #if os(macOS)
    func probe(_ candidates: [AntigravityLocalServerCandidate], useLsof: Bool) -> FuelQuotaPluginSnapshot? {
      for c in candidates.prefix(4) {
        var ports = c.ports
        if ports.isEmpty && useLsof, let raw = runBoundedProcess(executable: "/usr/sbin/lsof", arguments: ["-Pan", "-p", "\(c.pid)", "-iTCP", "-sTCP:LISTEN"], timeout: 1.2) {
          ports += parseListeningLoopbackPorts(String(decoding: raw, as: UTF8.self))
          if let ext = c.extensionServerPort, !ports.contains(ext) { ports.append(ext) }
        }
        for port in ports.prefix(4) {
          for scheme in (port == c.extensionServerPort ? ["http", "https"] : ["https", "http"]) {
            let token = scheme == "http" ? (c.extensionCsrfToken ?? c.csrfToken) : c.csrfToken
            for method in ["RetrieveUserQuotaSummary", "GetUserStatus"] {
              guard let url = URL(string: "\(scheme)://127.0.0.1:\(port)/exa.language_server_pb.LanguageServerService/\(method)") else { continue }
              var req = URLRequest(url: url, timeoutInterval: 1.2)
              req.httpMethod = "POST"
              req.setValue("application/json", forHTTPHeaderField: "Content-Type")
              req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
              if let token, !token.isEmpty { req.setValue(token, forHTTPHeaderField: "X-Codeium-Csrf-Token") }
              req.httpBody = Data(#"{"metadata":{"ideName":"antigravity","extensionName":"antigravity","locale":"en"}}"#.utf8)
              if let res = syncHTTPFetch(request: req, timeout: 1.2, delegate: LoopbackTLSDelegate()),
                 (200...299).contains(res.statusCode),
                 let snap = parseQuotaResponseData(res.body, now: now) { return snap }
            }
          }
        }
      }
      return nil
    }
    if let snap = probe(discoverDaemonHubCandidates(homeDirectory: homeDirectory), useLsof: false) { return snap }
    if let ps = runBoundedProcess(executable: "/bin/ps", arguments: ["-ax", "-o", "pid=,command="], timeout: 1.2),
       let snap = probe(parseProcessList(String(decoding: ps, as: UTF8.self)), useLsof: true) { return snap }
    let agyBins = [homeDirectory.appendingPathComponent(".local/bin/agy").path, "/opt/homebrew/bin/agy", "/usr/local/bin/agy", "/Applications/Antigravity.app/Contents/Resources/app/bin/agy"]
    if let bin = agyBins.first(where: { FileManager.default.isExecutableFile(atPath: $0) }),
       let data = runBoundedProcess(executable: bin, arguments: ["usage", "--json"], homeDirectory: homeDirectory, timeout: 6.0, requireZeroExit: true) {
      return parseQuotaResponseData(data, pluginID: "agy-cli", now: now)
    }
    #endif
    return nil
  }

  private static func extractFlag(_ flag: String, from command: String) -> String? {
    let tokens = command.split(whereSeparator: \.isWhitespace).map(String.init)
    for (idx, tok) in tokens.enumerated() {
      if tok == flag, idx + 1 < tokens.count { return tokens[idx + 1] }
      if tok.hasPrefix("\(flag)=") { return String(tok.dropFirst(flag.count + 1)) }
    }
    return nil
  }

  fileprivate static func parseTimestamp(_ raw: Any?) -> Date? {
    if let num = (raw as? NSNumber)?.doubleValue, num > 0 {
      return Date(timeIntervalSince1970: num > 10_000_000_000 ? num / 1000.0 : num)
    }
    guard let str = raw as? String, !str.isEmpty else { return nil }
    let frac = ISO8601DateFormatter()
    frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return frac.date(from: str) ?? ISO8601DateFormatter().date(from: str)
  }
}

// MARK: - 3. CodexBar CLI & Non-TCC Snapshot Plugin

public struct CodexBarQuotaPlugin: FuelQuotaPlugin {
  private static let memo = QuotaMemoCache<[String: FuelQuotaPluginSnapshot]>()
  public let pluginID = "codexbar"
  public let supportedProviderIDs: Set<String> = [FuelProviderID.codex, FuelProviderID.antigravity, FuelProviderID.geminiApp, FuelProviderID.claude]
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
    self.enableLiveCLIProbe = enableLiveCLIProbe ?? (explicitCacheURL == nil && homeDirectory.standardizedFileURL == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL)
    self.customCLIRunner = customCLIRunner
  }

  public func fetchQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot? {
    guard supportedProviderIDs.contains(providerID) else { return nil }
    var sawFresh = false
    for (url, isExplicit, maxAge) in candidateURLs() {
      guard FileManager.default.fileExists(atPath: url.path),
            let data = try? Data(contentsOf: url, options: [.mappedIfSafe]), data.count <= 2_097_152 else { continue }
      if !isExplicit, let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
         now.timeIntervalSince(mtime) > maxAge { continue }
      let parsed = Self.parseSnapshotData(data, snapshotTTL: snapshotTTL, now: now)
      if !parsed.isEmpty { sawFresh = true }
      if let matched = parsed[providerID], matched.hasWindows { return matched }
    }
    if sawFresh { return nil }
    if let customCLIRunner {
      return customCLIRunner().flatMap { Self.parseSnapshotData($0, snapshotTTL: snapshotTTL, now: now)[providerID] }.flatMap { $0.hasWindows ? $0 : nil }
    }
    guard enableLiveCLIProbe, providerID == FuelProviderID.codex || providerID == FuelProviderID.antigravity else { return nil }
    let key = homeDirectory.standardizedFileURL.path
    if let hit = Self.memo.lookup(key: key, now: now) { return hit.value[providerID] }
    let cliData = Self.invokeCodexBarCLI(homeDirectory: homeDirectory)
    let map = cliData.map { Self.parseSnapshotData($0, snapshotTTL: snapshotTTL, now: now) } ?? [:]
    Self.memo.store(key: key, value: map, ttl: map.isEmpty ? 60 : cliRefreshInterval, now: now)
    if let cliData, !map.isEmpty { writeAtomicFile0600(cliData, to: cliCacheFileURL()) }
    return map[providerID]?.hasWindows == true ? map[providerID] : nil
  }

  public func invalidateCache() { Self.memo.invalidate(key: homeDirectory.standardizedFileURL.path) }

  public func fetchStaleQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot? {
    guard supportedProviderIDs.contains(providerID) else { return nil }
    for (url, isExplicit, _) in candidateURLs() where !isExplicit {
      guard FileManager.default.fileExists(atPath: url.path),
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
            now.timeIntervalSince(mtime) <= maxStaleSnapshotAgeSeconds,
            let data = try? Data(contentsOf: url, options: [.mappedIfSafe]), data.count <= 2_097_152,
            let matched = Self.parseSnapshotData(data, snapshotTTL: maxStaleSnapshotAgeSeconds, now: now)[providerID],
            matched.hasWindows, !matched.hasAllWindowsExpired(at: now) else { continue }
      return matched.withStaleState(isStale: true, now: now)
    }
    return nil
  }

  public static func parseSnapshotData(_ data: Data, pluginID: String = "codexbar", snapshotTTL: TimeInterval = 45 * 60, now: Date = Date()) -> [String: FuelQuotaPluginSnapshot] {
    guard let json = try? JSONSerialization.jsonObject(with: data) else { return [:] }
    if let arr = json as? [[String: Any]] { return parseEntries(arr, enabled: nil, outer: nil, pluginID: pluginID, ttl: snapshotTTL, now: now) }
    guard let root = json as? [String: Any] else { return [:] }
    let outer = AntigravityLocalServerQuotaPlugin.parseTimestamp(root["generatedAt"] ?? root["updatedAt"])
    if let outer, now.timeIntervalSince(outer) > snapshotTTL { return [:] }
    if let entries = root["entries"] as? [[String: Any]] {
      return parseEntries(entries, enabled: (root["enabledProviders"] as? [String]).map { Set($0.map { $0.lowercased() }) }, outer: outer, pluginID: pluginID, ttl: snapshotTTL, now: now)
    }
    guard let providers = root["providers"] as? [String: Any] else { return [:] }
    var out: [String: FuelQuotaPluginSnapshot] = [:]
    for (k, v) in providers {
      guard let dict = v as? [String: Any], hasNoProviderError(dict), let canon = canonicalProviderID(rawProvider: k, rawSource: dict["source"] as? String) else { continue }
      let ts = AntigravityLocalServerQuotaPlugin.parseTimestamp(dict["updatedAt"] ?? dict["generatedAt"]) ?? outer
      if let ts, now.timeIntervalSince(ts) > snapshotTTL { continue }
      if let snap = parseWindowPair(dict, pluginID: pluginID, observedAt: ts, now: now) { out[canon] = snap }
    }
    return out
  }

  fileprivate static func hasNoProviderError(_ dict: [String: Any]) -> Bool {
    guard let err = dict["error"], !(err is NSNull) else { return true }
    return (err as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true
  }

  private static func parseEntries(_ entries: [[String: Any]], enabled: Set<String>?, outer: Date?, pluginID: String, ttl: TimeInterval, now: Date) -> [String: FuelQuotaPluginSnapshot] {
    var out: [String: FuelQuotaPluginSnapshot] = [:]
    for e in entries where hasNoProviderError(e) {
      guard let raw = (e["provider"] as? String) ?? (e["providerID"] as? String) ?? (e["id"] as? String),
            enabled == nil || enabled!.contains(raw.lowercased()),
            let canon = canonicalProviderID(rawProvider: raw, rawSource: e["source"] as? String) else { continue }
      let c = (e["usage"] as? [String: Any]) ?? e
      let tsRaw = firstDictValue(e, keys: ["updatedAt", "generatedAt"])
        ?? firstDictValue(c, keys: ["updatedAt", "generatedAt"])
      let ts = AntigravityLocalServerQuotaPlugin.parseTimestamp(tsRaw) ?? outer
      if let ts, now.timeIntervalSince(ts) > ttl { continue }
      if let snap = parseWindowPair(c, pluginID: pluginID, observedAt: ts, now: now) { out[canon] = snap }
    }
    return out
  }

  static func canonicalProviderID(rawProvider: String, rawSource: String?) -> String? {
    let key = rawProvider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let src = rawSource?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    switch key {
    case "codex", "openai-codex": return FuelProviderID.codex
    case "antigravity", "agy": return FuelProviderID.antigravity
    case "gemini_app", "gemini-app", "geminiapp": return FuelProviderID.geminiApp
    case "gemini": return ["cli", "gemini-cli", "oauth", "api"].contains(src ?? "") ? nil : FuelProviderID.geminiApp
    case "claude", "claude-code": return FuelProviderID.claude
    default: return nil
    }
  }

  fileprivate static func parseWindowPair(_ dict: [String: Any], pluginID: String, observedAt: Date?, now: Date) -> FuelQuotaPluginSnapshot? {
    let rawP = dict["primary"] as? [String: Any], rawS = dict["secondary"] as? [String: Any]
    let pMins = (rawP?["windowMinutes"] as? NSNumber)?.intValue ?? (rawP?["window_minutes"] as? NSNumber)?.intValue
    let sMins = (rawS?["windowMinutes"] as? NSNumber)?.intValue ?? (rawS?["window_minutes"] as? NSNumber)?.intValue
    var ordP = rawP, ordS = rawS
    if let pMins, pMins >= 1_440, let sMins, sMins <= 720 { ordP = rawS; ordS = rawP }
    else if rawS == nil, let pMins, pMins >= 1_440 { ordP = nil; ordS = rawP }

    if let extras = dict["extraRateWindows"] as? [[String: Any]], !extras.isEmpty {
      let cands = extras.compactMap { item -> (isGem: Bool, mins: Int, used: Double, dict: [String: Any])? in
        guard let win = item["window"] as? [String: Any] else { return nil }
        let mins = (win["windowMinutes"] as? NSNumber)?.intValue ?? (win["window_minutes"] as? NSNumber)?.intValue ?? 0
        let used = (win["usedPercent"] as? NSNumber)?.doubleValue ?? (win["used_percent"] as? NSNumber)?.doubleValue ?? 0
        return ("\((item["id"] as? String) ?? "") \((item["title"] as? String) ?? "")".lowercased().contains("gemini"), mins, used, win)
      }
      func best(_ pool: [(isGem: Bool, mins: Int, used: Double, dict: [String: Any])]) -> [String: Any]? {
        let g = pool.filter(\.isGem)
        return (g.isEmpty ? pool : g).max(by: { $0.used < $1.used })?.dict
      }
      if let b5 = best(cands.filter { $0.mins > 0 && $0.mins <= 720 }) { ordP = b5 }
      if let b7 = best(cands.filter { $0.mins >= 1_440 }) { ordS = b7 }
    }
    let p = DualTrackFuelCollector.parseRateWindow(ordP, defaultLabel: "5h 会话窗口", now: now)
    let s = DualTrackFuelCollector.parseRateWindow(ordS, defaultLabel: "7d 周限额", now: now)
    return (p != nil || s != nil) ? FuelQuotaPluginSnapshot(pluginID: pluginID, primaryWindow: p, secondaryWindow: s, observedAt: observedAt) : nil
  }

  private func cliCacheFileURL() -> URL { homeDirectory.appendingPathComponent(".local/state/opl-fleet/fuel-plugins/.codexbar-cli-cache.json") }
  public func nonTCCSnapshotCandidatePaths() -> [String] { candidateURLs().map(\.0.path) }
  private func candidateURLs() -> [(URL, Bool, TimeInterval)] {
    (explicitCacheURL.map { [($0, true, snapshotTTL)] } ?? []) + [
      (homeDirectory.appendingPathComponent(".local/state/codexbar/quota.json"), false, snapshotTTL),
      (cliCacheFileURL(), false, snapshotTTL),
    ]
  }

  private static func invokeCodexBarCLI(homeDirectory: URL) -> Data? {
    #if os(macOS)
    let bins = ["/opt/homebrew/bin/codexbar", "/usr/local/bin/codexbar", homeDirectory.appendingPathComponent(".local/bin/codexbar").path, "/Applications/CodexBar.app/Contents/Helpers/CodexBarCLI"]
    guard let exe = bins.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
    var merged: [[String: Any]] = []
    for p in ["codex", "antigravity"] {
      guard let data = runBoundedProcess(executable: exe, arguments: ["usage", "--format", "json", "--provider", p], homeDirectory: homeDirectory, timeout: 6.0),
            let parsed = try? JSONSerialization.jsonObject(with: data) else { continue }
      if let arr = parsed as? [[String: Any]] { merged += arr }
      else if let obj = parsed as? [String: Any] { merged.append(obj) }
    }
    return merged.isEmpty ? nil : try? JSONSerialization.data(withJSONObject: merged)
    #else
    return nil
    #endif
  }
}

// MARK: - 3B. Native Codex OAuth Usage Plugin

public struct CodexOAuthQuotaPlugin: FuelQuotaPlugin {
  private static let memo = QuotaMemoCache<FuelQuotaPluginSnapshot?>()
  public let pluginID = "codex-oauth"
  public let supportedProviderIDs: Set<String> = [FuelProviderID.codex]
  public let codexHome: URL
  public let refreshInterval: TimeInterval
  public let enableLiveNetworkProbe: Bool
  private let customFetcher: (@Sendable (_ accessToken: String, _ accountID: String?) -> Data?)?

  public init(codexHome: URL, refreshInterval: TimeInterval = 180, enableLiveNetworkProbe: Bool? = nil, customFetcher: (@Sendable (_ accessToken: String, _ accountID: String?) -> Data?)? = nil) {
    self.codexHome = codexHome
    self.refreshInterval = max(30, refreshInterval)
    self.enableLiveNetworkProbe = enableLiveNetworkProbe ?? (codexHome.standardizedFileURL == FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true).standardizedFileURL)
    self.customFetcher = customFetcher
  }

  public func invalidateCache() { Self.memo.invalidate(homePrefix: codexHome.standardizedFileURL.path) }
  public func fetchStaleQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot? {
    providerID == FuelProviderID.codex ? Self.memo.lookupLastGood(homeKey: codexHome.standardizedFileURL.path, now: now) : nil
  }

  public func fetchQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot? {
    guard providerID == FuelProviderID.codex, customFetcher != nil || enableLiveNetworkProbe else { return nil }
    let authURL = codexHome.appendingPathComponent("auth.json")
    guard let data = try? Data(contentsOf: authURL, options: [.mappedIfSafe]), data.count <= 262_144,
          let tokens = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["tokens"] as? [String: Any],
          let access = (tokens["access_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !access.isEmpty else { return nil }
    let rawAccount = (tokens["account_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let accountID = (rawAccount?.isEmpty == false) ? rawAccount : nil
    let mtime = (try? authURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate?.timeIntervalSince1970 ?? 0
    let homeKey = codexHome.standardizedFileURL.path
    let key = "\(homeKey)#\(mtime)"
    if let hit = Self.memo.lookup(key: key, now: now) { return hit.value }
    let respData: Data? = {
      if let customFetcher { return customFetcher(access, accountID) }
      #if os(macOS)
      guard let url = URL(string: "https://chatgpt.com/backend-api/wham/usage") else { return nil }
      var req = URLRequest(url: url, timeoutInterval: 4.0)
      req.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
      req.setValue("application/json", forHTTPHeaderField: "Accept")
      req.setValue("codex-cli", forHTTPHeaderField: "User-Agent")
      if let accountID { req.setValue(accountID, forHTTPHeaderField: "ChatGPT-Account-Id") }
      guard let res = syncHTTPFetch(request: req, timeout: 4.0), (200...299).contains(res.statusCode), !res.body.isEmpty else { return nil }
      return res.body
      #else
      return nil
      #endif
    }()
    let snap = respData.flatMap { Self.parseUsageResponseData($0, pluginID: pluginID, now: now) }
    Self.memo.store(key: key, value: snap, ttl: snap?.hasWindows == true ? refreshInterval : 60, now: now, homeKey: homeKey, goodSnapshot: snap)
    return snap
  }

  public static func parseUsageResponseData(_ data: Data, pluginID: String = "codex-oauth", now: Date = Date()) -> FuelQuotaPluginSnapshot? {
    guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], CodexBarQuotaPlugin.hasNoProviderError(root) else { return nil }
    let rl = (root["rate_limit"] as? [String: Any]) ?? (root["rateLimit"] as? [String: Any]) ?? root
    let p = DualTrackFuelCollector.parseRateWindow((rl["primary_window"] as? [String: Any]) ?? (rl["primaryWindow"] as? [String: Any]) ?? (rl["primary"] as? [String: Any]), defaultLabel: "5h 会话窗口", now: now)
    let s = DualTrackFuelCollector.parseRateWindow((rl["secondary_window"] as? [String: Any]) ?? (rl["secondaryWindow"] as? [String: Any]) ?? (rl["secondary"] as? [String: Any]), defaultLabel: "7d 周限额", now: now)
    return (p != nil || s != nil) ? FuelQuotaPluginSnapshot(pluginID: pluginID, primaryWindow: p, secondaryWindow: s, observedAt: now, accountHint: (root["plan_type"] as? String) ?? (root["planType"] as? String)) : nil
  }
}

// MARK: - 3C. Native Gemini App Web Quota Plugin

public struct GeminiWebQuotaPlugin: FuelQuotaPlugin {
  private static let memo = QuotaMemoCache<FuelQuotaPluginSnapshot?>()
  public static let querySignature = "2/5lDNmBrHIZkSoin7wYb4bP/STTnKMgWgTsrorauoKeg="
  public static let queryVariablesJSON = #"{"includeUsageLimits":true,"g1Request":{"entrypoints":["GEMINI_USAGE_SETTINGS_UPGRADE_BANNER"]},"workspaceRequest":{"recommendationsForSurfaceRequests":[]}}"#

  public enum GraphQLParseOutcome: Equatable, Sendable {
    case ok(FuelQuotaPluginSnapshot), retryNextAccount, signedOut, invalid
  }

  public let pluginID = "gemini-web"
  public let supportedProviderIDs: Set<String> = [FuelProviderID.geminiApp]
  public let homeDirectory: URL
  public let refreshInterval: TimeInterval
  public let enableLiveNetworkProbe: Bool
  private let customFetcher: (@Sendable (_ prefix: String, _ cookieHeader: String) -> (statusCode: Int, location: String?, body: Data)?)?

  public init(
    homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
    refreshInterval: TimeInterval = 180,
    enableLiveNetworkProbe: Bool? = nil,
    customFetcher: (@Sendable (_ prefix: String, _ cookieHeader: String) -> (statusCode: Int, location: String?, body: Data)?)? = nil
  ) {
    self.homeDirectory = homeDirectory
    self.refreshInterval = max(30, refreshInterval)
    self.enableLiveNetworkProbe = enableLiveNetworkProbe ?? (homeDirectory.standardizedFileURL == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL)
    self.customFetcher = customFetcher
  }

  public func invalidateCache() { Self.memo.invalidate(homePrefix: homeDirectory.standardizedFileURL.path) }
  public func fetchStaleQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot? {
    providerID == FuelProviderID.geminiApp ? Self.memo.lookupLastGood(homeKey: homeDirectory.standardizedFileURL.path, now: now) : nil
  }

  public func fetchQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot? {
    guard providerID == FuelProviderID.geminiApp, customFetcher != nil || enableLiveNetworkProbe else { return nil }
    let homeKey = homeDirectory.standardizedFileURL.path
    let key = "\(homeKey)#\(cookieFingerprint())"
    if let cached = Self.memo.lookup(key: key, now: now) {
      if let snap = cached.value, snap.hasWindows { return snap.withStaleState(isStale: snap.isStale, now: now) }
      return cached.signedOut ? nil : Self.memo.lookupLastGood(homeKey: homeKey, now: now)
    }
    guard let cookieHeader = resolveCookieHeader() else { return nil }

    var resolved: FuelQuotaPluginSnapshot?, signedOut = false, backoff: TimeInterval = 300
    for prefix in ["", "/u/1", "/u/2", "/u/3"] {
      guard let res = customFetcher?(prefix, cookieHeader) ?? Self.fetchUsageGraphQL(prefix: prefix, cookieHeader: cookieHeader) else { break }
      if (300...399).contains(res.statusCode) {
        let loc = (res.location ?? "").lowercased()
        if loc.contains("google.com/sorry") { backoff = 900 }
        else if loc.contains("accounts.google.com") { signedOut = true }
        break
      }
      if res.statusCode == 429 { backoff = 900; break }
      guard res.statusCode == 200, String(data: res.body, encoding: .utf8)?.drop(while: \.isWhitespace).first != "<" else { break }
      switch Self.parseGraphQLResponseData(res.body, pluginID: pluginID, now: now) {
      case .ok(let snap): resolved = snap
      case .retryNextAccount: continue
      case .signedOut: signedOut = true
      case .invalid: break
      }
      break
    }

    if let resolved, resolved.hasWindows {
      Self.memo.store(key: key, value: resolved, ttl: refreshInterval, now: now, homeKey: homeKey, goodSnapshot: resolved)
      if customFetcher == nil { persistSidecar(resolved, now: now) }
      return resolved
    }
    Self.memo.store(key: key, value: nil, ttl: backoff, now: now, signedOut: signedOut, homeKey: homeKey)
    return signedOut ? nil : Self.memo.lookupLastGood(homeKey: homeKey, now: now)
  }

  private func persistSidecar(_ snap: FuelQuotaPluginSnapshot, now: Date) {
    let iso = ISO8601DateFormatter()
    func enc(_ w: SubscriptionRateWindow?, _ mins: Int) -> [String: Any]? {
      guard let w else { return nil }
      var o: [String: Any] = ["windowMinutes": mins, "usedPercent": w.usedPercent]
      if let r = w.resetsAt { o["resetsAt"] = iso.string(from: r) }
      return o
    }
    var payload: [String: Any] = ["schema": "opl.fleet.fuel.sidecar.v1", "provider": FuelProviderID.geminiApp, "updatedAt": iso.string(from: snap.observedAt ?? now)]
    if let p = enc(snap.primaryWindow, 300) { payload["primary"] = p }
    if let s = enc(snap.secondaryWindow, 10_080) { payload["secondary"] = s }
    if let data = try? JSONSerialization.data(withJSONObject: payload) {
      writeAtomicFile0600(data, to: SidecarDirectoryQuotaPlugin.defaultDirectoryURL(homeDirectory: homeDirectory).appendingPathComponent("gemini_app.json"))
    }
  }

  private func headerURL() -> URL {
    if let env = ProcessInfo.processInfo.environment["OPL_GEMINI_APP_HEADER_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines), !env.isEmpty {
      return URL(fileURLWithPath: NSString(string: env).expandingTildeInPath)
    }
    return homeDirectory.appendingPathComponent(".config/opl-fleet/gemini-app-header.txt")
  }

  private func safariCookiesURL() -> URL {
    homeDirectory.appendingPathComponent("Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies")
  }

  private func cookieFingerprint() -> String {
    let h = headerURL()
    if let v = try? h.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]), (v.fileSize ?? 0) > 0 {
      return "header:\(v.contentModificationDate?.timeIntervalSince1970 ?? 0):\(v.fileSize!)"
    }
    if Self.hasSilentFullDiskAccess(homeDirectory: homeDirectory),
       let v = try? safariCookiesURL().resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
       let sz = v.fileSize, sz > 0, sz <= 16 * 1024 * 1024 {
      return "safari:\(v.contentModificationDate?.timeIntervalSince1970 ?? 0):\(sz)"
    }
    return "none"
  }

  private func resolveCookieHeader() -> String? {
    if let text = (try? String(contentsOf: headerURL(), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { return text }
    guard Self.hasSilentFullDiskAccess(homeDirectory: homeDirectory),
          let v = try? safariCookiesURL().resourceValues(forKeys: [.fileSizeKey]), (v.fileSize ?? 0) <= 16 * 1024 * 1024,
          let data = try? Data(contentsOf: safariCookiesURL(), options: [.mappedIfSafe]) else { return nil }
    return Self.parseSafariBinaryCookies(data)
  }

  public static func hasSilentFullDiskAccess(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
    #if os(macOS)
    for path in ["/Library/Application Support/com.apple.TCC/TCC.db", homeDirectory.appendingPathComponent("Library/Application Support/com.apple.TCC/TCC.db").path] {
      let fd = open(path, O_RDONLY)
      if fd >= 0 { close(fd); return true }
    }
    #endif
    return false
  }

  public static func parseSafariBinaryCookies(_ data: Data, domainSuffixes: [String] = ["google.com", "gemini.google.com"], now: Date = Date()) -> String? {
    let bytes = [UInt8](data)
    guard bytes.count >= 8, bytes[0] == 0x63, bytes[1] == 0x6F, bytes[2] == 0x6F, bytes[3] == 0x6B else { return nil }
    func u32BE(_ o: Int) -> Int? { guard o >= 0, o + 4 <= bytes.count else { return nil }; return Int((UInt32(bytes[o]) << 24) | (UInt32(bytes[o+1]) << 16) | (UInt32(bytes[o+2]) << 8) | UInt32(bytes[o+3])) }
    func u32LE(_ o: Int) -> Int? { guard o >= 0, o + 4 <= bytes.count else { return nil }; return Int(UInt32(bytes[o]) | (UInt32(bytes[o+1]) << 8) | (UInt32(bytes[o+2]) << 16) | (UInt32(bytes[o+3]) << 24)) }
    func f64LE(_ o: Int) -> Double? {
      guard o >= 0, o + 8 <= bytes.count else { return nil }
      var raw: UInt64 = 0; for i in 0..<8 { raw |= UInt64(bytes[o+i]) << (8 * i) }
      return Double(bitPattern: raw)
    }
    func cStr(_ s: Int, _ lim: Int) -> String? {
      guard s >= 0, s < lim, lim <= bytes.count else { return nil }
      var e = s; while e < lim && bytes[e] != 0 { e += 1 }
      return String(bytes: bytes[s..<e], encoding: .utf8)
    }
    guard let numPages = u32BE(4), numPages > 0, numPages <= 4096, 8 + numPages * 4 <= bytes.count else { return nil }
    let allowed = Set(domainSuffixes.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) }.filter { !$0.isEmpty })
    guard !allowed.isEmpty else { return nil }
    let macEpoch = 978_307_200.0, nowUnix = now.timeIntervalSince1970
    var order: [String] = [], selected: [String: (score: Int, created: Double, val: String)] = [:], cursor = 8 + numPages * 4
    for p in 0..<numPages {
      guard let pageSize = u32BE(8 + p * 4) else { return nil }
      let ps = cursor, pe = ps + pageSize; cursor = pe
      guard pageSize >= 8, pe <= bytes.count, let count = u32LE(ps + 4), count <= 8192, 8 + count * 4 <= pageSize else { continue }
      for c in 0..<count {
        guard let rel = u32LE(ps + 8 + c * 4) else { continue }
        let co = ps + rel; guard co >= ps, co + 56 <= pe else { continue }
        let recLen = u32LE(co) ?? 0
        let ce = (recLen >= 56 && co + recLen <= pe) ? co + recLen : pe
        if let exp = f64LE(co + 40), exp.isFinite, exp > 0, exp + macEpoch < nowUnix { continue }
        let cre = f64LE(co + 48).flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0
        guard let ru = u32LE(co+16), let rn = u32LE(co+20), let rp = u32LE(co+24), let rv = u32LE(co+28),
              let dom = cStr(co+ru, ce)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")),
              allowed.contains(dom) else { continue }
        let cpath = (rp >= 56 && co + rp < ce) ? (cStr(co+rp, ce) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) : ""
        if !cpath.isEmpty && cpath != "/" && !cpath.hasPrefix("/_") && !cpath.hasPrefix("/usage") { continue }
        guard let name = cStr(co+rn, ce)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
              let val = cStr(co+rv, ce), !name.contains(where: { "\r\n;=".contains($0) }), !val.contains(where: { "\r\n;".contains($0) }) else { continue }
        if let prev = selected[name] { if dom.count > prev.score || (dom.count == prev.score && cre >= prev.created) { selected[name] = (dom.count, cre, val) } }
        else { order.append(name); selected[name] = (dom.count, cre, val) }
      }
    }
    guard selected["__Secure-1PSID"] != nil || selected["SID"] != nil else { return nil }
    return order.compactMap { n in selected[n].map { "\(n)=\($0.val)" } }.joined(separator: "; ")
  }

  private static func extractGraphQLChunks(from text: String) -> [[String: Any]] {
    var cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if cleaned.hasPrefix(")]}'") { cleaned = String(cleaned.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines) }
    guard !cleaned.isEmpty else { return [] }
    var values: [Any] = []
    if let single = try? JSONSerialization.jsonObject(with: Data(cleaned.utf8)) { values.append(single) }
    else {
      let chars = Array(cleaned.components(separatedBy: .newlines).map { let t = $0.trimmingCharacters(in: .whitespaces); return t.hasPrefix(")]}'") ? String(t.dropFirst(4)) : $0 }.joined(separator: "\n"))
      var i = 0
      while i < chars.count {
        guard chars[i] == "{" || chars[i] == "[" else { i += 1; continue }
        var depth = 0, inStr = false, esc = false, endIdx: Int?
        for j in i..<chars.count {
          let c = chars[j]
          if inStr { if esc { esc = false } else if c == "\\" { esc = true } else if c == "\"" { inStr = false }; continue }
          if c == "\"" { inStr = true } else if c == "{" || c == "[" { depth += 1 } else if c == "}" || c == "]" { depth -= 1; if depth == 0 { endIdx = j + 1; break } }
        }
        guard let endIdx else { break }
        if let parsed = try? JSONSerialization.jsonObject(with: Data(String(chars[i..<endIdx]).utf8)) { values.append(parsed); i = endIdx } else { i += 1 }
      }
    }
    var chunks: [[String: Any]] = []
    func push(_ raw: Any) {
      guard let d = raw as? [String: Any] else { return }
      chunks.append(d); if let inc = d["incremental"] as? [[String: Any]] { chunks += inc }
    }
    for v in values { if let arr = v as? [Any] { arr.forEach(push) } else { push(v) } }
    return chunks
  }

  public static func parseGraphQLResponseData(_ data: Data, pluginID: String = "gemini-web", now: Date = Date()) -> GraphQLParseOutcome {
    guard let text = String(data: data, encoding: .utf8) else { return .invalid }
    let chunks = extractGraphQLChunks(from: text)
    let viewerChunks = chunks.filter { ($0["data"] as? [String: Any])?.keys.contains("viewer") == true }
    let hasDeferred = chunks.contains { ($0["path"] as? [Any])?.first as? String == "viewer" }
    guard !chunks.isEmpty, !viewerChunks.isEmpty || hasDeferred else { return .invalid }
    var viewers: [[String: Any]] = []
    for vc in viewerChunks {
      guard let d = vc["data"] as? [String: Any] else { continue }
      if d["viewer"] is NSNull { return .signedOut }
      guard let v = d["viewer"] as? [String: Any] else { return .invalid }
      viewers.append(v)
    }
    var pools: [[String: Any]] = []
    for chunk in chunks {
      if let d = chunk["data"] as? [String: Any] {
        SidecarDirectoryQuotaPlugin.collectGeminiUsagePools(from: d, into: &pools)
        if let path = chunk["path"] as? [Any], path.contains(where: { ($0 as? String) == "getUsageInfo" }), let direct = d["pools"] as? [[String: Any]] { pools += direct }
      }
    }
    if let snap = SidecarDirectoryQuotaPlugin.parseGeminiAppPoolArray(pools, pluginID: pluginID, observedAt: now, now: now) { return .ok(snap) }
    let usageErrors = chunks.flatMap { ($0["errors"] as? [[String: Any]]) ?? [] }.filter { ($0["path"] as? [Any])?.contains(where: { ($0 as? String) == "getUsageInfo" }) == true }
    if !usageErrors.isEmpty && usageErrors.allSatisfy({ let code = (($0["extensions"] as? [String: Any])?["status"] as? [String: Any])?["code"] as? NSNumber; return code?.intValue == 7 || code?.intValue == 16 }) { return .retryNextAccount }
    if !viewers.isEmpty && viewers.allSatisfy({ $0.keys.contains("if_can_see_usage_limits") && $0["if_can_see_usage_limits"] is NSNull && $0["rpcs"] == nil }) { return .retryNextAccount }
    return .invalid
  }

  private static func fetchUsageGraphQL(prefix: String, cookieHeader: String) -> (statusCode: Int, location: String?, body: Data)? {
    #if os(macOS)
    var c = URLComponents()
    c.scheme = "https"; c.host = "gemini.google.com"
    c.path = "\(prefix)/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery"
    c.queryItems = [URLQueryItem(name: "query_signature", value: querySignature), URLQueryItem(name: "variables", value: queryVariablesJSON)]
    guard let url = c.url else { return nil }
    var req = URLRequest(url: url, timeoutInterval: 8.0)
    req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
    req.setValue("application/json", forHTTPHeaderField: "Accept")
    req.setValue("https://gemini.google.com", forHTTPHeaderField: "Origin")
    req.setValue("https://gemini.google.com/usage", forHTTPHeaderField: "Referer")
    req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
    return syncHTTPFetch(request: req, timeout: 8.0, delegate: NoRedirectSessionDelegate(), maxBytes: 2_097_152)
    #else
    return nil
    #endif
  }
}

// MARK: - 4. OPL Sidecar Fuel Plugin Directory

public struct SidecarDirectoryQuotaPlugin: FuelQuotaPlugin {
  public let pluginID = "opl-fuel-sidecar"
  public let supportedProviderIDs: Set<String> = [FuelProviderID.codex, FuelProviderID.antigravity, FuelProviderID.geminiApp, FuelProviderID.claude]
  public let directoryURL: URL
  public let snapshotTTL: TimeInterval

  public init(directoryURL: URL, snapshotTTL: TimeInterval = 45 * 60) {
    self.directoryURL = directoryURL; self.snapshotTTL = max(60, snapshotTTL)
  }

  public static func defaultDirectoryURL(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser, environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
    if let raw = environment["OPL_FLEET_FUEL_PLUGIN_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
      return URL(fileURLWithPath: NSString(string: raw).expandingTildeInPath, isDirectory: true)
    }
    return homeDirectory.appendingPathComponent(".local/state/opl-fleet/fuel-plugins", isDirectory: true)
  }

  public func fetchQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot? { loadSidecar(providerID, maxAge: snapshotTTL, isStale: false, now: now) }
  public func fetchStaleQuota(for providerID: String, now: Date) -> FuelQuotaPluginSnapshot? { loadSidecar(providerID, maxAge: max(snapshotTTL, maxStaleSnapshotAgeSeconds), isStale: true, now: now) }

  private func loadSidecar(_ providerID: String, maxAge: TimeInterval, isStale: Bool, now: Date) -> FuelQuotaPluginSnapshot? {
    guard supportedProviderIDs.contains(providerID) else { return nil }
    for name in (providerID == FuelProviderID.geminiApp ? ["gemini_app.json", "gemini-app.json"] : ["\(providerID).json"]) {
      let url = directoryURL.appendingPathComponent(name)
      guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]), data.count <= 524_288,
            let snap = Self.parseSidecarData(data, for: providerID, pluginID: pluginID, snapshotTTL: maxAge, now: now) else { continue }
      if isStale { if snap.hasAllWindowsExpired(at: now) { continue }; return snap.withStaleState(isStale: true, now: now) }
      return snap
    }
    return nil
  }

  public static func parseSidecarData(_ data: Data, for providerID: String, pluginID: String = "opl-fuel-sidecar", snapshotTTL: TimeInterval = 45 * 60, now: Date = Date()) -> FuelQuotaPluginSnapshot? {
    guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], CodexBarQuotaPlugin.hasNoProviderError(root) else { return nil }
    let ts = AntigravityLocalServerQuotaPlugin.parseTimestamp(root["updatedAt"] ?? root["generatedAt"])
    if let ts, now.timeIntervalSince(ts) > snapshotTTL { return nil }
    if let direct = CodexBarQuotaPlugin.parseWindowPair(root, pluginID: pluginID, observedAt: ts, now: now) { return direct }
    if providerID == FuelProviderID.geminiApp { return parseGeminiAppPools(root, pluginID: pluginID, observedAt: ts, now: now) }
    if providerID == FuelProviderID.antigravity { return AntigravityLocalServerQuotaPlugin.parseQuotaResponseData(data, pluginID: pluginID, now: now) }
    if providerID == FuelProviderID.codex { return CodexOAuthQuotaPlugin.parseUsageResponseData(data, pluginID: pluginID, now: now) }
    return nil
  }

  fileprivate static func collectGeminiUsagePools(from node: [String: Any], into sink: inout [[String: Any]], depth: Int = 0) {
    guard depth <= 8 else { return }
    if let pools = (node["getUsageInfo"] as? [String: Any])?["pools"] as? [[String: Any]] { sink += pools }
    for (k, v) in node where k != "pools" && k != "errors" {
      if let child = v as? [String: Any] { collectGeminiUsagePools(from: child, into: &sink, depth: depth + 1) }
    }
  }

  public static func parseGeminiAppPools(_ root: [String: Any], pluginID: String = "opl-fuel-sidecar", observedAt: Date? = nil, now: Date = Date()) -> FuelQuotaPluginSnapshot? {
    var collected = (root["pools"] as? [[String: Any]]) ?? []
    collectGeminiUsagePools(from: root, into: &collected)
    for chunk in (root["incremental"] as? [[String: Any]]) ?? [] { collectGeminiUsagePools(from: chunk, into: &collected) }
    return parseGeminiAppPoolArray(collected, pluginID: pluginID, observedAt: observedAt, now: now)
  }

  fileprivate static func parseGeminiAppPoolArray(_ pools: [[String: Any]], pluginID: String, observedAt: Date?, now: Date) -> FuelQuotaPluginSnapshot? {
    var p: SubscriptionRateWindow?, s: SubscriptionRateWindow?
    for pool in pools {
      let type = (firstDictString(pool, keys: ["poolType", "pool_type", "budgetPoolType", "budget_pool_type", "type"]) ?? "").uppercased()
      let directPct = firstDictDouble(pool, keys: ["usedPercent", "used_percent"])
      let fracRaw = firstDictDouble(pool, keys: ["percentageUsed", "pct_used"])
      let fracPct: Double? = fracRaw.map { value in
        (value > 0 && value <= 1) ? value * 100 : value
      }
      guard let used = directPct ?? fracPct, used.isFinite else { continue }
      let gxu = pool["gxu"] as? [String: Any]
      let resetRaw = firstDictValue(gxu, keys: ["windowRefreshesAt", "window_refreshes_at"])
        ?? firstDictValue(pool, keys: ["windowRefreshesAt", "window_refreshes_at", "resetsAt", "resets_at"])
      let resetsAt = AntigravityLocalServerQuotaPlugin.parseTimestamp(resetRaw)
      if p == nil && (type.contains("GXU_FIVE_HOURLY") || type.contains("5H")) { p = makeRateWindow(label: "5h 会话窗口", usedPercent: used, resetsAt: resetsAt, now: now) }
      else if s == nil && (type.contains("GXU_WEEKLY") || type.contains("WEEKLY")) { s = makeRateWindow(label: "7d 周限额", usedPercent: used, resetsAt: resetsAt, now: now) }
    }
    return (p != nil || s != nil) ? FuelQuotaPluginSnapshot(pluginID: pluginID, primaryWindow: p, secondaryWindow: s, observedAt: observedAt) : nil
  }
}

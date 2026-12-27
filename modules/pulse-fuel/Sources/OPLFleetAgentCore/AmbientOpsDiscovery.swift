@preconcurrency import Darwin
@preconcurrency import Foundation

public struct AmbientOpsService: Equatable, Sendable {
  public let instanceID: String
  public let name: String
  public let endpoint: URL
  public let displayPath: String
  public let supportsPairing: Bool

  public init(
    instanceID: String,
    name: String,
    endpoint: URL,
    displayPath: String,
    supportsPairing: Bool = false
  ) {
    self.instanceID = instanceID
    self.name = name
    self.endpoint = endpoint
    self.displayPath = displayPath
    self.supportsPairing = supportsPairing
  }
}

enum AmbientOpsEndpointKind: Int, Comparable {
  case ipv4Literal = 0
  case hostname = 1
  case ipv6Literal = 2

  static func < (lhs: Self, rhs: Self) -> Bool {
    lhs.rawValue < rhs.rawValue
  }

  static func classify(_ url: URL) -> Self {
    guard let rawHost = url.host?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
      !rawHost.isEmpty
    else {
      return .hostname
    }
    var addr4 = in_addr()
    if rawHost.withCString({ inet_pton(AF_INET, $0, &addr4) }) == 1 {
      return .ipv4Literal
    }
    var addr6 = in6_addr()
    if rawHost.withCString({ inet_pton(AF_INET6, $0, &addr6) }) == 1 {
      return .ipv6Literal
    }
    return .hostname
  }
}

public enum AmbientOpsDiscoveryContract {
  public static let serviceType = "_ambient-ops._tcp."
  public static let domain = "local."
  public static let protocolVersion = "1"
  public static let defaultDisplayPath = "/display/overview"

  public static func service(
    serviceName: String,
    hostName: String?,
    port: Int,
    txtRecordData: Data?
  ) -> AmbientOpsService? {
    guard
      let hostName = hostName?.trimmingCharacters(in: CharacterSet(charactersIn: ".")),
      !hostName.isEmpty,
      port > 0
    else { return nil }

    guard
      let metadata = parseServiceMetadata(serviceName: serviceName, txtRecordData: txtRecordData),
      let endpoint = buildHTTPURL(host: hostName, port: port, isIPv6Literal: false)
    else { return nil }

    return AmbientOpsService(
      instanceID: metadata.instanceID,
      name: metadata.name,
      endpoint: endpoint,
      displayPath: metadata.displayPath,
      supportsPairing: metadata.supportsPairing
    )
  }

  public static func services(
    serviceName: String,
    hostName: String?,
    port: Int,
    txtRecordData: Data?,
    addressData: [Data]?
  ) -> [AmbientOpsService] {
    guard port > 0,
      let metadata = parseServiceMetadata(serviceName: serviceName, txtRecordData: txtRecordData)
    else { return [] }

    let extracted = extractResolvedSocketLiterals(from: addressData ?? [])
    var candidateURLs: [URL] = []
    var seen = Set<URL>()

    func appendURL(_ url: URL?) {
      guard let url, seen.insert(url).inserted else { return }
      candidateURLs.append(url)
    }

    for ipv4 in extracted.ipv4 {
      appendURL(buildHTTPURL(host: ipv4, port: port, isIPv6Literal: false))
    }
    if let cleanedHost = hostName?.trimmingCharacters(in: CharacterSet(charactersIn: ".")),
      !cleanedHost.isEmpty
    {
      appendURL(buildHTTPURL(host: cleanedHost, port: port, isIPv6Literal: false))
    }
    for ipv6 in extracted.ipv6 {
      appendURL(buildHTTPURL(host: ipv6, port: port, isIPv6Literal: true))
    }

    return candidateURLs.map { endpoint in
      AmbientOpsService(
        instanceID: metadata.instanceID,
        name: metadata.name,
        endpoint: endpoint,
        displayPath: metadata.displayPath,
        supportsPairing: metadata.supportsPairing
      )
    }
  }

  public static func extractResolvedSocketLiterals(
    from addressData: [Data]
  ) -> (ipv4: [String], ipv6: [String]) {
    var ipv4List: [String] = []
    var ipv6List: [String] = []
    var seenV4 = Set<String>()
    var seenV6 = Set<String>()

    func recordIPv4(_ networkOrderAddr: in_addr) {
      let hostOrder = UInt32(bigEndian: networkOrderAddr.s_addr)
      // Reject 0.0.0.0, 255.255.255.255, loopback 127.0.0.0/8, and multicast 224.0.0.0/4.
      guard hostOrder != 0,
        hostOrder != 0xFFFF_FFFF,
        (hostOrder >> 24) != 127,
        (hostOrder & 0xF000_0000) != 0xE000_0000
      else { return }
      var copy = networkOrderAddr
      var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
      guard inet_ntop(AF_INET, &copy, &buffer, socklen_t(buffer.count)) != nil else { return }
      let length = buffer.prefix { $0 != 0 }.count
      let text = String(decoding: buffer.prefix(length).map { UInt8(bitPattern: $0) }, as: UTF8.self)
      if !text.isEmpty, seenV4.insert(text).inserted {
        ipv4List.append(text)
      }
    }

    for raw in addressData {
      guard raw.count >= MemoryLayout<sockaddr>.size else { continue }
      let family = raw.withUnsafeBytes { ptr in
        Int32(ptr.loadUnaligned(as: sockaddr.self).sa_family)
      }
      if family == AF_INET, raw.count >= MemoryLayout<sockaddr_in>.size {
        let sin = raw.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in.self) }
        recordIPv4(sin.sin_addr)
      } else if family == AF_INET6, raw.count >= MemoryLayout<sockaddr_in6>.size {
        let sin6 = raw.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in6.self) }
        let bytes = withUnsafeBytes(of: sin6.sin6_addr) { Array($0) }
        guard bytes.count == 16 else { continue }
        if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff {
          var v4 = in_addr()
          withUnsafeMutableBytes(of: &v4.s_addr) { dst in
            dst.copyBytes(from: bytes[12..<16])
          }
          recordIPv4(v4)
          continue
        }
        let isUnspecified = bytes.allSatisfy { $0 == 0 }
        let isLoopback = bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1
        let isLinkLocal = bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80
        let isMulticast = bytes[0] == 0xff
        guard !isUnspecified, !isLoopback, !isLinkLocal, !isMulticast else { continue }
        var copy = sin6.sin6_addr
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &copy, &buffer, socklen_t(buffer.count)) != nil else { continue }
        let length = buffer.prefix { $0 != 0 }.count
        let text = String(decoding: buffer.prefix(length).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        if !text.isEmpty, seenV6.insert(text).inserted {
          ipv6List.append(text)
        }
      }
    }

    return (ipv4List, ipv6List)
  }

  private static func buildHTTPURL(host: String, port: Int, isIPv6Literal: Bool) -> URL? {
    if isIPv6Literal {
      let clean = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
      guard !clean.isEmpty else { return nil }
      return URL(string: "http://[\(clean)]:\(port)")
    }
    var components = URLComponents()
    components.scheme = "http"
    components.host = host
    components.port = port
    return components.url
  }

  private static func parseServiceMetadata(
    serviceName: String,
    txtRecordData: Data?
  ) -> (instanceID: String, name: String, displayPath: String, supportsPairing: Bool)? {
    let txt = txtDictionary(txtRecordData)
    guard txt["protocol"] == protocolVersion else { return nil }
    let instanceID =
      normalizedInstanceID(txt["id"])
      ?? normalizedInstanceID(serviceName)
      ?? String(serviceName.lowercased().prefix(80))
    return (
      instanceID: instanceID,
      name: String((txt["name"] ?? serviceName).prefix(80)),
      displayPath: normalizedPath(txt["path"]),
      supportsPairing: txt["pairing"] == "1"
    )
  }

  public static func txtDictionary(_ data: Data?) -> [String: String] {
    guard let data else { return [:] }
    return NetService.dictionary(fromTXTRecord: data).reduce(into: [:]) {
      result, entry in
      guard let value = String(data: entry.value, encoding: .utf8) else { return }
      result[entry.key] = value
    }
  }

  public static func normalizedPath(_ value: String?) -> String {
    guard let value else { return defaultDisplayPath }
    let path = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard path.hasPrefix("/"), path.count <= 160 else {
      return defaultDisplayPath
    }
    return path
  }

  private static func normalizedInstanceID(_ value: String?) -> String? {
    guard let value else { return nil }
    let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard
      normalized.range(
        of: #"^[a-z0-9][a-z0-9._-]{0,79}$"#,
        options: .regularExpression
      ) != nil
    else { return nil }
    return normalized
  }
}

public struct AmbientOpsServiceSelector: Sendable {
  private let preferredInstanceID: String?
  private var failedEndpoints: Set<URL> = []

  public init(preferredInstanceID: String?) {
    self.preferredInstanceID =
      preferredInstanceID?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
  }

  public func select(from services: [AmbientOpsService]) -> AmbientOpsService? {
    services
      .filter { !failedEndpoints.contains($0.endpoint) }
      .sorted(by: isOrderedBefore)
      .first
  }

  public mutating func recordPushFailure(for service: AmbientOpsService) {
    failedEndpoints.insert(service.endpoint)
  }

  public mutating func resetFailures() {
    failedEndpoints.removeAll()
  }

  private func isOrderedBefore(_ lhs: AmbientOpsService, _ rhs: AmbientOpsService) -> Bool {
    let lhsPreferred = lhs.instanceID == preferredInstanceID
    let rhsPreferred = rhs.instanceID == preferredInstanceID
    if lhsPreferred != rhsPreferred {
      return lhsPreferred
    }
    if lhs.instanceID != rhs.instanceID {
      return lhs.instanceID < rhs.instanceID
    }
    let lhsKind = AmbientOpsEndpointKind.classify(lhs.endpoint)
    let rhsKind = AmbientOpsEndpointKind.classify(rhs.endpoint)
    if lhsKind != rhsKind {
      return lhsKind < rhsKind
    }
    return lhs.endpoint.absoluteString < rhs.endpoint.absoluteString
  }
}

@MainActor
public final class AmbientOpsDiscovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
  public var onServiceResolved: ((AmbientOpsService) -> Void)?
  public var onStatusChanged: ((String) -> Void)?

  private let browser = NetServiceBrowser()
  private var services: [NetService] = []
  private var resolvedServices: [URL: AmbientOpsService] = [:]
  private var selector = AmbientOpsServiceSelector(preferredInstanceID: nil)
  private var selectedService: AmbientOpsService?
  public private(set) var isRunning = false

  public override init() {
    super.init()
    browser.delegate = self
  }

  public func start(preferredInstanceID: String?) {
    guard !isRunning else { return }
    selector = AmbientOpsServiceSelector(preferredInstanceID: preferredInstanceID)
    resolvedServices.removeAll()
    selectedService = nil
    isRunning = true
    onStatusChanged?("正在查找局域网服务")
    browser.searchForServices(
      ofType: AmbientOpsDiscoveryContract.serviceType,
      inDomain: AmbientOpsDiscoveryContract.domain
    )
  }

  public func stop() {
    guard isRunning else { return }
    browser.stop()
    for service in services {
      service.stop()
    }
    services.removeAll()
    resolvedServices.removeAll()
    selectedService = nil
    isRunning = false
  }

  @discardableResult
  public func recordPushFailure(for service: AmbientOpsService) -> AmbientOpsService? {
    selector.recordPushFailure(for: service)
    if selectedService == service {
      selectedService = nil
    }
    return selectResolvedService()
  }

  @discardableResult
  public func retryFailedEndpoints() -> AmbientOpsService? {
    selector.resetFailures()
    selectedService = nil
    return selectResolvedService()
  }

  public func resetPushFailures() {
    selector.resetFailures()
  }

  nonisolated public func netServiceBrowserWillSearch(_ browser: NetServiceBrowser) {}

  nonisolated public func netServiceBrowser(
    _ browser: NetServiceBrowser,
    didFind service: NetService,
    moreComing: Bool
  ) {
    let box = AmbientOpsNetServiceBox(service)
    Task { @MainActor [weak self, box] in
      guard let self else { return }
      services.append(box.value)
      box.value.delegate = self
      box.value.resolve(withTimeout: 3)
    }
  }

  nonisolated public func netServiceBrowser(
    _ browser: NetServiceBrowser,
    didRemove service: NetService,
    moreComing: Bool
  ) {
    let box = AmbientOpsNetServiceBox(service)
    Task { @MainActor [weak self, box] in
      self?.services.removeAll { $0 == box.value }
    }
  }

  nonisolated public func netServiceBrowser(
    _ browser: NetServiceBrowser,
    didNotSearch errorDict: [String: NSNumber]
  ) {
    Task { @MainActor [weak self] in
      self?.isRunning = false
      self?.onStatusChanged?("自动发现不可用")
    }
  }

  nonisolated public func netServiceDidResolveAddress(_ sender: NetService) {
    let box = AmbientOpsNetServiceBox(sender)
    Task { @MainActor [weak self, box] in
      self?.handleResolved(box.value)
    }
  }

  nonisolated public func netService(
    _ sender: NetService,
    didNotResolve errorDict: [String: NSNumber]
  ) {
    let box = AmbientOpsNetServiceBox(sender)
    Task { @MainActor [weak self, box] in
      self?.services.removeAll { $0 == box.value }
    }
  }

  private func handleResolved(_ service: NetService) {
    services.removeAll { $0 == service }
    let candidates = AmbientOpsDiscoveryContract.services(
      serviceName: service.name,
      hostName: service.hostName,
      port: service.port,
      txtRecordData: service.txtRecordData(),
      addressData: service.addresses
    )
    guard !candidates.isEmpty else { return }
    for candidate in candidates {
      resolvedServices[candidate.endpoint] = candidate
    }
    _ = selectResolvedService()
  }

  @discardableResult
  private func selectResolvedService() -> AmbientOpsService? {
    guard
      let selected = selector.select(from: Array(resolvedServices.values)),
      selected != selectedService
    else { return selectedService }
    selectedService = selected
    onServiceResolved?(selected)
    return selected
  }
}

private final class AmbientOpsNetServiceBox: @unchecked Sendable {
  let value: NetService

  init(_ value: NetService) {
    self.value = value
  }
}

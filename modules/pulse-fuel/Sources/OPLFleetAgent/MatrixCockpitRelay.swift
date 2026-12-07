import Foundation
import OPLFleetAgentCore

@MainActor
final class MatrixCockpitRelay {
  private struct Target: Equatable {
    let endpoint: URL
    let identity: AmbientOpsMachineIdentity
    let bearerToken: String?
    let deviceKeyRaw: Data?
  }

  private struct HostMatrixConfig {
    let url: URL
    let token: String
  }

  private var target: Target?
  private var streamTask: Task<Void, Never>?
  private var flushTask: Task<Void, Never>?
  private var pendingEvents: [Data] = []
  private var hasEmittedNonEmptySnapshot = false
  private var uploadFailureCount = 0
  private var uploadBackoffUntil: Date = .distantPast

  private static let maxBatchEvents = 32
  private static let maxBatchBytes = 64 * 1024
  private static let flushDelayNs: UInt64 = 250_000_000

  func configure(
    endpoint: URL,
    identity: AmbientOpsMachineIdentity,
    bearerToken: String?,
    deviceKey: AmbientOpsDeviceKey?
  ) {
    let next = Target(
      endpoint: endpoint,
      identity: identity,
      bearerToken: bearerToken,
      deviceKeyRaw: deviceKey?.rawRepresentation
    )
    if next == target, streamTask != nil {
      return
    }
    let endpointChanged = target?.endpoint != endpoint || target?.identity.machineID != identity.machineID
    target = next
    if endpointChanged {
      uploadFailureCount = 0
      uploadBackoffUntil = .distantPast
    }
    if streamTask == nil {
      startStreamLoop()
    }
  }

  func stop() {
    target = nil
    streamTask?.cancel()
    streamTask = nil
    flushTask?.cancel()
    flushTask = nil
    pendingEvents.removeAll(keepingCapacity: false)
    hasEmittedNonEmptySnapshot = false
  }

  private func startStreamLoop() {
    streamTask?.cancel()
    streamTask = Task { [weak self] in
      var reconnectAttempts = 0
      while !Task.isCancelled {
        guard let self else { return }
        guard self.target != nil else { return }
        guard let hostConfig = Self.readLocalHostMatrixConfig() else {
          try? await Task.sleep(nanoseconds: 5_000_000_000)
          continue
        }

        do {
          try await self.consumeHostSse(config: hostConfig)
          reconnectAttempts = 0
        } catch is CancellationError {
          return
        } catch {
          reconnectAttempts += 1
        }

        if Task.isCancelled { return }
        let backoffSec = min(30, 2 * max(1, min(reconnectAttempts, 8)))
        try? await Task.sleep(nanoseconds: UInt64(backoffSec) * 1_000_000_000)
      }
    }
  }

  private func consumeHostSse(config: HostMatrixConfig) async throws {
    var request = URLRequest(url: config.url, cachePolicy: .reloadIgnoringLocalCacheData)
    request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
    request.timeoutInterval = 300

    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 300
    configuration.timeoutIntervalForResource = 0
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }

    let (bytes, response) = try await session.bytes(for: request)
    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
      throw URLError(.badServerResponse)
    }

    for try await line in bytes.lines {
      if Task.isCancelled { break }
      guard line.hasPrefix("data:") else { continue }
      let payloadString = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
      guard !payloadString.isEmpty, let jsonData = payloadString.data(using: .utf8) else { continue }
      handleHostEvent(jsonData)
    }
  }

  private func handleHostEvent(_ data: Data) {
    guard
      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let eventType = obj["type"] as? String
    else { return }

    switch eventType {
    case "snapshot":
      let panes = (obj["panes"] as? [[String: Any]]) ?? []
      if panes.isEmpty && !hasEmittedNonEmptySnapshot {
        return
      }
      hasEmittedNonEmptySnapshot = !panes.isEmpty
    case "pane_upsert", "pane_chunk", "pane_remove":
      if eventType == "pane_upsert" || eventType == "pane_chunk" {
        hasEmittedNonEmptySnapshot = true
      }
    default:
      return
    }

    if pendingEvents.count >= Self.maxBatchEvents {
      pendingEvents.removeFirst()
    }
    pendingEvents.append(data)
    scheduleFlush()
  }

  private func scheduleFlush() {
    guard flushTask == nil else { return }
    flushTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: Self.flushDelayNs)
      guard let self else { return }
      self.flushTask = nil
      await self.flushPendingEvents()
    }
  }

  private func flushPendingEvents() async {
    guard !pendingEvents.isEmpty, let currentTarget = target else {
      pendingEvents.removeAll(keepingCapacity: false)
      return
    }
    if Date() < uploadBackoffUntil {
      if pendingEvents.count > Self.maxBatchEvents {
        pendingEvents.removeFirst(pendingEvents.count - Self.maxBatchEvents)
      }
      return
    }

    var batch: [Data] = []
    var totalBytes = 16
    while !pendingEvents.isEmpty && batch.count < Self.maxBatchEvents {
      let next = pendingEvents[0]
      if !batch.isEmpty && totalBytes + next.count + 1 > Self.maxBatchBytes {
        break
      }
      batch.append(pendingEvents.removeFirst())
      totalBytes += next.count + 1
    }
    guard !batch.isEmpty else { return }

    var body = Data("{\"events\":[".utf8)
    for (idx, item) in batch.enumerated() {
      if idx > 0 { body.append(0x2c) }
      body.append(item)
    }
    body.append(contentsOf: "]}".utf8)

    do {
      let request = try Self.makeGatewayRequest(target: currentTarget, body: body)
      let (respData, response) = try await URLSession.shared.data(for: request)
      guard let http = response as? HTTPURLResponse else {
        throw URLError(.badServerResponse)
      }
      if http.statusCode == 404 {
        // Older Cockpit Gateway without /api/v1/agents/:id/matrix: back off quietly
        uploadFailureCount = max(uploadFailureCount + 1, 4)
        uploadBackoffUntil = Date().addingTimeInterval(60)
        return
      }
      if !(200..<300).contains(http.statusCode) {
        uploadFailureCount += 1
        let delay = min(60.0, 5.0 * Double(1 << min(uploadFailureCount - 1, 3)))
        uploadBackoffUntil = Date().addingTimeInterval(delay)
        return
      }
      if
        let decoded = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
        (decoded["disabled"] as? Bool) == true
      {
        // Back off quietly for 60s when Gateway disables live stream; auto-recovers when re-enabled
        pendingEvents.removeAll(keepingCapacity: false)
        uploadBackoffUntil = Date().addingTimeInterval(60)
        return
      }
      uploadFailureCount = 0
      uploadBackoffUntil = .distantPast
    } catch {
      uploadFailureCount += 1
      let delay = min(60.0, 5.0 * Double(1 << min(uploadFailureCount - 1, 3)))
      uploadBackoffUntil = Date().addingTimeInterval(delay)
    }

    if !pendingEvents.isEmpty && Date() >= uploadBackoffUntil {
      scheduleFlush()
    }
  }

  private static func makeGatewayRequest(target: Target, body: Data) throws -> URLRequest {
    if let bearerToken = target.bearerToken {
      let req = try AmbientOpsPushRequest(
        endpoint: target.endpoint,
        token: bearerToken,
        identity: target.identity
      )
      return req.matrixEventsRequest(body: body)
    }
    if let rawKey = target.deviceKeyRaw {
      let key = try AmbientOpsDeviceKey(rawRepresentation: rawKey)
      let signed = try AmbientOpsSignedPushRequest(
        endpoint: target.endpoint,
        deviceKey: key,
        identity: target.identity
      )
      return try signed.matrixEventsRequest(body: body)
    }
    throw AmbientOpsPushError.missingToken
  }

  private static func readLocalHostMatrixConfig() -> HostMatrixConfig? {
    let fm = FileManager.default
    let envStateDir = ProcessInfo.processInfo.environment["OPL_BRIDGE_STATE_DIR"]?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let stateDir = (envStateDir?.isEmpty == false ? envStateDir! : "/tmp/opl-gemini-companion")
    let stateURL = URL(fileURLWithPath: stateDir, isDirectory: true)

    var port = 38475
    let daemonJSON = stateURL.appendingPathComponent("daemon.json")
    if
      let metaData = try? Data(contentsOf: daemonJSON),
      let metaObj = try? JSONSerialization.jsonObject(with: metaData) as? [String: Any],
      let parsedPort = metaObj["http_port"] as? Int,
      parsedPort > 0
    {
      port = parsedPort
    }

    let tokenCandidates = [
      stateURL.appendingPathComponent("matrix-view.token"),
      fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/state/opl-fleet/host/matrix-view.token"),
    ]
    var token: String?
    for candidate in tokenCandidates {
      if
        let raw = try? String(contentsOf: candidate, encoding: .utf8)
          .trimmingCharacters(in: .whitespacesAndNewlines),
        !raw.isEmpty
      {
        token = raw
        break
      }
    }
    guard let token, let url = URL(string: "http://127.0.0.1:\(port)/matrix/events") else {
      return nil
    }
    return HostMatrixConfig(url: url, token: token)
  }
}

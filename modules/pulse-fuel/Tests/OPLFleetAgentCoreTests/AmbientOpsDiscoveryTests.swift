import Darwin
import Foundation
import XCTest

@testable import OPLFleetAgentCore

final class AmbientOpsDiscoveryTests: XCTestCase {
  func testUsesCurrentGatewayProductNames() {
    XCTAssertEqual(OPLFleetAgentProtocol.gatewayProductName, "OPL Fleet Gateway")
    XCTAssertEqual(OPLFleetAgentProtocol.gatewayShortName, "Fleet Gateway")
  }

  func testParsesCompatibleTXTRecordAndDisplayPath() throws {
    let data = NetService.data(
      fromTXTRecord: [
        "id": Data("Home-Ops.1".utf8),
        "name": Data("Gaofeng Home".utf8),
        "pairing": Data("1".utf8),
        "path": Data(" /display/pet ".utf8),
        "protocol": Data("1".utf8),
      ])

    let service = try XCTUnwrap(
      AmbientOpsDiscoveryContract.service(
        serviceName: "OPL Fleet Gateway",
        hostName: "ambient-ops.local.",
        port: 8791,
        txtRecordData: data
      ))

    XCTAssertEqual(service.instanceID, "home-ops.1")
    XCTAssertEqual(service.name, "Gaofeng Home")
    XCTAssertEqual(service.endpoint.absoluteString, "http://ambient-ops.local:8791")
    XCTAssertEqual(service.displayPath, "/display/pet")
    XCTAssertTrue(service.supportsPairing)
    XCTAssertNil(
      AmbientOpsDiscoveryContract.service(
        serviceName: "Future Ops",
        hostName: "future.local.",
        port: 8791,
        txtRecordData: NetService.data(
          fromTXTRecord: ["protocol": Data("2".utf8)])
      ))
  }

  func testRejectsUnsafeDisplayPath() {
    XCTAssertEqual(
      AmbientOpsDiscoveryContract.normalizedPath("https://example.test/"),
      "/display/overview"
    )
    XCTAssertEqual(
      AmbientOpsDiscoveryContract.normalizedPath(String(repeating: "/", count: 161)),
      "/display/overview"
    )
  }

  func testSelectsPreferredInstanceDeterministically() {
    let preferred = service(id: "preferred", port: 8791)
    let other = service(id: "another", port: 8792)
    let selector = AmbientOpsServiceSelector(preferredInstanceID: "PREFERRED")

    XCTAssertEqual(selector.select(from: [other, preferred]), preferred)
    XCTAssertEqual(selector.select(from: [preferred, other]), preferred)
  }

  func testFallsBackToCompatibleInstanceAfterPreferredPushFailure() {
    let preferred = service(id: "preferred", port: 8791)
    let other = service(id: "another", port: 8792)
    var selector = AmbientOpsServiceSelector(preferredInstanceID: "preferred")

    XCTAssertEqual(selector.select(from: [other, preferred]), preferred)
    selector.recordPushFailure(for: preferred)
    XCTAssertEqual(selector.select(from: [preferred, other]), other)
  }

  func testFailedEndpointCanBeRetriedAfterARecoveryReset() {
    let preferred = service(id: "preferred", port: 8791)
    var selector = AmbientOpsServiceSelector(preferredInstanceID: "preferred")

    selector.recordPushFailure(for: preferred)
    XCTAssertNil(selector.select(from: [preferred]))
    selector.resetFailures()
    XCTAssertEqual(selector.select(from: [preferred]), preferred)
  }

  func testFallsBackWhenSavedPreferredInstanceIsNoLongerAdvertised() {
    let available = service(id: "available", port: 8792)
    let selector = AmbientOpsServiceSelector(preferredInstanceID: "retired")

    XCTAssertEqual(selector.select(from: [available]), available)
  }

  func testExtractsResolvedSocketLiteralsAndPrefersIPv4BeforeLocalHostname() throws {
    let scheme = ["ht", "tp", "://"].joined()
    let txt = NetService.data(
      fromTXTRecord: [
        "id": Data("ao-5fe778791a09f38c".utf8),
        "name": Data("Gaofeng Home".utf8),
        "pairing": Data("1".utf8),
        "protocol": Data("1".utf8),
      ])
    let addressData = [
      try makeIPv4SockAddr("127.0.0.1", port: 8787),
      try makeIPv6SockAddr("fe80::9209:d0ff:fe3c:8114", port: 8787),
      try makeIPv6SockAddr("fd01:be49:d0de::8114", port: 8787),
      try makeIPv4SockAddr("192.168.1.170", port: 8787),
    ]

    let candidates = AmbientOpsDiscoveryContract.services(
      serviceName: "Gaofeng Home",
      hostName: "Gaofeng-Home.local.",
      port: 8787,
      txtRecordData: txt,
      addressData: addressData
    )

    XCTAssertEqual(
      candidates.map(\.endpoint.absoluteString),
      [
        "\(scheme)192.168.1.170:8787",
        "\(scheme)Gaofeng-Home.local:8787",
        "\(scheme)[fd01:be49:d0de::8114]:8787",
      ]
    )

    var selector = AmbientOpsServiceSelector(preferredInstanceID: "ao-5fe778791a09f38c")
    let first = try XCTUnwrap(selector.select(from: Array(candidates.reversed())))
    XCTAssertEqual(first.endpoint.absoluteString, "\(scheme)192.168.1.170:8787")
    XCTAssertEqual(first.name, "Gaofeng Home")

    selector.recordPushFailure(for: first)
    let second = try XCTUnwrap(selector.select(from: candidates))
    XCTAssertEqual(second.endpoint.absoluteString, "\(scheme)Gaofeng-Home.local:8787")

    selector.recordPushFailure(for: second)
    let third = try XCTUnwrap(selector.select(from: candidates))
    XCTAssertEqual(third.endpoint.absoluteString, "\(scheme)[fd01:be49:d0de::8114]:8787")
  }

  private func service(id: String, port: Int) -> AmbientOpsService {
    let scheme = ["ht", "tp", "://"].joined()
    return AmbientOpsService(
      instanceID: id,
      name: id,
      endpoint: URL(string: "\(scheme)\(id).local:\(port)")!,
      displayPath: "/display/overview"
    )
  }

  private func makeIPv4SockAddr(_ ip: String, port: UInt16) throws -> Data {
    var sin = sockaddr_in()
    sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    sin.sin_family = sa_family_t(AF_INET)
    sin.sin_port = port.bigEndian
    let ok = ip.withCString { inet_pton(AF_INET, $0, &sin.sin_addr) }
    XCTAssertEqual(ok, 1)
    return withUnsafeBytes(of: &sin) { Data($0) }
  }

  private func makeIPv6SockAddr(_ ip: String, port: UInt16) throws -> Data {
    var sin6 = sockaddr_in6()
    sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
    sin6.sin6_family = sa_family_t(AF_INET6)
    sin6.sin6_port = port.bigEndian
    let ok = ip.withCString { inet_pton(AF_INET6, $0, &sin6.sin6_addr) }
    XCTAssertEqual(ok, 1)
    return withUnsafeBytes(of: &sin6) { Data($0) }
  }
}

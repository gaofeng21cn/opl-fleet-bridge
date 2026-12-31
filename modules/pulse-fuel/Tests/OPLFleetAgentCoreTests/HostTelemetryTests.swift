import Foundation
import Testing

@testable import OPLFleetAgentCore

@Suite("HostTelemetry CPU, Memory, and Network Sampling")
struct HostTelemetryTests {
  @Test("CPU utilization uses idle delta and clamps to [0, 100]")
  func utilizationCalculationsAndBounds() throws {
    let u40 = try #require(HostTelemetrySampler.utilizationPercent(totalDelta: 100, idleDelta: 60))
    #expect(abs(u40 - 40.0) < 0.001)

    #expect(HostTelemetrySampler.utilizationPercent(totalDelta: 0, idleDelta: 0) == nil)
    #expect(HostTelemetrySampler.utilizationPercent(totalDelta: 100, idleDelta: 101) == nil)

    let u100 = try #require(HostTelemetrySampler.utilizationPercent(totalDelta: 100, idleDelta: 0))
    let u0 = try #require(HostTelemetrySampler.utilizationPercent(totalDelta: 100, idleDelta: 100))
    #expect(abs(u100 - 100.0) < 0.001)
    #expect(abs(u0 - 0.0) < 0.001)
  }

  @Test("Network telemetry computes decimal Mbps over elapsed seconds")
  func networkTelemetryDecimalMegabits() throws {
    let sampledAt = Date(timeIntervalSince1970: 1_000)
    let telemetry = try #require(
      HostNetworkTelemetrySampler.telemetry(
        receivedDelta: 25_000_000,
        sentDelta: 2_500_000,
        elapsedSeconds: 2,
        sampledAt: sampledAt
      )
    )

    #expect(abs(telemetry.downloadMbps - 100.0) < 0.001)
    #expect(abs(telemetry.uploadMbps - 10.0) < 0.001)
    #expect(telemetry.sampledAt == sampledAt)
    #expect(
      HostNetworkTelemetrySampler.telemetry(
        receivedDelta: 1,
        sentDelta: 1,
        elapsedSeconds: 0,
        sampledAt: sampledAt
      ) == nil
    )
  }

  @Test("Memory percent clamps and samples live macOS host memory")
  func memoryPercentAndLiveSample() throws {
    #expect(HostTelemetrySampler.memoryPercent(usedBytes: 1_024, totalBytes: 0) == nil)
    let m25 = try #require(HostTelemetrySampler.memoryPercent(usedBytes: 4_000, totalBytes: 16_000))
    let m100 = try #require(HostTelemetrySampler.memoryPercent(usedBytes: 32_000, totalBytes: 16_000))
    #expect(abs(m25 - 25.0) < 0.001)
    #expect(abs(m100 - 100.0) < 0.001)

    #if os(macOS)
      let memory = try #require(HostTelemetrySampler().sampleMemoryPercent())
      #expect(memory > 0)
      #expect(memory <= 100)
    #endif
  }
}

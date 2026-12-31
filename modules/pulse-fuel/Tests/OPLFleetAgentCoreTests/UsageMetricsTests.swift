import Foundation
import Testing

@testable import OPLFleetAgentCore

@Suite("UsageMetrics Rolling Window Aggregation")
struct UsageMetricsTests {
  @Test("Rolling windows use fixed-window denominators")
  func rollingWindowsUseFixedWindowDenominators() {
    let now = Date(timeIntervalSince1970: 1_000)
    let recent = makeEvent(
      at: now.addingTimeInterval(-30), total: 600, input: 500, cached: 400, output: 100)
    let older = makeEvent(
      at: now.addingTimeInterval(-120), total: 1_500, input: 1_200, cached: 800, output: 300)

    let snapshot = UsageMetricsCalculator.snapshot(
      events: [recent, older],
      now: now,
      activeSessions: 2,
      malformedRelevantLines: 0
    )

    #expect(abs(snapshot.oneMinute.tokensPerSecond - 10.0) < 0.001)
    #expect(abs(snapshot.oneMinute.requestsPerMinute - 1.0) < 0.001)
    #expect(abs((snapshot.oneMinute.cacheRatio ?? 0) - 0.8) < 0.001)
    #expect(abs(snapshot.fiveMinutes.tokensPerSecond - 7.0) < 0.001)
    #expect(abs(snapshot.fiveMinutes.requestsPerMinute - 0.4) < 0.001)
    #expect(abs(snapshot.thirtyMinutes.tokensPerSecond - (7.0 / 6.0)) < 0.001)
    #expect(abs(snapshot.thirtyMinutes.requestsPerMinute - (1.0 / 15.0)) < 0.001)
    #expect(abs(snapshot.oneHour.tokensPerSecond - (7.0 / 12.0)) < 0.001)
    #expect(abs(snapshot.oneHour.requestsPerMinute - (1.0 / 30.0)) < 0.001)
    #expect(snapshot.activeSessions == 2)
  }

  private func makeEvent(
    at date: Date,
    total: Int64,
    input: Int64,
    cached: Int64,
    output: Int64
  ) -> UsageEvent {
    UsageEvent(
      timestamp: date,
      usage: TokenUsage(
        inputTokens: input,
        cachedInputTokens: cached,
        outputTokens: output,
        totalTokens: total
      ),
      sessionID: UUID().uuidString,
      deduplicationKey: UUID().uuidString
    )
  }
}

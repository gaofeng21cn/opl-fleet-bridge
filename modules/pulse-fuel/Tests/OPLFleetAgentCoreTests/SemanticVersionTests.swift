import Testing

@testable import OPLFleetAgentCore

@Suite("SemanticVersion Parsing and Ordering")
struct SemanticVersionTests {
  @Test("Parses bare and v-prefixed versions")
  func parsesAppAndTagVersions() {
    #expect(SemanticVersion("0.2.0") == SemanticVersion(major: 0, minor: 2, patch: 0))
    #expect(SemanticVersion("v12.34.56") == SemanticVersion(major: 12, minor: 34, patch: 56))
  }

  @Test("Compares major, minor, and patch components monotonically")
  func comparesEachVersionComponent() throws {
    let v019 = try #require(SemanticVersion("0.1.9"))
    let v020 = try #require(SemanticVersion("0.2.0"))
    let v099 = try #require(SemanticVersion("0.9.9"))
    let v100 = try #require(SemanticVersion("1.0.0"))
    #expect(v019 < v020)
    #expect(v099 < v100)
    #expect(SemanticVersion("2.3.4") == SemanticVersion("v2.3.4"))
  }

  @Test("Rejects malformed version strings", arguments: ["0.2", "release-0.2.0", "0.2.beta", "-1.2.3"])
  func rejectsMalformedVersions(raw: String) {
    #expect(SemanticVersion(raw) == nil)
  }
}

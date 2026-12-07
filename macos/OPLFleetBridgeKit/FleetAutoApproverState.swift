import Foundation

public struct FleetAutoApproverState: Codable, Equatable, Sendable {
    public let isEnabled: Bool
    public let approvalPolicy: String
    public let accessibilityTrusted: Bool
    public let approvedCount: Int
    public let lastApprovedSummary: String?

    enum CodingKeys: String, CodingKey {
        case isEnabled = "is_enabled"
        case approvalPolicy = "approval_policy"
        case accessibilityTrusted = "accessibility_trusted"
        case approvedCount = "approved_count"
        case lastApprovedSummary = "last_approved_summary"
    }

    public init(isEnabled: Bool, approvalPolicy: String, accessibilityTrusted: Bool, approvedCount: Int,
                lastApprovedSummary: String?) {
        self.isEnabled = isEnabled
        self.approvalPolicy = approvalPolicy
        self.accessibilityTrusted = accessibilityTrusted
        self.approvedCount = approvedCount
        self.lastApprovedSummary = lastApprovedSummary
    }

    public func write(to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        var summary = try JSONSerialization.jsonObject(with: JSONEncoder().encode(self)) as? [String: Any] ?? [:]
        summary["last_approved_summary"] = lastApprovedSummary.map { $0 as Any } ?? NSNull()
        summary["updated_at"] = ISO8601DateFormatter().string(from: Date())
        try JSONSerialization.data(withJSONObject: summary).write(to: url, options: .atomic)
    }
}

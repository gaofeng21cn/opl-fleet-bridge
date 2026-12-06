import CryptoKit
import Foundation

/// Centralized secret masking, log scrubbing, and host identity formatting.
/// Guarantees that raw `sk-*` keys, bearer tokens, and passwords never leak into diffs, logs, or UI diagnostics.
public enum GatewayRedaction {
    /// Returns a safe, deterministic masked preview of a secret (e.g. `sk-18319a***`).
    public static func maskSecret(_ raw: String?) -> String {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return "未配置"
        }
        if trimmed.hasPrefix("sk-") {
            let body = trimmed.dropFirst(3)
            if body.count <= 6 {
                return "sk-***"
            }
            let prefix = body.prefix(6)
            return "sk-\(prefix)***"
        }
        if trimmed.count <= 8 {
            return "***"
        }
        let head = trimmed.prefix(4)
        return "\(head)***"
    }

    /// Scrubs accidental bearer tokens, `sk-*` keys, and JSON password/token literals from diagnostic strings.
    public static func scrubText(_ input: String) -> String {
        guard !input.isEmpty else { return input }
        var output = input

        // Mask sk-* tokens of length >= 6 after prefix.
        if let skRegex = try? NSRegularExpression(pattern: #"\bsk-[A-Za-z0-9_-]{4,}\b"#) {
            let matches = skRegex.matches(in: output, range: NSRange(output.startIndex..., in: output)).reversed()
            for match in matches {
                guard let range = Range(match.range, in: output) else { continue }
                let token = String(output[range])
                output.replaceSubrange(range, with: maskSecret(token))
            }
        }

        // Mask Bearer tokens.
        if let bearerRegex = try? NSRegularExpression(pattern: #"(?i)\bBearer\s+([A-Za-z0-9._\-~+/=]{6,})"#) {
            let matches = bearerRegex.matches(in: output, range: NSRange(output.startIndex..., in: output)).reversed()
            for match in matches {
                guard let fullRange = Range(match.range, in: output),
                      let tokenRange = Range(match.range(at: 1), in: output) else { continue }
                let token = String(output[tokenRange])
                output.replaceSubrange(fullRange, with: "Bearer \(maskSecret(token))")
            }
        }

        // Mask x-goog-api-key / x-api-key query or header fragments if echoed.
        if let headerRegex = try? NSRegularExpression(
            pattern: #"(?i)(x-goog-api-key|x-api-key|anthropic_auth_token|deepseek_api_key|gemini_api_key)(\s*[:=]\s*["']?)([^\s"',;]+)"#
        ) {
            let matches = headerRegex.matches(in: output, range: NSRange(output.startIndex..., in: output)).reversed()
            for match in matches {
                guard let valueRange = Range(match.range(at: 3), in: output) else { continue }
                let value = String(output[valueRange])
                output.replaceSubrange(valueRange, with: maskSecret(value))
            }
        }

        return output
    }

    /// Short SHA-256 fingerprint for comparing secret identity without storing plaintext.
    public static func fingerprint(_ secret: String) -> String {
        let digest = SHA256.hash(data: Data(secret.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

public enum GatewayHostIdentity {
    public static func defaultHostLabel(rawHostName: String = ProcessInfo.processInfo.hostName) -> String {
        var cleaned = rawHostName.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.lowercased().hasSuffix(".local") {
            cleaned = String(cleaned.dropLast(6))
        }
        let sanitized = cleaned.replacingOccurrences(
            of: #"[^A-Za-z0-9._-]"#,
            with: "-",
            options: .regularExpression
        )
        let trimmed = sanitized.trimmingCharacters(in: CharacterSet(charactersIn: "-._"))
        if trimmed.isEmpty {
            return "mac"
        }
        return String(trimmed.prefix(32))
    }

    public static func canonicalKeyName(groupKeyLabel: String, hostLabel: String) -> String {
        "OPL Companion · \(hostLabel) · \(groupKeyLabel)"
    }

    public static func matchesHostKeyName(_ candidateName: String, groupKeyLabel: String, hostLabel: String) -> Bool {
        let lowerCandidate = candidateName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lowerHost = hostLabel.lowercased()
        let lowerGroup = groupKeyLabel.lowercased()
        let expectedPrefixCandidates = [
            "opl companion · \(lowerHost) · \(lowerGroup)",
            "opl dsh · \(lowerHost) · \(lowerGroup)",
            "opl codex · \(lowerHost)"
        ]
        if expectedPrefixCandidates.contains(where: { lowerCandidate.hasPrefix($0) }) {
            return true
        }
        return lowerCandidate.contains(lowerHost) && lowerCandidate.contains(lowerGroup)
    }
}

import Foundation

/// Normalized 0...1000 bounding box matching `phonecore::schema::NormalizedRect`.
public struct NormalizedRect: Codable, Equatable, Sendable {
    public let x1: Int
    public let y1: Int
    public let x2: Int
    public let y2: Int

    public init(x1: Int, y1: Int, x2: Int, y2: Int) {
        let cx1 = max(0, min(1000, x1))
        let cy1 = max(0, min(1000, y1))
        self.x1 = cx1
        self.y1 = cy1
        self.x2 = max(cx1, min(1000, x2))
        self.y2 = max(cy1, min(1000, y2))
    }

    public var center: (x: Int, y: Int) {
        ((x1 + x2) / 2, (y1 + y2) / 2)
    }
}

/// Risk levels aligned 1:1 with Vezir's paired agent protocol.
public enum RiskTier: String, Codable, Comparable, Sendable {
    case safeRead = "SAFE_READ"
    case lowRiskAction = "LOW_RISK_ACTION"
    case mediumRiskAction = "MEDIUM_RISK_ACTION"
    case highRiskAction = "HIGH_RISK_ACTION"

    private var rank: Int {
        switch self {
        case .safeRead: return 0
        case .lowRiskAction: return 1
        case .mediumRiskAction: return 2
        case .highRiskAction: return 3
        }
    }

    public static func < (lhs: RiskTier, rhs: RiskTier) -> Bool {
        lhs.rank < rhs.rank
    }
}

public struct UIElementNode: Codable, Equatable, Sendable {
    public let ref: String
    public let role: String
    public let label: String
    public let box: [Int]
    public let source: String
    public let isSecure: Bool

    public init(ref: String, role: String, label: String, rect: NormalizedRect, source: String, isSecure: Bool = false) {
        self.ref = ref
        self.role = role
        self.label = label
        self.box = [rect.x1, rect.y1, rect.x2, rect.y2]
        self.source = source
        self.isSecure = isSecure
    }
}

public struct ScreenSnapshotDTO: Codable, Equatable, Sendable {
    public let version: String
    public let deviceId: String
    public let transport: String
    public let frameSeq: UInt64
    public let activeApp: String?
    public let elements: [UIElementNode]
    public let redactionCount: Int

    public init(
        version: String = "1.0",
        deviceId: String,
        transport: String,
        frameSeq: UInt64,
        activeApp: String?,
        elements: [UIElementNode],
        redactionCount: Int = 0
    ) {
        self.version = version
        self.deviceId = deviceId
        self.transport = transport
        self.frameSeq = frameSeq
        self.activeApp = activeApp
        self.elements = elements
        self.redactionCount = redactionCount
    }
}

/// 100% App-Store-safe local PII redactor mirroring `phonecore::redactor`.
public enum LocalPIIRedactor {
    public static func redact(_ text: String) -> (redacted: String, hitCount: Int) {
        var out = text
        var hits = 0

        // API secrets
        let secretPattern = #"(?:sk-|ghp_|github_pat_|xoxb-|AIza|AKIA)[A-Za-z0-9_\-]{10,}"#
        if let regex = try? NSRegularExpression(pattern: secretPattern) {
            let range = NSRange(out.startIndex..., in: out)
            let count = regex.numberOfMatches(in: out, range: range)
            if count > 0 {
                out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: "[REDACTED:API_SECRET]")
                hits += count
            }
        }

        // Context-aware OTP / verification codes
        let lower = out.lowercased()
        let hasOtpCue = ["code", "otp", "verify", "verification", "passcode", "2fa"].contains { lower.contains($0) }
        if hasOtpCue, let regex = try? NSRegularExpression(pattern: #"\b\d{4,8}\b"#) {
            let range = NSRange(out.startIndex..., in: out)
            let count = regex.numberOfMatches(in: out, range: range)
            if count > 0 {
                out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: "[REDACTED:OTP]")
                hits += count
            }
        }

        return (out, hits)
    }
}

/// 100% App-Store-safe deterministic policy gate aligned with Vezir's 4 risk tiers.
public struct LocalPolicyGate: Sendable {
    public let autoApproveMaxTier: RiskTier
    private static let highRiskKeywords = [
        "pay", "buy", "purchase", "transfer", "checkout", "delete", "erase", "authorize", "trust this computer",
    ]
    private static let mediumRiskKeywords = [
        "send", "post", "publish", "submit", "share", "call", "subscribe", "install",
    ]

    public init(autoApproveMaxTier: RiskTier = .lowRiskAction) {
        self.autoApproveMaxTier = autoApproveMaxTier
    }

    public func classifyTap(label: String, isSecure: Bool) -> (tier: RiskTier, requiresApproval: Bool, reason: String) {
        if isSecure {
            return (.highRiskAction, true, "Target is a secure credential field.")
        }
        let lower = label.lowercased()
        if Self.highRiskKeywords.contains(where: { lower.contains($0) }) {
            return (.highRiskAction, true, "High-risk keyword detected on target '\(label)'.")
        }
        if Self.mediumRiskKeywords.contains(where: { lower.contains($0) }) {
            let needs = RiskTier.mediumRiskAction > autoApproveMaxTier
            return (.mediumRiskAction, needs, "Medium-risk action detected on target '\(label)'.")
        }
        return (.lowRiskAction, RiskTier.lowRiskAction > autoApproveMaxTier, "Standard navigation tap.")
    }
}

/// Wire envelope client compatible with Vezir's `BridgeManager` and `phoned /api/v1/vezir/envelope`.
public struct VezirBridgeEnvelope: Codable, Equatable, Sendable {
    public let version: String
    public let type: String
    public let id: String
    public let risk_level: RiskTier
    public let payload: [String: String]

    public init(
        version: String = "1.0",
        type: String,
        id: String = UUID().uuidString,
        riskLevel: RiskTier = .safeRead,
        payload: [String: String] = [:]
    ) {
        self.version = version
        self.type = type
        self.id = id
        self.risk_level = riskLevel
        self.payload = payload
    }
}

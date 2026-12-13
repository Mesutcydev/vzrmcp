import Foundation
import PhoneUseCore

/// Sideload / GitHub-only on-device CoreDevice loopback session coordinator.
///
/// IMPORTANT: NEVER link `PhoneUseLoopback` into an App Store submission target.
/// Link this target ONLY in the standalone GitHub sideload app or Vezir's AltStore/Sideload scheme.
public struct LoopbackPairingMetadata: Codable, Equatable, Sendable {
    public let deviceUDID: String
    public let tunnelAddress: String
    public let displayServiceName: String
    public let hidServiceName: String

    public init(
        deviceUDID: String,
        tunnelAddress: String = "fd00::1",
        displayServiceName: String = "com.apple.coredevice.displayservice",
        hidServiceName: String = "com.apple.coredevice.hid"
    ) {
        self.deviceUDID = deviceUDID
        self.tunnelAddress = tunnelAddress
        self.displayServiceName = displayServiceName
        self.hidServiceName = hidServiceName
    }
}

public enum LoopbackSessionState: String, Codable, Equatable, Sendable {
    case idle
    case awaitingPairingFile
    case tunnelActive
    case coreDeviceReady
    case pausedForHumanApproval
    case stopped
}

/// Live status payload rendered in iOS Dynamic Island / Live Activity during autonomous runs.
public struct AgentLiveActivityState: Codable, Equatable, Sendable {
    public let sessionState: LoopbackSessionState
    public let stepIndex: Int
    public let currentAction: String
    public let riskTier: RiskTier
    public let awaitingApprovalTicket: String?

    public init(
        sessionState: LoopbackSessionState,
        stepIndex: Int,
        currentAction: String,
        riskTier: RiskTier,
        awaitingApprovalTicket: String? = nil
    ) {
        self.sessionState = sessionState
        self.stepIndex = stepIndex
        self.currentAction = currentAction
        self.riskTier = riskTier
        self.awaitingApprovalTicket = awaitingApprovalTicket
    }
}

public actor LoopbackTunnelCoordinator {
    public private(set) var state: LoopbackSessionState = .idle
    public private(set) var pairing: LoopbackPairingMetadata?
    private let policyGate: LocalPolicyGate

    public init(policyGate: LocalPolicyGate = LocalPolicyGate()) {
        self.policyGate = policyGate
    }

    public func configure(pairing: LoopbackPairingMetadata) {
        self.pairing = pairing
        self.state = .tunnelActive
    }

    public func evaluateLocalTap(label: String, isSecure: Bool) -> (allowed: Bool, tier: RiskTier, reason: String) {
        let decision = policyGate.classifyTap(label: label, isSecure: isSecure)
        if decision.requiresApproval {
            state = .pausedForHumanApproval
            return (false, decision.tier, decision.reason)
        }
        return (true, decision.tier, decision.reason)
    }

    public func emergencyStop() {
        state = .stopped
    }
}

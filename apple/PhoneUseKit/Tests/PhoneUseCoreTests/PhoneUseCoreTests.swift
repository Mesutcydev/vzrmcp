import Foundation
import Testing
import PhoneUseCore
import PhoneUseReplayKit
import PhoneUseLoopback

@Test func localPIIRedactionMasksOTPAndSecrets() {
    let otp = LocalPIIRedactor.redact("Your verification code is 648201")
    #expect(otp.redacted == "Your verification code is [REDACTED:OTP]")
    #expect(otp.hitCount == 1)

    let key = LocalPIIRedactor.redact("Token sk-live1234567890abcdef")
    #expect(key.redacted == "Token [REDACTED:API_SECRET]")
    #expect(key.hitCount == 1)
}

@Test func policyGateMatchesVezirRiskTiers() {
    let gate = LocalPolicyGate(autoApproveMaxTier: .lowRiskAction)

    let nav = gate.classifyTap(label: "Settings Tab", isSecure: false)
    #expect(nav.tier == .lowRiskAction)
    #expect(!nav.requiresApproval)

    let pay = gate.classifyTap(label: "Confirm Purchase $19.99", isSecure: false)
    #expect(pay.tier == .highRiskAction)
    #expect(pay.requiresApproval)

    let secure = gate.classifyTap(label: "Input", isSecure: true)
    #expect(secure.tier == .highRiskAction)
    #expect(secure.requiresApproval)
}

@Test func hidAccessoryFrameEncodingAndParking() {
    let tap = HIDCommand.tapNormalized(x: 500, y: 250).encodeFrame()
    #expect(tap.count == 7)
    #expect(tap[0] == 0x50 && tap[1] == 0x4C && tap[2] == 0x02)

    let park = HIDCommand.parkKeyboard.encodeFrame()
    #expect(park == Data([0x50, 0x4C, 0x05]))
}

@Test func loopbackCoordinatorPausesOnHighRiskTap() async {
    let coord = LoopbackTunnelCoordinator()
    await coord.configure(pairing: LoopbackPairingMetadata(deviceUDID: "test-udid"))

    let safe = await coord.evaluateLocalTap(label: "Open Feed", isSecure: false)
    #expect(safe.allowed)

    let blocked = await coord.evaluateLocalTap(label: "Transfer $500", isSecure: false)
    #expect(!blocked.allowed)
    #expect(blocked.tier == .highRiskAction)
    let state = await coord.state
    #expect(state == .pausedForHumanApproval)
}

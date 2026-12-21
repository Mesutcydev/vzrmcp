import SwiftUI

struct ApprovalsView: View {
    let controller: BridgeController
    let approvals: ApprovalStore
    let pairing: PairingStore
    let activity: ActivityStore
    let currentFrameSeq: Int

    private var policyEvents: [ActivityEvent] {
        Array(activity.events.filter { $0.kind == .policy }.prefix(8))
    }

    private var totalWaiting: Int {
        approvals.pending.count + pairing.pendingRequests.count
    }

    var body: some View {
        VZPage {
            if !pairing.pendingRequests.isEmpty {
                DotCard(
                    "Device Pairing Requests",
                    subtitle: "\(String(pairing.pendingRequests.count)) waiting"
                ) {
                    VStack(spacing: 0) {
                        ForEach(Array(pairing.pendingRequests.enumerated()), id: \.element.id) { index, req in
                            if index > 0 {
                                DotRule(color: VZ.Palette.hairlineStrong)
                                    .padding(.vertical, VZ.Space.md)
                            }
                            HStack(spacing: VZ.Space.md) {
                                DotLED(color: VZStatus.caution.tint, lit: true, size: 7)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(req.clientName)
                                        .font(VZ.Font.cardTitle)
                                        .foregroundStyle(VZ.Palette.ink)
                                    Text(verbatim: "\(req.subtitle) · Code \(req.formattedCode)")
                                        .font(VZ.Font.monoSmall)
                                        .foregroundStyle(VZ.Palette.inkSecondary)
                                }
                                Spacer()
                                Button("Reject", role: .destructive) {
                                    Task { await controller.decidePairing(requestID: req.id, approve: false, allowedPacks: []) }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                Button("Review & Approve") {
                                    pairing.activePromptRequest = req
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(VZ.Palette.ledGreen)
                                .controlSize(.small)
                            }
                        }
                    }
                }
            }

            DotCard(
                "Waiting for You",
                subtitle: approvals.pending.isEmpty ? "0 pending" : "\(String(approvals.pending.count)) waiting"
            ) {
                if !controller.isRunning {
                    HStack(spacing: VZ.Space.md) {
                        DotLED(color: VZ.Palette.ledOff, lit: false, size: 7)
                        Text("Start the bridge to receive approval requests from agents.")
                            .foregroundStyle(VZ.Palette.inkSecondary)
                        Spacer()
                        Button("Start Bridge") { controller.start() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                } else if approvals.pending.isEmpty {
                    HStack(spacing: VZ.Space.md) {
                        DotLED(color: VZ.Palette.ledGreen, lit: true, size: 7)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Nothing Waiting")
                                .font(VZ.Font.cardTitle)
                                .foregroundStyle(VZ.Palette.ink)
                            Text("Risky agent actions (Mac file writes, Apple Shortcuts, payments, deletions) pause here until you approve them.")
                                .font(VZ.Font.secondary)
                                .foregroundStyle(VZ.Palette.inkSecondary)
                        }
                    }
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(approvals.pending.enumerated()), id: \.element.id) { index, ticket in
                            if index > 0 {
                                DotRule(color: VZ.Palette.hairlineStrong)
                                    .padding(.vertical, VZ.Space.md)
                            }
                            ApprovalRow(
                                ticket: ticket,
                                currentFrameSeq: currentFrameSeq,
                                isPrimary: index == 0,
                                onApprove: { Task { await controller.decideApproval(ticketID: ticket.id, approve: true) } },
                                onReject: { Task { await controller.decideApproval(ticketID: ticket.id, approve: false) } }
                            )
                        }
                    }
                }
            }

            DotCard("How Risk Is Handled") {
                VStack(spacing: 0) {
                    ForEach(Array(RiskLevel.allCases.enumerated()), id: \.element) { index, tier in
                        if index > 0 {
                            DotRule(color: VZ.Palette.hairline)
                                .padding(.vertical, VZ.Space.sm)
                        }
                        HStack(alignment: .top, spacing: VZ.Space.md) {
                            DotLED(color: tier.status.tint, lit: true, size: 7)
                                .padding(.top, 5)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(tier.title)
                                    .font(VZ.Font.body.weight(.semibold))
                                    .foregroundStyle(VZ.Palette.ink)
                                Text(tier.summary)
                                    .font(VZ.Font.caption)
                                    .foregroundStyle(VZ.Palette.inkSecondary)
                            }
                            Spacer()
                        }
                    }
                }
            }

            if !policyEvents.isEmpty {
                DotCard("Recent Decisions") {
                    VStack(spacing: 0) {
                        ForEach(Array(policyEvents.enumerated()), id: \.element.id) { index, ev in
                            if index > 0 {
                                DotRule(color: VZ.Palette.hairline)
                                    .padding(.vertical, VZ.Space.sm)
                            }
                            HStack(alignment: .firstTextBaseline, spacing: VZ.Space.md) {
                                DotLED(color: tint(for: ev.outcome), lit: true, size: 6)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(ev.title)
                                        .font(VZ.Font.body.weight(.medium))
                                        .foregroundStyle(VZ.Palette.ink)
                                    if let d = ev.detail, !d.isEmpty {
                                        Text(d)
                                            .font(VZ.Font.caption)
                                            .foregroundStyle(VZ.Palette.inkSecondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                                Text(ev.date, format: .dateTime.hour().minute().second())
                                    .font(VZ.Font.monoSmall)
                                    .foregroundStyle(VZ.Palette.inkTertiary)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Approvals")
        .navigationSubtitle(totalWaiting == 0 ? "Nothing waiting" : "\(String(totalWaiting)) waiting")
    }

    private func tint(for o: DecisionOutcome) -> Color {
        switch o {
        case .approved: return VZStatus.success.tint
        case .rejected: return VZStatus.danger.tint
        case .paused: return VZStatus.caution.tint
        case .none: return VZ.Palette.inkTertiary
        }
    }
}

private struct ApprovalRow: View {
    let ticket: PendingApproval
    let currentFrameSeq: Int
    let isPrimary: Bool
    let onApprove: () -> Void
    let onReject: () -> Void

    private var frameChanged: Bool {
        ticket.expectedFrameSeq > 0 && currentFrameSeq > 0 && ticket.expectedFrameSeq != currentFrameSeq
    }

    var body: some View {
        VStack(alignment: .leading, spacing: VZ.Space.sm) {
            HStack {
                StatusBadge(text: ticket.risk.title, status: ticket.risk.status)
                Spacer()
                Text(verbatim: ticket.shortID)
                    .font(VZ.Font.monoSmall)
                    .foregroundStyle(VZ.Palette.inkTertiary)
            }
            Text(ticket.cleanReason)
                .font(VZ.Font.cardTitle)
                .foregroundStyle(VZ.Palette.ink)
            Text(ticket.risk.summary)
                .font(VZ.Font.secondary)
                .foregroundStyle(VZ.Palette.inkSecondary)
            if frameChanged {
                HStack(spacing: 6) {
                    DotLED(color: VZStatus.caution.tint, lit: true, size: 6)
                    Text("The screen changed since this was requested.")
                        .font(VZ.Font.caption)
                        .foregroundStyle(VZStatus.caution.tint)
                }
            }
            HStack {
                Spacer()
                Button("Reject", role: .destructive, action: onReject)
                    .buttonStyle(.bordered)
                    .keyboardShortcut(isPrimary ? KeyboardShortcut(.delete, modifiers: .command) : nil)
                Button(ticket.risk.approveButtonTitle, action: onApprove)
                    .buttonStyle(.borderedProminent)
                    .tint(ticket.risk == .high ? VZ.Palette.beacon : VZ.Palette.ledGreen)
                    .keyboardShortcut(isPrimary ? KeyboardShortcut(.return, modifiers: .command) : nil)
            }
        }
    }
}

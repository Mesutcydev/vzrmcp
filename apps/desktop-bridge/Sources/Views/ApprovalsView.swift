import SwiftUI

struct ApprovalsView: View {
    let controller: BridgeController
    let approvals: ApprovalStore
    let activity: ActivityStore
    let currentFrameSeq: Int

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Pending Approval Queue
                GroupBox {
                    if !controller.isRunning {
                        ContentUnavailableView(
                            "Bridge is Offline",
                            systemImage: "power",
                            description: Text("Start the bridge to receive approval requests from MCP agents.")
                        )
                        .padding(.vertical, 16)
                    } else if approvals.pending.isEmpty {
                        ContentUnavailableView(
                            "Queue Clear",
                            systemImage: "checkmark.shield",
                            description: Text("Sensitive agent actions (payments, deletions, sending messages, or opening Passwords/Settings) pause here for your explicit one-time approval.")
                        )
                        .padding(.vertical, 16)
                    } else {
                        VStack(spacing: 12) {
                            ForEach(Array(approvals.pending.enumerated()), id: \.element.id) { index, ticket in
                                ApprovalTicketCard(
                                    ticket: ticket,
                                    currentFrameSeq: currentFrameSeq,
                                    isPrimary: index == 0,
                                    onApprove: { Task { await controller.decideApproval(ticketID: ticket.id, approve: true) } },
                                    onReject: { Task { await controller.decideApproval(ticketID: ticket.id, approve: false) } }
                                )
                            }
                        }
                        .padding(4)
                    }
                } label: {
                    HStack {
                        Text("Waiting for Approval")
                            .font(.headline)
                        Spacer()
                        StatusBadge(
                            text: approvals.pending.isEmpty ? "Clear" : "\(approvals.pending.count) Pending",
                            tint: approvals.pending.isEmpty ? .green : .orange
                        )
                    }
                }

                // Policy Ladder Reference + Recent Decisions
                HStack(alignment: .top, spacing: 16) {
                    PolicyLadderCard()
                        .frame(maxWidth: .infinity)
                    RecentDecisionsCard(events: activity.events)
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(20)
            .frame(maxWidth: 960, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle("Approvals")
        .navigationSubtitle("Policy Firewall · Fail-Closed")
    }
}

private struct ApprovalTicketCard: View {
    let ticket: PendingApproval
    let currentFrameSeq: Int
    let isPrimary: Bool
    let onApprove: () -> Void
    let onReject: () -> Void

    private var frameMatches: Bool {
        ticket.expectedFrameSeq == 0 || currentFrameSeq == 0 || ticket.expectedFrameSeq == currentFrameSeq
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                StatusBadge(text: ticket.risk.title, tint: ticket.risk.tint)
                Spacer()
                Text("Ticket \(ticket.shortID)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            Text(ticket.cleanReason)
                .font(.headline)

            Text(ticket.risk.summary)
                .font(.callout)
                .foregroundStyle(.secondary)

            HStack(spacing: 12) {
                if ticket.expectedFrameSeq > 0 {
                    Label(
                        frameMatches
                            ? "Frame #\(ticket.expectedFrameSeq) matches"
                            : "Screen changed (expected #\(ticket.expectedFrameSeq), current #\(currentFrameSeq))",
                        systemImage: frameMatches ? "checkmark.circle" : "exclamationmark.triangle"
                    )
                    .font(.caption)
                    .foregroundStyle(frameMatches ? Color.secondary : Color.orange)
                }
                Spacer()
                Button("Reject", role: .destructive, action: onReject)
                    .buttonStyle(.bordered)
                    .keyboardShortcut(isPrimary ? KeyboardShortcut(.delete, modifiers: .command) : nil)
                Button(ticket.risk.approveButtonTitle, action: onApprove)
                    .buttonStyle(.borderedProminent)
                    .tint(ticket.risk == .high ? .orange : .accentColor)
                    .keyboardShortcut(isPrimary ? KeyboardShortcut(.return, modifiers: .command) : nil)
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(ticket.risk.tint.opacity(0.4), lineWidth: 1)
        )
    }
}

private struct PolicyLadderCard: View {
    var body: some View {
        GroupBox("Policy Ladder") {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(RiskLevel.allCases, id: \.self) { tier in
                    HStack(alignment: .top, spacing: 10) {
                        Circle()
                            .fill(tier.tint)
                            .frame(width: 8, height: 8)
                            .padding(.top, 4)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(tier.title)
                                .font(.callout.weight(.semibold))
                            Text(tier.summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }
}

private struct RecentDecisionsCard: View {
    let events: [ActivityEvent]

    private var policyEvents: [ActivityEvent] {
        Array(events.filter { $0.kind == .policy }.prefix(6))
    }

    var body: some View {
        GroupBox("Recent Policy Events") {
            if policyEvents.isEmpty {
                Text("Decisions will appear here as agents request approval.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(policyEvents) { ev in
                        HStack(spacing: 8) {
                            Image(systemName: icon(for: ev.outcome))
                                .foregroundStyle(tint(for: ev.outcome))
                                .frame(width: 16)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(ev.title)
                                    .font(.callout)
                                    .lineLimit(1)
                                if let detail = ev.detail, !detail.isEmpty {
                                    Text(detail)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                            Text(ev.date, format: .dateTime.hour().minute().second())
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .padding(4)
            }
        }
    }

    private func icon(for outcome: DecisionOutcome) -> String {
        switch outcome {
        case .approved: return "checkmark.circle.fill"
        case .rejected: return "xmark.circle.fill"
        case .paused: return "hand.raised.fill"
        case .none: return "exclamationmark.triangle.fill"
        }
    }

    private func tint(for outcome: DecisionOutcome) -> Color {
        switch outcome {
        case .approved: return .green
        case .rejected: return .red
        case .paused: return .orange
        case .none: return .secondary
        }
    }
}

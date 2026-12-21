import SwiftUI

struct ApprovalsView: View {
    let controller: BridgeController
    let approvals: ApprovalStore
    let activity: ActivityStore
    let currentFrameSeq: Int

    private var policyEvents: [ActivityEvent] {
        Array(activity.events.filter { $0.kind == .policy }.prefix(8))
    }

    var body: some View {
        Form {
            Section {
                if !controller.isRunning {
                    ContentUnavailableView(
                        "Bridge Is Off",
                        systemImage: "power",
                        description: Text("Start the bridge to receive approval requests from agents.")
                    )
                } else if approvals.pending.isEmpty {
                    ContentUnavailableView(
                        "Nothing Waiting",
                        systemImage: "checkmark.shield",
                        description: Text("Risky agent actions pause here until you approve them.")
                    )
                } else {
                    ForEach(Array(approvals.pending.enumerated()), id: \.element.id) { index, ticket in
                        ApprovalRow(
                            ticket: ticket,
                            currentFrameSeq: currentFrameSeq,
                            isPrimary: index == 0,
                            onApprove: { Task { await controller.decideApproval(ticketID: ticket.id, approve: true) } },
                            onReject: { Task { await controller.decideApproval(ticketID: ticket.id, approve: false) } }
                        )
                    }
                }
            } header: {
                Text("Waiting for You")
            }

            Section("How Risk Is Handled") {
                ForEach(RiskLevel.allCases, id: \.self) { tier in
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(tier.title)
                            Text(tier.summary)
                                .font(VZ.Font.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: tier.status.symbol)
                            .foregroundStyle(tier.status.tint)
                    }
                }
            }

            if !policyEvents.isEmpty {
                Section("Recent Decisions") {
                    ForEach(policyEvents) { ev in
                        LabeledContent {
                            Text(ev.date, format: .dateTime.hour().minute().second())
                                .monospacedDigit()
                        } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(ev.title)
                                    if let d = ev.detail, !d.isEmpty {
                                        Text(d).font(VZ.Font.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                            } icon: {
                                Image(systemName: icon(for: ev.outcome)).foregroundStyle(tint(for: ev.outcome))
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(VZ.Palette.ground)
        .navigationTitle("Approvals")
        .navigationSubtitle(approvals.pending.isEmpty ? "Nothing waiting" : "\(approvals.pending.count) waiting")
    }

    private func icon(for o: DecisionOutcome) -> String {
        switch o {
        case .approved: return "checkmark.circle.fill"
        case .rejected: return "xmark.circle.fill"
        case .paused: return "hand.raised.fill"
        case .none: return "exclamationmark.triangle.fill"
        }
    }

    private func tint(for o: DecisionOutcome) -> Color {
        switch o {
        case .approved: return VZStatus.success.tint
        case .rejected: return VZStatus.danger.tint
        case .paused: return VZStatus.caution.tint
        case .none: return .secondary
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
                    .foregroundStyle(.tertiary)
            }
            Text(ticket.cleanReason).font(VZ.Font.cardTitle)
            Text(ticket.risk.summary).font(VZ.Font.secondary).foregroundStyle(.secondary)
            if frameChanged {
                Label("The screen changed since this was requested.", systemImage: "exclamationmark.triangle.fill")
                    .font(VZ.Font.caption)
                    .foregroundStyle(VZStatus.caution.tint)
            }
            HStack {
                Spacer()
                Button("Reject", role: .destructive, action: onReject)
                    .keyboardShortcut(isPrimary ? KeyboardShortcut(.delete, modifiers: .command) : nil)
                Button(ticket.risk.approveButtonTitle, action: onApprove)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(isPrimary ? KeyboardShortcut(.return, modifiers: .command) : nil)
            }
        }
        .padding(.vertical, VZ.Space.xs)
    }
}

import SwiftUI

struct ActivityView: View {
    enum Mode: String, CaseIterable, Identifiable {
        case events = "Events"
        case logs = "Daemon Logs"
        var id: String { rawValue }
    }

    let controller: BridgeController
    let activity: ActivityStore

    @State private var mode: Mode = .events
    @State private var selectedKind: ActivityKind = .all
    @State private var query: String = ""

    private var filteredEvents: [ActivityEvent] {
        activity.events.filter { ev in
            let kindMatch = selectedKind == .all || ev.kind == selectedKind
            let textMatch = query.isEmpty
                || ev.title.localizedCaseInsensitiveContains(query)
                || (ev.detail?.localizedCaseInsensitiveContains(query) ?? false)
            return kindMatch && textMatch
        }
    }

    private var filteredLogs: [LogEntry] {
        if query.isEmpty { return activity.logs }
        return activity.logs.filter { $0.message.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Controls bar
            HStack(spacing: 12) {
                Picker("View", selection: $mode) {
                    ForEach(Mode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)

                if mode == .events {
                    Picker("Filter", selection: $selectedKind) {
                        ForEach(ActivityKind.allCases) { kind in
                            Text(kind.label).tag(kind)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(width: 120)
                }

                Spacer()

                if mode == .logs {
                    Button("Copy Logs", systemImage: "doc.on.doc") {
                        let text = activity.logs.map { "[\($0.date.formatted(date: .omitted, time: .standard))] \($0.message)" }.joined(separator: "\n")
                        controller.copy(text, label: "Logs")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(activity.logs.isEmpty)

                    Button("Clear") { activity.clearLogs() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(activity.logs.isEmpty)
                } else {
                    Button("Clear") { activity.clearEvents() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(activity.events.isEmpty)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            DotRule(color: VZ.Palette.hairlineStrong)
                .padding(.horizontal, 16)

            if mode == .events {
                if filteredEvents.isEmpty {
                    ContentUnavailableView(
                        "No Activity Events",
                        systemImage: "waveform.path.ecg",
                        description: Text("Bridge actions, policy decisions, and VM events appear here.")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(filteredEvents) { ev in
                        ActivityEventRow(event: ev)
                            .listRowBackground(Color.clear)
                    }
                    .scrollContentBackground(.hidden)
                    .listStyle(.inset)
                }
            } else {
                if filteredLogs.isEmpty {
                    ContentUnavailableView(
                        "No Daemon Logs",
                        systemImage: "terminal",
                        description: Text("Live output from phoned will appear here when the bridge runs.")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(filteredLogs.reversed()) { entry in
                                LogEntryRow(entry: entry)
                            }
                        }
                        .padding(VZ.Space.md)
                    }
                    .background(VZ.Palette.lcdBg, in: RoundedRectangle(cornerRadius: VZ.Radius.card, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: VZ.Radius.card, style: .continuous)
                            .strokeBorder(VZ.Palette.lcdRim, lineWidth: 0.75)
                    )
                    .padding(VZ.Space.lg)
                }
            }
        }
        .searchable(text: $query, placement: .toolbar, prompt: mode == .events ? "Filter events" : "Filter logs")
        .background(VZ.Palette.ground)
        .navigationTitle("Activity")
        .navigationSubtitle(mode == .events ? "\(String(filteredEvents.count)) events" : "\(String(filteredLogs.count)) lines")
    }
}

private struct ActivityEventRow: View {
    let event: ActivityEvent

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            DotLED(color: event.kind.status.tint, lit: true, size: 6)
                .frame(width: 12)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(event.title)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(VZ.Palette.ink)
                    FieldPrint(text: event.kind.label, color: event.kind.status.tint, size: 9)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(event.kind.status.tint.opacity(0.12), in: Capsule())
                }
                if let detail = event.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(VZ.Palette.inkSecondary)
                        .textSelection(.enabled)
                }
            }

            Spacer(minLength: 8)

            Text(event.date, format: .dateTime.hour().minute().second())
                .font(VZ.Font.monoSmall)
                .foregroundStyle(VZ.Palette.inkTertiary)
        }
        .padding(.vertical, 3)
    }
}

private struct LogEntryRow: View {
    let entry: LogEntry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(entry.date, format: .dateTime.hour().minute().second())
                .font(VZ.Font.monoSmall)
                .foregroundStyle(VZ.Palette.lcdDim)
                .frame(width: 66, alignment: .leading)
            Text(verbatim: entry.message)
                .font(VZ.Font.monoSmall)
                .foregroundStyle(VZ.Palette.lcdInk)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 1)
    }
}

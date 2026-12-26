import AppKit
import SwiftUI

struct ToolsView: View {
    let controller: BridgeController
    let toolPacks: ToolPackStore

    private var enabledPackCount: Int {
        toolPacks.packs.filter(\.enabled).count
    }

    private var budgetRatio: Double {
        Double(toolPacks.estimatedTokens) / 8192.0
    }

    var body: some View {
        VZPage {
            // 1. Dark LCD Hardware Readout
            DotLCDPanel {
                VStack(alignment: .leading, spacing: VZ.Space.md) {
                    HStack(alignment: .center, spacing: VZ.Space.md) {
                        DotLogoTile(size: 42)
                        VStack(alignment: .leading, spacing: 3) {
                            FieldPrint(text: "VZRMCP · MCP TOOLBOX", color: VZ.Palette.lcdInk, size: 11)
                            Text("Local tool packs for on-device iOS AI agents.")
                                .font(VZ.Font.secondary)
                                .foregroundStyle(VZ.Palette.lcdDim)
                        }
                        Spacer()
                        StatusBadge(
                            text: controller.isRunning ? "Online :\(String(controller.port))" : "Standby",
                            status: controller.isRunning ? .success : .neutral,
                            onDark: true
                        )
                    }

                    DotRule(color: Color.white.opacity(0.14))

                    HStack(alignment: .bottom, spacing: VZ.Space.xl) {
                        lcdMetric(label: "EXPOSED TOOLS", value: String(toolPacks.totalEnabledTools))
                        lcdMetric(label: "ACTIVE PACKS", value: "\(String(enabledPackCount))/\(String(max(toolPacks.packs.count, 8)))")
                        lcdMetric(label: "CONTEXT EST.", value: formattedTokenEstimate(toolPacks.estimatedTokens))

                        Spacer(minLength: VZ.Space.md)

                        VStack(alignment: .trailing, spacing: 6) {
                            FieldPrint(text: "8K MODEL BUDGET", color: VZ.Palette.lcdDim, size: 9.5)
                            DotMeter(ratio: budgetRatio, count: 16, dotSize: 6.5, spacing: 5, onDark: true)
                        }
                    }
                }
            }

            // 2. Tool Packs Module
            DotCard("Tool Packs", subtitle: "Toggle packs to shrink prompt context") {
                if !controller.isRunning {
                    HStack {
                        HStack(spacing: VZ.Space.sm) {
                            DotLED(color: VZ.Palette.ledOff, lit: false, size: 7)
                            Text("Start the bridge to load and toggle tool packs.")
                                .foregroundStyle(VZ.Palette.inkSecondary)
                        }
                        Spacer()
                        Button("Start Bridge") { controller.start() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                } else if toolPacks.packs.isEmpty {
                    Text("Loading tool packs…")
                        .font(VZ.Font.monoSmall)
                        .foregroundStyle(VZ.Palette.inkSecondary)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(toolPacks.packs.enumerated()), id: \.element.id) { index, pack in
                            if index > 0 {
                                DotRule(color: VZ.Palette.hairlineStrong)
                                    .padding(.vertical, VZ.Space.md)
                            }
                            ToolPackRow(pack: pack) { isOn in
                                Task { await controller.setToolPack(pack.id, enabled: isOn) }
                            }
                        }
                    }
                }
            }

            // 3. Mac Workspace Shared Folders Module
            DotCard(
                "Mac Workspace Folders",
                subtitle: "\(String(toolPacks.allowedFolders.count)) shared",
                trailing: {
                    Button("Add Folder…", systemImage: "folder.badge.plus") {
                        chooseFolders()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!controller.isRunning)
                }
            ) {
                VStack(alignment: .leading, spacing: VZ.Space.md) {
                    if toolPacks.allowedFolders.isEmpty {
                        HStack(spacing: VZ.Space.sm) {
                            DotLED(color: VZ.Palette.ledOff, lit: false, size: 6)
                            Text("No Mac folders shared yet. Agents can only access folders you explicitly add.")
                                .font(VZ.Font.secondary)
                                .foregroundStyle(VZ.Palette.inkSecondary)
                        }
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(toolPacks.allowedFolders.enumerated()), id: \.element) { index, folder in
                                if index > 0 {
                                    DotRule(color: VZ.Palette.hairlineStrong)
                                        .padding(.vertical, VZ.Space.sm)
                                }
                                HStack(spacing: VZ.Space.sm) {
                                    DotLED(color: VZ.Palette.ledGreen, lit: true, size: 6)
                                    Text(verbatim: (folder as NSString).abbreviatingWithTildeInPath)
                                        .font(VZ.Font.monoSmall)
                                        .foregroundStyle(VZ.Palette.ink)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .textSelection(.enabled)
                                    Spacer()
                                    VZIconButton(title: "Reveal in Finder", symbol: "arrow.up.forward.app") {
                                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder)])
                                    }
                                    VZIconButton(title: "Remove Folder", symbol: "minus.circle") {
                                        Task { await controller.removeWorkspaceFolder(folder) }
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }

                    DotRule(color: VZ.Palette.hairline)
                    HStack(spacing: VZ.Space.xs) {
                        DotLED(color: VZ.Palette.beacon, lit: true, size: 5)
                        Text("File writes/edits, shell commands, Git commits, Shortcuts, and Apple PIM writes always pause in Approvals under the Policy Firewall.")
                            .font(VZ.Font.caption)
                            .foregroundStyle(VZ.Palette.inkTertiary)
                    }
                }
            }
        }
        .navigationTitle("Tools")
        .navigationSubtitle(controller.isRunning ? "\(String(toolPacks.totalEnabledTools)) MCP tools exposed" : "Bridge offline")
    }

    private func lcdMetric(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            FieldPrint(text: label, color: VZ.Palette.lcdDim, size: 9.5)
            Text(verbatim: value)
                .font(VZ.Font.metric)
                .foregroundStyle(VZ.Palette.lcdInk)
                .monospacedDigit()
        }
    }

    private func formattedTokenEstimate(_ tokens: Int) -> String {
        if tokens >= 1000 {
            let k = Double(tokens) / 1000.0
            return String(format: "~%.1fK", k)
        }
        return "~\(String(tokens))"
    }

    private func chooseFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Share with MCP"
        panel.message = "Choose folders that connected AI agent apps may read or search."
        if panel.runModal() == .OK {
            let paths = panel.urls.map(\.path)
            Task { await controller.addWorkspaceFolders(paths) }
        }
    }
}

private struct ToolPackRow: View {
    let pack: ToolPackInfo
    let onToggle: (Bool) -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .top, spacing: VZ.Space.md) {
            DotPackGlyph(packID: pack.id, enabled: pack.enabled, size: 32)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: VZ.Space.xs) {
                HStack(alignment: .firstTextBaseline, spacing: VZ.Space.sm) {
                    Text(pack.name)
                        .font(VZ.Font.body.weight(.semibold))
                        .foregroundStyle(pack.enabled ? VZ.Palette.ink : VZ.Palette.inkSecondary)
                    FieldPrint(
                        text: "\(String(pack.toolCount)) tools · ~\(String(pack.estimatedTokens)) tok",
                        color: pack.enabled ? VZ.Palette.inkSecondary : VZ.Palette.inkTertiary,
                        size: 9.5
                    )
                }
                Text(pack.description)
                    .font(VZ.Font.caption)
                    .foregroundStyle(VZ.Palette.inkSecondary)
                if !pack.tools.isEmpty {
                    Text(verbatim: pack.tools.joined(separator: "  ·  "))
                        .font(VZ.Font.monoSmall)
                        .foregroundStyle(VZ.Palette.inkTertiary)
                        .lineLimit(3)
                        .textSelection(.enabled)
                        .padding(.top, 1)
                }
            }

            Spacer(minLength: VZ.Space.md)

            Toggle(pack.name, isOn: Binding(get: { pack.enabled }, set: onToggle))
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(VZ.Palette.beacon)
                .padding(.top, 4)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: VZ.Radius.control, style: .continuous)
                .fill(isHovered ? VZ.Palette.inset.opacity(0.6) : Color.clear)
        )
        .onHover { isHovered = $0 }
    }
}

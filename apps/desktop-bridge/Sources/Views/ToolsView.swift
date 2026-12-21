import AppKit
import SwiftUI

struct ToolsView: View {
    let controller: BridgeController
    let toolPacks: ToolPackStore

    var body: some View {
        Form {
            Section {
                HStack(spacing: VZ.Space.lg) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Active MCP Surface")
                            .font(VZ.Font.cardTitle)
                        Text("Toggle packs to keep context small for on-device iOS models.")
                            .font(VZ.Font.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    StatusBadge(
                        text: "\(String(toolPacks.totalEnabledTools)) tools",
                        status: toolPacks.totalEnabledTools > 0 ? .success : .neutral
                    )
                    StatusBadge(
                        text: formattedTokenEstimate(toolPacks.estimatedTokens),
                        status: .info
                    )
                }
            }

            Section("Tool Packs") {
                if !controller.isRunning {
                    LabeledContent("Bridge Offline") {
                        Button("Start Bridge") {
                            controller.start()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                } else if toolPacks.packs.isEmpty {
                    Text("Loading tool packs…")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(toolPacks.packs) { pack in
                        ToolPackRow(pack: pack) { isOn in
                            Task { await controller.setToolPack(pack.id, enabled: isOn) }
                        }
                    }
                }
            }

            Section {
                if toolPacks.allowedFolders.isEmpty {
                    Text("No Mac folders shared yet. Agents can only read/search/write inside folders you explicitly add.")
                        .font(VZ.Font.secondary)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(toolPacks.allowedFolders, id: \.self) { folder in
                        HStack(spacing: VZ.Space.sm) {
                            Image(systemName: "folder.fill")
                                .foregroundStyle(.secondary)
                            Text(verbatim: (folder as NSString).abbreviatingWithTildeInPath)
                                .font(VZ.Font.monoSmall)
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
                    }
                }

                Button("Add Folder…", systemImage: "folder.badge.plus") {
                    chooseFolders()
                }
                .disabled(!controller.isRunning)
            } header: {
                Text("Mac Workspace Folders")
            } footer: {
                Text("File writes and Apple Shortcuts always pause in Approvals under the Policy Firewall.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Tools")
        .navigationSubtitle(controller.isRunning ? "\(String(toolPacks.totalEnabledTools)) MCP tools exposed" : "Bridge offline")
    }

    private func formattedTokenEstimate(_ tokens: Int) -> String {
        if tokens >= 1000 {
            let k = Double(tokens) / 1000.0
            return String(format: "~%.1fK tok", k)
        }
        return "~\(String(tokens)) tok"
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

    var body: some View {
        Toggle(isOn: Binding(
            get: { pack.enabled },
            set: onToggle
        )) {
            VStack(alignment: .leading, spacing: VZ.Space.xs) {
                HStack(spacing: VZ.Space.sm) {
                    Image(systemName: pack.symbol)
                        .foregroundStyle(pack.enabled ? Color.accentColor : Color.secondary)
                        .frame(width: 18)
                    Text(pack.name)
                        .font(VZ.Font.body.weight(.medium))
                    Text(verbatim: "\(String(pack.toolCount)) tools")
                        .font(VZ.Font.caption)
                        .foregroundStyle(.secondary)
                    Text(verbatim: "· ~\(String(pack.estimatedTokens)) tok")
                        .font(VZ.Font.caption)
                        .foregroundStyle(.tertiary)
                }
                Text(pack.description)
                    .font(VZ.Font.caption)
                    .foregroundStyle(.secondary)
                if !pack.tools.isEmpty {
                    Text(verbatim: pack.tools.joined(separator: ", "))
                        .font(VZ.Font.monoSmall)
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

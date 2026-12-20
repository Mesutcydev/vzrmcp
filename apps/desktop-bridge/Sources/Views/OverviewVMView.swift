import AppKit
import SwiftUI

// MARK: - Native Scroll-Wheel Capture Overlay for VM Browser

struct ScrollWheelOverlay: NSViewRepresentable {
    let onScroll: (Int) -> Void

    func makeNSView(context: Context) -> ScrollCaptureNSView {
        let view = ScrollCaptureNSView()
        view.onScroll = onScroll
        return view
    }

    func updateNSView(_ nsView: ScrollCaptureNSView, context: Context) {
        nsView.onScroll = onScroll
    }

    final class ScrollCaptureNSView: NSView {
        var onScroll: ((Int) -> Void)?
        private var accumulatedDY: CGFloat = 0
        private var lastFlush: CFAbsoluteTime = 0

        override func scrollWheel(with event: NSEvent) {
            let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 24
            accumulatedDY += delta
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastFlush >= 0.16 && abs(accumulatedDY) >= 12 {
                let dy = Int(min(max(-accumulatedDY * 2.5, -2400), 2400))
                accumulatedDY = 0
                lastFlush = now
                if dy != 0 { onScroll?(dy) }
            }
        }
    }
}

// MARK: - Overview / Linux VM Page

struct OverviewVMView: View {
    let controller: BridgeController
    let vmStore: VMStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if !vmStore.containerAvailable {
                    MissingContainerBanner(
                        onCopyInstall: { controller.copy("brew install container", label: "Install command") },
                        onRecheck: { Task { await controller.refreshLinuxVM() } }
                    )
                }

                ManagedLinuxVMCard(controller: controller, vmStore: vmStore)

                if !vmStore.otherVMs.isEmpty {
                    OtherVMsSection(controller: controller, vmStore: vmStore)
                }

                RecentVMCommandsSection(
                    commands: vmStore.vm.history,
                    isRunning: vmStore.vm.isRunning
                )
            }
            .padding(20)
            .frame(maxWidth: 960, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle("Linux VM")
        .navigationSubtitle(vmStore.vm.isRunning ? vmStore.vm.pageLabel : vmStore.vm.stateLabel)
    }
}

// MARK: - Missing CLI Guidance Banner

private struct MissingContainerBanner: View {
    let onCopyInstall: () -> Void
    let onRecheck: () -> Void

    var body: some View {
        GroupBox {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "shippingbox.fill")
                    .font(.title2)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Apple container CLI is not installed")
                        .font(.headline)
                    Text("Install Apple's native container runtime to run the local Linux VM without Docker: `brew install container`")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button("Copy Command", systemImage: "doc.on.doc", action: onCopyInstall)
                    .buttonStyle(.bordered)
                Button("Re-check", action: onRecheck)
                    .buttonStyle(.borderedProminent)
            }
            .padding(4)
        }
    }
}

// MARK: - Managed Linux VM Card

private struct ManagedLinuxVMCard: View {
    let controller: BridgeController
    let vmStore: VMStore

    @State private var showControlAlert = false
    @State private var showBuildLogs = false
    @State private var typedText = ""

    private let ramOptions = [1024, 2048, 4096, 8192]

    var body: some View {
        let vm = vmStore.vm
        GroupBox {
            VStack(alignment: .leading, spacing: 14) {
                // Header Row
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text("Linux VM")
                                .font(.title2.weight(.semibold))
                            StatusBadge(text: vm.stateLabel, tint: vm.stateTint)
                            if vm.isRunning && vm.browserBusy {
                                ProgressView()
                                    .controlSize(.mini)
                                    .help("Browser is loading a page")
                            }
                        }
                        Text("Debian arm64 · \(vm.cpus) CPUs · \(vmStore.memoryLabel) RAM")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 12)

                    HStack(spacing: 8) {
                        Menu {
                            ForEach(ramOptions, id: \.self) { mb in
                                Button {
                                    controller.setVMMemoryMB(mb)
                                } label: {
                                    if mb == vmStore.memoryMB {
                                        Label(vmStore.memoryLabel(mb), systemImage: "checkmark")
                                    } else {
                                        Text(vmStore.memoryLabel(mb))
                                    }
                                }
                            }
                        } label: {
                            Label("RAM \(vmStore.memoryLabel)", systemImage: "memorychip")
                        }
                        .help("Memory allocated to the Linux VM (restarts the bridge & VM if running)")

                        if !vm.workspaceHost.isEmpty {
                            Button("Workspace", systemImage: "folder") {
                                controller.revealLinuxVMWorkspace()
                            }
                            .help("Reveal /workspace folder in Finder")
                        }

                        VMPrimaryActionButton(
                            vm: vm,
                            containerAvailable: vmStore.containerAvailable,
                            onStart: { Task { await controller.startLinuxVM() } },
                            onStop: { Task { await controller.stopLinuxVM() } }
                        )
                    }
                    .fixedSize()
                }

                // Live Browser Preview Stage
                VMBrowserViewport(
                    controller: controller,
                    vmStore: vmStore,
                    typedText: $typedText,
                    onRequestControl: { showControlAlert = true }
                )

                // Footer: URL or status detail + Build Log disclosure
                HStack(alignment: .center, spacing: 10) {
                    if vm.isRunning {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(vm.pageLabel)
                                .font(.headline)
                                .lineLimit(1)
                            if !vm.browserURL.isEmpty && vm.browserURL != "about:blank" {
                                Text(vm.browserURL)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                            }
                        }
                    } else {
                        Text(vm.detail.isEmpty ? defaultCaption(for: vm.state) : vm.detail)
                            .font(.callout)
                            .foregroundStyle(vm.state == "error" ? .red : .secondary)
                            .lineLimit(3)
                    }
                    Spacer()
                    if vm.isBuilding && !vm.buildLogTail.isEmpty {
                        Button(showBuildLogs ? "Hide Build Log" : "Show Build Log") {
                            showBuildLogs.toggle()
                        }
                        .buttonStyle(.link)
                    }
                }

                if vm.isBuilding && showBuildLogs && !vm.buildLogTail.isEmpty {
                    Text(vm.buildLogTail)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }
            .padding(6)
        }
        .alert("Take Control of the Linux VM Browser?", isPresented: $showControlAlert) {
            Button("Take Control (2 min)") {
                Task { _ = await controller.armLinuxVMControl() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Clicks, scrolling, and typed text will be sent to the VM's Chromium browser for two minutes. Avoid entering passwords or payment details.")
        }
    }

    private func defaultCaption(for state: String) -> String {
        switch state {
        case "stopped": return "Stopped. Files in /workspace remain saved on this Mac."
        case "not_created": return "Click Start to prepare the Linux VM image and launch Chromium."
        default: return "Start the Linux VM to view its headless browser and shell workspace."
        }
    }
}

private struct VMPrimaryActionButton: View {
    let vm: LinuxVM
    let containerAvailable: Bool
    let onStart: () -> Void
    let onStop: () -> Void

    var body: some View {
        if vm.isRunning {
            Button("Stop", systemImage: "stop.fill", role: .destructive, action: onStop)
                .buttonStyle(.bordered)
        } else if vm.isBusy {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(vm.isBuilding ? "Building…" : "Starting…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button("Cancel", action: onStop)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        } else {
            Button("Start", systemImage: "play.fill", action: onStart)
                .buttonStyle(.borderedProminent)
                .disabled(!containerAvailable)
        }
    }
}

// MARK: - Interactive Browser Viewport

private struct VMBrowserViewport: View {
    let controller: BridgeController
    let vmStore: VMStore
    @Binding var typedText: String
    let onRequestControl: () -> Void

    var body: some View {
        let vm = vmStore.vm
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .underPageBackgroundColor))

            if let image = vmStore.screenImage, vm.isRunning {
                InteractiveVMCanvas(
                    image: image,
                    isArmed: vmStore.isControlArmed,
                    controlUntil: vmStore.controlUntil,
                    typedText: $typedText,
                    onTapNormalized: { x, y in
                        Task { await controller.sendLinuxVMInput(action: "tap", args: ["x": x, "y": y]) }
                    },
                    onScroll: { dy in
                        Task { await controller.sendLinuxVMInput(action: "scroll", args: ["dy": dy]) }
                    },
                    onSendText: { text in
                        Task { await controller.sendLinuxVMInput(action: "type", args: ["text": text]) }
                    },
                    onSendKey: { key in
                        Task { await controller.sendLinuxVMInput(action: "key", args: ["key": key]) }
                    },
                    onBack: { Task { await controller.sendLinuxVMInput(action: "back") } },
                    onReload: { Task { await controller.sendLinuxVMInput(action: "reload") } },
                    onRequestControl: onRequestControl,
                    onReleaseControl: { vmStore.disarmControl() }
                )
            } else {
                ContentUnavailableView {
                    Label(
                        vm.isRunning ? "Waiting for Browser Frame" : vm.stateLabel,
                        systemImage: vm.isRunning ? "globe" : "cpu"
                    )
                } description: {
                    Text(placeholderCopy(for: vm))
                }
            }
        }
        .aspectRatio(vm.isRunning ? (16.0 / 10.0) : nil, contentMode: .fit)
        .frame(maxWidth: .infinity)
        .frame(height: vm.isRunning ? nil : 240)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(vmStore.isControlArmed ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: vmStore.isControlArmed ? 2 : 1)
        )
    }

    private func placeholderCopy(for vm: LinuxVM) -> String {
        switch vm.state {
        case "running": return "Chromium is starting up and rendering the first screenshot…"
        case "building_image": return "Building Python 3.12 + Chromium image once (a few minutes)…"
        case "starting": return "Booting the Apple container micro-VM…"
        case "error": return vm.detail.isEmpty ? "The Linux VM reported an error." : vm.detail
        default: return "Start the Linux VM to display its live browser preview here."
        }
    }
}

private struct InteractiveVMCanvas: View {
    let image: NSImage
    let isArmed: Bool
    let controlUntil: Date?
    @Binding var typedText: String
    let onTapNormalized: (Double, Double) -> Void
    let onScroll: (Int) -> Void
    let onSendText: (String) -> Void
    let onSendKey: (String) -> Void
    let onBack: () -> Void
    let onReload: () -> Void
    let onRequestControl: () -> Void
    let onReleaseControl: () -> Void

    var body: some View {
        GeometryReader { geo in
            let fitted = fittedRect(for: image, in: geo.size)
            ZStack {
                Color.black
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.medium)
                    .frame(width: fitted.width, height: fitted.height)
                    .position(x: fitted.midX, y: fitted.midY)
                    .allowsHitTesting(false)

                if isArmed {
                    ScrollWheelOverlay(onScroll: onScroll)
                        .frame(width: fitted.width, height: fitted.height)
                        .position(x: fitted.midX, y: fitted.midY)

                    Color.clear
                        .contentShape(Rectangle())
                        .frame(width: fitted.width, height: fitted.height)
                        .position(x: fitted.midX, y: fitted.midY)
                        .gesture(
                            DragGesture(minimumDistance: 0).onEnded { value in
                                let dist = hypot(value.translation.width, value.translation.height)
                                if dist < 6 {
                                    let nx = min(max((value.location.x / max(fitted.width, 1)) * 1000, 0), 1000)
                                    let ny = min(max((value.location.y / max(fitted.height, 1)) * 1000, 0), 1000)
                                    onTapNormalized(Double(nx), Double(ny))
                                } else {
                                    let dy = Int(min(max(-value.translation.height * 3.0, -4000), 4000))
                                    if dy != 0 { onScroll(dy) }
                                }
                            }
                        )
                }

                VStack {
                    if isArmed, let until = controlUntil {
                        HStack {
                            VMControlCountdownBadge(until: until, onRelease: onReleaseControl)
                            Spacer()
                        }
                    }
                    Spacer()
                    if isArmed {
                        VMInputBar(
                            typedText: $typedText,
                            onSendText: onSendText,
                            onSendKey: onSendKey,
                            onBack: onBack,
                            onReload: onReload
                        )
                    } else {
                        HStack {
                            Spacer()
                            Button("Take Control", systemImage: "hand.tap", action: onRequestControl)
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                        }
                    }
                }
                .padding(10)
            }
        }
    }

    private func fittedRect(for image: NSImage, in size: CGSize) -> CGRect {
        let iw = max(image.size.width, 1)
        let ih = max(image.size.height, 1)
        let ratio = min(size.width / iw, size.height / ih)
        let w = iw * ratio
        let h = ih * ratio
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }
}

private struct VMControlCountdownBadge: View {
    let until: Date
    let onRelease: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                let remaining = max(0, Int(until.timeIntervalSince(ctx.date).rounded(.up)))
                Label("Control Active · \(remaining)s", systemImage: "hand.tap.fill")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
            }
            Button("End", action: onRelease)
                .buttonStyle(.bordered)
                .controlSize(.mini)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: Capsule())
    }
}

private struct VMInputBar: View {
    @Binding var typedText: String
    let onSendText: (String) -> Void
    let onSendKey: (String) -> Void
    let onBack: () -> Void
    let onReload: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            TextField("Type into browser…", text: $typedText)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .onSubmit(submit)

            Button("Send", systemImage: "arrow.up.circle.fill", action: submit)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .disabled(typedText.isEmpty)
                .help("Send typed text")

            Divider().frame(height: 16)

            Button("Enter", systemImage: "return") { onSendKey("Enter") }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Send Enter")
            Button("Backspace", systemImage: "delete.left") { onSendKey("Backspace") }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Send Backspace")
            Button("Escape", systemImage: "escape") { onSendKey("Escape") }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Send Escape")
            Button("Back", systemImage: "chevron.left", action: onBack)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Browser Back")
            Button("Reload", systemImage: "arrow.clockwise", action: onReload)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Reload Page")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func submit() {
        let text = typedText
        typedText = ""
        guard !text.isEmpty else { return }
        onSendText(text)
    }
}

// MARK: - Other Local Container VMs

private struct OtherVMsSection: View {
    let controller: BridgeController
    let vmStore: VMStore

    var body: some View {
        GroupBox {
            VStack(spacing: 0) {
                ForEach(vmStore.otherVMs) { vm in
                    if vm.id != vmStore.otherVMs.first?.id {
                        Divider()
                    }
                    ContainerVMRow(
                        vm: vm,
                        isBusy: vm.isBusy || vmStore.toggleInFlight == vm.id,
                        anyToggleInFlight: vmStore.toggleInFlight != nil,
                        onToggle: { Task { await controller.toggleContainerVM(vm) } }
                    )
                }
            }
            .padding(2)
        } label: {
            HStack {
                Text("Other Local VMs")
                    .font(.headline)
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") {
                    Task { await controller.refreshContainerVMs() }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Refresh Apple container VMs")
            }
        }
    }
}

struct ContainerVMRow: View {
    let vm: LinuxVMEntry
    let isBusy: Bool
    let anyToggleInFlight: Bool
    let onToggle: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "desktopcomputer")
                .foregroundStyle(vm.isRunning ? Color.accentColor : .secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(vm.displayName)
                    .font(.body)
                    .lineLimit(1)
                Text(vm.specSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if isBusy {
                ProgressView().controlSize(.small)
            } else {
                Toggle(
                    vm.displayName,
                    isOn: Binding(get: { vm.isRunning }, set: { _ in onToggle() })
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(anyToggleInFlight)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 4)
    }
}

// MARK: - Recent VM Commands

private struct RecentVMCommandsSection: View {
    let commands: [LinuxVMCommand]
    let isRunning: Bool

    var body: some View {
        GroupBox {
            if commands.isEmpty {
                Text(isRunning
                     ? "No commands run yet. Ask an MCP agent to open a URL or run a shell command in the Linux VM."
                     : "Recent shell commands and browser steps will appear here once the Linux VM runs.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(commands) { cmd in
                        if cmd.id != commands.first?.id {
                            Divider()
                        }
                        VMCommandRow(command: cmd)
                    }
                }
                .padding(2)
            }
        } label: {
            HStack {
                Text("Recent Commands")
                    .font(.headline)
                Spacer()
                Text("\(commands.count) kept")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct VMCommandRow: View {
    let command: LinuxVMCommand

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(command.sourceLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 52, alignment: .leading)
                Text(command.command)
                    .font(.system(.callout, design: .monospaced))
                    .lineLimit(2)
                    .textSelection(.enabled)
                Spacer(minLength: 6)
                Text(command.statusLabel)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(command.statusTint)
                if command.durationMs > 0 {
                    Text(verbatim: "\(command.durationMs) ms")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Text(command.date, format: .dateTime.hour().minute().second())
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
            if !command.output.isEmpty {
                Text(command.output)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(.leading, 60)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 4)
    }
}

// MARK: - Shared Native Status Badge

struct StatusBadge: View {
    let text: String
    let tint: Color

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(tint)
                .frame(width: 7, height: 7)
            Text(text)
                .font(.caption.weight(.medium))
        }
        .foregroundStyle(tint == .secondary ? Color.secondary : tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(tint.opacity(0.14), in: Capsule())
    }
}

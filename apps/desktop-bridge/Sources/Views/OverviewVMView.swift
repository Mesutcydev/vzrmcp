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

    @State private var showControlAlert = false
    @State private var typedText = ""

    private let ramOptions = [1024, 2048, 4096, 8192]

    var body: some View {
        let vm = vmStore.vm
        VZPage {
            VMBrowserViewport(
                controller: controller,
                vmStore: vmStore,
                typedText: $typedText,
                onRequestControl: { showControlAlert = true }
            )
            .frame(maxHeight: 380)

            if !vmStore.containerAvailable {
                VZBanner(
                    status: .caution,
                    title: "Apple container CLI is not installed",
                    message: "Run brew install container to enable the Linux VM."
                ) {
                    Button("Copy Command") { controller.copy("brew install container", label: "Install command") }
                        .buttonStyle(.bordered)
                    Button("Re-check") { Task { await controller.refreshLinuxVM() } }
                        .buttonStyle(.borderedProminent)
                }
            }

            DotCard(
                "Machine",
                trailing: { StatusBadge(text: vm.stateLabel, status: vm.status) }
            ) {
                VStack(alignment: .leading, spacing: VZ.Space.sm) {
                    if vm.isRunning {
                        VZKeyValue(key: "Page", value: vm.pageLabel)
                        if !vm.browserURL.isEmpty && vm.browserURL != "about:blank" {
                            VZKeyValue(key: "Address", value: vm.browserURL)
                        }
                    } else if !vm.detail.isEmpty {
                        Text(vm.detail)
                            .font(VZ.Font.secondary)
                            .foregroundStyle(vm.state == "error" ? VZ.Palette.beacon : VZ.Palette.inkSecondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    VZKeyValue(key: "System", value: vm.os)
                    VZKeyValue(key: "Resources", value: "\(String(vm.cpus)) CPUs · \(vmStore.memoryLabel) RAM")
                    HStack {
                        FieldPrint(text: "Workspace")
                        Spacer()
                        Button(vm.workspacePath, systemImage: "folder") { controller.revealLinuxVMWorkspace() }
                            .buttonStyle(.link)
                            .disabled(vm.workspaceHost.isEmpty)
                    }
                    if vm.isBuilding && !vm.buildLogTail.isEmpty {
                        DotRule(color: VZ.Palette.hairline)
                        DisclosureGroup("Build Log") {
                            VZCodeBlock(text: vm.buildLogTail)
                        }
                    }
                }
            }

            if !vmStore.otherVMs.isEmpty {
                DotCard("Other Virtual Machines") {
                    VStack(spacing: 0) {
                        ForEach(Array(vmStore.otherVMs.enumerated()), id: \.element.id) { index, other in
                            if index > 0 {
                                DotRule(color: VZ.Palette.hairline)
                                    .padding(.vertical, VZ.Space.xs)
                            }
                            ContainerVMRow(
                                vm: other,
                                isBusy: other.isBusy || vmStore.toggleInFlight == other.id,
                                anyToggleInFlight: vmStore.toggleInFlight != nil,
                                onToggle: { Task { await controller.toggleContainerVM(other) } }
                            )
                        }
                    }
                }
            }

            DotCard("Recent Commands") {
                if vm.history.isEmpty {
                    Text(vm.isRunning
                         ? "Nothing yet. Ask an agent to open a page or run a command in the VM."
                         : "Commands and browser steps run in the VM will appear here.")
                        .font(VZ.Font.secondary)
                        .foregroundStyle(VZ.Palette.inkSecondary)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(vm.history.enumerated()), id: \.element.id) { index, cmd in
                            if index > 0 {
                                DotRule(color: VZ.Palette.hairline)
                                    .padding(.vertical, VZ.Space.xs)
                            }
                            VMCommandRow(command: cmd)
                        }
                    }
                }
            }
        }
        .navigationTitle("Linux VM")
        .navigationSubtitle(vm.isRunning ? vm.pageLabel : vm.stateLabel)
        .toolbar {
            ToolbarItemGroup {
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
                    Label("Memory", systemImage: "memorychip")
                }
                .help("VM memory (applies on restart)")

                VMPrimaryActionButton(
                    vm: vm,
                    containerAvailable: vmStore.containerAvailable,
                    onStart: { Task { await controller.startLinuxVM() } },
                    onStop: { Task { await controller.stopLinuxVM() } }
                )
            }
        }
        .alert("Take Control of the VM Browser?", isPresented: $showControlAlert) {
            Button("Take Control (2 min)") { Task { _ = await controller.armLinuxVMControl() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Clicks, scrolling and typing go to the VM's browser for two minutes. Avoid entering passwords or payment details.")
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
                        .lineLimit(3)
                        .frame(maxWidth: 420)
                } actions: {
                    if vm.state == "error" && vmStore.containerAvailable {
                        Button("Retry", systemImage: "arrow.clockwise") {
                            Task { await controller.startLinuxVM() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .aspectRatio(vm.isRunning ? (16.0 / 10.0) : nil, contentMode: .fit)
        .frame(maxWidth: .infinity)
        .frame(height: vm.isRunning ? nil : 240)
        .background(VZ.Surface.stage)
        .clipShape(RoundedRectangle(cornerRadius: VZ.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: VZ.Radius.card, style: .continuous)
                .strokeBorder(vmStore.isControlArmed ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: vmStore.isControlArmed ? 2 : 1)
        )
    }

    private func placeholderCopy(for vm: LinuxVM) -> String {
        switch vm.state {
        case "running": return "Chromium is starting up and rendering the first screenshot…"
        case "building_image": return "Building Python 3.12 + Chromium image once (a few minutes)…"
        case "starting": return "Booting the Apple container micro-VM…"
        case "error":
            let cleaned = vm.detail.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? "The Linux VM reported an error." : cleaned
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
                Label(title: { Text(verbatim: "Control Active · \(String(remaining))s") }, icon: { Image(systemName: "hand.tap.fill") })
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

            VZIconButton(title: "Send typed text", symbol: "arrow.up.circle.fill", action: submit)
                .disabled(typedText.isEmpty)

            Divider().frame(height: 16)

            VZIconButton(title: "Send Enter", symbol: "return") { onSendKey("Enter") }
            VZIconButton(title: "Send Backspace", symbol: "delete.left") { onSendKey("Backspace") }
            VZIconButton(title: "Send Escape", symbol: "escape") { onSendKey("Escape") }
            VZIconButton(title: "Browser Back", symbol: "chevron.left", action: onBack)
            VZIconButton(title: "Reload Page", symbol: "arrow.clockwise", action: onReload)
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

import SwiftUI

struct PhoneView: View {
    let controller: BridgeController
    let stream: PhoneStreamStore

    @State private var showURLSheet = false
    @State private var urlInput = "https://example.com"

    var body: some View {
        VStack(spacing: 0) {
            // Top control bar
            PhoneHeaderStrip(
                controller: controller,
                stream: stream,
                onOpenURL: { showURLSheet = true }
            )
            Divider()

            // Main content area
            HStack(spacing: 0) {
                // Live phone stage
                ZStack {
                    Color(nsColor: .underPageBackgroundColor)

                    if !controller.isRunning {
                        ContentUnavailableView {
                            Label("Bridge is Offline", systemImage: "power")
                        } description: {
                            Text("Start the bridge to connect to a physical iPhone, iPhone Mirroring, or Simulator.")
                        } actions: {
                            Button("Start Bridge") { controller.start() }
                                .buttonStyle(.borderedProminent)
                        }
                    } else if !controller.mirrorEnabled {
                        ContentUnavailableView {
                            Label("Phone Mirroring is Off", systemImage: "iphone.gen3")
                        } description: {
                            Text("MCP agents can still observe and control your phone when mirroring is off. Enable live mirroring only when you want to view or tap the screen here.")
                        } actions: {
                            Button("Enable Live Mirroring") { controller.setMirror(true) }
                                .buttonStyle(.borderedProminent)
                            Button("Inspect Once (OCR)") {
                                Task { await controller.observe(revealBoxes: true) }
                            }
                            .buttonStyle(.bordered)
                        }
                    } else {
                        VStack(spacing: 12) {
                            if controller.showOCROverlay {
                                HStack(spacing: 8) {
                                    Image(systemName: "viewfinder")
                                        .foregroundStyle(Color.accentColor)
                                    Text("Inspect mode active — click a highlighted box to tap by ref, or turn off Inspect for direct taps.")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Button("Done") { controller.showOCROverlay = false }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(.regularMaterial, in: Capsule())
                            }

                            PhoneCanvasView(
                                stream: stream,
                                isRunning: controller.isRunning,
                                showOCROverlay: controller.showOCROverlay,
                                observedNodes: controller.observedNodes,
                                onTapPoint: { nx, ny in
                                    Task { await controller.tapNormalized(x: nx, y: ny) }
                                },
                                onTapNode: { node in
                                    Task { await controller.tapElement(node) }
                                }
                            )
                            .aspectRatio(9.0 / 19.5, contentMode: .fit)
                            .frame(maxHeight: 560)

                            PhoneActionStrip(
                                isInspecting: controller.showOCROverlay,
                                isObserving: controller.isObserving,
                                onHome: { Task { await controller.pressButton("home") } },
                                onSwipeUp: { Task { await controller.swipe(up: true) } },
                                onSwipeDown: { Task { await controller.swipe(up: false) } },
                                onInspect: toggleInspect,
                                onOpenURL: { showURLSheet = true },
                                onLock: { Task { await controller.pressButton("lock") } }
                            )
                        }
                        .padding(20)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                Divider()

                // Right inspector column: Devices & Session Telemetry
                PhoneInspectorSidebar(controller: controller, stream: stream)
                    .frame(width: 260)
            }
        }
        .navigationTitle("Phone")
        .navigationSubtitle(controller.activeDevice?.name ?? "No Device")
        .sheet(isPresented: $showURLSheet) {
            OpenURLSheet(
                deviceName: controller.activeDevice?.name ?? "Active Device",
                urlInput: $urlInput,
                onSubmit: { url in
                    showURLSheet = false
                    Task { await controller.openURL(url) }
                },
                onCancel: { showURLSheet = false }
            )
        }
    }

    private func toggleInspect() {
        if controller.showOCROverlay {
            controller.showOCROverlay = false
        } else {
            Task { await controller.observe(revealBoxes: true) }
        }
    }
}

// MARK: - Top Control Strip

private struct PhoneHeaderStrip: View {
    let controller: BridgeController
    let stream: PhoneStreamStore
    let onOpenURL: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Toggle(
                "Mirror Screen",
                isOn: Binding(
                    get: { controller.mirrorEnabled },
                    set: { controller.setMirror($0) }
                )
            )
            .toggleStyle(.switch)
            .controlSize(.small)

            Divider().frame(height: 16)

            if let dev = controller.activeDevice {
                Label("\(dev.name) · \(dev.transportLabel)", systemImage: dev.symbol)
                    .font(.callout)
                    .lineLimit(1)
            } else {
                Text("No device selected")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if stream.isStreaming && stream.measuredFPS > 0 {
                Text(String(format: "%.1f FPS", stream.measuredFPS))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Button("Inspect", systemImage: "viewfinder") {
                if controller.showOCROverlay {
                    controller.showOCROverlay = false
                } else {
                    Task { await controller.observe(revealBoxes: true) }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!controller.isRunning || controller.isObserving)
            .keyboardShortcut("i", modifiers: .command)

            Button("Open URL…", systemImage: "globe", action: onOpenURL)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!controller.isRunning)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

// MARK: - Isolated High-Frequency Phone Canvas (Only this View observes stream.liveFrame)

private struct PhoneCanvasView: View {
    let stream: PhoneStreamStore
    let isRunning: Bool
    let showOCROverlay: Bool
    let observedNodes: [ObservedNode]
    let onTapPoint: (Int, Int) -> Void
    let onTapNode: (ObservedNode) -> Void

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black

                if let frame = stream.liveFrame {
                    Image(nsImage: frame)
                        .resizable()
                        .interpolation(.medium)
                        .aspectRatio(contentMode: .fill)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                        .allowsHitTesting(false)
                } else {
                    VStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(stream.isStreaming ? "Waiting for first frame…" : "Paused")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Color.clear
                    .contentShape(Rectangle())
                    .gesture(
                        SpatialTapGesture().onEnded { value in
                            guard isRunning, !showOCROverlay else { return }
                            let nx = max(0, min(1000, Int(value.location.x / max(1, geo.size.width) * 1000)))
                            let ny = max(0, min(1000, Int(value.location.y / max(1, geo.size.height) * 1000)))
                            onTapPoint(nx, ny)
                        }
                    )

                if showOCROverlay && !observedNodes.isEmpty {
                    ForEach(observedNodes) { node in
                        OCRBoxOverlay(node: node, containerSize: geo.size, onTap: { onTapNode(node) })
                    }
                }

                ForEach(stream.tapRipples) { ripple in
                    Circle()
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                        .background(Circle().fill(Color.accentColor.opacity(0.2)))
                        .frame(width: 28, height: 28)
                        .position(x: ripple.nx * geo.size.width, y: ripple.ny * geo.size.height)
                        .allowsHitTesting(false)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1.5)
            )
            .shadow(color: .black.opacity(0.18), radius: 12, x: 0, y: 6)
        }
    }
}

private struct OCRBoxOverlay: View {
    let node: ObservedNode
    let containerSize: CGSize
    let onTap: () -> Void

    var body: some View {
        let left = node.x1 / 1000.0 * containerSize.width
        let top = node.y1 / 1000.0 * containerSize.height
        let w = max(34, (node.x2 - node.x1) / 1000.0 * containerSize.width)
        let h = max(22, (node.y2 - node.y1) / 1000.0 * containerSize.height)
        let tint: Color = node.isSecure ? .red : (node.isHighRisk ? .orange : .accentColor)

        Button(action: onTap) {
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(tint.opacity(0.14))
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(tint, lineWidth: 1.5)
                Text("\(node.ref) \(node.label)")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(tint, in: RoundedRectangle(cornerRadius: 3, style: .continuous))
            }
            .frame(width: w, height: h)
        }
        .buttonStyle(.plain)
        .position(x: left + w / 2, y: top + h / 2)
        .help("\(node.ref) · \(node.label)")
    }
}

// MARK: - Action Strip & Right Inspector

private struct PhoneActionStrip: View {
    let isInspecting: Bool
    let isObserving: Bool
    let onHome: () -> Void
    let onSwipeUp: () -> Void
    let onSwipeDown: () -> Void
    let onInspect: () -> Void
    let onOpenURL: () -> Void
    let onLock: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button("Home", systemImage: "house", action: onHome)
            Button("Swipe Up", systemImage: "arrow.up", action: onSwipeUp)
            Button("Swipe Down", systemImage: "arrow.down", action: onSwipeDown)
            Button(isInspecting ? "Hide OCR" : "Inspect", systemImage: "viewfinder", action: onInspect)
                .disabled(isObserving)
            Button("URL", systemImage: "globe", action: onOpenURL)
            Button("Lock", systemImage: "lock", action: onLock)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }
}

private struct PhoneInspectorSidebar: View {
    let controller: BridgeController
    let stream: PhoneStreamStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox("Available Devices") {
                    if controller.devices.isEmpty {
                        Text(controller.isRunning ? "Scanning for iPhones & Simulators…" : "Start the bridge to discover devices.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(4)
                    } else {
                        VStack(spacing: 4) {
                            ForEach(controller.devices) { dev in
                                let isSelected = controller.activeDevice?.id == dev.id
                                Button {
                                    Task { await controller.selectDevice(dev) }
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: dev.symbol)
                                            .foregroundStyle(dev.connected ? Color.accentColor : .secondary)
                                            .frame(width: 18)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(dev.name)
                                                .font(.callout.weight(isSelected ? .semibold : .regular))
                                                .lineLimit(1)
                                            Text("\(dev.transportLabel) · \(dev.connected ? "Connected" : "Offline")")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        if isSelected {
                                            Image(systemName: "checkmark")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(Color.accentColor)
                                        }
                                    }
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 5)
                                    .background(
                                        isSelected ? Color.accentColor.opacity(0.12) : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                GroupBox("Session") {
                    LabeledContent("Status", value: controller.statusCaption)
                    LabeledContent("Frame", value: "#\(stream.frameSeq)")
                    LabeledContent("OCR Elements", value: "\(controller.observedNodes.count)")
                    LabeledContent("Redacted Secrets", value: "\(controller.redactionCount)")
                }
                .font(.caption)
            }
            .padding(14)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

// MARK: - Native Open URL Sheet

private struct OpenURLSheet: View {
    let deviceName: String
    @Binding var urlInput: String
    let onSubmit: (String) -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Open URL on \(deviceName)")
                .font(.headline)
            Text("Opens this address in Safari on the active device.")
                .font(.callout)
                .foregroundStyle(.secondary)
            TextField("https://example.com", text: $urlInput)
                .textFieldStyle(.roundedBorder)
                .onSubmit { onSubmit(urlInput) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Open in Safari") { onSubmit(urlInput) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}

import SwiftUI

struct PhoneView: View {
    let controller: BridgeController
    let stream: PhoneStreamStore

    @State private var showURLSheet = false
    @State private var showInspector = true
    @State private var urlInput = "https://example.com"

    var body: some View {
        ZStack {
            VZ.Surface.stage
            stage
        }
        .inspector(isPresented: $showInspector) {
            PhoneInspector(controller: controller, stream: stream)
                .inspectorColumnWidth(min: 220, ideal: VZ.Layout.inspectorWidth, max: 320)
        }
        .navigationTitle("Phone")
        .navigationSubtitle(controller.activeDevice?.name ?? "No device")
        .toolbar {
            ToolbarItemGroup {
                Toggle(isOn: Binding(get: { controller.mirrorEnabled }, set: { controller.setMirror($0) })) {
                    Label("Mirror", systemImage: "rectangle.on.rectangle")
                }
                .help("Show the live phone screen")

                Button("Inspect", systemImage: "viewfinder", action: toggleInspect)
                    .disabled(!controller.isRunning || controller.isObserving)
                    .keyboardShortcut("i", modifiers: .command)
                    .help("Outline tappable text on screen (⌘I)")

                Button("Open URL", systemImage: "globe") { showURLSheet = true }
                    .disabled(!controller.isRunning)

                Button("Details", systemImage: "sidebar.trailing") { showInspector.toggle() }
                    .help("Show or hide details")
            }
        }
        .sheet(isPresented: $showURLSheet) {
            OpenURLSheet(
                deviceName: controller.activeDevice?.name ?? "the phone",
                urlInput: $urlInput,
                onSubmit: { url in
                    showURLSheet = false
                    Task { await controller.openURL(url) }
                },
                onCancel: { showURLSheet = false }
            )
        }
    }

    @ViewBuilder
    private var stage: some View {
        if !controller.isRunning {
            ContentUnavailableView {
                Label("Bridge Is Off", systemImage: "power")
            } description: {
                Text("Start the bridge to connect an iPhone, iPhone Mirroring or the Simulator.")
            } actions: {
                Button("Start Bridge") { controller.start() }.buttonStyle(.borderedProminent)
            }
        } else if !controller.mirrorEnabled {
            ContentUnavailableView {
                Label("Mirroring Is Off", systemImage: "iphone.gen3")
            } description: {
                Text("Agents can still see and control the phone. Turn on mirroring to watch and tap it here.")
            } actions: {
                Button("Turn On Mirroring") { controller.setMirror(true) }.buttonStyle(.borderedProminent)
            }
        } else {
            VStack(spacing: VZ.Space.lg) {
                PhoneCanvasView(
                    stream: stream,
                    isRunning: controller.isRunning,
                    showOCROverlay: controller.showOCROverlay,
                    observedNodes: controller.observedNodes,
                    onTapPoint: { nx, ny in Task { await controller.tapNormalized(x: nx, y: ny) } },
                    onTapNode: { node in Task { await controller.tapElement(node) } }
                )
                .aspectRatio(9.0 / 19.5, contentMode: .fit)
                .frame(maxHeight: 580)

                PhoneActionStrip(
                    onHome: { Task { await controller.pressButton("home") } },
                    onSwipeUp: { Task { await controller.swipe(up: true) } },
                    onSwipeDown: { Task { await controller.swipe(up: false) } },
                    onLock: { Task { await controller.pressButton("lock") } }
                )
            }
            .padding(VZ.Space.xl)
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
    let onHome: () -> Void
    let onSwipeUp: () -> Void
    let onSwipeDown: () -> Void
    let onLock: () -> Void

    var body: some View {
        ControlGroup {
            Button("Home", systemImage: "house", action: onHome)
            Button("Swipe Up", systemImage: "arrow.up", action: onSwipeUp)
            Button("Swipe Down", systemImage: "arrow.down", action: onSwipeDown)
            Button("Lock", systemImage: "lock", action: onLock)
        }
        .controlGroupStyle(.navigation)
        .labelStyle(.iconOnly)
        .fixedSize()
    }
}

private struct PhoneInspector: View {
    let controller: BridgeController
    let stream: PhoneStreamStore

    var body: some View {
        Form {
            Section("Devices") {
                if controller.devices.isEmpty {
                    Text(controller.isRunning ? "Looking for devices…" : "Start the bridge to find devices.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(controller.devices) { dev in
                        InspectorDeviceRow(
                            device: dev,
                            isSelected: controller.activeDevice?.id == dev.id,
                            onSelect: { Task { await controller.selectDevice(dev) } }
                        )
                    }
                }
            }
            Section("Session") {
                VZKeyValue(key: "Status", value: controller.statusCaption)
                if stream.isStreaming && stream.measuredFPS > 0 {
                    VZKeyValue(key: "Frame rate", value: String(format: "%.0f fps", stream.measuredFPS))
                }
                VZKeyValue(key: "Text found", value: String(controller.observedNodes.count))
                VZKeyValue(key: "Secrets hidden", value: String(controller.redactionCount))
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(VZ.Palette.ground)
    }
}

private struct InspectorDeviceRow: View {
    let device: DiscoveredDevice
    let isSelected: Bool
    let onSelect: () -> Void

    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Button(action: onSelect) {
            HStack(spacing: 8) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : device.symbol)
                    .foregroundStyle(isSelected ? VZ.Palette.beacon : VZ.Palette.inkSecondary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(device.name)
                        .foregroundStyle(VZ.Palette.ink)
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        DotLED(color: device.connected ? VZ.Palette.ledGreen : VZ.Palette.ledOff, lit: device.connected, size: 5)
                        Text(verbatim: "\(device.transportLabel) · \(device.connected ? "Connected" : "Offline")")
                            .font(VZ.Font.caption)
                            .foregroundStyle(VZ.Palette.inkSecondary)
                    }
                }
                Spacer()
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(isHovered ? VZ.Palette.hairline : Color.clear))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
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

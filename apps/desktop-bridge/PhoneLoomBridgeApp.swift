import AppKit
import Combine
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import SwiftUI
import WebKit

// MARK: - Design Tokens

enum LoomPalette {
    static let canvas = Color(red: 0.035, green: 0.043, blue: 0.063)        // #090B10
    static let surface = Color(red: 0.063, green: 0.078, blue: 0.114)       // #10141D
    static let surfaceElevated = Color(red: 0.086, green: 0.106, blue: 0.153)
    static let hairline = Color.white.opacity(0.08)
    static let hairlineStrong = Color.white.opacity(0.15)
    static let ink = Color(red: 0.945, green: 0.961, blue: 0.984)
    static let inkSoft = Color(red: 0.580, green: 0.639, blue: 0.722)
    static let inkFaint = Color(red: 0.392, green: 0.455, blue: 0.545)
    static let accent = Color(red: 0.231, green: 0.510, blue: 0.965)        // #3B82F6
    static let emerald = Color(red: 0.204, green: 0.827, blue: 0.600)       // #34D399
    static let amber = Color(red: 0.984, green: 0.749, blue: 0.141)         // #FBBF24
    static let crimson = Color(red: 0.973, green: 0.443, blue: 0.443)       // #F87171
}

enum StudioTab: String, CaseIterable, Identifiable {
    case console = "Console"
    case connect = "Connect Vezir"
    case activity = "Activity"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .console: return "iphone.gen3"
        case .connect: return "qrcode"
        case .activity: return "waveform.path.ecg"
        }
    }
}

// MARK: - Server Controller

@MainActor
final class BridgeServerController: ObservableObject {
    @Published var isRunning = false
    @Published var port: Int = 7740
    @Published var bindLAN: Bool = true
    @Published var authToken: String = ""
    @Published var showToken: Bool = false
    @Published var lanIP: String = "127.0.0.1"
    @Published var statusLine: String = "Standby"
    @Published var toast: String? = nil
    @Published var consoleReloadToken = UUID()
    @Published var deviceCount: Int = 0
    @Published var pendingApprovals: Int = 0
    @Published var logs: [String] = []

    var onStateChange: ((Bool) -> Void)?

    private var process: Process?
    private var pollTimer: Timer?

    init() {
        lanIP = Self.detectLocalIP()
        let saved = UserDefaults.standard.string(forKey: "phoneloom.bridge.token") ?? ""
        if saved.isEmpty {
            let generated = Self.makeToken()
            UserDefaults.standard.set(generated, forKey: "phoneloom.bridge.token")
            authToken = generated
        } else {
            authToken = saved
        }
        appendLog("PhoneLoom Bridge initialized on \(lanIP)")
    }

    var consoleURL: URL {
        URL(string: "http://127.0.0.1:\(port)/")!
    }

    var mcpURLString: String {
        let host = bindLAN ? lanIP : "127.0.0.1"
        return "http://\(host):\(port)/mcp"
    }

    var claudeMCPConfigSnippet: String {
        """
        {
          "mcpServers": {
            "phoneloom": {
              "command": "\(resolvePhonedBinary()?.path ?? "phoned")",
              "args": ["mcp"]
            }
          }
        }
        """
    }

    func toggle() {
        isRunning ? stop() : start()
    }

    func regenerateToken() {
        guard !isRunning else { return }
        authToken = Self.makeToken()
        UserDefaults.standard.set(authToken, forKey: "phoneloom.bridge.token")
        flashToast("Rotated Bearer token")
    }

    func start() {
        guard !isRunning else { return }
        lanIP = Self.detectLocalIP()
        UserDefaults.standard.set(authToken, forKey: "phoneloom.bridge.token")

        guard let binary = resolvePhonedBinary() else {
            statusLine = "phoned binary missing"
            appendLog("ERROR: bundled phoned binary not found")
            return
        }

        let proc = Process()
        proc.executableURL = binary
        let host = bindLAN ? "0.0.0.0" : "127.0.0.1"
        var args = ["serve", "--host", host, "--port", "\(port)"]
        let trimmed = authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            args.append(contentsOf: ["--token", trimmed])
        }
        proc.arguments = args

        let pipe = Pipe()
        proc.standardError = pipe
        proc.standardOutput = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let line = String(data: data, encoding: .utf8) else { return }
            let cleaned = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return }
            Task { @MainActor in
                self?.appendLog(cleaned)
            }
        }

        proc.terminationHandler = { [weak self] _ in
            pipe.fileHandleForReading.readabilityHandler = nil
            Task { @MainActor in
                self?.isRunning = false
                self?.process = nil
                self?.pollTimer?.invalidate()
                self?.pollTimer = nil
                self?.deviceCount = 0
                self?.pendingApprovals = 0
                self?.statusLine = "Standby"
                self?.onStateChange?(false)
                self?.appendLog("Bridge stopped")
            }
        }

        do {
            try proc.run()
            self.process = proc
            self.isRunning = true
            self.statusLine = "Live · \(host):\(port)"
            self.onStateChange?(true)
            appendLog("Started phoned on \(host):\(port)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) { [weak self] in
                self?.consoleReloadToken = UUID()
                self?.refreshStats()
            }
            pollTimer?.invalidate()
            pollTimer = Timer.scheduledTimer(withTimeInterval: 8.0, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refreshStats() }
            }
        } catch {
            self.statusLine = "Failed to start"
            appendLog("ERROR: \(error.localizedDescription)")
        }
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
        if let proc = process {
            proc.terminate()
            process = nil
        }
        isRunning = false
        deviceCount = 0
        pendingApprovals = 0
        statusLine = "Standby"
        onStateChange?(false)
    }

    func reloadConsole() {
        consoleReloadToken = UUID()
        refreshStats()
        flashToast("Console refreshed")
    }

    func openInBrowser() {
        if !isRunning { start() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let url = self?.consoleURL else { return }
            NSWorkspace.shared.open(url)
        }
    }

    func copy(_ text: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        flashToast("\(label) copied")
    }

    private func appendLog(_ text: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let prefix = formatter.string(from: Date())
        for line in text.split(separator: "\n") {
            logs.insert("[\(prefix)] \(line)", at: 0)
        }
        if logs.count > 120 {
            logs = Array(logs.prefix(120))
        }
    }

    private func flashToast(_ message: String) {
        withAnimation(.spring(response: 0.25, dampingFraction: 1.0)) {
            toast = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            if self?.toast == message {
                withAnimation(.spring(response: 0.25, dampingFraction: 1.0)) {
                    self?.toast = nil
                }
            }
        }
    }

    private func refreshStats() {
        guard isRunning else { return }
        let base = "http://127.0.0.1:\(port)"
        Task {
            if let url = URL(string: "\(base)/api/v1/devices"),
               let (data, _) = try? await URLSession.shared.data(from: url),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let devices = obj["devices"] as? [[String: Any]] {
                self.deviceCount = devices.count
            }
            if let url = URL(string: "\(base)/api/v1/approvals"),
               let (data, _) = try? await URLSession.shared.data(from: url),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let pending = obj["pending"] as? [[String: Any]] {
                self.pendingApprovals = pending.count
            }
        }
    }

    func resolvePhonedBinary() -> URL? {
        if let bundled = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("phoned"),
           FileManager.default.isExecutableFile(atPath: bundled.path) {
            return bundled
        }
        let fallback = URL(fileURLWithPath: "/Users/m/.gemini/antigravity/scratch/phoneloom/target/release/phoned")
        if FileManager.default.isExecutableFile(atPath: fallback.path) {
            return fallback
        }
        return nil
    }

    private static func makeToken() -> String {
        "pl-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(14).lowercased())"
    }

    private static func detectLocalIP() -> String {
        var address = "127.0.0.1"
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return address }
        defer { freeifaddrs(ifaddr) }

        for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let interface = ptr.pointee
            let addrFamily = interface.ifa_addr.pointee.sa_family
            if addrFamily == UInt8(AF_INET) {
                let name = String(cString: interface.ifa_name)
                if name == "en0" || name == "en1" {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    getnameinfo(
                        interface.ifa_addr,
                        socklen_t(interface.ifa_addr.pointee.sa_len),
                        &hostname,
                        socklen_t(hostname.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    )
                    let candidate = String(cString: hostname)
                    if !candidate.isEmpty && !candidate.hasPrefix("169.254.") {
                        address = candidate
                        break
                    }
                }
            }
        }
        return address
    }
}

// MARK: - Embedded WebView & QR Helper

struct EmbeddedConsoleWebView: NSViewRepresentable {
    let url: URL
    let reloadToken: UUID

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.setValue(false, forKey: "drawsBackground")
        context.coordinator.lastToken = reloadToken
        webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        if context.coordinator.lastToken != reloadToken {
            context.coordinator.lastToken = reloadToken
            webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        }
    }

    final class Coordinator {
        var lastToken: UUID?
    }
}

func generateQRCode(from text: String) -> NSImage? {
    let context = CIContext()
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(text.utf8)
    filter.correctionLevel = "M"
    guard let output = filter.outputImage else { return nil }
    let scaled = output.transformed(by: CGAffineTransform(scaleX: 7, y: 7))
    guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
    return NSImage(cgImage: cgImage, size: NSSize(width: 148, height: 148))
}

// MARK: - Tactile Button Style (Pointer-Down Response)

struct TactileScaleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.965 : 1.0)
            .opacity(configuration.isPressed ? 0.92 : 1.0)
            .animation(.spring(response: 0.18, dampingFraction: 1.0), value: configuration.isPressed)
    }
}

// MARK: - Main Studio View

struct PhoneLoomStudioView: View {
    @ObservedObject var controller: BridgeServerController
    @State private var selectedTab: StudioTab = .console
    @Namespace private var tabNamespace

    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                unifiedToolbar
                Rectangle().fill(LoomPalette.hairline).frame(height: 1)
                contentArea
            }
            .background(LoomPalette.canvas)

            if let toast = controller.toast {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(LoomPalette.emerald)
                    Text(toast)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(LoomPalette.ink)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(LoomPalette.surfaceElevated, in: Capsule())
                .overlay(Capsule().strokeBorder(LoomPalette.hairlineStrong, lineWidth: 1))
                .shadow(color: .black.opacity(0.45), radius: 18, y: 8)
                .padding(.bottom, 18)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .preferredColorScheme(.dark)
        .frame(minWidth: 1080, minHeight: 720)
    }

    // MARK: Unified Seamless Toolbar (Sits Flush Under Traffic Lights)

    private var unifiedToolbar: some View {
        HStack(spacing: 16) {
            // Traffic-light breathing room
            Color.clear.frame(width: 68, height: 1)

            // Brand + Live Status
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: controller.isRunning
                                    ? [LoomPalette.accent, LoomPalette.emerald]
                                    : [Color.white.opacity(0.14), Color.white.opacity(0.06)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 26, height: 26)
                    Image(systemName: "sparkles")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                }

                Text("PhoneLoom")
                    .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(LoomPalette.ink)

                HStack(spacing: 5) {
                    Circle()
                        .fill(controller.isRunning ? LoomPalette.emerald : LoomPalette.inkFaint)
                        .frame(width: 6.5, height: 6.5)
                        .shadow(color: controller.isRunning ? LoomPalette.emerald.opacity(0.8) : .clear, radius: 4)
                    Text(controller.isRunning ? "LIVE · :\(controller.port)" : "STANDBY")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(controller.isRunning ? LoomPalette.emerald : LoomPalette.inkSoft)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    (controller.isRunning ? LoomPalette.emerald : Color.white).opacity(0.08),
                    in: Capsule()
                )
            }

            Spacer()

            // Center Segmented Switcher
            HStack(spacing: 2) {
                ForEach(StudioTab.allCases) { tab in
                    Button {
                        withAnimation(.spring(response: 0.28, dampingFraction: 1.0)) {
                            selectedTab = tab
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: tab.symbol)
                                .font(.system(size: 11, weight: .medium))
                            Text(tab.rawValue)
                                .font(.system(size: 12, weight: .medium))
                            if tab == .activity && controller.pendingApprovals > 0 {
                                Text("\(controller.pendingApprovals)")
                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(LoomPalette.amber, in: Capsule())
                                    .foregroundStyle(.black)
                            }
                        }
                        .foregroundStyle(selectedTab == tab ? LoomPalette.ink : LoomPalette.inkSoft)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background {
                            if selectedTab == tab {
                                Capsule()
                                    .fill(Color.white.opacity(0.12))
                                    .overlay(Capsule().strokeBorder(LoomPalette.hairlineStrong, lineWidth: 1))
                                    .matchedGeometryEffect(id: "tabPill", in: tabNamespace)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(LoomPalette.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(LoomPalette.hairline, lineWidth: 1))

            Spacer()

            // Quick Tools + Tactile Hardware Power Toggle
            HStack(spacing: 8) {
                if controller.isRunning {
                    toolbarIcon("arrow.clockwise", help: "Reload Console") { controller.reloadConsole() }
                    toolbarIcon("safari", help: "Open in Browser") { controller.openInBrowser() }
                }

                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 1.0)) {
                        controller.toggle()
                    }
                } label: {
                    HStack(spacing: 8) {
                        ZStack(alignment: controller.isRunning ? .trailing : .leading) {
                            Capsule()
                                .fill(controller.isRunning ? LoomPalette.emerald : Color.white.opacity(0.18))
                                .frame(width: 34, height: 19)
                            Circle()
                                .fill(.white)
                                .frame(width: 15, height: 15)
                                .padding(2)
                                .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                        }
                        Text(controller.isRunning ? "ON" : "OFF")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(controller.isRunning ? LoomPalette.emerald : LoomPalette.inkSoft)
                            .frame(width: 24, alignment: .leading)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(LoomPalette.surface, in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(
                            controller.isRunning ? LoomPalette.emerald.opacity(0.45) : LoomPalette.hairlineStrong,
                            lineWidth: 1
                        )
                    )
                }
                .buttonStyle(TactileScaleButtonStyle())
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 52)
        .background(Color(red: 0.047, green: 0.059, blue: 0.086))
    }

    private func toolbarIcon(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(LoomPalette.inkSoft)
                .frame(width: 28, height: 28)
                .background(LoomPalette.surface, in: Circle())
                .overlay(Circle().strokeBorder(LoomPalette.hairline, lineWidth: 1))
        }
        .buttonStyle(TactileScaleButtonStyle())
        .help(help)
    }

    // MARK: Content Switcher

    @ViewBuilder
    private var contentArea: some View {
        switch selectedTab {
        case .console:
            consoleView
        case .connect:
            connectView
        case .activity:
            activityView
        }
    }

    // MARK: Tab 1 — Embedded Live Console / Atmospheric Standby

    private var consoleView: some View {
        ZStack {
            if controller.isRunning {
                EmbeddedConsoleWebView(
                    url: controller.consoleURL,
                    reloadToken: controller.consoleReloadToken
                )
            } else {
                ZStack {
                    RadialGradient(
                        colors: [LoomPalette.accent.opacity(0.14), LoomPalette.emerald.opacity(0.04), .clear],
                        center: .center,
                        startRadius: 20,
                        endRadius: 340
                    )

                    VStack(spacing: 28) {
                        // Sculpted Power Ring Button
                        Button {
                            withAnimation(.spring(response: 0.32, dampingFraction: 1.0)) {
                                controller.start()
                            }
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(LoomPalette.surface)
                                    .frame(width: 118, height: 118)
                                    .overlay(
                                        Circle().strokeBorder(
                                            LinearGradient(
                                                colors: [LoomPalette.accent.opacity(0.8), LoomPalette.emerald.opacity(0.7)],
                                                startPoint: .topLeading,
                                                endPoint: .bottomTrailing
                                            ),
                                            lineWidth: 2
                                        )
                                    )
                                    .shadow(color: LoomPalette.accent.opacity(0.28), radius: 34)
                                Image(systemName: "power")
                                    .font(.system(size: 40, weight: .light))
                                    .foregroundStyle(.white)
                            }
                        }
                        .buttonStyle(TactileScaleButtonStyle())

                        VStack(spacing: 8) {
                            Text("Start PhoneLoom Bridge")
                                .font(.system(size: 26, weight: .semibold, design: .rounded))
                                .foregroundStyle(LoomPalette.ink)
                            Text("Press the power ring to boot the local Streamable HTTP MCP bridge,\n0..1000 viewport console, and out-of-band Policy Firewall.")
                                .font(.system(size: 13.5))
                                .foregroundStyle(LoomPalette.inkSoft)
                                .multilineTextAlignment(.center)
                                .lineSpacing(3)
                        }

                        HStack(spacing: 10) {
                            standbyChip("Vezir MCP 2025-06-18", icon: "bolt.horizontal.fill", color: LoomPalette.accent)
                            standbyChip("On-Device PII Redaction", icon: "eye.slash.fill", color: LoomPalette.emerald)
                            standbyChip("4-Tier Approval Firewall", icon: "shield.lefthalf.filled", color: LoomPalette.amber)
                        }
                    }
                    .padding(40)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func standbyChip(_ title: String, icon: String, color: Color) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 11))
                .foregroundStyle(color)
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(LoomPalette.ink.opacity(0.85))
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 7)
        .background(LoomPalette.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(LoomPalette.hairline, lineWidth: 1))
    }

    // MARK: Tab 2 — Connect Vezir & Coding Agents

    private var connectView: some View {
        ScrollView {
            HStack(alignment: .top, spacing: 20) {
                // Card 1: Vezir iOS Setup
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("VEZIR ON IPHONE")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(LoomPalette.accent)
                            Text("Pair via Local Network MCP")
                                .font(.system(size: 18, weight: .semibold, design: .rounded))
                                .foregroundStyle(LoomPalette.ink)
                        }
                        Spacer()
                        if let qr = generateQRCode(from: controller.mcpURLString) {
                            Image(nsImage: qr)
                                .interpolation(.none)
                                .resizable()
                                .frame(width: 78, height: 78)
                                .padding(6)
                                .background(.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }

                    copyField(title: "MCP ENDPOINT URL", value: controller.mcpURLString, label: "MCP URL")

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("BEARER TOKEN")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(LoomPalette.inkFaint)
                            Spacer()
                            Button(controller.showToken ? "Hide" : "Reveal") { controller.showToken.toggle() }
                                .buttonStyle(.plain)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(LoomPalette.inkSoft)
                            Button("Rotate") { controller.regenerateToken() }
                                .buttonStyle(.plain)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(controller.isRunning ? LoomPalette.inkFaint : LoomPalette.amber)
                                .disabled(controller.isRunning)
                            Button("Copy") { controller.copy(controller.authToken, label: "Token") }
                                .buttonStyle(.plain)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(LoomPalette.accent)
                        }
                        Group {
                            if controller.showToken {
                                TextField("Bearer token", text: $controller.authToken)
                            } else {
                                SecureField("Bearer token", text: $controller.authToken)
                            }
                        }
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5, design: .monospaced))
                        .padding(10)
                        .background(LoomPalette.canvas, in: RoundedRectangle(cornerRadius: 9))
                        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(LoomPalette.hairline, lineWidth: 1))
                        .disabled(controller.isRunning)
                    }

                    Toggle("Listen on Wi-Fi LAN (0.0.0.0) so your iPhone can connect", isOn: $controller.bindLAN)
                        .font(.system(size: 12.5))
                        .foregroundStyle(LoomPalette.ink)
                        .disabled(controller.isRunning)

                    Divider().overlay(LoomPalette.hairline)

                    VStack(alignment: .leading, spacing: 6) {
                        stepRow("1", "Turn PhoneLoom Bridge ON using the top-right switch.")
                        stepRow("2", "Open Vezir on iPhone › Settings › Connections › PhoneLoom.")
                        stepRow("3", "Paste the MCP URL & Bearer Token. Mutating actions ask before running.")
                    }
                }
                .padding(22)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(LoomPalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(LoomPalette.hairline, lineWidth: 1))

                // Card 2: Claude Code / Codex / Cursor MCP Config
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("CODING AGENTS")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(LoomPalette.emerald)
                        Text("Claude Code · Codex · Cursor")
                            .font(.system(size: 18, weight: .semibold, design: .rounded))
                            .foregroundStyle(LoomPalette.ink)
                    }

                    Text("Use stdio MCP directly with the bundled binary, or point any HTTP MCP client to the LAN URL on the left.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(LoomPalette.inkSoft)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("STDIO MCP CONFIG")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(LoomPalette.inkFaint)
                            Spacer()
                            Button("Copy JSON") { controller.copy(controller.claudeMCPConfigSnippet, label: "MCP JSON") }
                                .buttonStyle(.plain)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(LoomPalette.accent)
                        }
                        Text(controller.claudeMCPConfigSnippet)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(LoomPalette.ink.opacity(0.88))
                            .textSelection(.enabled)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(LoomPalette.canvas, in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(LoomPalette.hairline, lineWidth: 1))
                    }

                    copyField(title: "WEB CONSOLE URL", value: controller.consoleURL.absoluteString, label: "Console URL")
                }
                .padding(22)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(LoomPalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(LoomPalette.hairline, lineWidth: 1))
            }
            .padding(24)
        }
    }

    private func copyField(title: String, value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(LoomPalette.inkFaint)
                Spacer()
                Button("Copy") { controller.copy(value, label: label) }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(LoomPalette.accent)
            }
            Text(value)
                .font(.system(size: 12.5, design: .monospaced))
                .foregroundStyle(LoomPalette.ink)
                .textSelection(.enabled)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(LoomPalette.canvas, in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(LoomPalette.hairline, lineWidth: 1))
        }
    }

    private func stepRow(_ num: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(num)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(LoomPalette.accent)
                .frame(width: 20, height: 20)
                .background(LoomPalette.accent.opacity(0.14), in: Circle())
            Text(text)
                .font(.system(size: 12.5))
                .foregroundStyle(LoomPalette.inkSoft)
        }
    }

    // MARK: Tab 3 — Activity & Daemon Stream

    private var activityView: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                statCard("STATUS", controller.isRunning ? "ONLINE" : "STANDBY", controller.isRunning ? LoomPalette.emerald : LoomPalette.inkSoft)
                statCard("DISCOVERED DEVICES", controller.isRunning ? "\(controller.deviceCount)" : "—", LoomPalette.accent)
                statCard("PENDING APPROVALS", controller.isRunning ? "\(controller.pendingApprovals)" : "—", controller.pendingApprovals > 0 ? LoomPalette.amber : LoomPalette.emerald)
                statCard("BIND ADDRESS", controller.bindLAN ? "0.0.0.0:\(controller.port)" : "127.0.0.1:\(controller.port)", LoomPalette.ink)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("DAEMON LOG STREAM")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(LoomPalette.inkFaint)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(controller.logs.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(LoomPalette.inkSoft)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(14)
                }
                .background(LoomPalette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(LoomPalette.hairline, lineWidth: 1))
            }
        }
        .padding(24)
    }

    private func statCard(_ label: String, _ value: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(LoomPalette.inkFaint)
            Text(value)
                .font(.system(size: 18, weight: .bold, design: .rounded))
                .foregroundStyle(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(LoomPalette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(LoomPalette.hairline, lineWidth: 1))
    }
}

// MARK: - App Delegate + Menu Bar Companion

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller = BridgeServerController()
    var window: NSWindow?
    var statusItem: NSStatusItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)

        let hosting = NSHostingController(rootView: PhoneLoomStudioView(controller: controller))
        let win = NSWindow(contentViewController: hosting)
        win.title = "PhoneLoom Bridge"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        win.isMovableByWindowBackground = true
        win.backgroundColor = NSColor(red: 0.035, green: 0.043, blue: 0.063, alpha: 1.0)
        win.setContentSize(NSSize(width: 1180, height: 750))
        win.minSize = NSSize(width: 980, height: 660)
        win.isReleasedWhenClosed = false
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = win

        setupStatusBar()
        controller.onStateChange = { [weak self] _ in
            self?.refreshMenuBar()
        }
    }

    private func setupStatusBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.statusItem = item
        refreshMenuBar()
    }

    private func refreshMenuBar() {
        guard let item = statusItem else { return }
        if let btn = item.button {
            let symbol = controller.isRunning ? "antenna.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash"
            btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "PhoneLoom Bridge")
        }
        let menu = NSMenu()
        let status = NSMenuItem(title: controller.isRunning ? "Bridge: ON (:\(controller.port))" : "Bridge: OFF", action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())

        let toggleItem = NSMenuItem(
            title: controller.isRunning ? "Turn Server OFF" : "Turn Server ON",
            action: #selector(toggleFromMenu),
            keyEquivalent: "t"
        )
        toggleItem.target = self
        menu.addItem(toggleItem)

        let showItem = NSMenuItem(title: "Show Console Window", action: #selector(showWindow), keyEquivalent: "o")
        showItem.target = self
        menu.addItem(showItem)
        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit PhoneLoom Bridge", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        item.menu = menu
    }

    @objc private func toggleFromMenu() { controller.toggle() }

    @objc private func showWindow() {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func quitApp() {
        controller.stop()
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.stop()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
@MainActor
struct PhoneLoomBridgeLauncher {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}

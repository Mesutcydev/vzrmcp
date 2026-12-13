import AppKit
import Combine
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import SwiftUI

// MARK: - Models

enum StudioTab: String, CaseIterable, Identifiable {
    case live = "Live"
    case connect = "Connect"
    case firewall = "Firewall"

    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .live: return "iphone.gen3"
        case .connect: return "qrcode"
        case .firewall: return "shield.lefthalf.filled"
        }
    }
}

enum AppearanceMode: String, CaseIterable {
    case system = "System"
    case light = "Light"
    case dark = "Dark"

    var next: AppearanceMode {
        switch self {
        case .system: return .light
        case .light: return .dark
        case .dark: return .system
        }
    }

    var symbol: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max.fill"
        case .dark: return "moon.fill"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

struct DiscoveredDevice: Identifiable, Equatable {
    let id: String
    let name: String
    let transport: String
    let osVersion: String
    let connected: Bool

    var iconName: String {
        switch transport {
        case "coredevice": return "iphone"
        case "macos_continuity_mirror": return "macbook.and.iphone"
        case "simctl": return "apps.iphone"
        default: return "sparkles"
        }
    }

    var badgeColor: Color {
        switch transport {
        case "coredevice": return .blue
        case "macos_continuity_mirror": return .indigo
        case "simctl": return .teal
        default: return .purple
        }
    }

    var transportLabel: String {
        switch transport {
        case "coredevice": return "Wi-Fi / USB"
        case "macos_continuity_mirror": return "iPhone Mirroring"
        case "simctl": return "Simulator"
        default: return "Demo"
        }
    }
}

struct ObservedNode: Identifiable, Equatable {
    let id: String
    let ref: String
    let label: String
    let x1: Double
    let y1: Double
    let x2: Double
    let y2: Double
    let isSecure: Bool

    var isHighRisk: Bool {
        let lower = label.lowercased()
        return ["pay", "buy", "delete", "transfer", "checkout", "erase", "remove"].contains { lower.contains($0) }
    }
}

struct PendingApproval: Identifiable, Equatable {
    let id: String
    let riskLevel: String
    let reason: String
    let expectedFrameSeq: Int
}

struct ActivityEvent: Identifiable {
    let id = UUID()
    let timestamp: String
    let icon: String
    let tint: Color
    let title: String
    let detail: String?
}

struct TapRipple: Identifiable {
    let id = UUID()
    let nx: CGFloat
    let ny: CGFloat
}

// MARK: - Native MJPEG Stream Client (Zero WebView Seam)

final class MJPEGStreamClient: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var buffer = Data()
    private var isStopped = false
    private let onFrame: @Sendable (NSImage) -> Void
    private let onError: @Sendable (String) -> Void

    private static let boundaryData = Data("--phoneloomframe\r\n".utf8)
    private static let headerEndData = Data("\r\n\r\n".utf8)
    private static let jpegSOI = Data([0xFF, 0xD8])
    private static let jpegEOI = Data([0xFF, 0xD9])

    init(
        onFrame: @escaping @Sendable (NSImage) -> Void,
        onError: @escaping @Sendable (String) -> Void
    ) {
        self.onFrame = onFrame
        self.onError = onError
        super.init()
    }

    func start(url: URL) {
        stop()
        lock.lock()
        isStopped = false
        buffer.removeAll(keepingCapacity: true)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60 * 60 * 24
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInteractive
        let sess = URLSession(configuration: config, delegate: self, delegateQueue: q)
        let t = sess.dataTask(with: url)
        self.session = sess
        self.task = t
        lock.unlock()
        t.resume()
    }

    func stop() {
        lock.lock()
        isStopped = true
        let t = task
        let s = session
        task = nil
        session = nil
        buffer.removeAll(keepingCapacity: false)
        lock.unlock()
        t?.cancel()
        s?.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        if isStopped {
            lock.unlock()
            return
        }
        buffer.append(data)
        // Guard against unbounded growth if malformed
        if buffer.count > 4 * 1024 * 1024 {
            buffer.removeAll(keepingCapacity: true)
            lock.unlock()
            return
        }

        var extractedFrames: [Data] = []
        while true {
            guard let startRange = buffer.range(of: Self.jpegSOI) else { break }
            let searchRange = startRange.upperBound..<buffer.endIndex
            guard let endRange = buffer.range(of: Self.jpegEOI, in: searchRange) else { break }
            let jpegData = buffer.subdata(in: startRange.lowerBound..<endRange.upperBound)
            extractedFrames.append(jpegData)
            buffer.removeSubrange(buffer.startIndex..<endRange.upperBound)
        }
        lock.unlock()

        // Only decode the newest frame if multiple arrived in one chunk
        if let latest = extractedFrames.last, let img = NSImage(data: latest) {
            onFrame(img)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let stopped = isStopped
        lock.unlock()
        if stopped { return }
        if let err = error as NSError?, err.code == NSURLErrorCancelled { return }
        onError(error?.localizedDescription ?? "Stream ended")
    }
}

// MARK: - Native Vibrancy Background Helper

struct VisualEffectSurface: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = blendingMode
        v.state = .active
        return v
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}

// MARK: - Bridge Server + Live Device Controller

@MainActor
final class BridgeServerController: ObservableObject {
    @Published var isRunning = false
    @Published var port: Int = 7740
    @Published var bindLAN: Bool = true
    @Published var authToken: String = ""
    @Published var showToken: Bool = false
    @Published var lanIP: String = "127.0.0.1"
    @Published var toast: String? = nil

    // Live device & stream state
    @Published var devices: [DiscoveredDevice] = []
    @Published var activeTransport: String = ""
    @Published var liveFrame: NSImage? = nil
    @Published var isStreaming: Bool = false
    @Published var isObserving: Bool = false
    @Published var showOCROverlay: Bool = false
    @Published var observedNodes: [ObservedNode] = []
    @Published var frameSeq: Int = 0
    @Published var redactionCount: Int = 0
    @Published var statusCaption: String = "Ready"
    @Published var pendingApprovals: [PendingApproval] = []
    @Published var events: [ActivityEvent] = []
    @Published var logs: [String] = []
    @Published var tapRipples: [TapRipple] = []
    @Published var lastTicketReplay: [String: (action: String, ref: String, label: String)] = [:]

    var onStateChange: ((Bool) -> Void)?

    private var process: Process?
    private var pollTimer: Timer?
    private var streamClient: MJPEGStreamClient?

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
        appendLog("PhoneLoom Bridge ready on \(lanIP)")
    }

    var activeDevice: DiscoveredDevice? {
        devices.first(where: { $0.transport == activeTransport })
            ?? devices.first(where: { $0.connected })
            ?? devices.first
    }

    var baseURL: String { "http://127.0.0.1:\(port)" }
    var consoleURL: URL { URL(string: "\(baseURL)/")! }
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

    var pairingQRPayload: String {
        """
        {"type":"phoneloom_mcp","name":"PhoneLoom","url":"\(mcpURLString)","token":"\(authToken)"}
        """
    }

    // MARK: Server Lifecycle

    func toggle() {
        isRunning ? stop() : start()
    }

    func rotateToken() {
        let next = Self.makeToken()
        authToken = next
        UserDefaults.standard.set(next, forKey: "phoneloom.bridge.token")
        recordEvent(icon: "key.fill", tint: .orange, title: "Rotated Bearer token", detail: "Update token in Vezir")
        flashToast("New token generated")
        if isRunning {
            stop()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.start()
            }
        }
    }

    func start() {
        guard !isRunning else { return }
        guard let binary = resolvePhonedBinary() else {
            statusCaption = "phoned binary not found"
            appendLog("ERROR: Could not locate bundled phoned binary.")
            return
        }

        let host = bindLAN ? "0.0.0.0" : "127.0.0.1"
        let proc = Process()
        proc.executableURL = binary
        proc.arguments = ["serve", "--host", host, "--port", "\(port)", "--token", authToken]

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let line = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor in
                self?.appendLog(line.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }

        proc.terminationHandler = { [weak self] _ in
            Task { @MainActor in
                self?.stopStream()
                self?.isRunning = false
                self?.pendingApprovals = []
                self?.statusCaption = "Standby"
                self?.onStateChange?(false)
                self?.appendLog("Bridge stopped")
            }
        }

        do {
            try proc.run()
            self.process = proc
            self.isRunning = true
            self.statusCaption = "Connecting to devices…"
            self.onStateChange?(true)
            appendLog("Started phoned on \(host):\(port)")
            recordEvent(icon: "bolt.horizontal.circle.fill", tint: .green, title: "Bridge started", detail: "\(host):\(port)")

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                Task { @MainActor in
                    await self?.refreshDevices(autoStartStream: true)
                    await self?.refreshApprovals()
                }
            }
            pollTimer?.invalidate()
            pollTimer = Timer.scheduledTimer(withTimeInterval: 8.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    await self?.refreshDevices(autoStartStream: false)
                    await self?.refreshApprovals()
                }
            }
        } catch {
            self.statusCaption = "Failed to start"
            appendLog("ERROR: \(error.localizedDescription)")
        }
    }

    func stop() {
        stopStream()
        pollTimer?.invalidate()
        pollTimer = nil
        if let proc = process {
            proc.terminate()
            process = nil
        }
        isRunning = false
        liveFrame = nil
        observedNodes = []
        pendingApprovals = []
        statusCaption = "Standby"
        onStateChange?(false)
        recordEvent(icon: "power.circle.fill", tint: .secondary, title: "Bridge stopped", detail: nil)
    }

    // MARK: Native MJPEG Stream

    func startStream() {
        guard isRunning else { return }
        if activeTransport == "virtual_demo" {
            stopStream()
            showOCROverlay = true
            Task { await observe(revealBoxes: true) }
            return
        }
        stopStream()
        guard let url = URL(string: "\(baseURL)/api/v1/stream.mjpeg?t=\(Int(Date().timeIntervalSince1970 * 1000))") else {
            return
        }
        isStreaming = true
        let name = activeDevice?.name ?? activeTransport
        statusCaption = "Streaming \(name) · Click screen to tap"

        let client = MJPEGStreamClient(
            onFrame: { [weak self] img in
                Task { @MainActor [weak self] in
                    guard let self, self.isStreaming else { return }
                    self.liveFrame = img
                    self.frameSeq += 1
                }
            },
            onError: { [weak self] reason in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isStreaming = false
                    self.statusCaption = "Stream paused (\(reason))"
                }
            }
        )
        self.streamClient = client
        client.start(url: url)
    }

    func stopStream() {
        streamClient?.stop()
        streamClient = nil
        isStreaming = false
    }

    func toggleStream() {
        if isStreaming {
            stopStream()
            statusCaption = "Live stream paused"
        } else {
            startStream()
        }
    }

    // MARK: REST API Actions

    func refreshDevices(autoStartStream: Bool) async {
        guard isRunning, let url = URL(string: "\(baseURL)/api/v1/devices") else { return }
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["devices"] as? [[String: Any]] else { return }

        let active = obj["active_transport"] as? String ?? ""
        let parsed: [DiscoveredDevice] = list.compactMap { d in
            guard let id = d["device_id"] as? String,
                  let name = d["name"] as? String,
                  let transport = d["transport"] as? String else { return nil }
            let os = d["os_version"] as? String ?? "iOS"
            let connected = d["connected"] as? Bool ?? false
            return DiscoveredDevice(id: id, name: name, transport: transport, osVersion: os, connected: connected)
        }
        self.devices = parsed
        self.activeTransport = active

        if autoStartStream {
            if active == "virtual_demo" {
                self.showOCROverlay = true
                await self.observe(revealBoxes: true)
            } else {
                self.showOCROverlay = false
                self.startStream()
            }
        }
    }

    func selectTransport(_ transport: String) async {
        stopStream()
        liveFrame = nil
        observedNodes = []
        guard let resp = await postJSON("/api/v1/transport/select", body: ["transport": transport]) else { return }
        let selected = resp["active_transport"] as? String ?? transport
        recordEvent(icon: "arrow.triangle.2.circlepath", tint: .blue, title: "Switched device", detail: selected)
        await refreshDevices(autoStartStream: true)
    }

    func observe(revealBoxes: Bool = true) async {
        guard isRunning, !isObserving else { return }
        isObserving = true
        let t0 = Date()
        defer { isObserving = false }

        guard let resp = await postJSON("/api/v1/observe", body: [:]) else {
            statusCaption = "Observe request failed"
            return
        }
        if let err = resp["error"] as? String {
            statusCaption = err
            recordEvent(icon: "exclamationmark.triangle.fill", tint: .orange, title: "Observe error", detail: err)
            return
        }
        let elapsed = String(format: "%.1fs", Date().timeIntervalSince(t0))
        if let seq = resp["frame_seq"] as? Int { self.frameSeq = seq }
        let redactions = (resp["redactions"] as? [Any])?.count ?? 0
        self.redactionCount = redactions

        let rawEls = resp["elements"] as? [[String: Any]] ?? []
        let parsed: [ObservedNode] = rawEls.compactMap { e in
            guard let ref = e["ref"] as? String,
                  let label = e["label"] as? String,
                  let box = e["box"] as? [Any], box.count == 4 else { return nil }
            func num(_ v: Any) -> Double {
                if let d = v as? Double { return d }
                if let i = v as? Int { return Double(i) }
                return 0
            }
            return ObservedNode(
                id: "\(ref)-\(label)",
                ref: ref,
                label: label,
                x1: num(box[0]),
                y1: num(box[1]),
                x2: num(box[2]),
                y2: num(box[3]),
                isSecure: (e["is_secure"] as? Bool) ?? false
            )
        }
        self.observedNodes = parsed
        if revealBoxes || activeTransport == "virtual_demo" {
            self.showOCROverlay = true
        }
        if !isStreaming,
           let b64 = resp["screenshot_b64"] as? String,
           let imgData = Data(base64Encoded: b64),
           let img = NSImage(data: imgData) {
            self.liveFrame = img
        }
        statusCaption = "Inspected in \(elapsed) · \(parsed.count) elements · \(redactions) redacted"
        recordEvent(icon: "viewfinder", tint: .blue, title: "Inspected screen", detail: "\(parsed.count) elements (\(elapsed))")
    }

    func tapNormalized(x: Int, y: Int) async {
        let ripple = TapRipple(nx: CGFloat(x) / 1000.0, ny: CGFloat(y) / 1000.0)
        tapRipples.append(ripple)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            self?.tapRipples.removeAll { $0.id == ripple.id }
        }
        guard let resp = await postJSON("/api/v1/act", body: ["action": "tap", "x": x, "y": y]) else { return }
        handleActResponse(resp, actionLabel: "Tap (\(x), \(y))", replayMeta: nil)
    }

    func tapElement(_ node: ObservedNode) async {
        guard let resp = await postJSON("/api/v1/act", body: ["action": "tap", "ref": node.ref]) else { return }
        handleActResponse(resp, actionLabel: "Tap \"\(node.label)\"", replayMeta: ("tap", node.ref, node.label))
        if (resp["executed"] as? Bool) == true && activeTransport == "virtual_demo" {
            await observe(revealBoxes: true)
        }
    }

    func openURL(_ urlString: String) async {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let resp = await postJSON("/api/v1/act", body: ["action": "open_url", "url": trimmed]) else { return }
        handleActResponse(resp, actionLabel: "Open \(trimmed)", replayMeta: nil)
    }

    func launchApp(_ appName: String) async {
        guard let resp = await postJSON("/api/v1/act", body: ["action": "launch_app", "app": appName]) else { return }
        handleActResponse(resp, actionLabel: "Launch \(appName)", replayMeta: nil)
    }

    func pressButton(_ button: String) async {
        guard let resp = await postJSON("/api/v1/act", body: ["action": "press_button", "button": button]) else { return }
        handleActResponse(resp, actionLabel: "Press \(button.capitalized)", replayMeta: nil)
    }

    func swipe(up: Bool) async {
        let body: [String: Any] = up
            ? ["action": "swipe", "from_x": 500, "from_y": 750, "to_x": 500, "to_y": 250, "duration_ms": 240]
            : ["action": "swipe", "from_x": 500, "from_y": 280, "to_x": 500, "to_y": 760, "duration_ms": 240]
        guard let resp = await postJSON("/api/v1/act", body: body) else { return }
        handleActResponse(resp, actionLabel: up ? "Scroll Down" : "Scroll Up", replayMeta: nil)
    }

    func refreshApprovals() async {
        guard isRunning, let url = URL(string: "\(baseURL)/api/v1/approvals") else { return }
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["pending"] as? [[String: Any]] else { return }

        self.pendingApprovals = list.compactMap { t in
            guard let id = t["ticket_id"] as? String else { return nil }
            let risk = t["risk_level"] as? String ?? "HIGH_RISK"
            let reason = t["reason"] as? String ?? "Requires approval"
            let frame = t["expected_frame_seq"] as? Int ?? 0
            return PendingApproval(id: id, riskLevel: risk, reason: reason, expectedFrameSeq: frame)
        }
    }

    func decideApproval(ticketID: String, approve: Bool) async {
        _ = await postJSON("/api/v1/approvals/decide", body: ["ticket_id": ticketID, "approve": approve])
        recordEvent(
            icon: approve ? "checkmark.shield.fill" : "xmark.shield.fill",
            tint: approve ? .green : .red,
            title: approve ? "Approved action" : "Rejected action",
            detail: ticketID
        )
        if approve, let meta = lastTicketReplay[ticketID] {
            let replay = await postJSON(
                "/api/v1/act",
                body: ["action": meta.action, "ref": meta.ref, "approval_ticket_id": ticketID]
            )
            if let r = replay, (r["executed"] as? Bool) == true {
                flashToast("Approved & executed")
                if activeTransport == "virtual_demo" {
                    await observe(revealBoxes: true)
                }
            }
        } else {
            flashToast(approve ? "Ticket approved" : "Action blocked")
        }
        await refreshApprovals()
    }

    private func handleActResponse(
        _ resp: [String: Any],
        actionLabel: String,
        replayMeta: (String, String, String)?
    ) {
        let executed = (resp["executed"] as? Bool) ?? false
        let verdict = resp["verdict"] as? [String: Any]
        let risk = verdict?["risk_level"] as? String ?? ""
        if let tid = verdict?["ticket_id"] as? String, let meta = replayMeta {
            lastTicketReplay[tid] = meta
        }

        if executed {
            let msg = (resp["outcome"] as? [String: Any])?["message"] as? String ?? "Done"
            statusCaption = msg
            recordEvent(icon: "checkmark.circle.fill", tint: .green, title: actionLabel, detail: msg)
        } else if let err = resp["error"] as? String {
            statusCaption = err
            recordEvent(icon: "exclamationmark.circle.fill", tint: .orange, title: actionLabel, detail: err)
        } else {
            let reason = verdict?["reason"] as? String ?? "Paused by Policy Firewall"
            statusCaption = "Firewall paused · \(risk)"
            recordEvent(icon: "hand.raised.fill", tint: .orange, title: "Paused: \(actionLabel)", detail: reason)
            flashToast("Approval required in Firewall")
            Task { await refreshApprovals() }
        }
    }

    private func postJSON(_ path: String, body: [String: Any]) async -> [String: Any]? {
        guard isRunning, let url = URL(string: "\(baseURL)\(path)") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    // MARK: Utilities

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

    private func recordEvent(icon: String, tint: Color, title: String, detail: String?) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        events.insert(
            ActivityEvent(timestamp: f.string(from: Date()), icon: icon, tint: tint, title: title, detail: detail),
            at: 0
        )
        if events.count > 40 {
            events = Array(events.prefix(40))
        }
    }

    private func appendLog(_ text: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        let prefix = f.string(from: Date())
        for line in text.split(separator: "\n") {
            logs.insert("[\(prefix)] \(line)", at: 0)
        }
        if logs.count > 160 {
            logs = Array(logs.prefix(160))
        }
    }

    private func flashToast(_ message: String) {
        withAnimation(.spring(response: 0.28, dampingFraction: 1.0)) {
            toast = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.1) { [weak self] in
            if self?.toast == message {
                withAnimation(.spring(response: 0.28, dampingFraction: 1.0)) {
                    self?.toast = nil
                }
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

// MARK: - QR Generator & Tactile Button Style

func generateQRCode(from text: String) -> NSImage? {
    let context = CIContext()
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(text.utf8)
    filter.correctionLevel = "M"
    guard let output = filter.outputImage else { return nil }
    let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
    guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
    return NSImage(cgImage: cgImage, size: NSSize(width: 156, height: 156))
}

struct TactileScaleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
            .opacity(configuration.isPressed ? 0.88 : 1.0)
            .animation(.spring(response: 0.18, dampingFraction: 1.0), value: configuration.isPressed)
    }
}

// MARK: - Reusable iOS-Native Card & Icon Badge

struct IOSCard<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    let padding: CGFloat
    @ViewBuilder let content: () -> Content

    init(padding: CGFloat = 14, @ViewBuilder content: @escaping () -> Content) {
        self.padding = padding
        self.content = content
    }

    var body: some View {
        content()
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(scheme == .dark ? Color.white.opacity(0.065) : Color.white.opacity(0.86))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(
                        scheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.06),
                        lineWidth: 0.75
                    )
            )
            .shadow(
                color: scheme == .dark ? .black.opacity(0.24) : .black.opacity(0.05),
                radius: 12,
                y: 4
            )
    }
}

struct IOSSquircleIcon: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 28

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(color.gradient)
                .frame(width: size, height: size)
            Image(systemName: symbol)
                .font(.system(size: size * 0.48, weight: .semibold))
                .foregroundStyle(.white)
        }
    }
}

// MARK: - Main Apple-Native Studio View

struct PhoneLoomStudioView: View {
    @ObservedObject var controller: BridgeServerController
    @State private var selectedTab: StudioTab = .live
    @State private var appearance: AppearanceMode = .system
    @State private var showURLSheet: Bool = false
    @State private var urlInput: String = "mesut.uk"
    @State private var showMCPConfig: Bool = false
    @Namespace private var tabNS
    @Environment(\.colorScheme) private var systemScheme

    var body: some View {
        ZStack(alignment: .bottom) {
            // Native translucent backdrop
            VisualEffectSurface(material: .underWindowBackground, blendingMode: .behindWindow)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                unifiedHeader
                Divider().opacity(0.4)
                mainBody
            }

            // Floating Apple Pill Toast
            if let toast = controller.toast {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(toast)
                        .font(.system(size: 12.5, weight: .medium))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75))
                .shadow(color: .black.opacity(0.22), radius: 18, y: 8)
                .padding(.bottom, 20)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .preferredColorScheme(appearance.colorScheme)
        .frame(minWidth: 1020, minHeight: 700)
        .sheet(isPresented: $showURLSheet) {
            openURLSheet
        }
    }

    // MARK: Unified Seamless Header

    private var unifiedHeader: some View {
        HStack(spacing: 14) {
            // Space for macOS traffic lights
            Color.clear.frame(width: 68, height: 1)

            // App Identity & Status Pill
            HStack(spacing: 9) {
                IOSSquircleIcon(
                    symbol: "iphone.radiowaves.left.and.right",
                    color: controller.isRunning ? .blue : .gray,
                    size: 26
                )

                Text("PhoneLoom")
                    .font(.system(size: 14, weight: .semibold, design: .rounded))

                HStack(spacing: 5) {
                    Circle()
                        .fill(controller.isRunning ? Color.green : Color.secondary.opacity(0.5))
                        .frame(width: 6.5, height: 6.5)
                    Text(controller.isRunning ? "Live · :\(controller.port)" : "Standby")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(controller.isRunning ? .primary : .secondary)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(.thinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75))
            }

            Spacer()

            // iOS-Style Floating Segmented Control
            HStack(spacing: 2) {
                ForEach(StudioTab.allCases) { tab in
                    Button {
                        withAnimation(.spring(response: 0.28, dampingFraction: 1.0)) {
                            selectedTab = tab
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: tab.symbol)
                                .font(.system(size: 11.5, weight: .medium))
                            Text(tab.rawValue)
                                .font(.system(size: 12.5, weight: .medium))
                            if tab == .firewall && !controller.pendingApprovals.isEmpty {
                                Text("\(controller.pendingApprovals.count)")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5.5)
                                    .padding(.vertical, 1)
                                    .background(Color.orange, in: Capsule())
                            }
                        }
                        .foregroundStyle(selectedTab == tab ? .primary : .secondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background {
                            if selectedTab == tab {
                                Capsule()
                                    .fill(.background)
                                    .shadow(color: .black.opacity(0.10), radius: 4, y: 1)
                                    .matchedGeometryEffect(id: "studioTabPill", in: tabNS)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(Color.primary.opacity(0.06), in: Capsule())

            Spacer()

            // Right Controls: Appearance, Safari, Hardware iOS Toggle
            HStack(spacing: 8) {
                headerCircleButton(appearance.symbol, help: "Appearance: \(appearance.rawValue)") {
                    withAnimation(.spring(response: 0.25, dampingFraction: 1.0)) {
                        appearance = appearance.next
                    }
                }

                if controller.isRunning {
                    headerCircleButton("safari", help: "Open Web Console in Safari") {
                        controller.openInBrowser()
                    }
                }

                // Authentic iOS Switch Pill
                Button {
                    withAnimation(.spring(response: 0.30, dampingFraction: 1.0)) {
                        controller.toggle()
                    }
                } label: {
                    HStack(spacing: 7) {
                        ZStack(alignment: controller.isRunning ? .trailing : .leading) {
                            Capsule()
                                .fill(controller.isRunning ? Color.green : Color.primary.opacity(0.18))
                                .frame(width: 36, height: 21)
                            Circle()
                                .fill(.white)
                                .frame(width: 17, height: 17)
                                .padding(2)
                                .shadow(color: .black.opacity(0.22), radius: 2, y: 1)
                        }
                        Text(controller.isRunning ? "ON" : "OFF")
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .foregroundStyle(controller.isRunning ? Color.green : .secondary)
                            .frame(width: 22, alignment: .leading)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(.thinMaterial, in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(
                            controller.isRunning ? Color.green.opacity(0.35) : Color.primary.opacity(0.10),
                            lineWidth: 0.75
                        )
                    )
                }
                .buttonStyle(TactileScaleButtonStyle())
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 54)
        .background(.ultraThinMaterial)
    }

    private func headerCircleButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 30, height: 30)
                .background(.thinMaterial, in: Circle())
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75))
        }
        .buttonStyle(TactileScaleButtonStyle())
        .help(help)
    }

    // MARK: Main Content Switcher

    @ViewBuilder
    private var mainBody: some View {
        switch selectedTab {
        case .live:
            liveTab
        case .connect:
            connectTab
        case .firewall:
            firewallTab
        }
    }

    // MARK: Tab 1 — Seamless Native Live iPhone Studio

    @ViewBuilder
    private var liveTab: some View {
        if !controller.isRunning {
            standbyHero
        } else {
            HStack(spacing: 0) {
                leftSidebar
                    .frame(width: 248)
                Divider().opacity(0.35)
                centerPhoneStage
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider().opacity(0.35)
                rightInspector
                    .frame(width: 276)
            }
        }
    }

    // MARK: Standby Hero (Clean Luminous Apple Style)

    private var standbyHero: some View {
        ZStack {
            RadialGradient(
                colors: [Color.blue.opacity(0.14), Color.green.opacity(0.05), .clear],
                center: .center,
                startRadius: 20,
                endRadius: 340
            )
            .ignoresSafeArea()

            VStack(spacing: 28) {
                Button {
                    withAnimation(.spring(response: 0.34, dampingFraction: 1.0)) {
                        controller.start()
                    }
                } label: {
                    ZStack {
                        Circle()
                            .fill(.ultraThinMaterial)
                            .frame(width: 122, height: 122)
                            .overlay(
                                Circle().strokeBorder(
                                    LinearGradient(
                                        colors: [Color.blue.opacity(0.75), Color.green.opacity(0.65)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    ),
                                    lineWidth: 2
                                )
                            )
                            .shadow(color: Color.blue.opacity(0.24), radius: 32, y: 10)

                        Image(systemName: "power")
                            .font(.system(size: 42, weight: .light))
                            .foregroundStyle(.primary)
                    }
                }
                .buttonStyle(TactileScaleButtonStyle())

                VStack(spacing: 8) {
                    Text("PhoneLoom Bridge")
                        .font(.system(size: 28, weight: .semibold, design: .rounded))
                    Text("Tap to start live iPhone mirroring, local Vezir MCP pairing,\nand the 4-tier Policy Firewall.")
                        .font(.system(size: 13.5))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)
                }

                HStack(spacing: 10) {
                    featurePill("Vezir MCP", symbol: "bolt.horizontal.fill", color: .blue)
                    featurePill("On-Device Redaction", symbol: "eye.slash.fill", color: .green)
                    featurePill("Policy Firewall", symbol: "shield.lefthalf.filled", color: .orange)
                }
            }
            .padding(40)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func featurePill(_ title: String, symbol: String, color: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(color)
            Text(title)
                .font(.system(size: 12, weight: .medium))
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75))
    }

    // MARK: Left Translucent Sidebar (Devices + Quick Actions)

    private var leftSidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Devices section
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("DEVICES")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .tracking(0.6)
                        Spacer()
                        Button {
                            Task { await controller.refreshDevices(autoStartStream: false) }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Refresh devices")
                    }
                    .padding(.horizontal, 6)

                    IOSCard(padding: 6) {
                        VStack(spacing: 2) {
                            if controller.devices.isEmpty {
                                HStack(spacing: 10) {
                                    ProgressView().controlSize(.small)
                                    Text("Scanning devices…")
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                            } else {
                                ForEach(controller.devices.prefix(6)) { dev in
                                    deviceRow(dev)
                                }
                            }
                        }
                    }
                }

                // Quick Actions section
                VStack(alignment: .leading, spacing: 8) {
                    Text("QUICK LAUNCH")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .tracking(0.6)
                        .padding(.horizontal, 6)

                    IOSCard(padding: 6) {
                        VStack(spacing: 2) {
                            quickActionRow("Open Website…", symbol: "safari.fill", color: .blue) {
                                showURLSheet = true
                            }
                            Divider().padding(.leading, 40).opacity(0.4)
                            quickActionRow("Vezir", symbol: "sparkles", color: .indigo) {
                                Task { await controller.launchApp("vezir") }
                            }
                            Divider().padding(.leading, 40).opacity(0.4)
                            quickActionRow("Safari", symbol: "compass.drawing", color: .cyan) {
                                Task { await controller.launchApp("safari") }
                            }
                            Divider().padding(.leading, 40).opacity(0.4)
                            quickActionRow("Notes", symbol: "note.text", color: .yellow) {
                                Task { await controller.launchApp("notes") }
                            }
                            Divider().padding(.leading, 40).opacity(0.4)
                            quickActionRow("Maps", symbol: "map.fill", color: .green) {
                                Task { await controller.launchApp("maps") }
                            }
                            Divider().padding(.leading, 40).opacity(0.4)
                            quickActionRow("Calculator", symbol: "plus.forwardslash.minus", color: .orange) {
                                Task { await controller.launchApp("calculator") }
                            }
                        }
                    }
                }

                // Navigation Gestures
                VStack(alignment: .leading, spacing: 8) {
                    Text("GESTURES")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .tracking(0.6)
                        .padding(.horizontal, 6)

                    HStack(spacing: 8) {
                        compactGestureButton("Scroll Up", symbol: "arrow.up") {
                            Task { await controller.swipe(up: false) }
                        }
                        compactGestureButton("Scroll Down", symbol: "arrow.down") {
                            Task { await controller.swipe(up: true) }
                        }
                    }
                }
            }
            .padding(14)
        }
        .background(.ultraThinMaterial)
    }

    private func deviceRow(_ dev: DiscoveredDevice) -> some View {
        let isActive = dev.transport == controller.activeTransport
        return Button {
            Task { await controller.selectTransport(dev.transport) }
        } label: {
            HStack(spacing: 10) {
                IOSSquircleIcon(symbol: dev.iconName, color: dev.connected ? dev.badgeColor : .gray, size: 28)

                VStack(alignment: .leading, spacing: 1) {
                    Text(dev.name)
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                    Text("\(dev.transportLabel) · \(dev.osVersion)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if isActive {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.blue)
                } else {
                    Circle()
                        .fill(dev.connected ? Color.green : Color.secondary.opacity(0.35))
                        .frame(width: 7, height: 7)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(isActive ? Color.blue.opacity(0.12) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func quickActionRow(_ title: String, symbol: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                IOSSquircleIcon(symbol: symbol, color: color, size: 24)
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactileScaleButtonStyle())
    }

    private func compactGestureButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
            )
        }
        .buttonStyle(TactileScaleButtonStyle())
    }

    // MARK: Center Hero — Sculpted Titanium iPhone + Floating Glass Pill Dock

    private var centerPhoneStage: some View {
        VStack(spacing: 16) {
            Spacer(minLength: 8)

            // Active Device Subtle Eyebrow
            if let dev = controller.activeDevice {
                HStack(spacing: 7) {
                    Circle()
                        .fill(controller.isStreaming ? Color.green : Color.blue)
                        .frame(width: 7, height: 7)
                    Text(dev.name)
                        .font(.system(size: 12.5, weight: .semibold))
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text("iOS \(dev.osVersion)")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    if controller.frameSeq > 0 {
                        Text("· #\(controller.frameSeq)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75))
            }

            // Sculpted Natural Titanium iPhone Frame
            iphoneBezelView

            // Floating Frosted Glass Pill Dock
            HStack(spacing: 6) {
                dockPill(
                    title: controller.isStreaming ? "Live" : "Stream",
                    symbol: controller.isStreaming ? "dot.radiowaves.left.and.right" : "play.fill",
                    active: controller.isStreaming,
                    activeColor: .green
                ) {
                    controller.toggleStream()
                }

                dockPill(
                    title: controller.isObserving ? "Inspecting…" : "Inspect",
                    symbol: "viewfinder",
                    active: controller.showOCROverlay,
                    activeColor: .blue
                ) {
                    if controller.showOCROverlay && !controller.observedNodes.isEmpty && !controller.isObserving {
                        withAnimation(.spring(response: 0.25, dampingFraction: 1.0)) {
                            controller.showOCROverlay = false
                        }
                    } else {
                        Task { await controller.observe(revealBoxes: true) }
                    }
                }

                dockPill(title: "URL", symbol: "safari", active: false, activeColor: .blue) {
                    showURLSheet = true
                }

                dockPill(title: "Home", symbol: "house", active: false, activeColor: .blue) {
                    Task { await controller.pressButton("home") }
                }
            }
            .padding(6)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75))
            .shadow(color: .black.opacity(0.14), radius: 18, y: 8)

            Text(controller.statusCaption)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.horizontal, 24)

            Spacer(minLength: 8)
        }
        .padding(.horizontal, 20)
    }

    private var iphoneBezelView: some View {
        let isDemo = controller.activeTransport == "virtual_demo"

        return ZStack {
            // Outer Titanium Frame
            RoundedRectangle(cornerRadius: 48, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.30, green: 0.31, blue: 0.34),
                            Color(red: 0.14, green: 0.15, blue: 0.17),
                            Color(red: 0.22, green: 0.23, blue: 0.26),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 48, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.28), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.32), radius: 34, y: 18)

            // Inner Glass Display
            GeometryReader { geo in
                ZStack {
                    Color.black

                    if let frame = controller.liveFrame {
                        Image(nsImage: frame)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .allowsHitTesting(false)
                    } else if isDemo {
                        LinearGradient(
                            colors: [Color(red: 0.08, green: 0.11, blue: 0.18), Color(red: 0.04, green: 0.06, blue: 0.10)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    } else {
                        VStack(spacing: 12) {
                            ProgressView()
                                .controlSize(.regular)
                                .tint(.white)
                            Text("Connecting to display…")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.75))
                        }
                    }

                    // Fake Dynamic Island & Home Bar only in Virtual Demo mode
                    if isDemo {
                        VStack {
                            Capsule()
                                .fill(Color.black)
                                .frame(width: 82, height: 22)
                                .overlay(Capsule().strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5))
                                .padding(.top, 10)
                            Spacer()
                            Capsule()
                                .fill(Color.white.opacity(0.32))
                                .frame(width: 96, height: 4)
                                .padding(.bottom, 8)
                        }
                        .allowsHitTesting(false)
                    }

                    // Direct click-to-tap capture layer
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { location in
                            guard !isDemo else { return }
                            let nx = max(0, min(1000, Int((location.x / max(1, geo.size.width)) * 1000.0)))
                            let ny = max(0, min(1000, Int((location.y / max(1, geo.size.height)) * 1000.0)))
                            Task { await controller.tapNormalized(x: nx, y: ny) }
                        }

                    // Optional Crisp OCR Element Overlay (Toggled via Inspect)
                    if controller.showOCROverlay || isDemo {
                        ForEach(controller.observedNodes) { node in
                            let left = (node.x1 / 1000.0) * geo.size.width
                            let top = (node.y1 / 1000.0) * geo.size.height
                            let w = max(44, ((node.x2 - node.x1) / 1000.0) * geo.size.width)
                            let h = max(24, ((node.y2 - node.y1) / 1000.0) * geo.size.height)
                            let tint: Color = node.isSecure ? .red : (node.isHighRisk ? .orange : .blue)

                            Button {
                                Task { await controller.tapElement(node) }
                            } label: {
                                HStack(spacing: 4) {
                                    Text(node.label)
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .lineLimit(1)
                                        .foregroundStyle(.white)
                                    Spacer(minLength: 2)
                                    Text(node.ref)
                                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                                        .foregroundStyle(.white.opacity(0.85))
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(Color.black.opacity(0.35), in: Capsule())
                                }
                                .padding(.horizontal, 7)
                                .frame(width: w, height: h)
                                .background(tint.opacity(0.28), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(tint.opacity(0.85), lineWidth: 1)
                                )
                            }
                            .buttonStyle(TactileScaleButtonStyle())
                            .position(x: left + w / 2, y: top + h / 2)
                        }
                    }

                    // Subtle Tap Ripples
                    ForEach(controller.tapRipples) { r in
                        Circle()
                            .strokeBorder(Color.blue, lineWidth: 2)
                            .background(Circle().fill(Color.blue.opacity(0.25)))
                            .frame(width: 30, height: 30)
                            .position(x: r.nx * geo.size.width, y: r.ny * geo.size.height)
                            .allowsHitTesting(false)
                            .transition(.scale(scale: 0.4).combined(with: .opacity))
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 39, style: .continuous))
            .padding(9)
        }
        .frame(width: 282, height: 590)
    }

    private func dockPill(
        title: String,
        symbol: String,
        active: Bool,
        activeColor: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 11.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(active ? activeColor : .primary)
            .padding(.horizontal, 13)
            .padding(.vertical, 7)
            .background(
                Capsule()
                    .fill(active ? activeColor.opacity(0.15) : Color.primary.opacity(0.05))
            )
        }
        .buttonStyle(TactileScaleButtonStyle())
    }

    // MARK: Right Inspector (Policy Firewall + Clean Activity Feed)

    private var rightInspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Policy Firewall Section
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("POLICY FIREWALL")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .tracking(0.6)
                        Spacer()
                        Text(controller.pendingApprovals.isEmpty ? "Clear" : "\(controller.pendingApprovals.count) Pending")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(controller.pendingApprovals.isEmpty ? .green : .orange)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2.5)
                            .background(
                                (controller.pendingApprovals.isEmpty ? Color.green : Color.orange).opacity(0.14),
                                in: Capsule()
                            )
                    }
                    .padding(.horizontal, 6)

                    if controller.pendingApprovals.isEmpty {
                        IOSCard(padding: 14) {
                            HStack(alignment: .top, spacing: 11) {
                                IOSSquircleIcon(symbol: "checkmark.shield.fill", color: .green, size: 30)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Protected")
                                        .font(.system(size: 13, weight: .semibold))
                                    Text("Sensitive actions (Pay, Delete, Settings, Passwords) automatically pause here for your 1-tap approval.")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.secondary)
                                        .lineSpacing(2)
                                }
                            }
                        }
                    } else {
                        ForEach(controller.pendingApprovals) { ticket in
                            approvalCard(ticket)
                        }
                    }
                }

                // Recent Activity Section
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("ACTIVITY")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .tracking(0.6)
                        Spacer()
                        if controller.redactionCount > 0 {
                            Text("\(controller.redactionCount) PII hidden")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 6)

                    IOSCard(padding: 10) {
                        if controller.events.isEmpty {
                            Text("Actions from Vezir or this console will appear here.")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(6)
                        } else {
                            VStack(spacing: 8) {
                                ForEach(controller.events.prefix(10)) { ev in
                                    HStack(alignment: .top, spacing: 9) {
                                        Image(systemName: ev.icon)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(ev.tint)
                                            .frame(width: 18)
                                            .padding(.top, 1)
                                        VStack(alignment: .leading, spacing: 1.5) {
                                            HStack {
                                                Text(ev.title)
                                                    .font(.system(size: 12, weight: .medium))
                                                    .lineLimit(1)
                                                Spacer()
                                                Text(ev.timestamp)
                                                    .font(.system(size: 10, design: .monospaced))
                                                    .foregroundStyle(.tertiary)
                                            }
                                            if let detail = ev.detail, !detail.isEmpty {
                                                Text(detail)
                                                    .font(.system(size: 11))
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(2)
                                            }
                                        }
                                    }
                                    if ev.id != controller.events.prefix(10).last?.id {
                                        Divider().opacity(0.35)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .padding(14)
        }
        .background(.ultraThinMaterial)
    }

    private func approvalCard(_ ticket: PendingApproval) -> some View {
        IOSCard(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(ticket.riskLevel)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.orange.opacity(0.16), in: Capsule())
                    Spacer()
                    Text("#\(ticket.expectedFrameSeq)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                Text(ticket.reason)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineSpacing(2)

                HStack(spacing: 8) {
                    Button {
                        Task { await controller.decideApproval(ticketID: ticket.id, approve: true) }
                    } label: {
                        Text("Approve")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(Color.green, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(TactileScaleButtonStyle())

                    Button {
                        Task { await controller.decideApproval(ticketID: ticket.id, approve: false) }
                    } label: {
                        Text("Reject")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(TactileScaleButtonStyle())
                }
            }
        }
    }

    // MARK: Tab 2 — Connect Vezir (iOS Settings Inset Style)

    private var connectTab: some View {
        ScrollView {
            VStack(spacing: 18) {
                // Hero Pairing Card
                IOSCard(padding: 20) {
                    HStack(alignment: .center, spacing: 22) {
                        // Crisp white iOS QR badge
                        VStack(spacing: 8) {
                            if let qr = generateQRCode(from: controller.pairingQRPayload) {
                                Image(nsImage: qr)
                                    .interpolation(.none)
                                    .resizable()
                                    .frame(width: 144, height: 144)
                                    .padding(10)
                                    .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                    .shadow(color: .black.opacity(0.08), radius: 10, y: 4)
                            }
                            Text("Vezir MCP QR")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                        }

                        VStack(alignment: .leading, spacing: 14) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Connect Vezir on iPhone")
                                    .font(.system(size: 20, weight: .semibold, design: .rounded))
                                Text("Keep your iPhone and Mac on the same Wi-Fi network.")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                            }

                            VStack(spacing: 10) {
                                copyableSettingRow(
                                    label: "MCP Endpoint",
                                    value: controller.mcpURLString,
                                    symbol: "link",
                                    color: .blue
                                ) {
                                    controller.copy(controller.mcpURLString, label: "MCP URL")
                                }

                                HStack(spacing: 10) {
                                    IOSSquircleIcon(symbol: "key.fill", color: .orange, size: 28)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Bearer Token")
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(.secondary)
                                        Text(controller.showToken ? controller.authToken : String(repeating: "•", count: 16))
                                            .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                                            .textSelection(.enabled)
                                    }
                                    Spacer()
                                    Button {
                                        controller.showToken.toggle()
                                    } label: {
                                        Image(systemName: controller.showToken ? "eye.slash" : "eye")
                                            .font(.system(size: 12))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 28, height: 28)
                                            .background(Color.primary.opacity(0.06), in: Circle())
                                    }
                                    .buttonStyle(TactileScaleButtonStyle())

                                    Button("Copy") {
                                        controller.copy(controller.authToken, label: "Bearer Token")
                                    }
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(Color.blue, in: Capsule())
                                    .buttonStyle(TactileScaleButtonStyle())

                                    Button {
                                        controller.rotateToken()
                                    } label: {
                                        Image(systemName: "arrow.triangle.2.circlepath")
                                            .font(.system(size: 11.5, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 28, height: 28)
                                            .background(Color.primary.opacity(0.06), in: Circle())
                                    }
                                    .buttonStyle(TactileScaleButtonStyle())
                                    .help("Generate new token")
                                }
                                .padding(10)
                                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }

                            Toggle(isOn: $controller.bindLAN) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Allow Wi-Fi LAN Access (0.0.0.0)")
                                        .font(.system(size: 12.5, weight: .medium))
                                    Text("Required for Vezir on iPhone to reach this Mac")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .toggleStyle(.switch)
                            .tint(.green)
                            .onChange(of: controller.bindLAN) { _, _ in
                                if controller.isRunning {
                                    controller.stop()
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                        controller.start()
                                    }
                                }
                            }
                        }
                    }
                }

                // 3-Step Visual Pairing Guide
                IOSCard(padding: 18) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("How to Pair in Vezir")
                            .font(.system(size: 14, weight: .semibold))
                        stepRow(1, "Open Vezir on your iPhone → Settings → Connections → Add a connection.")
                        Divider().padding(.leading, 34).opacity(0.4)
                        stepRow(2, "Choose PhoneLoom, paste the MCP Endpoint and Bearer Token, and tap Connect.")
                        Divider().padding(.leading, 34).opacity(0.4)
                        stepRow(3, "Ask Vezir: \"Use PhoneLoom to open Safari and go to mesut.uk\".")
                    }
                }

                // Collapsible Desktop Agent MCP Config
                IOSCard(padding: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            IOSSquircleIcon(symbol: "terminal.fill", color: .purple, size: 26)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Claude Code, Cursor & Antigravity MCP")
                                    .font(.system(size: 13.5, weight: .semibold))
                                Text("Standard stdio MCP config for desktop AI agents")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Copy JSON") {
                                controller.copy(controller.claudeMCPConfigSnippet, label: "MCP JSON")
                            }
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.primary.opacity(0.08), in: Capsule())
                            .buttonStyle(TactileScaleButtonStyle())

                            Button {
                                withAnimation(.spring(response: 0.28, dampingFraction: 1.0)) {
                                    showMCPConfig.toggle()
                                }
                            } label: {
                                Image(systemName: showMCPConfig ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 28, height: 28)
                                    .background(Color.primary.opacity(0.06), in: Circle())
                            }
                            .buttonStyle(.plain)
                        }

                        if showMCPConfig {
                            Text(controller.claudeMCPConfigSnippet)
                                .font(.system(size: 11.5, design: .monospaced))
                                .textSelection(.enabled)
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                    }
                }
            }
            .frame(maxWidth: 740)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
    }

    private func copyableSettingRow(
        label: String,
        value: String,
        symbol: String,
        color: Color,
        onCopy: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            IOSSquircleIcon(symbol: symbol, color: color, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1)
            }
            Spacer()
            Button("Copy", action: onCopy)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.blue, in: Capsule())
                .buttonStyle(TactileScaleButtonStyle())
        }
        .padding(10)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func stepRow(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(number)")
                .font(.system(size: 11.5, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Color.blue, in: Circle())
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(.primary.opacity(0.88))
        }
    }

    // MARK: Tab 3 — Firewall & Logs

    private var firewallTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Summary Metric Tiles
                HStack(spacing: 12) {
                    metricTile("Bridge", controller.isRunning ? "Online" : "Standby", symbol: "antenna.radiowaves.left.and.right", color: controller.isRunning ? .green : .gray)
                    metricTile("Devices", "\(controller.devices.count)", symbol: "iphone", color: .blue)
                    metricTile("Pending Approvals", "\(controller.pendingApprovals.count)", symbol: "shield.lefthalf.filled", color: controller.pendingApprovals.isEmpty ? .green : .orange)
                    metricTile("PII Redacted", "\(controller.redactionCount)", symbol: "eye.slash.fill", color: .purple)
                }

                if !controller.pendingApprovals.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("APPROVAL QUEUE")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .tracking(0.6)
                        ForEach(controller.pendingApprovals) { ticket in
                            approvalCard(ticket)
                        }
                    }
                }

                // Daemon Log Card
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("DAEMON LOG")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .tracking(0.6)
                        Spacer()
                        Button("Copy Logs") {
                            controller.copy(controller.logs.joined(separator: "\n"), label: "Logs")
                        }
                        .font(.system(size: 11.5, weight: .medium))
                        .buttonStyle(.plain)
                        .foregroundStyle(.blue)
                    }

                    IOSCard(padding: 12) {
                        LazyVStack(alignment: .leading, spacing: 5) {
                            ForEach(Array(controller.logs.prefix(80).enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: 820)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
    }

    private func metricTile(_ title: String, _ value: String, symbol: String, color: Color) -> some View {
        IOSCard(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    IOSSquircleIcon(symbol: symbol, color: color, size: 26)
                    Spacer()
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(value)
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                    Text(title)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Open URL Sheet

    private var openURLSheet: some View {
        VStack(spacing: 18) {
            HStack(spacing: 10) {
                IOSSquircleIcon(symbol: "safari.fill", color: .blue, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Open URL on iPhone")
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                    Text("Opens directly in Safari on \(controller.activeDevice?.name ?? "active device")")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            TextField("https://mesut.uk", text: $urlInput)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 13.5))
                .onSubmit {
                    let target = urlInput
                    showURLSheet = false
                    Task { await controller.openURL(target) }
                }

            HStack {
                Spacer()
                Button("Cancel") {
                    showURLSheet = false
                }
                .keyboardShortcut(.cancelAction)

                Button("Open in Safari") {
                    let target = urlInput
                    showURLSheet = false
                    Task { await controller.openURL(target) }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 390)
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
        win.title = "PhoneLoom"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        win.isMovableByWindowBackground = true
        win.backgroundColor = .clear
        win.isOpaque = false
        win.setContentSize(NSSize(width: 1140, height: 760))
        win.minSize = NSSize(width: 980, height: 690)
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
        let status = NSMenuItem(title: controller.isRunning ? "PhoneLoom: Live (:\(controller.port))" : "PhoneLoom: Standby", action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())

        let toggleItem = NSMenuItem(
            title: controller.isRunning ? "Turn Bridge OFF" : "Turn Bridge ON",
            action: #selector(toggleFromMenu),
            keyEquivalent: "t"
        )
        toggleItem.target = self
        menu.addItem(toggleItem)

        let showItem = NSMenuItem(title: "Show PhoneLoom Window", action: #selector(showWindow), keyEquivalent: "o")
        showItem.target = self
        menu.addItem(showItem)
        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit PhoneLoom", action: #selector(quitApp), keyEquivalent: "q")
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

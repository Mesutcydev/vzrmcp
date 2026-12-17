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

    private static let boundaryData = Data("--vzrmcpframe\r\n".utf8)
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

// MARK: - Linux VM (Apple container sandbox + browser)

struct LinuxVMCommand: Identifiable, Equatable {
    let id = UUID()
    let at: Double
    let source: String
    let command: String
    let exitCode: Int?
    let durationMs: Int
    let timedOut: Bool
    let ok: Bool
    let output: String

    var timeLabel: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: Date(timeIntervalSince1970: at))
    }

    var sourceLabel: String {
        switch source {
        case "shell", "exec": return "SHELL"
        case "browser": return "BROWSER"
        case "write_file": return "WRITE"
        default: return source.uppercased()
        }
    }

    var statusLabel: String {
        if timedOut { return "TIMED OUT" }
        if source == "browser" { return ok ? "OK" : "FAILED" }
        if let exitCode { return exitCode == 0 ? "OK" : "EXIT \(exitCode)" }
        return ok ? "OK" : "FAILED"
    }

    var statusColor: Color {
        if timedOut { return WT.amber }
        if source == "browser" { return ok ? WT.green : WT.red }
        if let exitCode { return exitCode == 0 ? WT.green : WT.red }
        return ok ? WT.green : WT.red
    }
}

struct LinuxVM: Equatable {
    var state: String = "not_created"
    var detail: String = ""
    var os: String = "Linux arm64 · Debian (Python 3.12)"
    var runtime: String = "Apple container"
    var cpus: Int = 2
    var memoryMB: Int = 2048
    var browser: String = "Chromium headless · Playwright"
    var browserReady: Bool = false
    var browserURL: String = ""
    var browserTitle: String = ""
    var screenAvailable: Bool = false
    var screenRev: Int = 0
    var workspaceHost: String = ""
    var workspacePath: String = "/workspace"
    var container: String = "vzrmcp-linux-vm"
    var history: [LinuxVMCommand] = []

    var running: Bool { state == "running" }
    var busyBuilding: Bool { state == "building_image" }

    var stateLabel: String {
        switch state {
        case "running": return "RUNNING"
        case "starting": return "STARTING"
        case "building_image": return "BUILDING IMAGE"
        case "stopped": return "STOPPED"
        case "error": return "ERROR"
        default: return "NOT CREATED"
        }
    }

    var stateColor: Color {
        switch state {
        case "running": return WT.green
        case "starting": return WT.cyan
        case "building_image": return WT.amber
        case "error": return WT.red
        case "stopped": return WT.text2
        default: return WT.text3
        }
    }

    var memoryText: String { "\(memoryMB / 1024) GB" }

    var pageLabel: String {
        if !browserTitle.isEmpty { return browserTitle }
        if !browserURL.isEmpty && browserURL != "about:blank" { return browserURL }
        return "Blank page"
    }
}

/// One local Apple `container` VM shown in the app's VMs menu and menu-bar menu.
struct LinuxVMEntry: Identifiable, Equatable {
    let id: String
    let image: String
    let cpus: Int
    let memoryMB: Int
    var state: String

    var displayName: String {
        id == "vzrmcp-linux-vm" ? "Linux VM (vzrmcp)" : id
    }

    var isRunning: Bool { state == "running" }
    var isBusy: Bool { state == "building_image" || state == "starting" }

    var statusText: String {
        switch state {
        case "running": return "On"
        case "stopped", "not_created", "not created": return "Off"
        case "building_image": return "Building image…"
        case "starting": return "Starting…"
        case "error": return "Error"
        default: return state.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    var detailText: String {
        "\(image) · \(cpus) CPU · \(memoryMB) MB"
    }
}

/// Runs the Apple container CLI off the main thread for the VMs menu.
enum ContainerVMCLI {
    static func binary() -> String? {
        let candidates = [
            "/opt/homebrew/bin/container",
            "/usr/local/bin/container",
            "/usr/bin/container",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func run(_ args: [String]) -> (code: Int32, out: Data, error: String) {
        guard let bin = binary() else { return (-1, Data(), "Apple container CLI not found") }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = args
        let out = Pipe()
        let err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        do { try proc.run() } catch { return (-1, Data(), error.localizedDescription) }
        proc.waitUntilExit()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errText = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (proc.terminationStatus, data, errText)
    }

    static func listEntries() -> [LinuxVMEntry] {
        let res = run(["list", "--all", "--format", "json"])
        guard res.code == 0,
              let arr = try? JSONSerialization.jsonObject(with: res.out) as? [[String: Any]] else { return [] }
        var entries: [LinuxVMEntry] = []
        for item in arr {
            guard let id = item["id"] as? String, !id.isEmpty else { continue }
            if id == "buildkit" { continue }
            let config = item["configuration"] as? [String: Any] ?? [:]
            let labels = config["labels"] as? [String: Any] ?? [:]
            if labels["com.apple.container.plugin"] != nil { continue }
            let status = item["status"] as? [String: Any] ?? [:]
            let resources = config["resources"] as? [String: Any] ?? [:]
            let image = (config["image"] as? [String: Any])?["reference"] as? String ?? ""
            let memBytes = (resources["memoryInBytes"] as? NSNumber)?.doubleValue ?? 0
            entries.append(LinuxVMEntry(
                id: id,
                image: image,
                cpus: (resources["cpus"] as? NSNumber)?.intValue ?? 0,
                memoryMB: memBytes > 0 ? Int(memBytes / 1_048_576.0) : 0,
                state: status["state"] as? String ?? "stopped"
            ))
        }
        return entries
    }
}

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
    /// Phone screen mirroring (MJPEG stream) is optional and off by default.
    /// Persisted under vzrmcp.bridge.mirror; the bridge and VMs never need it.
    @Published var mirrorEnabled: Bool = false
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

    // Linux VM (Apple container sandbox + browser)
    @Published var linuxVM = LinuxVM()
    @Published var linuxVMContainerAvailable: Bool = true
    @Published var linuxVMImagePresent: Bool = false
    @Published var linuxVMImage: NSImage? = nil

    // Linux VM interactive control: short-lived browser-input token from
    // /api/v1/vm/control; clicks, drags and typed text on the VM screen go
    // through /api/v1/vm/input while the token is alive.
    @Published var linuxVMControlUntil: Date? = nil
    private var linuxVMControlToken: String? = nil

    // Local Apple container VMs shown in the VMs menu + menu-bar menu
    @Published var containerVMs: [LinuxVMEntry] = []
    @Published var vmToggleInFlight: String? = nil
    /// Managed Linux VM RAM in MB (passed to phoned as VZRMCP_VM_MEMORY_MB).
    @Published var vmMemoryMB: Int = 2048
    private var containerVMRefreshInFlight = false
    private var vmRefreshTimer: Timer?

    private let apiSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 30
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        return URLSession(configuration: cfg)
    }()
    /// Last ETag + screen_rev rendered, so idle VM polling downloads nothing.
    private var linuxVMScreenETag: String? = nil
    private var linuxVMScreenRevSeen: Int = -1

    var onStateChange: ((Bool) -> Void)?
    var onVMsChange: (() -> Void)?

    private var process: Process?
    private var processGeneration = 0
    private var outputPipe: Pipe?
    private var pollTimer: Timer?
    private var streamClient: MJPEGStreamClient?

    init() {
        Self.migrateLegacyDefaults()
        mirrorEnabled = UserDefaults.standard.bool(forKey: "vzrmcp.bridge.mirror")
        if let savedMem = UserDefaults.standard.object(forKey: "vzrmcp.vm.memoryMB") as? Int, savedMem > 0 {
            vmMemoryMB = savedMem
        }
        lanIP = Self.detectLocalIP()
        let saved = UserDefaults.standard.string(forKey: "vzrmcp.bridge.token") ?? ""
        if saved.isEmpty {
            let generated = Self.makeToken()
            UserDefaults.standard.set(generated, forKey: "vzrmcp.bridge.token")
            authToken = generated
        } else {
            authToken = saved
        }
        appendLog("vzrmcp ready on \(lanIP)")
    }

    /// One-time migration from the old bundle id / preference keys so the existing
    /// Bridge token, port, bindLAN and autostart settings survive the rename.
    private static func migrateLegacyDefaults() {
        let defaults = UserDefaults.standard
        guard let legacy = defaults.persistentDomain(forName: "com.phoneloom.bridge") else { return }
        for (key, value) in legacy where key.hasPrefix("phoneloom.") {
            let migratedKey = "vzrmcp." + key.dropFirst("phoneloom.".count)
            if defaults.object(forKey: migratedKey) == nil {
                defaults.set(value, forKey: migratedKey)
            }
        }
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
            "vzrmcp": {
              "command": "\(resolvePhonedBinary()?.path ?? "phoned")",
              "args": ["mcp"]
            }
          }
        }
        """
    }

    var pairingQRPayload: String {
        """
        {"type":"vzrmcp_mcp","name":"vzrmcp","url":"\(mcpURLString)","token":"\(authToken)"}
        """
    }

    // MARK: Server Lifecycle

    func toggle() {
        isRunning ? stop() : start()
    }

    func rotateToken() {
        let next = Self.makeToken()
        authToken = next
        UserDefaults.standard.set(next, forKey: "vzrmcp.bridge.token")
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
        var env = ProcessInfo.processInfo.environment
        env["VZRMCP_VM_MEMORY_MB"] = String(vmMemoryMB)
        proc.environment = env

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        self.outputPipe = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                // EOF: clear the handler or the file handle keeps calling it
                // with empty data and spins a CPU core after phoned exits.
                handle.readabilityHandler = nil
                return
            }
            guard let line = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor in
                self?.appendLog(line.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }

        processGeneration += 1
        let generation = processGeneration
        proc.terminationHandler = { [weak self] _ in
            Task { @MainActor in
                // Ignore a stale termination callback from a previous process
                // after the bridge was restarted (token rotate / VM RAM change).
                guard let self, self.processGeneration == generation else { return }
                self.stopStream()
                self.isRunning = false
                self.pendingApprovals = []
                self.statusCaption = "Standby"
                self.onStateChange?(false)
                self.appendLog("Bridge stopped")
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
            vmRefreshTimer?.invalidate()
            vmRefreshTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
                Task { @MainActor in await self?.refreshContainerVMs() }
            }
            Task { @MainActor in await self.refreshContainerVMs() }
        } catch {
            self.statusCaption = "Failed to start"
            appendLog("ERROR: \(error.localizedDescription)")
        }
    }

    func stop() {
        stopStream()
        pollTimer?.invalidate()
        pollTimer = nil
        vmRefreshTimer?.invalidate()
        vmRefreshTimer = nil
        processGeneration += 1
        outputPipe?.fileHandleForReading.readabilityHandler = nil
        outputPipe = nil
        if let proc = process {
            proc.terminationHandler = nil
            proc.terminate()
            process = nil
        }
        isRunning = false
        liveFrame = nil
        observedNodes = []
        pendingApprovals = []
        linuxVM = LinuxVM()
        linuxVMImage = nil
        linuxVMScreenETag = nil
        linuxVMScreenRevSeen = -1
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

    /// Opt-in phone mirroring. Turning it off stops the MJPEG stream at once;
    /// turning it on starts streaming only when the bridge is already running.
    func setMirror(_ on: Bool) {
        guard mirrorEnabled != on else { return }
        mirrorEnabled = on
        UserDefaults.standard.set(on, forKey: "vzrmcp.bridge.mirror")
        if on {
            if isRunning { startStream() }
            else { statusCaption = "Mirror on · starts with the bridge" }
        } else {
            stopStream()
            if isRunning { statusCaption = "Bridge on · mirroring off" }
        }
        onStateChange?(isRunning)
    }

    // MARK: REST API Actions

    func refreshDevices(autoStartStream: Bool) async {
        guard isRunning, let url = URL(string: "\(baseURL)/api/v1/devices") else { return }
        guard let (data, _) = try? await apiSession.data(from: url),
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
            if !mirrorEnabled {
                if isRunning { statusCaption = "Bridge on · mirroring off" }
            } else if active == "virtual_demo" {
                self.showOCROverlay = true
                await self.observe(revealBoxes: true)
            } else if !active.isEmpty {
                self.showOCROverlay = false
                self.startStream()
            }
        } else if mirrorEnabled, isRunning, !isStreaming, !isObserving,
                  !active.isEmpty, active != "virtual_demo" {
            // Keep an opt-in mirror alive across transport hiccups and restarts.
            self.startStream()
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
        guard let (data, _) = try? await apiSession.data(from: url),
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

    // MARK: Linux VM (Apple container sandbox + browser)

    func refreshLinuxVM() async {
        guard isRunning, let url = URL(string: "\(baseURL)/api/v1/vm") else { return }
        guard let (data, _) = try? await apiSession.data(from: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        await MainActor.run { self.applyLinuxVMPayload(obj) }
    }

    func refreshLinuxVMScreen(force: Bool = true) async {
        guard isRunning, linuxVM.screenAvailable else { return }
        // Idle polls only fetch when the server says the screen changed.
        if !force, linuxVMImage != nil, linuxVMScreenRevSeen == linuxVM.screenRev { return }
        guard let url = URL(string: "\(baseURL)/api/v1/vm/screen?w=1280&format=jpeg") else { return }
        var req = URLRequest(url: url)
        req.setValue("image/jpeg", forHTTPHeaderField: "Accept")
        if let etag = linuxVMScreenETag, linuxVMImage != nil {
            req.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        guard let (data, resp) = try? await apiSession.data(for: req) else { return }
        let http = resp as? HTTPURLResponse
        let status = http?.statusCode ?? 200
        if status == 304 {
            await MainActor.run {
                if self.linuxVMImage != nil { self.linuxVMScreenRevSeen = self.linuxVM.screenRev }
            }
            return
        }
        guard status == 200, !data.isEmpty, let image = NSImage(data: data) else { return }
        let etag = http?.value(forHTTPHeaderField: "ETag")
        await MainActor.run {
            self.linuxVMImage = image
            self.linuxVMScreenETag = etag
            self.linuxVMScreenRevSeen = self.linuxVM.screenRev
        }
    }

    // MARK: Linux VM interactive control

    var linuxVMControlArmed: Bool {
        guard let until = linuxVMControlUntil else { return false }
        return until > Date()
    }

    /// Mints a 2-minute control token; the screen becomes clickable afterwards.
    func armLinuxVMControl() async -> Bool {
        guard isRunning, linuxVM.running, linuxVMControlToken == nil,
              let obj = await postJSON("/api/v1/vm/control", body: [:]),
              let token = obj["token"] as? String, !token.isEmpty else { return false }
        let ttl = (obj["expires_in"] as? NSNumber)?.doubleValue ?? 120
        await MainActor.run {
            self.linuxVMControlToken = token
            self.linuxVMControlUntil = Date().addingTimeInterval(ttl)
        }
        return true
    }

    func disarmLinuxVMControl() {
        linuxVMControlToken = nil
        linuxVMControlUntil = nil
    }

    /// Forwards one input action to the VM's Chromium; on a rejected or
    /// expired token the control state drops so the next click re-asks.
    func sendLinuxVMInput(action: String, args: [String: Any] = [:]) async {
        guard isRunning, let token = linuxVMControlToken, !token.isEmpty else { return }
        var body: [String: Any] = ["token": token, "action": action]
        for (key, value) in args { body[key] = value }
        if let obj = await postJSON("/api/v1/vm/input", body: body), obj["ok"] as? Bool == true {
            // Give the browser bridge a beat, then pull the fresh frame in.
            try? await Task.sleep(nanoseconds: 500_000_000)
            await refreshLinuxVMScreen()
        } else {
            await MainActor.run { self.disarmLinuxVMControl() }
        }
    }

    func startLinuxVM() async {
        if let obj = await postJSON("/api/v1/vm/start", body: [:]) {
            await MainActor.run { self.applyLinuxVMPayload(obj) }
            if let err = obj["error"] as? String { flashToast(err) }
            else if let msg = obj["message"] as? String { flashToast(msg) }
        }
        await refreshLinuxVM()
    }

    func stopLinuxVM() async {
        if let obj = await postJSON("/api/v1/vm/stop", body: [:]) {
            await MainActor.run {
                self.applyLinuxVMPayload(obj)
                self.linuxVMImage = nil
                self.linuxVMScreenETag = nil
                self.linuxVMScreenRevSeen = -1
                self.disarmLinuxVMControl()
            }
        }
        await refreshLinuxVM()
    }

    // MARK: VM memory setting

    func vmMemoryLabel(_ mb: Int) -> String {
        mb % 1024 == 0 ? "\(mb / 1024) GB" : "\(mb) MB"
    }

    var vmMemoryLabel: String { vmMemoryLabel(vmMemoryMB) }

    /// Persists the managed Linux VM's RAM and bounces phoned so the new
    /// VZRMCP_VM_MEMORY_MB takes effect. A running VM is restarted with it.
    func setVMMemoryMB(_ mb: Int) {
        let clamped = min(max(mb, 512), 16_384)
        guard clamped != vmMemoryMB else { return }
        vmMemoryMB = clamped
        UserDefaults.standard.set(clamped, forKey: "vzrmcp.vm.memoryMB")
        let label = vmMemoryLabel(clamped)
        guard isRunning else {
            flashToast("VM RAM set to \(label) — applies on next start")
            return
        }
        if linuxVM.busyBuilding {
            flashToast("VM RAM set to \(label) — applies after this build")
            return
        }
        let wasRunning = linuxVM.running
        Task { @MainActor in
            if wasRunning { await self.stopLinuxVM() }
            self.stop()
            try? await Task.sleep(nanoseconds: 500_000_000)
            self.start()
            self.flashToast("VM RAM set to \(label)")
            if wasRunning {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                await self.startLinuxVM()
                if self.linuxVM.state == "stopped" || self.linuxVM.state == "not_created" {
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    await self.startLinuxVM()
                }
            }
        }
    }

    /// Reads local Apple container VMs for the menus and merges the managed
    /// vzrmcp Linux VM state from the bridge (including "not created").
    func refreshContainerVMs() async {
        if containerVMRefreshInFlight { return }
        containerVMRefreshInFlight = true
        let listed = await Task.detached(priority: .utility) { ContainerVMCLI.listEntries() }.value
        let (bridgeUp, managed) = await MainActor.run { (self.isRunning, self.linuxVM) }
        var merged = listed
        if bridgeUp {
            let cliRunning = listed.contains { $0.id == "vzrmcp-linux-vm" && $0.isRunning }
            let state = (managed.state == "not_created" || managed.state == "stopped") && cliRunning ? "running" : managed.state
            let entry = LinuxVMEntry(
                id: "vzrmcp-linux-vm",
                image: "vzrmcp-linux-vm:latest",
                cpus: managed.cpus,
                memoryMB: managed.memoryMB,
                state: state
            )
            if let idx = merged.firstIndex(where: { $0.id == "vzrmcp-linux-vm" }) {
                merged[idx] = entry
            } else {
                merged.insert(entry, at: 0)
            }
        }
        merged.sort { a, b in
            if a.isRunning != b.isRunning { return a.isRunning && !b.isRunning }
            if (a.id == "vzrmcp-linux-vm") != (b.id == "vzrmcp-linux-vm") { return a.id == "vzrmcp-linux-vm" }
            return a.id.localizedCaseInsensitiveCompare(b.id) == .orderedAscending
        }
        await MainActor.run {
            self.containerVMs = merged
            self.containerVMRefreshInFlight = false
            self.onVMsChange?()
        }
    }

    /// Easy on/off toggle used by both the in-app VMs menu and menu-bar menu.
    func toggleContainerVM(_ vm: LinuxVMEntry) async {
        guard vmToggleInFlight == nil, !vm.isBusy else { return }
        await MainActor.run { self.vmToggleInFlight = vm.id }
        let bridgeUp = await MainActor.run { self.isRunning }
        if vm.id == "vzrmcp-linux-vm" && bridgeUp {
            if vm.isRunning {
                await stopLinuxVM()
            } else {
                await startLinuxVM()
            }
        } else {
            let action = vm.isRunning ? "stop" : "start"
            let res = await Task.detached(priority: .utility) { ContainerVMCLI.run([action, vm.id]) }.value
            if res.code != 0 {
                let detail = res.error.isEmpty ? "container \(action) exited \(res.code)" : res.error
                await MainActor.run { self.flashToast("VM \(action) failed: \(detail)") }
            }
        }
        await MainActor.run { self.vmToggleInFlight = nil }
        await refreshContainerVMs()
        if bridgeUp { await refreshLinuxVM() }
    }

    func revealLinuxVMWorkspace() {
        let path = linuxVM.workspaceHost
        guard !path.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    private func applyLinuxVMPayload(_ obj: [String: Any]) {
        if let runtime = obj["runtime"] as? [String: Any] {
            linuxVMContainerAvailable = runtime["available"] as? Bool ?? false
            linuxVMImagePresent = runtime["image_present"] as? Bool ?? false
        }
        guard let m = obj["machine"] as? [String: Any] else { return }
        var vm = LinuxVM()
        vm.state = m["state"] as? String ?? "not_created"
        vm.detail = m["detail"] as? String ?? ""
        vm.os = m["os"] as? String ?? vm.os
        vm.runtime = m["runtime"] as? String ?? vm.runtime
        vm.cpus = m["cpus"] as? Int ?? vm.cpus
        vm.memoryMB = m["memory_mb"] as? Int ?? vm.memoryMB
        vm.browser = m["browser"] as? String ?? vm.browser
        vm.browserReady = m["browser_ready"] as? Bool ?? false
        vm.browserURL = m["browser_url"] as? String ?? ""
        vm.browserTitle = m["browser_title"] as? String ?? ""
        vm.screenAvailable = m["screen_available"] as? Bool ?? false
        vm.screenRev = (m["screen_rev"] as? NSNumber)?.intValue ?? 0
        vm.workspaceHost = m["workspace_host"] as? String ?? ""
        vm.workspacePath = m["workspace_path"] as? String ?? "/workspace"
        vm.container = m["container"] as? String ?? vm.container
        if let raw = m["history"] as? [[String: Any]] {
            vm.history = raw.map { h in
                LinuxVMCommand(
                    at: h["at"] as? Double ?? 0,
                    source: h["source"] as? String ?? "",
                    command: h["command"] as? String ?? "",
                    exitCode: h["exit_code"] as? Int,
                    durationMs: h["duration_ms"] as? Int ?? 0,
                    timedOut: h["timed_out"] as? Bool ?? false,
                    ok: h["ok"] as? Bool ?? true,
                    output: h["output"] as? String ?? ""
                )
            }
        }
        let wasRunning = linuxVM.running
        if wasRunning && !vm.running {
            linuxVMImage = nil
            linuxVMScreenETag = nil
            linuxVMScreenRevSeen = -1
        }
        linuxVM = vm
    }

    private func postJSON(_ path: String, body: [String: Any]) async -> [String: Any]? {
        guard isRunning, let url = URL(string: "\(baseURL)\(path)") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, _) = try? await apiSession.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    // MARK: Snapshot demo state (design verification only)

    func applySnapshotDemoState() {
        frameSeq = 1284
        var demoVM = LinuxVM()
        demoVM.state = "running"
        demoVM.detail = "Linux VM is up — Chromium and the shell are ready."
        demoVM.browserReady = true
        demoVM.browserURL = "https://en.wikipedia.org/wiki/Istanbul"
        demoVM.browserTitle = "Istanbul - Wikipedia"
        demoVM.screenAvailable = true
        demoVM.workspaceHost = linuxVM.workspaceHost.isEmpty
            ? NSHomeDirectory() + "/Library/Application Support/vzrmcp/VirtualMachine/workspace"
            : linuxVM.workspaceHost
        let now = Date().timeIntervalSince1970
        demoVM.history = [
            LinuxVMCommand(at: now - 51, source: "browser", command: "browser open https://en.wikipedia.org/wiki/Istanbul", exitCode: nil, durationMs: 0, timedOut: false, ok: true, output: "Opened https://en.wikipedia.org/wiki/Istanbul — Istanbul - Wikipedia"),
            LinuxVMCommand(at: now - 37, source: "browser", command: "browser click “English”", exitCode: nil, durationMs: 0, timedOut: false, ok: true, output: "Clicked English — Wikipedia, the free encyclopedia"),
            LinuxVMCommand(at: now - 22, source: "shell", command: "uname -a", exitCode: 0, durationMs: 96, timedOut: false, ok: true, output: "Linux vzrmcp-linux-vm 6.18.35 #1 SMP aarch64 GNU/Linux"),
            LinuxVMCommand(at: now - 9, source: "write_file", command: "/workspace/notes/istanbul.txt · 412 bytes", exitCode: nil, durationMs: 0, timedOut: false, ok: true, output: ""),
        ]
        linuxVM = demoVM
        redactionCount = 7
        pendingApprovals = [
            PendingApproval(
                id: "tk_7f31",
                riskLevel: "MEDIUM_RISK_ACTION",
                reason: "Target matches medium-risk action ('send').",
                expectedFrameSeq: 1284
            ),
            PendingApproval(
                id: "tk_7f22",
                riskLevel: "HIGH_RISK_ACTION",
                reason: "Action inside sensitive app 'com.apple.Passwords' requires explicit approval.",
                expectedFrameSeq: 1283
            )
        ]
        events = [
            ActivityEvent(timestamp: "19:52:04", icon: "hand.raised.fill", tint: .orange, title: "Paused: Tap \"Send\"", detail: "Target matches medium-risk action ('send')."),
            ActivityEvent(timestamp: "19:52:01", icon: "viewfinder", tint: .blue, title: "Inspected screen", detail: "4 elements (0.6s)"),
            ActivityEvent(timestamp: "19:51:58", icon: "eye.slash.fill", tint: .purple, title: "2 secrets kept off the wire", detail: "one-time code · e-mail address"),
            ActivityEvent(timestamp: "19:51:55", icon: "checkmark.circle.fill", tint: .green, title: "Typed into Message", detail: "\"On my way — see you at 19:30\" · Messages"),
            ActivityEvent(timestamp: "19:51:49", icon: "bolt.horizontal.circle.fill", tint: .green, title: "Live view started", detail: "xoxo7 · coredevice · 30 fps"),
            ActivityEvent(timestamp: "19:51:40", icon: "bolt.horizontal.circle.fill", tint: .green, title: "Bridge started", detail: "0.0.0.0:7740 · MCP + REST ready")
        ]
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
        let fallback = URL(fileURLWithPath: "/Users/m/.gemini/antigravity/scratch/vzrmcp/target/release/phoned")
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

// MARK: - QR Generator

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

// MARK: - Watchtower Design System

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: alpha
        )
    }
}

enum WT {
    static let bg = Color(hex: 0x070A0F)
    static let panel = Color(hex: 0x0B1017)
    static let panel2 = Color(hex: 0x0E141D)
    static let card = Color(hex: 0x111925)
    static let card2 = Color(hex: 0x0C121B)
    static let raise2 = Color(hex: 0x0D131C)

    static let text = Color(hex: 0xE9EEF6)
    static let text2 = Color(hex: 0x9FB0C7)
    static let text3 = Color(hex: 0x7385A0)

    static let line = Color(hex: 0x94B4DC).opacity(0.10)
    static let line2 = Color(hex: 0x94B4DC).opacity(0.20)
    static let line3 = Color(hex: 0x94B4DC).opacity(0.32)

    static let green = Color(hex: 0x3EE08F)
    static let greenSoft = Color(hex: 0x3EE08F).opacity(0.12)
    static let greenLine = Color(hex: 0x3EE08F).opacity(0.38)
    static let amber = Color(hex: 0xFFB224)
    static let amberSoft = Color(hex: 0xFFB224).opacity(0.12)
    static let amberLine = Color(hex: 0xFFB224).opacity(0.42)
    static let red = Color(hex: 0xFF5F6B)
    static let redSoft = Color(hex: 0xFF5F6B).opacity(0.13)
    static let redLine = Color(hex: 0xFF5F6B).opacity(0.45)
    static let cyan = Color(hex: 0x4FC3F7)
    static let cyanSoft = Color(hex: 0x4FC3F7).opacity(0.12)
    static let violet = Color(hex: 0xA591FF)
    static let violetSoft = Color(hex: 0xA591FF).opacity(0.13)
    static let blue = Color(hex: 0x8FA8FF)

    static let ink = Color(hex: 0x04160C)
    static let amberInk = Color(hex: 0x1A1000)

    static let appVersion: String = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.8.1"

    static func mono(_ size: CGFloat, _ weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

enum RailTab: String, CaseIterable, Identifiable {
    case live, guardTab, vm, connect, feed, logs

    var id: String { rawValue }

    var title: String {
        switch self {
        case .live: return "Live"
        case .guardTab: return "Guard"
        case .vm: return "VM"
        case .connect: return "Connect"
        case .feed: return "Feed"
        case .logs: return "Logs"
        }
    }

    var page: String { title.uppercased() }

    var symbol: String {
        switch self {
        case .live: return "iphone.gen3"
        case .guardTab: return "checkmark.shield"
        case .vm: return "cpu"
        case .connect: return "qrcode"
        case .feed: return "waveform.path.ecg"
        case .logs: return "terminal"
        }
    }

    var keyChar: String {
        switch self {
        case .live: return "1"
        case .guardTab: return "2"
        case .vm: return "3"
        case .connect: return "4"
        case .feed: return "5"
        case .logs: return "6"
        }
    }

    var key: KeyEquivalent { KeyEquivalent(Character(keyChar)) }
}

enum WTTier: String {
    case safe, low, medium, high

    init(risk: String) {
        let u = risk.uppercased()
        if u.contains("HIGH") { self = .high }
        else if u.contains("MEDIUM") { self = .medium }
        else if u.contains("LOW") { self = .low }
        else { self = .safe }
    }

    var label: String {
        switch self {
        case .safe: return "SAFE"
        case .low: return "LOW"
        case .medium: return "MEDIUM"
        case .high: return "HIGH"
        }
    }

    var color: Color {
        switch self {
        case .safe: return WT.green
        case .low: return WT.cyan
        case .medium: return WT.amber
        case .high: return WT.red
        }
    }

    var soft: Color {
        switch self {
        case .safe: return WT.greenSoft
        case .low: return WT.cyanSoft
        case .medium: return WT.amberSoft
        case .high: return WT.redSoft
        }
    }

    var line: Color {
        switch self {
        case .safe: return WT.greenLine
        case .low: return WT.cyan.opacity(0.45)
        case .medium: return WT.amberLine
        case .high: return WT.redLine
        }
    }

    var ruleLine: String {
        switch self {
        case .safe: return "observe · wait · list_devices · policy_status"
        case .low: return "tap · swipe · press_button · type_text"
        case .medium: return "send · post · submit · call · install"
        case .high: return "pay · buy · delete · Passwords · secure fields"
        }
    }

    var policyText: String {
        switch self {
        case .safe: return "auto-allow · no ticket"
        case .low: return "auto-allow · frame checked"
        case .medium: return "pause → your approval"
        case .high: return "fail-closed · explicit ticket"
        }
    }

    var why: String {
        switch self {
        case .safe: return "Read-only observation. Nothing on the phone changes."
        case .low: return "A low-risk navigation step, checked against the frame it was planned on."
        case .medium: return "This step has a side effect outside your phone. Nothing runs until you approve it."
        case .high: return "This step touches money, secrets, or a secure app. It needs an explicit one-use ticket."
        }
    }

    var approveTitle: String { self == .high ? "Allow once" : "Approve" }
}

enum WTKind: String {
    case policy, agent, action, redact, system

    var label: String { rawValue.uppercased() }

    var color: Color {
        switch self {
        case .policy: return WT.amber
        case .agent: return WT.blue
        case .action: return WT.cyan
        case .redact: return WT.violet
        case .system: return WT.green
        }
    }
}

func wtKind(for ev: ActivityEvent) -> WTKind {
    let icon = ev.icon.lowercased()
    if icon.contains("shield") || icon.contains("hand.raised") || icon.contains("triangle") || icon.contains("exclamationmark.circle") {
        return .policy
    }
    if icon.contains("bolt") || icon.contains("power") || icon.contains("arrow.triangle") {
        return .system
    }
    if icon.contains("viewfinder") || icon.contains("checkmark.circle") || icon.contains("eye.slash") || icon.contains("eye") {
        return .action
    }
    return .action
}

func wtCleanReason(_ raw: String) -> String {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    while s.hasSuffix(".") { s.removeLast() }
    return s.replacingOccurrences(of: "com.apple.", with: "")
}

func wtActionLine(for reason: String) -> String {
    let lower = reason.lowercased()
    if let r = reason.range(of: "'[^']+'", options: .regularExpression) {
        let quoted = String(reason[r]).trimmingCharacters(in: CharacterSet(charactersIn: "'")).replacingOccurrences(of: "com.apple.", with: "")
        if lower.contains("sensitive app") { return "launch_app “\(quoted)”" }
        if lower.contains("medium-risk") || lower.contains("high-risk keyword") { return "tap · target “\(quoted)”" }
        if lower.contains("hardware button") { return "press_button “\(quoted)”" }
        if lower.contains("custom url") || lower.contains("web url") { return "open_url “\(quoted)”" }
        if lower.contains("launching") { return "launch_app “\(quoted)”" }
        if lower.contains("appintent") { return "app_intent “\(quoted)”" }
        return "phone_act · “\(quoted)”"
    }
    if lower.contains("observation") { return "observe" }
    return "phone_act · awaiting ticket"
}

func wtShortTicket(_ id: String) -> String {
    if id.count <= 12 { return id }
    return "…" + String(id.suffix(10))
}

extension DiscoveredDevice {
    var wtTransportCode: String {
        switch transport {
        case "coredevice": return "CORE-DEVICE"
        case "simctl": return "SIMULATOR"
        case "macos_continuity_mirror": return "CONTINUITY"
        case "virtual_demo": return "DEMO"
        default: return transport.uppercased()
        }
    }
}

// MARK: - Watchtower Primitives

struct WTCaps: View {
    let text: String
    var color: Color = WT.text3
    var size: CGFloat = 10

    var body: some View {
        Text(text.uppercased())
            .font(WT.mono(size, .semibold))
            .tracking(size * 0.14)
            .foregroundStyle(color)
            .lineLimit(1)
    }
}

struct WTKbd: View {
    let text: String
    var tone: Color? = nil

    var body: some View {
        let c = tone ?? WT.text2
        Text(text)
            .font(WT.mono(10, .semibold))
            .foregroundStyle(tone == nil ? WT.text2 : c.opacity(0.72))
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(RoundedRectangle(cornerRadius: 4).fill(tone == nil ? Color.white.opacity(0.04) : c.opacity(0.10)))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(tone == nil ? WT.line2 : c.opacity(0.38), lineWidth: 1))
    }
}

struct LoomGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.midX, y: rect.minY + rect.height * 0.56))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        return p
    }
}

struct LoomMark: View {
    var size: CGFloat = 21

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .fill(LinearGradient(colors: [Color(hex: 0x1C2A3D), Color(hex: 0x0A121D)], startPoint: .topLeading, endPoint: .bottomTrailing))
            RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .strokeBorder(WT.amber.opacity(0.55), lineWidth: 1)
            LoomGlyph()
                .stroke(WT.amber, style: StrokeStyle(lineWidth: max(1.5, size * 0.105), lineCap: .round, lineJoin: .round))
                .frame(width: size * 0.50, height: size * 0.40)
                .offset(y: size * 0.035)
            Circle()
                .fill(WT.green)
                .frame(width: size * 0.14, height: size * 0.14)
                .offset(y: -size * 0.305)
        }
        .frame(width: size, height: size)
    }
}

struct WTLattice: Shape {
    var step: CGFloat = 44

    func path(in rect: CGRect) -> Path {
        var p = Path()
        var x = rect.minX + step
        while x < rect.maxX {
            p.move(to: CGPoint(x: x, y: rect.minY))
            p.addLine(to: CGPoint(x: x, y: rect.maxY))
            x += step
        }
        var y = rect.minY + step
        while y < rect.maxY {
            p.move(to: CGPoint(x: rect.minX, y: y))
            p.addLine(to: CGPoint(x: rect.maxX, y: y))
            y += step
        }
        return p
    }
}

struct WTCorners: View {
    var color: Color = WT.line3
    var inset: CGFloat = 14
    var len: CGFloat = 14

    var body: some View {
        GeometryReader { g in
            Path { p in
                let w = g.size.width
                let h = g.size.height
                p.move(to: CGPoint(x: inset, y: inset + len))
                p.addLine(to: CGPoint(x: inset, y: inset))
                p.addLine(to: CGPoint(x: inset + len, y: inset))
                p.move(to: CGPoint(x: w - inset - len, y: inset))
                p.addLine(to: CGPoint(x: w - inset, y: inset))
                p.addLine(to: CGPoint(x: w - inset, y: inset + len))
                p.move(to: CGPoint(x: inset, y: h - inset - len))
                p.addLine(to: CGPoint(x: inset, y: h - inset))
                p.addLine(to: CGPoint(x: inset + len, y: h - inset))
                p.move(to: CGPoint(x: w - inset - len, y: h - inset))
                p.addLine(to: CGPoint(x: w - inset, y: h - inset))
                p.addLine(to: CGPoint(x: w - inset, y: h - inset - len))
            }
            .stroke(color, lineWidth: 1)
        }
    }
}

struct WTClock: View {
    @State private var text: String = WTClock.format(Date())
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        Text(text)
            .font(WT.mono(10, .medium))
            .foregroundStyle(WT.text3)
            .onReceive(timer) { now in text = WTClock.format(now) }
    }

    static func format(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }
}

extension View {
    func wtPanel(padding: CGFloat = 16, radius: CGFloat = 10) -> some View {
        self
            .padding(padding)
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(WT.panel))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(WT.line, lineWidth: 1))
    }

    @ViewBuilder
    func wtShortcut(_ enabled: Bool, _ key: KeyEquivalent, _ modifiers: EventModifiers = .command) -> some View {
        if enabled {
            self.keyboardShortcut(key, modifiers: modifiers)
        } else {
            self
        }
    }
}

// MARK: - Watchtower Buttons & Small Controls

enum WTButtonKind {
    case primary, approve, danger, ghost, plain
}

struct WTButton: View {
    let title: String
    var icon: String? = nil
    var kind: WTButtonKind = .ghost
    var height: CGFloat = 30
    let action: () -> Void

    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let icon {
                    Image(systemName: icon).font(.system(size: 11.5, weight: .semibold))
                }
                Text(title).font(.system(size: 12.5, weight: .semibold))
            }
            .foregroundStyle(fg)
            .padding(.horizontal, 13)
            .frame(height: height)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(bg))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(border, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }

    private var fg: Color {
        switch kind {
        case .primary, .approve: return WT.amberInk
        case .danger: return WT.red
        default: return WT.text
        }
    }

    private var bg: Color {
        switch kind {
        case .primary: return WT.amber.opacity(hover ? 1.0 : 0.94)
        case .approve: return WT.green.opacity(hover ? 1.0 : 0.94)
        case .danger: return hover ? WT.redSoft : Color.clear
        case .ghost: return hover ? Color.white.opacity(0.04) : Color.clear
        case .plain: return hover ? Color.white.opacity(0.05) : Color.clear
        }
    }

    private var border: Color {
        switch kind {
        case .primary, .approve: return Color.clear
        case .danger: return WT.redLine
        case .ghost: return hover ? WT.line3 : WT.line2
        case .plain: return Color.clear
        }
    }
}

struct WTMiniButton: View {
    let title: String
    var icon: String? = nil
    let action: () -> Void

    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon {
                    Image(systemName: icon).font(.system(size: 9.5, weight: .semibold))
                }
                Text(title.uppercased()).font(WT.mono(9.5, .semibold)).tracking(0.6)
            }
            .foregroundStyle(hover ? WT.text : WT.text2)
            .padding(.horizontal, 8)
            .frame(height: 25)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(hover ? Color.white.opacity(0.06) : Color.clear))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(hover ? WT.line3 : WT.line2, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

struct WTSwitch: View {
    @Binding var isOn: Bool

    var body: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.16)) { isOn.toggle() }
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule().fill(isOn ? WT.green : WT.line2).frame(width: 36, height: 21)
                Circle()
                    .fill(Color.white)
                    .frame(width: 17, height: 17)
                    .padding(2)
                    .shadow(color: .black.opacity(0.3), radius: 1.5, x: 0, y: 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct WTGlyphButton: View {
    let title: String
    let icon: String
    var active: Bool = false
    let action: () -> Void

    @State private var hover = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                ZStack {
                    Circle().fill(active ? WT.cyanSoft : Color.white.opacity(hover ? 0.07 : 0.035))
                    Circle().strokeBorder(active ? WT.cyan : (hover ? WT.amberLine : WT.line3), lineWidth: 1)
                    Image(systemName: icon).font(.system(size: 13, weight: .medium)).foregroundStyle(active ? WT.cyan : (hover ? WT.amber : WT.text))
                }
                .frame(width: 34, height: 34)
                Text(title.uppercased())
                    .font(WT.mono(9, .semibold))
                    .tracking(0.8)
                    .foregroundStyle(active ? WT.cyan : WT.text3)
            }
            .frame(width: 58)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(title)
    }
}

// MARK: - Watchtower Live Pieces

struct WTFeedRow: View {
    let event: ActivityEvent

    var body: some View {
        let kind = wtKind(for: event)
        HStack(alignment: .top, spacing: 9) {
            VStack(spacing: 0) {
                Circle()
                    .fill(kind.color)
                    .frame(width: 7, height: 7)
                    .shadow(color: kind.color.opacity(0.6), radius: 3)
                    .padding(.top, 5)
                Rectangle()
                    .fill(WT.line2.opacity(0.55))
                    .frame(width: 1)
                    .frame(maxHeight: .infinity)
                    .padding(.top, 3)
            }
            .frame(width: 9)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    Text(event.timestamp).font(WT.mono(10.5, .medium)).foregroundStyle(WT.text3)
                    Text(kind.label).font(WT.mono(9.5, .bold)).tracking(1.0).foregroundStyle(kind.color)
                }
                Text(event.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(WT.text)
                    .lineSpacing(1)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = event.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundStyle(WT.text2)
                        .lineSpacing(1.5)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 1)
                }
            }
            .padding(.bottom, 15)
            Spacer(minLength: 0)
        }
    }
}

struct WTStatItem: View {
    let label: String
    let value: String
    var color: Color = WT.text

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label.uppercased()).font(WT.mono(9.5, .semibold)).tracking(1.0).foregroundStyle(WT.text3)
            Text(value).font(WT.mono(11, .semibold)).foregroundStyle(color).lineLimit(1)
        }
        .padding(.horizontal, 10)
    }
}

struct WTPhoneView: View {
    @ObservedObject var controller: BridgeServerController

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 46, style: .continuous)
                .fill(LinearGradient(stops: [
                    .init(color: Color(hex: 0x3E4654), location: 0.0),
                    .init(color: Color(hex: 0x151A22), location: 0.28),
                    .init(color: Color(hex: 0x0A0D12), location: 0.62),
                    .init(color: Color(hex: 0x2B3340), location: 1.0)
                ], startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay(
                    RoundedRectangle(cornerRadius: 46, style: .continuous)
                        .strokeBorder(Color(hex: 0x94B4DC).opacity(0.22), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.55), radius: 34, x: 0, y: 24)
                .shadow(color: WT.cyan.opacity(0.10), radius: 38)
            screen
                .padding(8)
        }
    }

    private var screen: some View {
        GeometryReader { geo in
            ZStack {
                Color.black

                if let frame = controller.liveFrame {
                    Image(nsImage: frame)
                        .resizable()
                        .interpolation(.medium)
                        .aspectRatio(contentMode: .fill)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                        .allowsHitTesting(false)
                } else if controller.isRunning {
                    VStack(spacing: 9) {
                        ProgressView().controlSize(.small)
                        Text(controller.isStreaming ? "Waiting for the first frame…" : "Stream is paused")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(WT.text2)
                    }
                } else {
                    VStack(spacing: 9) {
                        Image(systemName: "power").font(.system(size: 22, weight: .light)).foregroundStyle(WT.text3)
                        Text("Bridge is offline").font(.system(size: 11.5, weight: .medium)).foregroundStyle(WT.text2)
                    }
                }

                Color.clear
                    .contentShape(Rectangle())
                    .gesture(
                        SpatialTapGesture().onEnded { value in
                            guard controller.isRunning, !controller.showOCROverlay else { return }
                            let nx = max(0, min(1000, Int(value.location.x / max(1, geo.size.width) * 1000)))
                            let ny = max(0, min(1000, Int(value.location.y / max(1, geo.size.height) * 1000)))
                            Task { await controller.tapNormalized(x: nx, y: ny) }
                        }
                    )

                if controller.showOCROverlay && !controller.observedNodes.isEmpty {
                    ForEach(controller.observedNodes) { node in
                        ocrBox(node, in: geo.size)
                    }
                }

                ForEach(controller.tapRipples) { r in
                    Circle()
                        .strokeBorder(WT.cyan, lineWidth: 2)
                        .background(Circle().fill(WT.cyan.opacity(0.2)))
                        .frame(width: 30, height: 30)
                        .position(x: r.nx * geo.size.width, y: r.ny * geo.size.height)
                        .allowsHitTesting(false)
                }
                .animation(.easeOut(duration: 0.2), value: controller.tapRipples.count)
            }
            .clipShape(RoundedRectangle(cornerRadius: 39, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 39, style: .continuous)
                    .strokeBorder(Color.black.opacity(0.6), lineWidth: 3)
            )
        }
    }

    private func ocrBox(_ node: ObservedNode, in size: CGSize) -> some View {
        let left = node.x1 / 1000.0 * size.width
        let top = node.y1 / 1000.0 * size.height
        let w = max(36, (node.x2 - node.x1) / 1000.0 * size.width)
        let h = max(24, (node.y2 - node.y1) / 1000.0 * size.height)
        let tint: Color = node.isSecure ? WT.red : (node.isHighRisk ? WT.amber : WT.cyan)
        return Button {
            Task { await controller.tapElement(node) }
        } label: {
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 4, style: .continuous).fill(tint.opacity(0.14))
                RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(tint, lineWidth: 1.5)
                HStack(spacing: 3) {
                    Text(node.ref).font(WT.mono(8.5, .bold))
                    Text(node.label).font(.system(size: 8.5, weight: .semibold)).lineLimit(1)
                }
                .foregroundStyle(WT.ink)
                .padding(.horizontal, 4)
                .padding(.vertical, 1.5)
                .background(RoundedRectangle(cornerRadius: 3).fill(tint))
                .fixedSize(horizontal: true, vertical: true)
            }
            .frame(width: w, height: h)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .position(x: left + w / 2, y: top + h / 2)
        .help("\(node.ref) · \(node.label)")
    }
}

struct WTDecisionCard: View {
    let ticket: PendingApproval
    let tier: WTTier
    let enabled: Bool
    var usesShortcuts: Bool = true
    let onReject: () -> Void
    let onApprove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Circle().fill(tier.color).frame(width: 6, height: 6).shadow(color: tier.color, radius: 4)
                    Text("\(tier.label.uppercased()) RISK").font(WT.mono(9.5, .bold)).tracking(1.2).foregroundStyle(tier.color)
                }
                Spacer(minLength: 6)
                Text(wtShortTicket(ticket.id)).font(WT.mono(10, .medium)).foregroundStyle(WT.text3).lineLimit(1)
            }

            Text(wtCleanReason(ticket.reason))
                .font(.system(size: 16.5, weight: .semibold))
                .tracking(-0.2)
                .foregroundStyle(WT.text)
                .lineSpacing(1.5)
                .fixedSize(horizontal: false, vertical: true)

            Text(tier.why)
                .font(.system(size: 12.5))
                .foregroundStyle(WT.text2)
                .lineSpacing(2.4)
                .fixedSize(horizontal: false, vertical: true)

            WTCaps(text: "Action that will run", size: 9).padding(.top, 2)

            VStack(alignment: .leading, spacing: 2) {
                Text("phone_act · \(wtActionLine(for: ticket.reason))")
                    .font(WT.mono(11, .semibold))
                    .foregroundStyle(WT.text)
                    .lineLimit(2)
                Text(verbatim: "ticket \(wtShortTicket(ticket.id)) · expect_frame #\(ticket.expectedFrameSeq)")
                    .font(WT.mono(10, .medium))
                    .foregroundStyle(WT.text3)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(WT.card2))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(WT.line, lineWidth: 1))

            HStack(spacing: 1) {
                metaCell("Ticket", wtShortTicket(ticket.id))
                metaCell("Frame", "#\(ticket.expectedFrameSeq)")
                metaCell("Tier", tier.label)
            }
            .background(WT.line)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(WT.line, lineWidth: 1))

            HStack(spacing: 7) {
                Button(action: onReject) {
                    HStack(spacing: 7) {
                        if usesShortcuts { WTKbd(text: "⌘⌫") }
                        Text("Reject").font(.system(size: 12.5, weight: .semibold))
                    }
                    .foregroundStyle(WT.text)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.clear))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(WT.line2, lineWidth: 1))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!enabled)
                .wtShortcut(usesShortcuts && enabled, .delete)

                Button(action: onApprove) {
                    HStack(spacing: 7) {
                        if usesShortcuts { WTKbd(text: "⌘↩", tone: WT.ink) }
                        Text(tier.approveTitle).font(.system(size: 12.5, weight: .bold))
                    }
                    .foregroundStyle(WT.ink)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(tier == .high ? WT.amber : WT.green))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!enabled)
                .wtShortcut(usesShortcuts && enabled, .return)
            }
            .padding(.top, 3)
        }
        .padding(13)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(LinearGradient(colors: [WT.card, Color(hex: 0x0D141F)], startPoint: .top, endPoint: .bottom))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(WT.line2, lineWidth: 1)
        )
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1.5).fill(tier.color).frame(width: 2).padding(.vertical, 1)
        }
    }

    private func metaCell(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            WTCaps(text: label, size: 8.5)
            Text(value).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(WT.text).lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WT.card2)
    }
}

struct WTNextRow: View {
    let ticket: PendingApproval
    let onSelect: () -> Void

    @State private var hover = false

    var body: some View {
        let tier = WTTier(risk: ticket.riskLevel)
        Button(action: onSelect) {
            HStack(spacing: 8) {
                Circle().fill(tier == .high ? WT.red : tier.color).frame(width: 6, height: 6)
                Text(wtCleanReason(ticket.reason))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(hover ? WT.text : WT.text2)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(tier.label).font(WT.mono(9, .semibold)).tracking(0.8).foregroundStyle(WT.text3)
            }
            .padding(.horizontal, 9)
            .frame(height: 34)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(hover ? Color.white.opacity(0.03) : Color.clear))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(hover ? WT.line2 : WT.line, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

struct WTPolicyCheck: View {
    let ticket: PendingApproval
    let tier: WTTier

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WTCaps(text: "Policy check · tripwire", size: 9.5).padding(.bottom, 7)
            infoRow("rule", tier.ruleLine, first: true)
            infoRow("tier", "\(tier.label) · \(tier.policyText)", color: tier.color)
            infoRow("frame", "#\(ticket.expectedFrameSeq) unchanged ✓ anti-TOCTOU pass")
            infoRow("ticket", "\(wtShortTicket(ticket.id)) · single use")
        }
        .padding(.horizontal, 12)
        .padding(.top, 11)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.white.opacity(0.02)))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(WT.line, lineWidth: 1))
    }

    private func infoRow(_ key: String, _ value: String, color: Color? = nil, first: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(key.uppercased()).font(WT.mono(9, .semibold)).tracking(1.0).foregroundStyle(WT.text3).frame(width: 42, alignment: .leading)
            Text(value).font(WT.mono(10.5, .medium)).foregroundStyle(color ?? WT.text2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 5.5)
        .overlay(alignment: .top) {
            if !first { Rectangle().fill(WT.line).frame(height: 1) }
        }
    }
}

struct WTSessionBlock: View {
    @ObservedObject var controller: BridgeServerController

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            WTCaps(text: "Session", size: 9.5)
            HStack(spacing: 7) {
                mini("FRAME", "#\(controller.frameSeq)")
                mini("MASKED", "\(controller.redactionCount)")
                mini("STREAM", controller.isStreaming ? "LIVE" : (controller.isRunning ? "IDLE" : "OFF"), color: controller.isStreaming ? WT.green : WT.text2)
            }
            Text(controller.statusCaption)
                .font(WT.mono(10, .medium))
                .foregroundStyle(WT.text3)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.white.opacity(0.015)))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(WT.line, lineWidth: 1))
    }

    private func mini(_ label: String, _ value: String, color: Color = WT.text) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            WTCaps(text: label, size: 8)
            Text(value).font(WT.mono(11, .semibold)).foregroundStyle(color).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(WT.card2))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(WT.line, lineWidth: 1))
    }
}

struct WTGuardEmpty: View {
    let icon: String
    let title: String
    let text: String
    var tint: Color = WT.green

    var body: some View {
        VStack(spacing: 7) {
            ZStack {
                Circle().fill(tint.opacity(0.12))
                Circle().strokeBorder(tint.opacity(0.38), lineWidth: 1)
                Image(systemName: icon).font(.system(size: 17, weight: .medium)).foregroundStyle(tint)
            }
            .frame(width: 42, height: 42)
            .padding(.bottom, 2)
            Text(title).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(WT.text)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(WT.text2)
                .multilineTextAlignment(.center)
                .lineSpacing(2)
                .frame(maxWidth: 250)
        }
        .padding(.vertical, 24)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity)
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(WT.line2, style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
        )
    }
}

// MARK: - Live Screen

struct WTLiveView: View {
    @ObservedObject var controller: BridgeServerController
    @Binding var selectedTicket: String?
    let shortcutsEnabled: Bool
    let onInspect: () -> Void
    let onURL: () -> Void

    private var tickets: [PendingApproval] { controller.pendingApprovals }

    private var currentTicket: PendingApproval? {
        if let id = selectedTicket, let t = tickets.first(where: { $0.id == id }) { return t }
        return tickets.first
    }

    var body: some View {
        HStack(spacing: 0) {
            feedColumn
            stageColumn
            guardColumn
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WT.bg)
    }

    // MARK: Feed column

    private var feedColumn: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                WTCaps(text: "Event feed")
                Spacer(minLength: 4)
                HStack(spacing: 5) {
                    Circle().fill(controller.isRunning ? WT.green : WT.text3).frame(width: 5, height: 5)
                    WTCaps(text: controller.isRunning ? "LIVE · \(controller.events.count)" : "OFFLINE")
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 38)
            .overlay(alignment: .bottom) { Rectangle().fill(WT.line).frame(height: 1) }

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if controller.events.isEmpty {
                        WTCaps(text: "No events yet", size: 10).padding(.horizontal, 4).padding(.top, 14)
                    } else {
                        ForEach(controller.events) { ev in
                            WTFeedRow(event: ev)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 12)
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.hidden)

            HStack {
                WTCaps(text: "Local only", size: 9.5)
                Spacer()
                WTCaps(text: "Retention 24h", size: 9.5)
            }
            .padding(.horizontal, 14)
            .frame(height: 32)
            .overlay(alignment: .top) { Rectangle().fill(WT.line).frame(height: 1) }
        }
        .frame(width: 296)
        .frame(maxHeight: .infinity)
        .background(WT.panel)
        .overlay(alignment: .trailing) { Rectangle().fill(WT.line).frame(width: 1) }
    }

    // MARK: Stage column

    private var stageColumn: some View {
        VStack(spacing: 0) {
            stageTopBar
            GeometryReader { geo in
                ZStack {
                    if controller.isRunning {
                        stageContent(size: geo.size)
                    } else {
                        offlinePanel
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(hex: 0x080C12))
    }

    private var stageTopBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 0) {
                WTStatItem(label: "Device", value: controller.activeDevice?.name ?? "—")
                statDivider
                WTStatItem(label: "Frame", value: "#\(controller.frameSeq)")
                statDivider
                WTStatItem(label: "FPS", value: controller.isStreaming ? "30.0" : "—", color: controller.isStreaming ? WT.green : WT.text2)
                statDivider
                WTStatItem(label: "Masked", value: "\(controller.redactionCount)")
            }
            Spacer(minLength: 6)
            Button(action: onInspect) {
                HStack(spacing: 6) {
                    Image(systemName: "eye").font(.system(size: 11, weight: .medium))
                    Text("INSPECT").font(WT.mono(10, .semibold)).tracking(1.1)
                }
                .foregroundStyle(controller.showOCROverlay ? WT.cyan : WT.text2)
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(controller.showOCROverlay ? WT.cyanSoft : Color.clear))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(controller.showOCROverlay ? WT.cyan : WT.line2, lineWidth: 1))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut("i", modifiers: .command)
            .help("Inspect screen (⌘I)")
        }
        .padding(.leading, 12)
        .padding(.trailing, 12)
        .frame(height: 38)
        .background(WT.panel2)
        .overlay(alignment: .bottom) { Rectangle().fill(WT.line).frame(height: 1) }
    }

    private var statDivider: some View {
        Rectangle().fill(WT.line).frame(width: 1, height: 14)
    }

    private func stageContent(size: CGSize) -> some View {
        let phoneH = max(380, min(600, size.height - 132))
        let phoneW = phoneH * 284.0 / 600.0
        return ZStack {
            WTLattice()
                .stroke(WT.line, lineWidth: 1)
                .mask(
                    RadialGradient(
                        colors: [.black, .black.opacity(0.85), .clear],
                        center: .center,
                        startRadius: 50,
                        endRadius: max(size.width, size.height) * 0.62
                    )
                )
            RadialGradient(colors: [WT.cyan.opacity(0.10), WT.amber.opacity(0.04), .clear], center: .center, startRadius: 0, endRadius: 300)
            WTCorners()

            VStack(spacing: 0) {
                HStack {
                    WTCaps(text: "CAM 01 · 368 × 800 · MJPEG", size: 9.5)
                    Spacer()
                    WTCaps(text: "FRAME \(controller.frameSeq)", size: 9.5)
                }
                .padding(.horizontal, 38)
                .padding(.top, 14)

                Spacer(minLength: 0)

                WTPhoneView(controller: controller)
                    .frame(width: phoneW, height: phoneH)

                actionsRow
                    .padding(.top, 8)

                captionRow
                    .padding(.top, 6)
                    .padding(.bottom, 10)

                Spacer(minLength: 0)
            }
        }
    }

    private var actionsRow: some View {
        HStack(spacing: 8) {
            WTGlyphButton(title: "Home", icon: "house") {
                Task { await controller.pressButton("home") }
            }
            WTGlyphButton(title: "Swipe ↑", icon: "arrow.up") {
                Task { await controller.swipe(up: true) }
            }
            WTGlyphButton(title: "Swipe ↓", icon: "arrow.down") {
                Task { await controller.swipe(up: false) }
            }
            WTGlyphButton(title: "Inspect", icon: "eye", active: controller.showOCROverlay, action: onInspect)
            WTGlyphButton(title: "URL", icon: "globe", action: onURL)
            WTGlyphButton(title: "Lock", icon: "lock") {
                Task { await controller.pressButton("lock") }
            }
        }
    }

    private var captionRow: some View {
        HStack(spacing: 8) {
            Circle().fill(controller.isStreaming ? WT.green : WT.amber).frame(width: 5, height: 5)
            Text(captionText)
                .font(WT.mono(10, .medium))
                .tracking(0.5)
                .foregroundStyle(WT.text2)
                .lineLimit(1)
        }
    }

    private var captionText: String {
        if controller.isStreaming {
            return "STREAMING · CLICK PHONE TO TAP · FRAME #\(controller.frameSeq)"
        }
        return controller.statusCaption.uppercased()
    }

    private var offlinePanel: some View {
        VStack(spacing: 0) {
            ZStack {
                Circle().strokeBorder(WT.line3, style: StrokeStyle(lineWidth: 1, dash: [4, 4])).frame(width: 84, height: 84)
                Circle().strokeBorder(WT.line, lineWidth: 1).frame(width: 112, height: 112)
                Image(systemName: "power").font(.system(size: 26, weight: .light)).foregroundStyle(WT.text3)
            }
            .padding(.bottom, 20)

            WTCaps(text: "Bridge offline", color: WT.text, size: 12)
            Text("phoned is not running. Agents cannot reach this Mac and the device stream is stopped.")
                .font(.system(size: 12.5))
                .foregroundStyle(WT.text2)
                .multilineTextAlignment(.center)
                .lineSpacing(2.5)
                .frame(maxWidth: 330)
                .padding(.top, 8)

            WTButton(title: "Bring bridge online", icon: "power", kind: .primary) {
                controller.start()
            }
            .padding(.top, 18)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            ZStack {
                WTLattice().stroke(WT.line, lineWidth: 1).mask(RadialGradient(colors: [.black, .clear], center: .center, startRadius: 40, endRadius: 320))
                WTCorners()
            }
        )
    }

    // MARK: Guard column

    private var guardColumn: some View {
        VStack(spacing: 0) {
            HStack {
                WTCaps(text: "Guard queue")
                Spacer()
                guardPager
            }
            .padding(.horizontal, 14)
            .frame(height: 38)
            .overlay(alignment: .bottom) { Rectangle().fill(WT.line).frame(height: 1) }

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ladderRow

                    if !controller.isRunning {
                        WTGuardEmpty(icon: "power", title: "Bridge offline", text: "No agent sessions while the bridge is off.", tint: WT.text3)
                    } else if let ticket = currentTicket {
                        WTDecisionCard(
                            ticket: ticket,
                            tier: WTTier(risk: ticket.riskLevel),
                            enabled: shortcutsEnabled,
                            onReject: { reject(ticket) },
                            onApprove: { approve(ticket) }
                        )
                        if tickets.count > 1 {
                            WTCaps(text: "Up next", size: 9).padding(.top, 4).padding(.leading, 2)
                            ForEach(tickets.filter { $0.id != ticket.id }) { other in
                                WTNextRow(ticket: other) { selectedTicket = other.id }
                            }
                        }
                        WTPolicyCheck(ticket: ticket, tier: WTTier(risk: ticket.riskLevel))
                        WTSessionBlock(controller: controller)
                    } else {
                        WTGuardEmpty(icon: "checkmark.shield", title: "Queue clear", text: "No agent request is waiting. Sensitive steps will pause here for your call.", tint: WT.green)
                        WTSessionBlock(controller: controller)
                    }
                }
                .padding(13)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.hidden)

            HStack {
                WTCaps(text: "Policy outside the model", size: 9)
                Spacer()
                WTCaps(text: "Fail-closed", size: 9)
            }
            .padding(.horizontal, 14)
            .frame(height: 30)
            .overlay(alignment: .top) { Rectangle().fill(WT.line).frame(height: 1) }
        }
        .frame(width: 348)
        .frame(maxHeight: .infinity)
        .background(WT.panel)
        .overlay(alignment: .leading) { Rectangle().fill(WT.line).frame(width: 1) }
    }

    private var guardPager: some View {
        Group {
            if controller.isRunning, let ticket = currentTicket, let idx = tickets.firstIndex(where: { $0.id == ticket.id }) {
                HStack(spacing: 4) {
                    Text(String(format: "%02d", idx + 1)).font(WT.mono(10.5, .semibold)).foregroundStyle(WT.amber)
                    Text("/ \(String(format: "%02d", tickets.count))").font(WT.mono(10.5, .medium)).foregroundStyle(WT.text2)
                }
            } else {
                Text("— / —").font(WT.mono(10.5, .medium)).foregroundStyle(WT.text3)
            }
        }
    }

    private var ladderRow: some View {
        let active = (controller.isRunning ? currentTicket : nil).map { WTTier(risk: $0.riskLevel) }
        return HStack(spacing: 4) {
            ForEach([WTTier.safe, .low, .medium, .high], id: \.self) { tier in
                let on = active == tier
                Text(tier.label)
                    .font(WT.mono(9, .bold))
                    .tracking(0.8)
                    .foregroundStyle(on ? tier.color : WT.text3)
                    .frame(maxWidth: .infinity)
                    .frame(height: 24)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(on ? tier.soft : Color.white.opacity(0.015)))
                    .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(on ? tier.line : WT.line, lineWidth: 1))
            }
        }
    }

    private func approve(_ ticket: PendingApproval) {
        selectedTicket = nil
        Task { await controller.decideApproval(ticketID: ticket.id, approve: true) }
    }

    private func reject(_ ticket: PendingApproval) {
        selectedTicket = nil
        Task { await controller.decideApproval(ticketID: ticket.id, approve: false) }
    }
}

// MARK: - Watchtower Pages

struct WTPage<Content: View>: View {
    let eyebrow: String
    let title: String
    let subtitle: String
    var trailing: AnyView? = nil
    let content: () -> Content

    init(eyebrow: String, title: String, subtitle: String, trailing: AnyView? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.eyebrow = eyebrow
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing
        self.content = content
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .bottom, spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        WTCaps(text: eyebrow)
                        Text(title)
                            .font(.system(size: 23, weight: .bold))
                            .tracking(-0.4)
                            .foregroundStyle(WT.text)
                        Text(subtitle)
                            .font(.system(size: 13))
                            .foregroundStyle(WT.text2)
                            .lineSpacing(2.5)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: 640, alignment: .leading)
                    }
                    Spacer(minLength: 0)
                    if let trailing { trailing.padding(.bottom, 3) }
                }
                content()
            }
            .padding(.horizontal, 30)
            .padding(.top, 22)
            .padding(.bottom, 34)
            .frame(maxWidth: 1040, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(WT.bg)
    }
}

struct WTLadderCard: View {
    private let rows: [(WTTier, String, String)] = [
        (.safe, "Look, don’t touch", "The agent may observe the screen, wait, and list devices."),
        (.low, "Navigation & typing", "Taps, swipes, hardware buttons and drafts — each checked against its planned frame."),
        (.medium, "Side effects", "Sending, posting, submitting, calling, subscribing, installing."),
        (.high, "Money & secrets", "Paying, buying, deleting, Passwords, Settings, secure fields.")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WTCaps(text: "The policy ladder").padding(.bottom, 8)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .top, spacing: 10) {
                    Text(row.0.label)
                        .font(WT.mono(9, .bold))
                        .tracking(0.8)
                        .foregroundStyle(row.0.color)
                        .frame(width: 66)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.1).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(WT.text)
                        Text(row.2).font(.system(size: 11.5)).foregroundStyle(WT.text2).lineSpacing(1.5).fixedSize(horizontal: false, vertical: true)
                        Text(row.0.policyText.uppercased() + " · " + row.0.ruleLine)
                            .font(WT.mono(9, .medium))
                            .tracking(0.4)
                            .foregroundStyle(WT.text3)
                            .lineSpacing(1.5)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 2)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 10)
                .overlay(alignment: .top) {
                    if row.0 != .safe { Rectangle().fill(WT.line).frame(height: 1) }
                }
            }
        }
        .wtPanel(padding: 16)
    }
}

struct WTRecentDecisions: View {
    let events: [ActivityEvent]

    private var rows: [ActivityEvent] {
        Array(events.filter { wtKind(for: $0) == .policy }.prefix(5))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            WTCaps(text: "Recent decisions · this session").padding(.bottom, 2)
            if rows.isEmpty {
                Text("Decisions will appear here as agents ask for approval.")
                    .font(.system(size: 12))
                    .foregroundStyle(WT.text3)
                    .padding(.vertical, 8)
            } else {
                ForEach(rows) { ev in
                    HStack(spacing: 9) {
                        Image(systemName: ev.icon.contains("xmark") ? "xmark" : "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(ev.icon.contains("xmark") ? WT.red : WT.green)
                            .frame(width: 14)
                        Text(ev.title).font(.system(size: 12, weight: .medium)).foregroundStyle(WT.text).lineLimit(1)
                        Spacer(minLength: 8)
                        Text(ev.timestamp).font(WT.mono(10, .medium)).foregroundStyle(WT.text3)
                    }
                    .padding(.vertical, 8)
                    .overlay(alignment: .top) {
                        if ev.id != rows.first?.id { Rectangle().fill(WT.line).frame(height: 1) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .wtPanel(padding: 16)
    }
}

struct WTGuardView: View {
    @ObservedObject var controller: BridgeServerController
    let shortcutsEnabled: Bool

    var body: some View {
        WTPage(
            eyebrow: "Guard",
            title: "Guard",
            subtitle: "vzrmcp decides outside the model. Risky steps stop here with the exact action, the frame it was computed against, and the ticket that will release it.",
            trailing: AnyView(WTCaps(text: "Fail-closed by default"))
        ) {
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        WTCaps(text: "Queue · waiting for your call")
                        Spacer()
                        Text(queueText)
                            .font(WT.mono(10, .semibold))
                            .tracking(1.1)
                            .foregroundStyle(controller.pendingApprovals.isEmpty ? WT.green : WT.amber)
                    }
                    if !controller.isRunning {
                        WTGuardEmpty(icon: "power", title: "Bridge offline", text: "Start the bridge to receive approval requests from agents.", tint: WT.text3)
                    } else if controller.pendingApprovals.isEmpty {
                        WTGuardEmpty(icon: "checkmark.shield", title: "Queue clear", text: "No agent request is waiting. Sensitive actions will pause here before they run.", tint: WT.green)
                    } else {
                        ForEach(controller.pendingApprovals) { ticket in
                            WTDecisionCard(
                                ticket: ticket,
                                tier: WTTier(risk: ticket.riskLevel),
                                enabled: shortcutsEnabled && controller.isRunning,
                                usesShortcuts: false,
                                onReject: { Task { await controller.decideApproval(ticketID: ticket.id, approve: false) } },
                                onApprove: { Task { await controller.decideApproval(ticketID: ticket.id, approve: true) } }
                            )
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .wtPanel(padding: 16)

                WTLadderCard()
                    .frame(width: 356)
            }

            WTRecentDecisions(events: controller.events)
        }
    }

    private var queueText: String {
        let n = controller.pendingApprovals.count
        if n == 0 { return "QUEUE CLEAR" }
        return "\(n) WAITING FOR YOU"
    }
}

struct WTConnectView: View {
    @ObservedObject var controller: BridgeServerController
    @State private var showToken = false

    private var lanBinding: Binding<Bool> {
        Binding(
            get: { controller.bindLAN },
            set: { newValue in
                guard newValue != controller.bindLAN else { return }
                controller.bindLAN = newValue
                if controller.isRunning {
                    controller.stop()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { controller.start() }
                }
            }
        )
    }

    var body: some View {
        WTPage(
            eyebrow: "Connect",
            title: "Connect",
            subtitle: "Three ways onto the bridge. Pair Vezir from your iPhone, wire a desktop agent over stdio, or call the HTTP endpoint directly."
        ) {
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        WTCaps(text: "Vezir on iPhone")
                        Spacer()
                        WTCaps(text: "Recommended", color: WT.amber)
                    }

                    HStack(alignment: .top, spacing: 18) {
                        VStack(spacing: 7) {
                            if let qr = generateQRCode(from: controller.pairingQRPayload) {
                                Image(nsImage: qr)
                                    .interpolation(.none)
                                    .resizable()
                                    .frame(width: 158, height: 158)
                                    .padding(11)
                                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white))
                                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.white.opacity(0.2), lineWidth: 1))
                            }
                            Text("Scan with Vezir — or copy by hand")
                                .font(.system(size: 11.5))
                                .foregroundStyle(WT.text3)
                        }

                        VStack(spacing: 7) {
                            WTCopyRow(label: "MCP endpoint", value: controller.mcpURLString) {
                                controller.copy(controller.mcpURLString, label: "MCP endpoint")
                            }

                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 1) {
                                    WTCaps(text: "Bearer token", size: 8.5)
                                    Text(showToken ? controller.authToken : String(repeating: "•", count: 16))
                                        .font(WT.mono(11, .medium))
                                        .foregroundStyle(WT.text)
                                        .lineLimit(1)
                                        .textSelection(.enabled)
                                }
                                Spacer(minLength: 6)
                                WTMiniButton(title: showToken ? "Hide" : "Reveal") { showToken.toggle() }
                                WTMiniButton(title: "Copy", icon: "doc.on.doc") {
                                    controller.copy(controller.authToken, label: "Bearer token")
                                }
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 7)
                            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(WT.card2))
                            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(WT.line, lineWidth: 1))

                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Allow Wi-Fi LAN access").font(.system(size: 12, weight: .medium)).foregroundStyle(WT.text)
                                    Text("Binds 0.0.0.0 so your iPhone can reach this Mac on the same network.")
                                        .font(.system(size: 11))
                                        .foregroundStyle(WT.text3)
                                        .lineSpacing(1.5)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 6)
                                WTSwitch(isOn: lanBinding)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 8)
                            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(WT.line, lineWidth: 1))
                        }
                    }

                    Rectangle().fill(WT.line).frame(height: 1)

                    VStack(alignment: .leading, spacing: 8) {
                        connectStep("1", "Open Vezir → Settings → Connections → Add a connection.")
                        connectStep("2", "Choose vzrmcp, then paste the endpoint and token — or scan the QR code. Both devices on the same Wi-Fi.")
                        connectStep("3", "Ask Vezir: “Use vzrmcp to text Ayşe that I’m running late.” The Send step will pause in Guard for you.")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .wtPanel(padding: 18)

                VStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            WTCaps(text: "Desktop agents · stdio")
                            Spacer()
                            WTMiniButton(title: "Copy JSON", icon: "doc.on.doc") {
                                controller.copy(controller.claudeMCPConfigSnippet, label: "MCP JSON")
                            }
                        }
                        Text(controller.claudeMCPConfigSnippet)
                            .font(WT.mono(10.5, .medium))
                            .foregroundStyle(WT.text)
                            .lineSpacing(3)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(11)
                            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(WT.card2))
                            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(WT.line, lineWidth: 1))
                        HStack(spacing: 7) {
                            WTButton(title: "Copy command", icon: "doc.on.doc", kind: .ghost, height: 27) {
                                let cmd = controller.resolvePhonedBinary()?.path ?? "phoned"
                                controller.copy("\(cmd) mcp", label: "stdio command")
                            }
                        }
                        Text("Claude Code · Codex · Cursor · Antigravity")
                            .font(.system(size: 11))
                            .foregroundStyle(WT.text3)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .wtPanel(padding: 16)

                    VStack(alignment: .leading, spacing: 0) {
                        WTCaps(text: "Bridge facts").padding(.bottom, 8)
                        factRow("Status", controller.isRunning ? "LISTENING · :\(controller.port)" : "STOPPED", color: controller.isRunning ? WT.green : WT.text2, first: true)
                        factRow("Bind", controller.bindLAN ? "0.0.0.0" : "127.0.0.1")
                        factRow("Device", controller.activeDevice?.name ?? "—")
                        factRow("Transport", controller.activeDevice?.wtTransportCode ?? "—")
                        factRow("Tools", "24 · phone_observe … browser_open")
                        factRow("Version", WT.appVersion)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .wtPanel(padding: 16)
                }
                .frame(width: 336)
            }
        }
    }

    private func connectStep(_ n: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Text(n).font(WT.mono(9.5, .bold)).foregroundStyle(WT.amber).frame(width: 15, alignment: .leading)
            Text(text).font(.system(size: 12.5)).foregroundStyle(WT.text2).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private func factRow(_ key: String, _ value: String, color: Color = WT.text, first: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(key.uppercased()).font(WT.mono(9.5, .semibold)).tracking(1.0).foregroundStyle(WT.text3)
            Spacer(minLength: 8)
            Text(value).font(WT.mono(10.5, .semibold)).foregroundStyle(color).multilineTextAlignment(.trailing).lineLimit(2)
        }
        .padding(.vertical, 7)
        .overlay(alignment: .top) {
            if !first { Rectangle().fill(WT.line).frame(height: 1) }
        }
    }
}

struct WTCopyRow: View {
    let label: String
    let value: String
    let onCopy: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                WTCaps(text: label, size: 8.5)
                Text(value)
                    .font(WT.mono(11, .medium))
                    .foregroundStyle(WT.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 6)
            WTMiniButton(title: "Copy", icon: "doc.on.doc", action: onCopy)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(WT.card2))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(WT.line, lineWidth: 1))
    }
}

struct WTFeedTableRow: View {
    let event: ActivityEvent

    var body: some View {
        let kind = wtKind(for: event)
        HStack(alignment: .top, spacing: 12) {
            Text(event.timestamp).font(WT.mono(10.5, .medium)).foregroundStyle(WT.text3).frame(width: 62, alignment: .leading)
            Text(kind.label).font(WT.mono(9.5, .bold)).tracking(1.0).foregroundStyle(kind.color).frame(width: 56, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                Text(event.title).font(.system(size: 12.5, weight: .medium)).foregroundStyle(WT.text)
                if let detail = event.detail, !detail.isEmpty {
                    Text(detail).font(.system(size: 11.5)).foregroundStyle(WT.text2).lineSpacing(1.5).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .overlay(alignment: .top) { Rectangle().fill(WT.line).frame(height: 1) }
    }
}

struct WTFeedView: View {
    @ObservedObject var controller: BridgeServerController
    @State private var activeFilter = "all"

    private let filters: [(String, String)] = [
        ("all", "ALL"), ("agent", "AGENT"), ("action", "ACTION"),
        ("policy", "POLICY"), ("redact", "REDACT"), ("system", "SYSTEM")
    ]

    private var filtered: [ActivityEvent] {
        controller.events.filter { activeFilter == "all" || wtKind(for: $0).rawValue == activeFilter }
    }

    var body: some View {
        WTPage(
            eyebrow: "Feed",
            title: "Feed",
            subtitle: "Every step agents took — redacted locally, kept on this Mac."
        ) {
            HStack(spacing: 5) {
                ForEach(filters, id: \.0) { f in
                    Button {
                        activeFilter = f.0
                    } label: {
                        Text(f.1)
                            .font(WT.mono(9.5, .semibold))
                            .tracking(1.0)
                            .foregroundStyle(activeFilter == f.0 ? WT.amberInk : WT.text2)
                            .padding(.horizontal, 10)
                            .frame(height: 26)
                            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(activeFilter == f.0 ? WT.amber : Color.clear))
                            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(activeFilter == f.0 ? Color.clear : WT.line, lineWidth: 1))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                if filtered.isEmpty {
                    WTCaps(text: "Nothing of this kind yet", size: 10)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 26)
                } else {
                    ForEach(filtered) { ev in
                        WTFeedTableRow(event: ev)
                    }
                }
            }
            .wtPanel(padding: 4)
        }
    }
}

struct WTLogRow: View {
    let line: String

    var body: some View {
        let parts = splitLog(line)
        HStack(alignment: .top, spacing: 12) {
            Text(parts.0).font(WT.mono(10.5, .medium)).foregroundStyle(WT.text3).frame(width: 58, alignment: .leading)
            Text(parts.1)
                .font(WT.mono(10.5, .medium))
                .foregroundStyle(WT.text2)
                .lineSpacing(2.5)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 3)
    }

    private func splitLog(_ line: String) -> (String, String) {
        if line.hasPrefix("["), let r = line.range(of: "] ") {
            let ts = String(line[line.index(after: line.startIndex)..<r.lowerBound])
            return (ts, String(line[r.upperBound...]))
        }
        return ("—", line)
    }
}

struct WTLogsView: View {
    @ObservedObject var controller: BridgeServerController

    var body: some View {
        WTPage(
            eyebrow: "Console",
            title: "Daemon logs",
            subtitle: "Live output of phoned serve — bound to \(controller.bindLAN ? "0.0.0.0" : "127.0.0.1"):\(controller.port).",
            trailing: AnyView(
                WTButton(title: "Copy logs", icon: "doc.on.doc", kind: .ghost) {
                    controller.copy(controller.logs.joined(separator: "\n"), label: "Logs")
                }
            )
        ) {
            VStack(alignment: .leading, spacing: 0) {
                if controller.logs.isEmpty {
                    WTCaps(text: "No log lines yet", size: 10).padding(18)
                } else {
                    ForEach(Array(controller.logs.prefix(140).enumerated()), id: \.offset) { _, line in
                        WTLogRow(line: line)
                    }
                }
            }
            .padding(.vertical, 8)
            .wtPanel(padding: 0)
        }
    }
}

// MARK: - Linux VM page (Apple container sandbox + browser)

struct WTLinuxVMView: View {
    @ObservedObject var controller: BridgeServerController
    private let ticker = Timer.publish(every: 1.2, on: .main, in: .common).autoconnect()
    @State private var confirmControl = false
    @State private var typed = ""

    private var vm: LinuxVM { controller.linuxVM }

    var body: some View {
        WTPage(
            eyebrow: "Linux VM machine",
            title: "Linux VM",
            subtitle: "A real Linux sandbox in an Apple container on this Mac — Python 3.12 shell, headless Chromium and a /workspace shared with the Mac, no Docker. Vezir's API and on-device models drive it over MCP; the iPhone watches its browser in the preview card.",
            trailing: AnyView(runtimeChip)
        ) {
            machineCard
            historyCard
            vezirCard
        }
        .task { await controller.refreshLinuxVM() }
        .onReceive(ticker) { _ in
            Task {
                await controller.refreshLinuxVM()
                if controller.linuxVM.screenAvailable {
                    await controller.refreshLinuxVMScreen(force: false)
                }
            }
        }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            if let until = controller.linuxVMControlUntil, until <= Date() {
                controller.disarmLinuxVMControl()
            }
        }
    }

    private var runtimeChip: some View {
        HStack(spacing: 7) {
            Circle().fill(controller.linuxVMContainerAvailable ? WT.green : WT.red).frame(width: 6, height: 6)
            Text(controller.linuxVMContainerAvailable ? "APPLE CONTAINER" : "CONTAINER CLI MISSING")
                .font(WT.mono(9.5, .bold)).tracking(1.2)
                .foregroundStyle(controller.linuxVMContainerAvailable ? WT.green : WT.red)
        }
        .padding(.horizontal, 10).frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(controller.linuxVMContainerAvailable ? WT.greenSoft : WT.redSoft))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(controller.linuxVMContainerAvailable ? WT.greenLine : WT.redLine, lineWidth: 1))
    }

    private var machineCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 16) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(WT.bg)
                    if let image = controller.linuxVMImage, vm.running {
                        vmScreen(image)
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: vm.running ? "globe" : "cpu")
                                .font(.system(size: 22, weight: .regular))
                                .foregroundStyle(vm.stateColor.opacity(0.9))
                            Text(placeholderText)
                                .font(WT.mono(10, .medium))
                                .foregroundStyle(WT.text3)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 18)
                        }
                    }
                }
                .aspectRatio(16.0 / 10.0, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(controller.linuxVMControlArmed ? WT.amberLine : WT.line2, lineWidth: controller.linuxVMControlArmed ? 1.5 : 1))
                .confirmationDialog("Take control of the Linux VM browser?", isPresented: $confirmControl, titleVisibility: .visible) {
                    Button("Take control for 2 minutes") {
                        Task { _ = await controller.armLinuxVMControl() }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Clicks, drags and typed text go to the VM's Chromium for the next two minutes. Never type passwords or payment details.")
                }

                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 7) {
                        Circle().fill(vm.stateColor).frame(width: 7, height: 7)
                        Text(vm.stateLabel).font(WT.mono(10, .bold)).tracking(1.2).foregroundStyle(vm.stateColor)
                        Spacer(minLength: 4)
                        WTCaps(text: vm.container, size: 8.5)
                    }
                    Text(vm.pageLabel)
                        .font(.system(size: 15.5, weight: .semibold)).tracking(-0.15)
                        .foregroundStyle(WT.text).lineLimit(2)
                    if !vm.browserURL.isEmpty && vm.browserURL != "about:blank" {
                        Text(vm.browserURL)
                            .font(WT.mono(10.5, .medium)).foregroundStyle(WT.text3)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    }
                    Text(vm.detail)
                        .font(.system(size: 12)).foregroundStyle(WT.text2)
                        .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                    Divider().overlay(WT.line)
                    VStack(alignment: .leading, spacing: 5) {
                        specRow("System", vm.os)
                        specRow("Runtime", "\(vm.runtime) · no Docker")
                        specRow("Machine", "\(vm.cpus) CPUs · \(vm.memoryText) RAM")
                        specRow("Browser", vm.browser)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        WTCaps(text: "Workspace", size: 8.5)
                        Text("\(vm.workspacePath) ⇄ \(vm.workspaceHost)")
                            .font(WT.mono(10, .medium)).foregroundStyle(WT.text2)
                            .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 2)
                    HStack(spacing: 8) {
                        if vm.running {
                            WTButton(title: "Stop", icon: "stop.fill", kind: .ghost, height: 30) {
                                Task { await controller.stopLinuxVM() }
                            }
                        } else if vm.state == "building_image" || vm.state == "starting" {
                            WTButton(title: "Starting…", icon: "hourglass", kind: .ghost, height: 30) {
                                Task { await controller.refreshLinuxVM() }
                            }
                        } else {
                            WTButton(title: vm.state == "stopped" ? "Start Linux VM" : "Build & start Linux VM", icon: "play.fill", kind: .approve, height: 30) {
                                Task { await controller.startLinuxVM() }
                            }
                        }
                        WTButton(title: "Reveal workspace", icon: "folder", kind: .ghost, height: 30) {
                            controller.revealLinuxVMWorkspace()
                        }
                        .disabled(vm.workspaceHost.isEmpty)
                    }
                }
                .frame(width: 330, alignment: .leading)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(LinearGradient(colors: [WT.card, Color(hex: 0x0D141F)], startPoint: .top, endPoint: .bottom))
        )
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(WT.line2, lineWidth: 1))
    }

    private var placeholderText: String {
        switch vm.state {
        case "running": return "Waiting for the browser's first frame…"
        case "building_image": return "Building the image (Python 3.12 + Chromium) — one time, a few minutes…"
        case "starting": return "Booting the Linux VM…"
        case "error": return "The Linux VM reported an error — details on the right."
        case "stopped": return "Start the Linux VM to open its browser and shell."
        default: return "Build and start the Linux VM to open its browser and shell."
        }
    }

    // MARK: Interactive VM screen (click to take control)

    private func vmScreen(_ image: NSImage) -> some View {
        GeometryReader { geo in
            let fitted = fittedRect(for: image, in: geo.size)
            ZStack {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: fitted.width, height: fitted.height)
                    .position(x: fitted.midX, y: fitted.midY)
                    .allowsHitTesting(false)
                if controller.linuxVMControlArmed {
                    Color.clear
                        .contentShape(Rectangle())
                        .frame(width: fitted.width, height: fitted.height)
                        .position(x: fitted.midX, y: fitted.midY)
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onEnded { value in
                                    let distance = hypot(value.translation.width, value.translation.height)
                                    if distance < 6 {
                                        let nx = min(max((value.location.x / max(fitted.width, 1)) * 1000, 0), 1000)
                                        let ny = min(max((value.location.y / max(fitted.height, 1)) * 1000, 0), 1000)
                                        Task { await controller.sendLinuxVMInput(action: "tap", args: ["x": Double(nx), "y": Double(ny)]) }
                                    } else {
                                        let dy = Int(min(max(-value.translation.height * 3.0, -4000), 4000))
                                        if dy != 0 {
                                            Task { await controller.sendLinuxVMInput(action: "scroll", args: ["dy": dy]) }
                                        }
                                    }
                                }
                        )
                }
                controlOverlays
                    .frame(width: fitted.width, height: fitted.height)
                    .position(x: fitted.midX, y: fitted.midY)
            }
        }
    }

    @ViewBuilder
    private var controlOverlays: some View {
        if controller.linuxVMControlArmed {
            VStack(alignment: .trailing, spacing: 6) {
                HStack {
                    controlCountdown
                    Spacer()
                }
                Spacer()
                vmControlBar
            }
        } else {
            VStack {
                Spacer()
                Button {
                    confirmControl = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "hand.tap")
                            .font(.system(size: 11, weight: .bold))
                        Text(verbatim: "TAKE CONTROL")
                            .font(WT.mono(9.5, .bold)).tracking(1)
                    }
                    .foregroundStyle(WT.amberInk)
                    .padding(.horizontal, 12)
                    .frame(height: 26)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(WT.amber))
                }
                .buttonStyle(.plain)
            }
            .padding(10)
        }
    }

    private var controlCountdown: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let remaining = max(0, Int((controller.linuxVMControlUntil ?? Date()).timeIntervalSinceNow.rounded(.up)))
            Text(verbatim: "CONTROL · \(remaining)s")
                .font(WT.mono(9, .bold)).tracking(1)
                .foregroundStyle(WT.amber)
                .padding(.horizontal, 8)
                .frame(height: 20)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(WT.bg.opacity(0.92)))
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(WT.amberLine, lineWidth: 1))
        }
    }

    private var vmControlBar: some View {
        HStack(spacing: 6) {
            TextField("Type into the page…", text: $typed)
                .textFieldStyle(.plain)
                .font(WT.mono(10.5, .medium))
                .foregroundStyle(WT.text)
                .onSubmit(sendTyped)
            Button { sendTyped() } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(typed.isEmpty ? WT.text3 : WT.amber)
            }
            .buttonStyle(.plain)
            .disabled(typed.isEmpty)
            .help("Send text")
            vmGlyph("return", "Enter") { sendKey("Enter") }
            vmGlyph("delete.left", "Backspace") { sendKey("Backspace") }
            vmGlyph("chevron.left", "Back") { Task { await controller.sendLinuxVMInput(action: "back") } }
            vmGlyph("arrow.clockwise", "Reload") { Task { await controller.sendLinuxVMInput(action: "reload") } }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(WT.bg.opacity(0.94)))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(WT.amberLine, lineWidth: 1))
    }

    private func vmGlyph(_ symbol: String, _ tip: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(WT.text2)
                .frame(width: 22, height: 22)
        }
        .buttonStyle(.plain)
        .help(tip)
    }

    private func sendTyped() {
        let text = typed
        typed = ""
        guard !text.isEmpty else { return }
        Task { await controller.sendLinuxVMInput(action: "type", args: ["text": text]) }
    }

    private func sendKey(_ key: String) {
        Task { await controller.sendLinuxVMInput(action: "key", args: ["key": key]) }
    }

    private func fittedRect(for image: NSImage, in size: CGSize) -> CGRect {
        let iw = max(image.size.width, 1)
        let ih = max(image.size.height, 1)
        let ratio = min(size.width / iw, size.height / ih)
        let width = iw * ratio
        let height = ih * ratio
        return CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2,
                      width: width, height: height)
    }

    private func specRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label.uppercased())
                .font(WT.mono(8.5, .bold)).tracking(1.1).foregroundStyle(WT.text3)
                .frame(width: 62, alignment: .leading)
            Text(value)
                .font(WT.mono(10.5, .medium)).foregroundStyle(WT.text2)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var historyCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                WTCaps(text: "Recent commands")
                Spacer()
                WTCaps(text: "\(vm.history.count) of 8 kept", size: 9)
            }
            if vm.history.isEmpty {
                Text(vm.running
                     ? "No commands yet — ask Vezir: “Open example.com in the Linux VM” or “Run uname -a in the Linux VM”."
                     : "Start the Linux VM; every shell command and browser step Vezir runs will be listed here.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(WT.text2)
                    .lineSpacing(2.2)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(vm.history.enumerated()), id: \.element.id) { index, item in
                        if index > 0 { Divider().overlay(WT.line) }
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(item.sourceLabel)
                                    .font(WT.mono(8.5, .bold)).tracking(1.1)
                                    .foregroundStyle(WT.amber)
                                    .frame(width: 56, alignment: .leading)
                                Text(item.command)
                                    .font(WT.mono(11, .semibold)).foregroundStyle(WT.text)
                                    .lineLimit(2).textSelection(.enabled)
                                Spacer(minLength: 6)
                                Text(item.statusLabel)
                                    .font(WT.mono(9, .bold)).tracking(0.8)
                                    .foregroundStyle(item.statusColor)
                                Text("\(item.durationMs) ms")
                                    .font(WT.mono(9, .medium)).foregroundStyle(WT.text3)
                                    .frame(width: 52, alignment: .trailing)
                            }
                            if !item.output.isEmpty {
                                Text(item.output)
                                    .font(WT.mono(10.5, .regular)).foregroundStyle(WT.text2)
                                    .lineLimit(2).lineSpacing(1.8)
                                    .padding(.leading, 64)
                            }
                        }
                        .padding(.vertical, 9)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .wtPanel(padding: 0)
    }

    private var vezirCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                WTCaps(text: "How Vezir uses it")
                Spacer()
                WTCaps(text: "API + on-device models · MCP", size: 9)
            }
            step("1", "Ask Vezir — any API model or the on-device model: “Open example.com in the Linux VM and tell me what it says” or “Run uname -a in the Linux VM”.")
            step("2", "Vezir calls this bridge's vm_* and browser_* tools over MCP. Its preview card shows the Linux VM's browser screen while it works; tap the card to go full screen.")
            step("3", "Files written under /workspace stay on this Mac: \(vm.workspaceHost.isEmpty ? "~/Library/Application Support/vzrmcp/VirtualMachine/workspace" : vm.workspaceHost).")
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: "sparkles").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(WT.amber).padding(.top, 2)
                Text("Tools over MCP (24 total): vm_status, vm_start, vm_stop, vm_exec, vm_read_file, vm_write_file, vm_list_files, browser_open, browser_read, browser_click, browser_type, browser_scroll, browser_eval.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(WT.text2)
                    .lineSpacing(1.8)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 2)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .wtPanel(padding: 0)
    }

    private func step(_ n: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Text(n).font(WT.mono(9.5, .bold)).foregroundStyle(WT.amber).frame(width: 15, alignment: .leading)
            Text(text).font(.system(size: 12.5)).foregroundStyle(WT.text2).lineSpacing(2.2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}

// MARK: - Watchtower Root View

struct WTCommand: Identifiable {
    let id = UUID()
    let group: String
    let label: String
    let icon: String
    let hint: String
    let run: () -> Void
}

struct WatchtowerRootView: View {
    @ObservedObject var controller: BridgeServerController

    @State private var tab: RailTab = WatchtowerRootView.initialTab
    @State private var selectedTicket: String? = nil
    @State private var showPalette = false
    @State private var palQuery = ""
    @State private var palSel = 0
    @State private var showURLSheet = false
    @State private var urlInput = "mesut.uk"
    @FocusState private var paletteFocused: Bool
    @FocusState private var urlFocused: Bool
    private let vmTicker = Timer.publish(every: 5, on: .main, in: .common).autoconnect()

    private var overlayOpen: Bool { showPalette || showURLSheet }

    static var initialTab: RailTab {
        guard let arg = CommandLine.arguments.first(where: { $0.hasPrefix("--tab=") }) else { return .live }
        switch arg.replacingOccurrences(of: "--tab=", with: "").lowercased() {
        case "guard": return .guardTab
        case "vm", "models": return .vm
        case "connect": return .connect
        case "feed": return .feed
        case "logs": return .logs
        default: return .live
        }
    }

    private var currentTicket: PendingApproval? {
        if let id = selectedTicket, let t = controller.pendingApprovals.first(where: { $0.id == id }) { return t }
        return controller.pendingApprovals.first
    }

    var body: some View {
        ZStack {
            WT.bg.ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                HStack(spacing: 0) {
                    rail
                    content
                }
                statusBar
            }

            if showPalette { paletteOverlay }
            if showURLSheet { urlOverlay }

            if let toast = controller.toast {
                toastOverlay(toast)
            }
        }
        .preferredColorScheme(.dark)
        .frame(minWidth: 1180, minHeight: 760)
        .animation(.easeOut(duration: 0.2), value: controller.toast)
        .onChange(of: showPalette) { _, open in
            if open {
                palQuery = ""
                palSel = 0
                DispatchQueue.main.async { paletteFocused = true }
            }
        }
        .onChange(of: showURLSheet) { _, open in
            if open { DispatchQueue.main.async { urlFocused = true } }
        }
        .task { await controller.refreshContainerVMs() }
        .onReceive(vmTicker) { _ in
            Task { await controller.refreshContainerVMs() }
        }
    }

    // MARK: Top bar

    private var topBar: some View {
        HStack(spacing: 12) {
            Color.clear.frame(width: 62, height: 1)

            HStack(spacing: 8) {
                LoomMark(size: 21)
                Text("vzrmcp").font(.system(size: 13.5, weight: .semibold)).foregroundStyle(WT.text)
                Text("/").font(WT.mono(12, .medium)).foregroundStyle(WT.text3)
                Text(tab.page).font(WT.mono(10.5, .semibold)).tracking(1.5).foregroundStyle(WT.amber)
            }

            Spacer(minLength: 8)

            deviceChip

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                livePill
                vmMenu

                Button {
                    showPalette = true
                } label: {
                    HStack(spacing: 6) {
                        WTKbd(text: "⌘K")
                        Text("Commands").font(.system(size: 11.5, weight: .medium)).foregroundStyle(WT.text2)
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(WT.line, lineWidth: 1))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut("k", modifiers: .command)
                .help("Command palette (⌘K)")

                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { controller.toggle() }
                } label: {
                    HStack(spacing: 7) {
                        Circle().fill(controller.isRunning ? WT.green : WT.text3).frame(width: 6, height: 6)
                        Text(controller.isRunning ? "POWER ON" : "POWER OFF")
                            .font(WT.mono(10.5, .semibold))
                            .tracking(1.0)
                            .foregroundStyle(controller.isRunning ? WT.green : WT.text2)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(controller.isRunning ? WT.greenSoft : Color.clear))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(controller.isRunning ? WT.greenLine : WT.line2, lineWidth: 1))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(controller.isRunning ? "Stop the bridge" : "Start the bridge")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 14)
        .frame(height: 48)
        .background(
            LinearGradient(colors: [Color(hex: 0x141C28).opacity(0.94), Color(hex: 0x0A0F16).opacity(0.94)], startPoint: .top, endPoint: .bottom)
        )
        .overlay(alignment: .bottom) { Rectangle().fill(WT.line).frame(height: 1) }
    }

    private var chipSep: some View {
        Rectangle().fill(WT.line2).frame(width: 1, height: 12)
    }

    @ViewBuilder
    private var deviceChip: some View {
        if let dev = controller.activeDevice {
            HStack(spacing: 8) {
                Image(systemName: "iphone.gen3").font(.system(size: 11.5, weight: .medium)).foregroundStyle(WT.cyan)
                Text(dev.name).font(WT.mono(11.5, .semibold)).foregroundStyle(WT.text).lineLimit(1)
                chipSep
                Text("iOS \(dev.osVersion)").font(WT.mono(11, .medium)).foregroundStyle(WT.text2).lineLimit(1)
                chipSep
                Text(dev.wtTransportCode).font(WT.mono(10.5, .semibold)).tracking(0.8).foregroundStyle(WT.text2).lineLimit(1)
            }
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(0.03)))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(WT.line2, lineWidth: 1))
            .help("Active device")
        } else {
            HStack(spacing: 7) {
                Image(systemName: "iphone.gen3").font(.system(size: 11.5, weight: .medium)).foregroundStyle(WT.text3)
                Text(controller.isRunning ? "Scanning for devices…" : "No device yet")
                    .font(WT.mono(11, .medium))
                    .foregroundStyle(WT.text2)
            }
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(0.03)))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(WT.line, lineWidth: 1))
        }
    }

    private var vmMenu: some View {
        let running = controller.containerVMs.filter { $0.isRunning }.count
        return Menu {
            let vms = controller.containerVMs
            if vms.isEmpty {
                Button("No VMs found") {}.disabled(true)
            }
            ForEach(vms) { vm in
                Button {
                    Task { await controller.toggleContainerVM(vm) }
                } label: {
                    Label(vm.isBusy ? "\(vm.displayName) — \(vm.statusText)"
                          : "\(vm.isRunning ? "Turn OFF" : "Turn ON") · \(vm.displayName) (\(vm.statusText))  ·  \(vm.detailText)",
                          systemImage: vm.isRunning ? "stop.circle" : "play.circle")
                }
                .disabled(vm.isBusy || controller.vmToggleInFlight != nil)
            }
            Divider()
            Button("Refresh VMs") {
                Task { await controller.refreshContainerVMs() }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "shippingbox")
                    .font(.system(size: 11, weight: .medium))
                Text(verbatim: running > 0 ? "VMs · \(running) on" : "VMs")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(running > 0 ? WT.amber : WT.text2)
            .padding(.horizontal, 8)
            .frame(height: 26)
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(WT.line, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Active VMs — click to turn one on or off")
    }

    private var livePill: some View {
        HStack(spacing: 6) {
            Circle().fill(controller.isRunning ? WT.green : WT.text3).frame(width: 6, height: 6)
            Text(controller.isRunning ? "LIVE" : "OFFLINE")
                .font(WT.mono(10.5, .semibold))
                .tracking(1.2)
            if controller.isRunning {
                Text(verbatim: ":\(controller.port)").font(WT.mono(10.5, .medium)).opacity(0.75)
            }
        }
        .foregroundStyle(controller.isRunning ? WT.green : WT.text2)
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(controller.isRunning ? WT.greenSoft : Color.white.opacity(0.03)))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(controller.isRunning ? WT.greenLine : WT.line2, lineWidth: 1))
    }

    // MARK: Rail

    private var rail: some View {
        VStack(spacing: 2) {
            ForEach(RailTab.allCases) { t in
                railButton(t)
            }
            Spacer(minLength: 0)
            Button {
                showPalette = true
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: "command").font(.system(size: 16, weight: .medium)).frame(height: 18)
                    Text("⌘K").font(WT.mono(8.5, .semibold)).tracking(0.8)
                }
                .foregroundStyle(WT.text3)
                .frame(width: 52)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Command palette (⌘K)")
        }
        .padding(.top, 10)
        .padding(.bottom, 10)
        .frame(width: 64)
        .frame(maxHeight: .infinity)
        .background(WT.panel)
        .overlay(alignment: .trailing) { Rectangle().fill(WT.line).frame(width: 1) }
    }

    private func railButton(_ t: RailTab) -> some View {
        let on = tab == t
        let badge = t == .guardTab ? controller.pendingApprovals.count : 0
        return Button {
            withAnimation(.easeInOut(duration: 0.15)) { tab = t }
        } label: {
            VStack(spacing: 4) {
                Image(systemName: t.symbol).font(.system(size: 16, weight: .medium)).frame(height: 18)
                Text(t.title.uppercased()).font(WT.mono(8.5, .semibold)).tracking(0.9)
            }
            .foregroundStyle(on ? WT.amber : WT.text3)
            .frame(width: 52)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(on ? WT.amber.opacity(0.07) : Color.clear))
            .overlay(alignment: .leading) {
                if on {
                    RoundedRectangle(cornerRadius: 2).fill(WT.amber).frame(width: 2, height: 26).offset(x: -6)
                }
            }
            .overlay(alignment: .topTrailing) {
                if badge > 0 {
                    Text(verbatim: "\(badge)")
                        .font(WT.mono(9.5, .bold))
                        .foregroundStyle(WT.amberInk)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 15, minHeight: 15)
                        .background(Capsule().fill(WT.amber))
                        .offset(x: -4, y: 3)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(t.key, modifiers: .command)
        .help("\(t.title) (⌘\(t.keyChar))")
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        switch tab {
        case .live:
            WTLiveView(
                controller: controller,
                selectedTicket: $selectedTicket,
                shortcutsEnabled: !overlayOpen,
                onInspect: toggleInspect,
                onURL: { showURLSheet = true }
            )
        case .guardTab:
            WTGuardView(controller: controller, shortcutsEnabled: !overlayOpen)
        case .vm:
            WTLinuxVMView(controller: controller)
        case .connect:
            WTConnectView(controller: controller)
        case .feed:
            WTFeedView(controller: controller)
        case .logs:
            WTLogsView(controller: controller)
        }
    }

    // MARK: Status bar

    private var statusBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 7) {
                Circle().fill(controller.isRunning ? WT.green : WT.text3).frame(width: 5, height: 5)
                Text("phoned").font(WT.mono(10, .semibold)).foregroundStyle(WT.text2)
                Text("v\(WT.appVersion)").font(WT.mono(10, .medium)).foregroundStyle(WT.text3)
                Text("·").font(WT.mono(10)).foregroundStyle(WT.text3.opacity(0.6))
                Text(verbatim: "port \(controller.port)").font(WT.mono(10, .medium)).foregroundStyle(WT.text3)
            }
            Spacer(minLength: 8)
            Text(verbatim: "MCP /mcp · 24 tools · redactor ON · \(controller.redactionCount) masked")
                .font(WT.mono(10, .medium))
                .foregroundStyle(WT.text3)
                .lineLimit(1)
            Spacer(minLength: 8)
            HStack(spacing: 7) {
                if let dev = controller.activeDevice {
                    Text("\(dev.name) · \(dev.transport)").font(WT.mono(10, .medium)).foregroundStyle(WT.text3).lineLimit(1)
                    Text("·").font(WT.mono(10)).foregroundStyle(WT.text3.opacity(0.6))
                }
                WTClock()
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 28)
        .background(WT.panel)
        .overlay(alignment: .top) { Rectangle().fill(WT.line).frame(height: 1) }
    }

    // MARK: Commands

    private var commands: [WTCommand] {
        var list: [WTCommand] = []
        list.append(WTCommand(group: "Navigate", label: "Go to Live", icon: "iphone.gen3", hint: "⌘1", run: { tab = .live }))
        list.append(WTCommand(group: "Navigate", label: "Go to Guard", icon: "checkmark.shield", hint: "⌘2", run: { tab = .guardTab }))
        list.append(WTCommand(group: "Navigate", label: "Go to Linux VM", icon: "cpu", hint: "⌘3", run: { tab = .vm }))
        list.append(WTCommand(group: "Navigate", label: "Go to Connect", icon: "qrcode", hint: "⌘4", run: { tab = .connect }))
        list.append(WTCommand(group: "Navigate", label: "Go to Feed", icon: "waveform.path.ecg", hint: "⌘5", run: { tab = .feed }))
        list.append(WTCommand(group: "Navigate", label: "Go to Logs", icon: "terminal", hint: "⌘6", run: { tab = .logs }))

        list.append(WTCommand(group: "Device", label: controller.showOCROverlay ? "Hide inspect overlay" : "Inspect screen", icon: "eye", hint: "⌘I", run: { toggleInspect() }))
        list.append(WTCommand(group: "Device", label: "Open a URL on \(controller.activeDevice?.name ?? "device")", icon: "globe", hint: "", run: { showURLSheet = true }))
        list.append(WTCommand(group: "Device", label: "Press Home", icon: "house", hint: "", run: { Task { await controller.pressButton("home") } }))
        list.append(WTCommand(group: "Device", label: "Lock the iPhone", icon: "lock", hint: "", run: { Task { await controller.pressButton("lock") } }))

        list.append(WTCommand(group: "Guard", label: "Approve selected request", icon: "checkmark.shield", hint: "⌘↩", run: { approveCurrent() }))
        list.append(WTCommand(group: "Guard", label: "Reject selected request", icon: "xmark.shield", hint: "⌘⌫", run: { rejectCurrent() }))

        list.append(WTCommand(group: "Bridge", label: controller.isRunning ? "Stop the bridge" : "Start the bridge", icon: "power", hint: "", run: { controller.toggle() }))
        list.append(WTCommand(group: "Bridge", label: "Copy MCP endpoint", icon: "link", hint: "", run: { controller.copy(controller.mcpURLString, label: "MCP endpoint") }))
        list.append(WTCommand(group: "Bridge", label: "Copy bearer token", icon: "key", hint: "", run: { controller.copy(controller.authToken, label: "Bearer token") }))
        list.append(WTCommand(group: "Bridge", label: "Open web console in Safari", icon: "safari", hint: "", run: { controller.openInBrowser() }))

        if controller.linuxVM.running {
            list.append(WTCommand(group: "Linux VM", label: "Stop the Linux VM", icon: "stop.circle", hint: "", run: { Task { await controller.stopLinuxVM() } }))
        } else {
            list.append(WTCommand(group: "Linux VM", label: "Start the Linux VM (Apple container)", icon: "play.circle", hint: "", run: { Task { await controller.startLinuxVM() } }))
        }
        if !controller.linuxVM.workspaceHost.isEmpty {
            list.append(WTCommand(group: "Linux VM", label: "Reveal Linux VM workspace", icon: "folder", hint: "", run: { controller.revealLinuxVMWorkspace() }))
        }
        return list
    }

    private var filteredCommands: [WTCommand] {
        let q = palQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return commands }
        return commands.filter { ($0.label + " " + $0.group).lowercased().contains(q) }
    }

    private var paletteGroups: [String] {
        var seen: [String] = []
        for c in filteredCommands where !seen.contains(c.group) { seen.append(c.group) }
        return seen
    }

    private func closePalette() {
        showPalette = false
        palQuery = ""
        palSel = 0
    }

    private func runCommand(_ c: WTCommand) {
        closePalette()
        DispatchQueue.main.async { c.run() }
    }

    private func runSelectedCommand() {
        let list = filteredCommands
        guard list.indices.contains(palSel) else { return }
        runCommand(list[palSel])
    }

    private func movePalette(_ delta: Int) {
        let n = filteredCommands.count
        guard n > 0 else { return }
        palSel = (palSel + delta + n) % n
    }

    private func toggleInspect() {
        guard controller.isRunning else { return }
        if controller.showOCROverlay && !controller.observedNodes.isEmpty {
            controller.showOCROverlay = false
        } else {
            Task { await controller.observe(revealBoxes: true) }
        }
    }

    private func approveCurrent() {
        guard controller.isRunning, let t = currentTicket else { return }
        selectedTicket = nil
        Task { await controller.decideApproval(ticketID: t.id, approve: true) }
    }

    private func rejectCurrent() {
        guard controller.isRunning, let t = currentTicket else { return }
        selectedTicket = nil
        Task { await controller.decideApproval(ticketID: t.id, approve: false) }
    }

    private func submitURL() {
        let target = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        showURLSheet = false
        Task { await controller.openURL(target) }
    }

    // MARK: Palette overlay

    private var paletteOverlay: some View {
        let list = filteredCommands
        let groups = paletteGroups
        return ZStack(alignment: .top) {
            Color.black.opacity(0.62)
                .ignoresSafeArea()
                .onTapGesture { closePalette() }

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").font(.system(size: 14, weight: .medium)).foregroundStyle(WT.text3)
                    TextField("Type a command…", text: $palQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14))
                        .foregroundStyle(WT.text)
                        .focused($paletteFocused)
                        .onSubmit { runSelectedCommand() }
                        .onChange(of: palQuery) { _, _ in palSel = 0 }
                        .onKeyPress(.downArrow) { movePalette(1); return .handled }
                        .onKeyPress(.upArrow) { movePalette(-1); return .handled }
                        .onKeyPress(.escape) { closePalette(); return .handled }
                    WTKbd(text: "esc")
                }
                .padding(.horizontal, 14)
                .frame(height: 48)

                Rectangle().fill(WT.line).frame(height: 1)

                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if list.isEmpty {
                            Text("No command matches “\(palQuery)”.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(WT.text3)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 26)
                        } else {
                            ForEach(groups, id: \.self) { group in
                                WTCaps(text: group, size: 9)
                                    .padding(.horizontal, 9)
                                    .padding(.top, 12)
                                    .padding(.bottom, 5)
                                ForEach(list.filter { $0.group == group }) { c in
                                    paletteRow(c, list: list)
                                }
                            }
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 322)
                .scrollIndicators(.hidden)

                Rectangle().fill(WT.line).frame(height: 1)

                HStack(spacing: 14) {
                    HStack(spacing: 4) {
                        WTKbd(text: "↑")
                        WTKbd(text: "↓")
                        Text("navigate")
                    }
                    HStack(spacing: 4) {
                        WTKbd(text: "↵")
                        Text("run")
                    }
                    Spacer()
                    Text("vzrmcp Commands")
                }
                .font(WT.mono(10, .medium))
                .foregroundStyle(WT.text2)
                .padding(.horizontal, 14)
                .frame(height: 32)
                .background(Color.white.opacity(0.02))
            }
            .frame(width: 540)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(WT.raise2))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(WT.line3, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: .black.opacity(0.6), radius: 44, x: 0, y: 26)
            .padding(.top, 92)
        }
    }

    private func paletteRow(_ c: WTCommand, list: [WTCommand]) -> some View {
        let idx = list.firstIndex(where: { $0.id == c.id }) ?? 0
        let selected = idx == palSel
        return Button {
            runCommand(c)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: c.icon)
                    .font(.system(size: 12.5, weight: .medium))
                    .frame(width: 17)
                    .foregroundStyle(selected ? WT.amber : WT.text3)
                Text(c.label)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? WT.text : WT.text2)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if !c.hint.isEmpty { WTKbd(text: c.hint) }
            }
            .padding(.horizontal, 9)
            .frame(height: 34)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(selected ? WT.amber.opacity(0.16) : Color.clear)
            )
            .overlay(alignment: .leading) {
                if selected {
                    RoundedRectangle(cornerRadius: 1.5).fill(WT.amber).frame(width: 2, height: 18)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { palSel = idx }
        }
    }

    // MARK: URL overlay

    private var urlOverlay: some View {
        ZStack {
            Color.black.opacity(0.55)
                .ignoresSafeArea()
                .onTapGesture { showURLSheet = false }

            VStack(alignment: .leading, spacing: 12) {
                WTCaps(text: "Open URL · \(controller.activeDevice?.name ?? "active device")", color: WT.amber, size: 10.5)
                Text("vzrmcp will open this address in Safari on the live device — right now, on the current frame.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(WT.text2)
                    .lineSpacing(2.2)
                    .fixedSize(horizontal: false, vertical: true)

                TextField("mesut.uk", text: $urlInput)
                    .textFieldStyle(.plain)
                    .font(WT.mono(12.5, .medium))
                    .foregroundStyle(WT.text)
                    .focused($urlFocused)
                    .onSubmit { submitURL() }
                    .padding(.horizontal, 11)
                    .frame(height: 36)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(WT.card2))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(WT.line2, lineWidth: 1))

                HStack(spacing: 7) {
                    Spacer()
                    WTButton(title: "Cancel", kind: .ghost) { showURLSheet = false }
                        .keyboardShortcut(.cancelAction)
                    WTButton(title: "Open in Safari", kind: .primary) { submitURL() }
                        .keyboardShortcut(.defaultAction)
                }
                .padding(.top, 2)
            }
            .padding(18)
            .frame(width: 400)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(WT.raise2))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(WT.line3, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: .black.opacity(0.6), radius: 44, x: 0, y: 26)
        }
    }

    // MARK: Toast

    private func toastOverlay(_ text: String) -> some View {
        VStack {
            Spacer()
            HStack(spacing: 8) {
                Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(WT.green)
                Text(text).font(WT.mono(11, .medium)).foregroundStyle(WT.text).lineLimit(1)
            }
            .padding(.horizontal, 13)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color(hex: 0x131C28)))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(WT.line3, lineWidth: 1))
            .shadow(color: .black.opacity(0.5), radius: 16, x: 0, y: 8)
            .padding(.bottom, 44)
        }
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .allowsHitTesting(false)
    }
}

// MARK: - iOS-style Home (VM-first UI) + Menu-Bar Mini Panel

/// Semantic colors that follow the system appearance, tuned to the iOS palette:
/// grouped background, inset grouped cards, label hierarchy and system accents.
enum IOS {
    static func dyn(_ light: NSColor, _ dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }

    static let groupedBg = dyn(NSColor(red: 0.949, green: 0.949, blue: 0.969, alpha: 1),
                               NSColor(red: 0, green: 0, blue: 0, alpha: 1))
    static let cell = dyn(NSColor(red: 1, green: 1, blue: 1, alpha: 1),
                          NSColor(red: 0.110, green: 0.110, blue: 0.118, alpha: 1))
    static let fill = dyn(NSColor(white: 0, alpha: 0.06),
                          NSColor(white: 1, alpha: 0.10))
    static let fillStrong = dyn(NSColor(white: 0, alpha: 0.11),
                                NSColor(white: 1, alpha: 0.16))
    static let separator = dyn(NSColor(white: 0, alpha: 0.12),
                               NSColor(white: 1, alpha: 0.16))
    static let switchOff = dyn(NSColor(red: 0.914, green: 0.914, blue: 0.922, alpha: 1),
                               NSColor(red: 0.224, green: 0.224, blue: 0.239, alpha: 1))
    static let grayTile = dyn(NSColor(white: 0.56, alpha: 1),
                              NSColor(white: 0.38, alpha: 1))

    static let label = Color(nsColor: .labelColor)
    static let secondaryLabel = Color(nsColor: .secondaryLabelColor)
    static let tertiaryLabel = Color(nsColor: .tertiaryLabelColor)
    static let blue = Color(nsColor: .systemBlue)
    static let green = Color(nsColor: .systemGreen)
    static let orange = Color(nsColor: .systemOrange)
    static let red = Color(nsColor: .systemRed)

    // Slightly darkened accents for text/tinted controls in light mode, so
    // green/orange/red labels keep readable contrast on tinted capsules.
    static let greenButton = dyn(NSColor(red: 0.14, green: 0.56, blue: 0.28, alpha: 1),
                                 NSColor(red: 0.19, green: 0.84, blue: 0.35, alpha: 1))
    static let orangeText = dyn(NSColor(red: 0.78, green: 0.38, blue: 0.0, alpha: 1),
                                NSColor(red: 1.0, green: 0.58, blue: 0.0, alpha: 1))
    static let redTint = dyn(NSColor(red: 0.84, green: 0.0, blue: 0.08, alpha: 1),
                             NSColor(red: 1.0, green: 0.27, blue: 0.23, alpha: 1))
}

struct IOSDivider: View {
    var leading: CGFloat = 16
    var body: some View {
        Rectangle()
            .fill(IOS.separator)
            .frame(height: 0.5)
            .padding(.leading, leading)
    }
}

private extension View {
    func iosCard() -> some View {
        self
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(IOS.cell))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct IOSIconTile: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 30

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
            .fill(color)
            .frame(width: size, height: size)
            .overlay(
                Image(systemName: symbol)
                    .font(.system(size: size * 0.46, weight: .semibold))
                    .foregroundStyle(.white)
            )
    }
}

struct SimplePillButton: View {
    let title: String
    let icon: String
    var active: Bool = false
    var tint: Color = IOS.green
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 12, weight: .semibold))
                Text(title).font(.system(size: 13, weight: .semibold))
            }
            .foregroundStyle(active ? tint : IOS.label)
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(Capsule().fill(active ? tint.opacity(0.16) : (hover ? IOS.fillStrong : IOS.fill)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

struct SimpleSwitch: View {
    let isOn: Bool
    var tint: Color = IOS.green
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule().fill(isOn ? tint : IOS.switchOff).frame(width: 51, height: 31)
                Capsule()
                    .strokeBorder(isOn ? Color.clear : IOS.separator, lineWidth: 0.5)
                    .frame(width: 51, height: 31)
                Circle()
                    .fill(Color.white)
                    .frame(width: 27, height: 27)
                    .padding(2)
                    .shadow(color: .black.opacity(0.18), radius: 2.5, x: 0, y: 1.5)
            }
            .frame(width: 51, height: 31)
            .contentShape(Rectangle())
            .animation(.spring(response: 0.28, dampingFraction: 0.85), value: isOn)
        }
        .buttonStyle(.plain)
    }
}

struct IOSActionButton: View {
    enum Style {
        case filled(Color)
        case tinted(Color)
        case gray
        case plain
    }

    let title: String
    var icon: String? = nil
    var style: Style = .gray
    var height: CGFloat = 34
    var expands: Bool = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let icon {
                    Image(systemName: icon).font(.system(size: height * 0.36, weight: .semibold))
                }
                Text(title).font(.system(size: height * 0.41, weight: .semibold))
            }
            .foregroundStyle(fg)
            .padding(.horizontal, height * 0.42)
            .frame(height: height)
            .frame(maxWidth: expands ? .infinity : nil)
            .background(Capsule().fill(bg))
            .contentShape(Capsule())
            .opacity(hover ? 0.86 : 1)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }

    private var fg: Color {
        switch style {
        case .filled: return .white
        case .tinted(let color): return color
        case .gray: return IOS.label
        case .plain: return IOS.blue
        }
    }

    private var bg: Color {
        switch style {
        case .filled(let color): return color
        case .tinted(let color): return color.opacity(0.15)
        case .gray: return IOS.fill
        case .plain: return .clear
        }
    }
}

struct IOSIconButton: View {
    let symbol: String
    var tint: Color? = nil
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint ?? IOS.label)
                .frame(width: 34, height: 34)
                .background(Circle().fill(hover ? IOS.fillStrong : IOS.fill))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

/// One VM row with a quick on/off switch — shared by the window and the
/// menu-bar mini panel.
struct VMToggleRow: View {
    @ObservedObject var controller: BridgeServerController
    let vm: LinuxVMEntry

    private var stateColor: Color {
        if vm.isRunning { return IOS.green }
        return vm.state == "error" ? IOS.red : IOS.tertiaryLabel
    }

    private var detailLabel: String {
        if vm.isBusy { return vm.statusText }
        let mem = vm.memoryMB > 0
            ? (vm.memoryMB % 1024 == 0 ? "\(vm.memoryMB / 1024) GB" : "\(vm.memoryMB) MB")
            : ""
        var parts = [vm.statusText]
        if vm.cpus > 0 { parts.append("\(vm.cpus) CPU") }
        if !mem.isEmpty { parts.append(mem) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 12) {
            IOSIconTile(symbol: "desktopcomputer", color: vm.isRunning ? IOS.blue : IOS.grayTile, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(vm.displayName)
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(IOS.label)
                    .lineLimit(1)
                Text(detailLabel)
                    .font(.system(size: 12))
                    .foregroundStyle(IOS.secondaryLabel)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if vm.isBusy || controller.vmToggleInFlight == vm.id {
                ProgressView().controlSize(.small).frame(width: 51, height: 31)
            } else {
                SimpleSwitch(isOn: vm.isRunning) {
                    Task { await controller.toggleContainerVM(vm) }
                }
                .disabled(controller.vmToggleInFlight != nil)
                .help(vm.isRunning ? "Turn \(vm.displayName) off" : "Turn \(vm.displayName) on")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }
}

struct SimpleRootView: View {
    @ObservedObject var controller: BridgeServerController
    var onOpenAdvanced: () -> Void
    var onMiniMode: () -> Void

    var body: some View {
        ZStack {
            IOS.groupedBg.ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                Rectangle().fill(IOS.separator).frame(height: 0.5)
                ScrollView {
                    VStack(spacing: 18) {
                        SimpleVMCard(controller: controller)
                        SimpleVMListCard(controller: controller)
                        SimpleMirrorCard(controller: controller)
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 18)
                    .padding(.bottom, 28)
                    .frame(maxWidth: 720)
                    .frame(maxWidth: .infinity)
                }
            }

            if let toast = controller.toast {
                toastOverlay(toast)
            }
        }
        .frame(minWidth: 860, minHeight: 620)
        .animation(.easeOut(duration: 0.2), value: controller.toast)
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            Color.clear.frame(width: 62, height: 1)

            HStack(spacing: 8) {
                LoomMark(size: 22)
                Text("vzrmcp")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(IOS.label)
            }

            Spacer(minLength: 8)

            SimplePillButton(
                title: "Bridge",
                icon: "power",
                active: controller.isRunning,
                tint: IOS.greenButton
            ) {
                withAnimation(.easeInOut(duration: 0.18)) { controller.toggle() }
            }
            .help(controller.isRunning ? "Bridge is on — click to stop" : "Bridge is off — click to start")

            SimplePillButton(
                title: "Mirror",
                icon: "iphone.gen3",
                active: controller.mirrorEnabled,
                tint: IOS.orangeText
            ) {
                withAnimation(.easeInOut(duration: 0.18)) { controller.setMirror(!controller.mirrorEnabled) }
            }
            .help("Optional phone screen mirroring")

            SimplePillButton(title: "Mini", icon: "rectangle.topthird.inset.filled") {
                onMiniMode()
            }
            .help("Mini mode — keep only the menu-bar panel")

            SimplePillButton(title: "Advanced", icon: "slider.horizontal.3") {
                onOpenAdvanced()
            }
            .help("Open the full console (Guard, Connect, Feed, Logs)")
        }
        .padding(.leading, 12)
        .padding(.trailing, 16)
        .frame(height: 56)
        .background(IOS.groupedBg)
    }

    private func toastOverlay(_ text: String) -> some View {
        VStack {
            Spacer()
            Text(text)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(IOS.label)
                .padding(.horizontal, 16)
                .frame(height: 36)
                .background(Capsule().fill(IOS.cell))
                .overlay(Capsule().strokeBorder(IOS.separator, lineWidth: 0.5))
                .shadow(color: .black.opacity(0.18), radius: 12, x: 0, y: 4)
                .padding(.bottom, 22)
        }
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .allowsHitTesting(false)
    }
}

struct SimpleVMListCard: View {
    @ObservedObject var controller: BridgeServerController

    private var others: [LinuxVMEntry] {
        controller.containerVMs.filter { $0.id != "vzrmcp-linux-vm" }
    }

    var body: some View {
        let vms = others
        if !vms.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("Other VMs")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(IOS.secondaryLabel)
                    Text(verbatim: "\(vms.filter { $0.isRunning }.count) on")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(IOS.secondaryLabel)
                    Spacer()
                    Button {
                        Task { await controller.refreshContainerVMs() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(IOS.blue)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Refresh VMs")
                }
                .padding(.horizontal, 8)

                VStack(spacing: 0) {
                    ForEach(Array(vms.enumerated()), id: \.element.id) { index, vm in
                        if index > 0 { IOSDivider(leading: 56) }
                        VMToggleRow(controller: controller, vm: vm)
                    }
                }
                .iosCard()
            }
        }
    }
}

struct SimpleMirrorCard: View {
    @ObservedObject var controller: BridgeServerController

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Phone")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(IOS.secondaryLabel)
                .padding(.horizontal, 8)

            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    IOSIconTile(symbol: "iphone.gen3", color: IOS.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Mirror Phone Screen")
                            .font(.system(size: 15, weight: .regular))
                            .foregroundStyle(IOS.label)
                        Text(mirrorSubtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(IOS.secondaryLabel)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 8)
                    SimpleSwitch(isOn: controller.mirrorEnabled, tint: IOS.orange) {
                        controller.setMirror(!controller.mirrorEnabled)
                    }
                    .help("Optional — the bridge and VMs keep working with mirroring off")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                if controller.mirrorEnabled {
                    IOSDivider(leading: 0)
                    mirrorContent
                        .padding(16)
                }
            }
            .iosCard()
        }
    }

    @ViewBuilder
    private var mirrorContent: some View {
        if controller.isRunning {
            HStack(alignment: .top, spacing: 20) {
                WTPhoneView(controller: controller)
                    .frame(width: 190, height: 402)
                VStack(alignment: .leading, spacing: 6) {
                    if let dev = controller.activeDevice {
                        Text(dev.name)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(IOS.label)
                        Text("iOS \(dev.osVersion) · \(dev.transportLabel)")
                            .font(.system(size: 13))
                            .foregroundStyle(IOS.secondaryLabel)
                    } else {
                        Text(controller.isStreaming ? "Starting the stream…" : "Looking for a device…")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(IOS.secondaryLabel)
                    }
                    Text(controller.isStreaming ? "Live — tap the screen to interact." : "Waiting for the first frame…")
                        .font(.system(size: 13))
                        .foregroundStyle(IOS.secondaryLabel)
                    Spacer(minLength: 8)
                    Text("Mirroring is optional. Turn it off any time; the bridge and VMs keep running.")
                        .font(.system(size: 12))
                        .foregroundStyle(IOS.tertiaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text("Turn the bridge on to mirror your phone.")
                .font(.system(size: 13))
                .foregroundStyle(IOS.secondaryLabel)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var mirrorSubtitle: String {
        if !controller.mirrorEnabled { return "Off — the bridge runs without streaming your phone" }
        return controller.isRunning ? "On — live phone screen" : "On — starts with the bridge"
    }
}

struct SimpleVMCard: View {
    @ObservedObject var controller: BridgeServerController
    private let ticker = Timer.publish(every: 1.2, on: .main, in: .common).autoconnect()
    private let controlTicker = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    private let ramOptions = [1024, 2048, 4096, 8192]
    @State private var confirmControl = false
    @State private var typed = ""

    private var vm: LinuxVM { controller.linuxVM }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            screenArea
            footerLine
        }
        .padding(16)
        .iosCard()
        .task { await controller.refreshLinuxVM() }
        .onReceive(ticker) { _ in
            Task {
                await controller.refreshLinuxVM()
                if controller.linuxVM.screenAvailable {
                    await controller.refreshLinuxVMScreen(force: false)
                }
            }
        }
        .onReceive(controlTicker) { _ in
            if let until = controller.linuxVMControlUntil, until <= Date() {
                controller.disarmLinuxVMControl()
            }
        }
    }

    private var stateColor: Color {
        switch vm.state {
        case "running": return IOS.green
        case "starting": return IOS.blue
        case "building_image": return IOS.orange
        case "error": return IOS.red
        case "stopped": return IOS.secondaryLabel
        default: return IOS.tertiaryLabel
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Linux VM")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(IOS.label)
                HStack(spacing: 6) {
                    Circle().fill(stateColor).frame(width: 8, height: 8)
                    Text(headerSubtitle)
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(IOS.secondaryLabel)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            headerAction
        }
    }

    @ViewBuilder
    private var headerAction: some View {
        if vm.running {
            IOSActionButton(title: "Stop", icon: "stop.fill", style: .tinted(IOS.redTint)) {
                Task { await controller.stopLinuxVM() }
            }
        } else if vm.state == "building_image" || vm.state == "starting" {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(vm.state == "building_image" ? "Building…" : "Starting…")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(IOS.secondaryLabel)
            }
            .frame(height: 34)
        } else {
            IOSActionButton(title: "Start", icon: "play.fill", style: .filled(IOS.greenButton)) {
                Task { await controller.startLinuxVM() }
            }
        }
    }

    private var headerSubtitle: String {
        switch vm.state {
        case "running": return "Running"
        case "starting": return "Starting…"
        case "building_image": return "Building the image once — a few minutes…"
        case "error": return "Error — open Advanced for details"
        case "stopped": return "Stopped"
        default: return "Not created yet"
        }
    }

    private var ramMenu: some View {
        Menu {
            ForEach(ramOptions, id: \.self) { mb in
                Button {
                    controller.setVMMemoryMB(mb)
                } label: {
                    if mb == controller.vmMemoryMB {
                        Label(controller.vmMemoryLabel(mb), systemImage: "checkmark")
                    } else {
                        Text(controller.vmMemoryLabel(mb))
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "memorychip").font(.system(size: 12, weight: .semibold))
                Text(verbatim: "RAM \(controller.vmMemoryLabel)")
                    .font(.system(size: 13, weight: .medium))
            }
            .foregroundStyle(IOS.label)
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(Capsule().fill(IOS.fill))
            .contentShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Memory for the managed Linux VM (restarts the VM to apply)")
    }

    private var screenArea: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.black)
            if let image = controller.linuxVMImage, vm.running {
                vmScreen(image)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: vm.running ? "globe" : "cpu")
                        .font(.system(size: 30, weight: .regular))
                        .foregroundStyle(Color.white.opacity(0.35))
                    Text(placeholderText)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.55))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
            }
        }
        .aspectRatio(16.0 / 10.0, contentMode: .fit)
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(controller.linuxVMControlArmed ? IOS.blue.opacity(0.95) : Color.clear, lineWidth: 2))
        .confirmationDialog("Take control of the Linux VM browser?", isPresented: $confirmControl, titleVisibility: .visible) {
            Button("Take control for 2 minutes") {
                Task { _ = await controller.armLinuxVMControl() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Clicks, drags and typed text go to the VM's Chromium for the next two minutes. Never type passwords or payment details.")
        }
    }

    @ViewBuilder
    private var footerLine: some View {
        HStack(alignment: .center, spacing: 10) {
            if vm.running {
                VStack(alignment: .leading, spacing: 2) {
                    Text(vm.pageLabel)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(IOS.label)
                        .lineLimit(1)
                    if !vm.browserURL.isEmpty && vm.browserURL != "about:blank" {
                        Text(vm.browserURL)
                            .font(.system(size: 12))
                            .foregroundStyle(IOS.secondaryLabel)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                }
                Spacer(minLength: 8)
                IOSIconButton(symbol: "folder") {
                    controller.revealLinuxVMWorkspace()
                }
                .disabled(vm.workspaceHost.isEmpty)
                .help("Reveal the VM workspace in Finder")
            } else {
                Text(vm.state == "error" && !vm.detail.isEmpty ? vm.detail : placeholderText)
                    .font(.system(size: 13))
                    .foregroundStyle(IOS.secondaryLabel)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
            }
            ramMenu
        }
    }

    private var placeholderText: String {
        switch vm.state {
        case "running": return "Waiting for the browser's first frame…"
        case "building_image": return "Building the image (Python 3.12 + Chromium) — one time, a few minutes…"
        case "starting": return "Booting the Linux VM…"
        case "error": return "The Linux VM reported an error — open Advanced for details."
        case "stopped": return "Start the Linux VM to show its browser here."
        default: return "Start the Linux VM to build it and show its browser here."
        }
    }

    // MARK: Interactive VM screen (click to take control)

    private func vmScreen(_ image: NSImage) -> some View {
        GeometryReader { geo in
            let fitted = fittedRect(for: image, in: geo.size)
            ZStack {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: fitted.width, height: fitted.height)
                    .position(x: fitted.midX, y: fitted.midY)
                    .allowsHitTesting(false)
                if controller.linuxVMControlArmed {
                    Color.clear
                        .contentShape(Rectangle())
                        .frame(width: fitted.width, height: fitted.height)
                        .position(x: fitted.midX, y: fitted.midY)
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onEnded { value in
                                    let distance = hypot(value.translation.width, value.translation.height)
                                    if distance < 6 {
                                        let nx = min(max((value.location.x / max(fitted.width, 1)) * 1000, 0), 1000)
                                        let ny = min(max((value.location.y / max(fitted.height, 1)) * 1000, 0), 1000)
                                        Task { await controller.sendLinuxVMInput(action: "tap", args: ["x": Double(nx), "y": Double(ny)]) }
                                    } else {
                                        let dy = Int(min(max(-value.translation.height * 3.0, -4000), 4000))
                                        if dy != 0 {
                                            Task { await controller.sendLinuxVMInput(action: "scroll", args: ["dy": dy]) }
                                        }
                                    }
                                }
                        )
                }
                controlOverlays
                    .frame(width: fitted.width, height: fitted.height)
                    .position(x: fitted.midX, y: fitted.midY)
            }
        }
    }

    @ViewBuilder
    private var controlOverlays: some View {
        if controller.linuxVMControlArmed {
            VStack(alignment: .trailing, spacing: 6) {
                HStack {
                    controlCountdown
                    Spacer()
                }
                Spacer()
                vmControlBar
            }
            .padding(8)
        } else {
            VStack {
                Spacer()
                HStack {
                    Spacer()
                    IOSActionButton(title: "Take Control", icon: "hand.tap", style: .filled(IOS.blue), height: 32) {
                        confirmControl = true
                    }
                }
            }
            .padding(12)
        }
    }

    private var controlCountdown: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let remaining = max(0, Int((controller.linuxVMControlUntil ?? Date()).timeIntervalSinceNow.rounded(.up)))
            Text(verbatim: "Control · \(remaining)s")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.white)
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(Capsule().fill(Color.black.opacity(0.62)))
        }
    }

    private var vmControlBar: some View {
        HStack(spacing: 6) {
            TextField("Type into the page…", text: $typed)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Color.white)
                .tint(Color.white)
                .onSubmit(sendTyped)
            Button { sendTyped() } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(typed.isEmpty ? Color.white.opacity(0.3) : IOS.blue)
            }
            .buttonStyle(.plain)
            .disabled(typed.isEmpty)
            .help("Send text")
            vmGlyph("return", "Enter") { sendKey("Enter") }
            vmGlyph("delete.left", "Backspace") { sendKey("Backspace") }
            vmGlyph("chevron.left", "Back") { Task { await controller.sendLinuxVMInput(action: "back") } }
            vmGlyph("arrow.clockwise", "Reload") { Task { await controller.sendLinuxVMInput(action: "reload") } }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.black.opacity(0.72)))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Color.white.opacity(0.22), lineWidth: 0.8))
    }

    private func vmGlyph(_ symbol: String, _ tip: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.86))
                .frame(width: 24, height: 24)
        }
        .buttonStyle(.plain)
        .help(tip)
    }

    private func sendTyped() {
        let text = typed
        typed = ""
        guard !text.isEmpty else { return }
        Task { await controller.sendLinuxVMInput(action: "type", args: ["text": text]) }
    }

    private func sendKey(_ key: String) {
        Task { await controller.sendLinuxVMInput(action: "key", args: ["key": key]) }
    }

    private func fittedRect(for image: NSImage, in size: CGSize) -> CGRect {
        let iw = max(image.size.width, 1)
        let ih = max(image.size.height, 1)
        let ratio = min(size.width / iw, size.height / ih)
        let width = iw * ratio
        let height = ih * ratio
        return CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2,
                      width: width, height: height)
    }
}

/// Compact iOS-style panel that drops down from the menu-bar item: bridge +
/// mirror switches and quick VM on/off, with nothing else in the way.
struct MiniPanelView: View {
    @ObservedObject var controller: BridgeServerController
    var onOpenWindow: () -> Void
    var onQuit: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header

            VStack(spacing: 14) {
                bridgeCard
                vmsSection
            }
            .padding(.horizontal, 12)
            .padding(.top, 2)
            .padding(.bottom, 10)
            .frame(maxHeight: .infinity, alignment: .top)

            footer
        }
        .frame(width: 320, height: 430)
        .background(IOS.groupedBg)
    }

    private var bridgeSubtitle: String {
        controller.isRunning ? "Serving on port \(controller.port)" : "Stopped"
    }

    private var header: some View {
        HStack(spacing: 8) {
            LoomMark(size: 20)
            Text("vzrmcp")
                .font(.system(size: 19, weight: .bold))
                .foregroundStyle(IOS.label)
            Spacer()
            HStack(spacing: 5) {
                Circle()
                    .fill(controller.isRunning ? IOS.greenButton : IOS.tertiaryLabel)
                    .frame(width: 7, height: 7)
                Text(controller.isRunning ? "On" : "Off")
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(controller.isRunning ? IOS.greenButton : IOS.secondaryLabel)
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(Capsule().fill(controller.isRunning ? IOS.green.opacity(0.15) : IOS.fill))
        }
        .padding(.horizontal, 16)
        .frame(height: 52)
    }

    private var bridgeCard: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                IOSIconTile(symbol: "power", color: controller.isRunning ? IOS.green : IOS.grayTile)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Bridge")
                        .font(.system(size: 15, weight: .regular))
                        .foregroundStyle(IOS.label)
                    Text(bridgeSubtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(IOS.secondaryLabel)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                SimpleSwitch(isOn: controller.isRunning) {
                    withAnimation(.easeInOut(duration: 0.16)) { controller.toggle() }
                }
            }

            IOSDivider(leading: 0)

            HStack(spacing: 12) {
                IOSIconTile(symbol: "iphone.gen3", color: IOS.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Mirror Phone")
                        .font(.system(size: 15, weight: .regular))
                        .foregroundStyle(IOS.label)
                    Text(mirrorSubtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(IOS.secondaryLabel)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                SimpleSwitch(isOn: controller.mirrorEnabled, tint: IOS.orange) {
                    controller.setMirror(!controller.mirrorEnabled)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .iosCard()
    }

    private var mirrorSubtitle: String {
        if !controller.mirrorEnabled { return "Optional · off" }
        return controller.isRunning ? "Live screen streaming" : "Starts with the bridge"
    }

    private var vmsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("VMs")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(IOS.secondaryLabel)
                Text(verbatim: "\(controller.containerVMs.filter { $0.isRunning }.count) on")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(IOS.secondaryLabel)
                Spacer()
                Button {
                    Task { await controller.refreshContainerVMs() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(IOS.blue)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Refresh VMs")
            }
            .padding(.horizontal, 8)

            ScrollView {
                VStack(spacing: 0) {
                    if controller.containerVMs.isEmpty {
                        Text("No VMs found")
                            .font(.system(size: 14))
                            .foregroundStyle(IOS.secondaryLabel)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 16)
                    } else {
                        ForEach(Array(controller.containerVMs.enumerated()), id: \.element.id) { index, vm in
                            if index > 0 { IOSDivider(leading: 56) }
                            VMToggleRow(controller: controller, vm: vm)
                        }
                    }
                }
                .iosCard()
            }
            .frame(maxHeight: .infinity)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Rectangle().fill(IOS.separator).frame(height: 0.5)
            HStack(spacing: 8) {
                IOSActionButton(title: "Open Window", icon: "macwindow", style: .filled(IOS.blue), height: 38, expands: true) {
                    onOpenWindow()
                }
                IOSActionButton(title: "Quit", style: .gray, height: 38) {
                    onQuit()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .background(IOS.groupedBg)
    }
}

// MARK: - App Delegate + Menu Bar Companion

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller = BridgeServerController()
    var window: NSWindow?
    var advancedWindow: NSWindow?
    var statusItem: NSStatusItem?
    var vmsMenuTimer: Timer?
    var popover: NSPopover?
    var miniMode = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)

        let args = CommandLine.arguments
        let useConsole = args.contains("--console") || args.contains(where: { $0.hasPrefix("--tab=") })
        let forceMini = args.contains("--mini")
        if args.contains("--light") { NSApp.appearance = NSAppearance(named: .aqua) }

        let rootView: AnyView
        if forceMini {
            rootView = AnyView(MiniPanelView(controller: controller, onOpenWindow: {}, onQuit: {}))
        } else if useConsole {
            rootView = AnyView(WatchtowerRootView(controller: controller))
        } else {
            rootView = AnyView(SimpleRootView(
                controller: controller,
                onOpenAdvanced: { [weak self] in self?.openAdvancedWindow() },
                onMiniMode: { [weak self] in self?.enterMiniMode() }
            ))
        }

        let hosting = NSHostingController(rootView: rootView)
        let win = NSWindow(contentViewController: hosting)
        win.title = "vzrmcp"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        win.isMovableByWindowBackground = true
        win.backgroundColor = NSColor.windowBackgroundColor
        win.isOpaque = true
        if forceMini {
            win.styleMask = [.titled, .fullSizeContentView]
            win.isMovableByWindowBackground = false
            win.setContentSize(NSSize(width: 320, height: 430))
            win.minSize = NSSize(width: 320, height: 430)
            win.maxSize = NSSize(width: 320, height: 430)
        } else if useConsole {
            win.setContentSize(NSSize(width: 1320, height: 860))
            win.minSize = NSSize(width: 1180, height: 760)
        } else {
            win.setContentSize(NSSize(width: 1080, height: 840))
            win.minSize = NSSize(width: 860, height: 620)
        }
        win.isReleasedWhenClosed = false
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = win

        setupStatusBar()
        controller.onStateChange = { [weak self] _ in
            self?.refreshMenuBar()
        }
        controller.onVMsChange = { [weak self] in
            self?.refreshMenuBar()
        }
        vmsMenuTimer?.invalidate()
        vmsMenuTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.controller.refreshContainerVMs() }
        }
        Task { @MainActor in await controller.refreshContainerVMs() }

        let autoStart = args.contains("--autostart") || UserDefaults.standard.bool(forKey: "vzrmcp.bridge.autostart")

        // Optional headless launch: `vzrmcp.app/Contents/MacOS/VzrmcpBridge --autostart`
        // starts phoned immediately.
        // Debug snapshot: --snapshot <png path> [--demo] [--mini|--tab=...] renders the UI offscreen and exits.
        if let si = args.firstIndex(of: "--snapshot"), si + 1 < args.count {
            let path = args[si + 1]
            let demo = args.contains("--demo")
            controller.start()
            let startVM = args.contains("--start-vm")
            self.awaitSnapshotReady(path: path, demo: demo, autoStart: autoStart, started: Date(), waitVM: startVM, vmRequested: false, vmDeadline: nil)
        } else if autoStart {
            controller.start()
        }
    }

    private func awaitSnapshotReady(path: String, demo: Bool, autoStart: Bool, started: Date, waitVM: Bool, vmRequested: Bool, vmDeadline: Date?) {
        let elapsed = Date().timeIntervalSince(started)
        let ready = !controller.devices.isEmpty && elapsed > 4.0
        if !ready && elapsed < 14.0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self.awaitSnapshotReady(path: path, demo: demo, autoStart: autoStart, started: started, waitVM: waitVM, vmRequested: vmRequested, vmDeadline: vmDeadline)
            }
            return
        }
        // Debug snapshot can wait for the Linux VM (and its browser screen) so the VM page is captured live.
        if waitVM {
            let deadline = vmDeadline ?? Date().addingTimeInterval(90)
            let running = controller.linuxVM.running
            if !vmRequested && !running {
                Task { await controller.startLinuxVM() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    self.awaitSnapshotReady(path: path, demo: demo, autoStart: autoStart, started: started, waitVM: waitVM, vmRequested: true, vmDeadline: deadline)
                }
                return
            }
            if !running && Date() < deadline {
                Task { await controller.refreshLinuxVM() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    self.awaitSnapshotReady(path: path, demo: demo, autoStart: autoStart, started: started, waitVM: waitVM, vmRequested: true, vmDeadline: deadline)
                }
                return
            }
            if running {
                Task {
                    await controller.refreshLinuxVMScreen()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        self.awaitSnapshotReady(path: path, demo: demo, autoStart: autoStart, started: started, waitVM: false, vmRequested: true, vmDeadline: deadline)
                    }
                }
                return
            }
        }
        if demo { controller.applySnapshotDemoState() }
        DispatchQueue.main.asyncAfter(deadline: .now() + (waitVM ? 1.4 : 1.0)) {
            self.writeSnapshot(to: path)
            if !autoStart { self.controller.stop() }
            NSApp.terminate(nil)
        }
    }

    private func writeSnapshot(to path: String) {
        guard let win = window, let view = win.contentView else { return }
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bounds = view.bounds
        guard bounds.width > 0 else { return }

        // 1) Layer render of the live window (captures ScrollViews and real frames)
        if let layer = view.layer {
            let scale = win.backingScaleFactor
            let w = Int(bounds.width * scale)
            let h = Int(bounds.height * scale)
            let cs = CGColorSpaceCreateDeviceRGB()
            if let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                ctx.translateBy(x: 0, y: CGFloat(h))
                ctx.scaleBy(x: scale, y: -scale)
                layer.render(in: ctx)
                if let img = ctx.makeImage() {
                    let rep = NSBitmapImageRep(cgImage: img)
                    if let png = rep.representation(using: .png, properties: [:]) {
                        try? png.write(to: URL(fileURLWithPath: path))
                    }
                }
            }
        }

        // 2) cacheDisplay fallback
        if let rep = view.bitmapImageRepForCachingDisplay(in: bounds) {
            view.cacheDisplay(in: bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path + ".cache.png"))
            }
        }
    }

    private func setupStatusBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.statusItem = item
        if let btn = item.button {
            btn.target = self
            btn.action = #selector(statusItemClicked(_:))
            btn.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        refreshMenuBar()
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            closePopover()
            let menu = buildStatusMenu()
            if let event = NSApp.currentEvent {
                NSMenu.popUpContextMenu(menu, with: event, for: sender)
            }
        } else {
            togglePopover(sender)
        }
    }

    private func togglePopover(_ sender: NSStatusBarButton) {
        if let pop = popover, pop.isShown {
            pop.performClose(nil)
            return
        }
        showPopover(for: sender)
    }

    private func showPopover(for sender: NSStatusBarButton) {
        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = true
        pop.contentSize = NSSize(width: 320, height: 430)
        pop.contentViewController = NSHostingController(rootView: MiniPanelView(
            controller: controller,
            onOpenWindow: { [weak self] in self?.openWindowFromTray() },
            onQuit: { [weak self] in self?.quitApp() }
        ))
        popover = pop
        pop.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func closePopover() {
        popover?.performClose(nil)
        popover = nil
    }

    /// Just the tray icon + tooltip; the popover itself is live SwiftUI.
    private func refreshMenuBar() {
        guard let btn = statusItem?.button else { return }
        let symbol = controller.isRunning ? "antenna.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash"
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "vzrmcp")
        let state = controller.isRunning ? "Bridge on" : "Bridge off"
        let mirror = controller.isRunning && controller.mirrorEnabled ? " · Mirroring" : ""
        btn.toolTip = "vzrmcp — \(state)\(mirror)"
    }

    /// Right-click menu: the classic list of bridge, VM and quit actions.
    private func buildStatusMenu() -> NSMenu {
        let menu = NSMenu()
        let status = NSMenuItem(title: controller.isRunning ? "vzrmcp: Live (:\(controller.port))" : "vzrmcp: Standby", action: nil, keyEquivalent: "")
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

        let mirrorItem = NSMenuItem(title: "Mirror Phone Screen", action: #selector(toggleMirrorFromMenu), keyEquivalent: "")
        mirrorItem.target = self
        mirrorItem.state = controller.mirrorEnabled ? .on : .off
        menu.addItem(mirrorItem)

        let showItem = NSMenuItem(title: "Show vzrmcp Window", action: #selector(showWindow), keyEquivalent: "o")
        showItem.target = self
        menu.addItem(showItem)

        let miniItem = NSMenuItem(title: "Mini Mode (menu-bar only)", action: #selector(miniModeFromMenu), keyEquivalent: "")
        miniItem.target = self
        menu.addItem(miniItem)
        menu.addItem(.separator())

        // Active VMs submenu: one click toggles each VM on/off (checkbox = On).
        let runningCount = controller.containerVMs.filter { $0.isRunning }.count
        let vmsItem = NSMenuItem(title: "VMs (\(runningCount) on)", action: nil, keyEquivalent: "")
        let vmsMenu = NSMenu(title: "VMs")
        let vms = controller.containerVMs
        if vms.isEmpty {
            let empty = NSMenuItem(title: "No VMs found", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            vmsMenu.addItem(empty)
        }
        for vm in vms {
            let title = vm.isBusy ? "\(vm.displayName) — \(vm.statusText)"
                : "\(vm.isRunning ? "Turn OFF" : "Turn ON") — \(vm.displayName) (\(vm.statusText))  ·  \(vm.detailText)"
            let item = NSMenuItem(title: title, action: #selector(toggleVMFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = vm.id
            item.state = vm.isRunning ? .on : .off
            item.isEnabled = !vm.isBusy && controller.vmToggleInFlight == nil
            vmsMenu.addItem(item)
        }
        vmsMenu.addItem(.separator())
        let refreshVMsItem = NSMenuItem(title: "Refresh VMs", action: #selector(refreshVMsFromMenu), keyEquivalent: "")
        refreshVMsItem.target = self
        vmsMenu.addItem(refreshVMsItem)
        vmsItem.submenu = vmsMenu
        menu.addItem(vmsItem)
        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit vzrmcp", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        return menu
    }

    @objc private func toggleFromMenu() { controller.toggle() }

    @objc private func toggleMirrorFromMenu() {
        controller.setMirror(!controller.mirrorEnabled)
        refreshMenuBar()
    }

    @objc private func miniModeFromMenu() { enterMiniMode() }

    @objc private func toggleVMFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let vm = controller.containerVMs.first(where: { $0.id == id }) else { return }
        Task { @MainActor in
            await controller.toggleContainerVM(vm)
            self.refreshMenuBar()
        }
    }

    @objc private func refreshVMsFromMenu() {
        Task { @MainActor in
            await controller.refreshContainerVMs()
            self.refreshMenuBar()
        }
    }

    @objc private func showWindow() {
        closePopover()
        leaveMiniMode()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Mini mode: hide every window and the Dock icon, leaving only the
    /// menu-bar item and its panel for quick bridge/VM switches.
    func enterMiniMode() {
        guard !miniMode else {
            if let btn = statusItem?.button { showPopover(for: btn) }
            return
        }
        miniMode = true
        closePopover()
        window?.orderOut(nil)
        advancedWindow?.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
        if let btn = statusItem?.button {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.miniMode else { return }
                self.showPopover(for: btn)
            }
        }
    }

    private func leaveMiniMode() {
        guard miniMode else { return }
        miniMode = false
        NSApp.setActivationPolicy(.regular)
    }

    private func openWindowFromTray() {
        closePopover()
        leaveMiniMode()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// The full Watchtower console (Guard, Connect, Feed, Logs, palette)
    /// opens in its own window so the simple home stays untouched.
    func openAdvancedWindow() {
        if let adv = advancedWindow {
            leaveMiniMode()
            adv.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let hosting = NSHostingController(rootView: WatchtowerRootView(controller: controller))
        let adv = NSWindow(contentViewController: hosting)
        adv.title = "vzrmcp — Console"
        adv.titleVisibility = .hidden
        adv.titlebarAppearsTransparent = true
        adv.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        adv.isMovableByWindowBackground = true
        adv.backgroundColor = NSColor(srgbRed: 0.027, green: 0.039, blue: 0.059, alpha: 1)
        adv.isOpaque = true
        adv.setContentSize(NSSize(width: 1320, height: 860))
        adv.minSize = NSSize(width: 1180, height: 760)
        adv.isReleasedWhenClosed = false
        adv.center()
        adv.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        advancedWindow = adv
    }

    @objc private func quitApp() {
        controller.stop()
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.stop()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !miniMode
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showWindow() }
        return true
    }
}

@main
@MainActor
struct VzrmcpBridgeLauncher {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}

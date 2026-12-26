import AppKit
import Foundation
import Observation
import ServiceManagement
import SwiftUI

// MARK: - 1. Isolated Phone Stream Store (Only PhoneCanvasView subscribes to high-FPS frames)

@MainActor
@Observable
final class PhoneStreamStore {
    var liveFrame: NSImage? = nil
    var isStreaming: Bool = false
    var measuredFPS: Double = 0
    var frameSeq: Int = 0
    var tapRipples: [TapRipple] = []

    @ObservationIgnored private var frameTimestamps: [CFAbsoluteTime] = []

    func recordFrame(_ img: NSImage) {
        liveFrame = img
        frameSeq += 1
        let now = CFAbsoluteTimeGetCurrent()
        frameTimestamps.append(now)
        let cutoff = now - 2.0
        while let first = frameTimestamps.first, first < cutoff {
            frameTimestamps.removeFirst()
        }
        let fps = frameTimestamps.count >= 2 ? Double(frameTimestamps.count) / 2.0 : 0
        if abs(fps - measuredFPS) >= 0.4 {
            measuredFPS = (fps * 10).rounded() / 10
        }
    }

    func reset() {
        liveFrame = nil
        isStreaming = false
        measuredFPS = 0
        frameTimestamps.removeAll(keepingCapacity: false)
    }

    func addRipple(nx: CGFloat, ny: CGFloat) {
        let ripple = TapRipple(nx: nx, ny: ny)
        tapRipples.append(ripple)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(420))
            self?.tapRipples.removeAll { $0.id == ripple.id }
        }
    }
}

// MARK: - 2. Isolated Linux VM Store

@MainActor
@Observable
final class VMStore {
    var vm = LinuxVM()
    var containerAvailable: Bool = true
    var imagePresent: Bool = false
    var screenImage: NSImage? = nil
    var controlUntil: Date? = nil
    var containerVMs: [LinuxVMEntry] = []
    var toggleInFlight: String? = nil
    var memoryMB: Int = 2048

    @ObservationIgnored var controlToken: String? = nil
    @ObservationIgnored var screenETag: String? = nil
    @ObservationIgnored var screenRevSeen: Int = -1
    @ObservationIgnored var containerRefreshInFlight = false
    @ObservationIgnored var screenFetchInFlight = false
    @ObservationIgnored var controlExpiryTask: Task<Void, Never>? = nil

    var isControlArmed: Bool {
        guard let until = controlUntil else { return false }
        return until > Date()
    }

    var runningContainerCount: Int {
        containerVMs.filter(\.isRunning).count
    }

    var otherVMs: [LinuxVMEntry] {
        containerVMs.filter { $0.id != "vzrmcp-linux-vm" }
    }

    func memoryLabel(_ mb: Int) -> String {
        mb % 1024 == 0 ? "\(mb / 1024) GB" : "\(mb) MB"
    }

    var memoryLabel: String { memoryLabel(memoryMB) }

    func disarmControl() {
        controlExpiryTask?.cancel()
        controlExpiryTask = nil
        controlToken = nil
        if controlUntil != nil { controlUntil = nil }
    }

    func armControl(token: String, ttlSeconds: Double) {
        controlExpiryTask?.cancel()
        controlToken = token
        let expiry = Date().addingTimeInterval(ttlSeconds)
        controlUntil = expiry
        controlExpiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(1, ttlSeconds)))
            guard !Task.isCancelled else { return }
            self?.disarmControl()
        }
    }

    func resetOnStop() {
        disarmControl()
        if vm != LinuxVM() { vm = LinuxVM() }
        screenImage = nil
        screenETag = nil
        screenRevSeen = -1
    }
}

// MARK: - 3. Isolated Policy Approvals Store

@MainActor
@Observable
final class ApprovalStore {
    var pending: [PendingApproval] = []
    @ObservationIgnored var replayMetadata: [String: (action: String, ref: String, label: String)] = [:]

    func updatePending(_ list: [PendingApproval]) {
        if pending != list {
            pending = list
        }
        let activeIDs = Set(list.map(\.id))
        replayMetadata = replayMetadata.filter { activeIDs.contains($0.key) }
    }

    func clear() {
        if !pending.isEmpty { pending = [] }
        replayMetadata.removeAll(keepingCapacity: false)
    }
}

// MARK: - 4. Isolated Activity & Logs Store

@MainActor
@Observable
final class ActivityStore {
    var events: [ActivityEvent] = []
    var logs: [LogEntry] = []

    @ObservationIgnored private var nextEventID = 1
    @ObservationIgnored private var nextLogID = 1

    func record(
        kind: ActivityKind,
        symbol: String,
        title: String,
        detail: String? = nil,
        outcome: DecisionOutcome = .none
    ) {
        let ev = ActivityEvent(
            id: nextEventID,
            date: Date(),
            kind: kind,
            outcome: outcome,
            symbol: symbol,
            title: title,
            detail: detail
        )
        nextEventID += 1
        var updated = events
        updated.insert(ev, at: 0)
        if updated.count > 100 { updated.removeLast(updated.count - 100) }
        events = updated
    }

    func appendLogs(chunk: String) {
        let rawLines = chunk
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !rawLines.isEmpty else { return }
        let now = Date()
        let newEntries = rawLines.map { line -> LogEntry in
            defer { nextLogID += 1 }
            return LogEntry(id: nextLogID, date: now, message: line)
        }
        var updated = logs
        updated.append(contentsOf: newEntries)
        if updated.count > 300 {
            updated.removeFirst(updated.count - 300)
        }
        logs = updated
    }

    func clearLogs() {
        logs = []
    }

    func clearEvents() {
        events = []
    }
}

// MARK: - 4b. Isolated Tool Packs Store

@MainActor
@Observable
final class ToolPackStore {
    var packs: [ToolPackInfo] = []
    var allowedFolders: [String] = []
    var totalEnabledTools: Int = 0
    var estimatedTokens: Int = 0

    var enabledPackIDs: [String] {
        packs.filter(\.enabled).map(\.id)
    }

    func applyPayload(_ obj: [String: Any]) {
        if let rawPacks = obj["packs"] as? [[String: Any]] {
            let parsed = rawPacks.compactMap { item -> ToolPackInfo? in
                guard let id = item["id"] as? String,
                      let name = item["name"] as? String else { return nil }
                return ToolPackInfo(
                    id: id,
                    name: name,
                    description: item["description"] as? String ?? "",
                    enabled: item["enabled"] as? Bool ?? true,
                    toolCount: (item["tool_count"] as? NSNumber)?.intValue ?? 0,
                    estimatedTokens: (item["estimated_tokens"] as? NSNumber)?.intValue ?? 0,
                    tools: item["tools"] as? [String] ?? []
                )
            }
            if packs != parsed { packs = parsed }
        }
        if let folders = obj["allowed_folders"] as? [String], allowedFolders != folders {
            allowedFolders = folders
        }
        let toolCount = (obj["total_enabled_tools"] as? NSNumber)?.intValue ?? 0
        if totalEnabledTools != toolCount { totalEnabledTools = toolCount }
        let tokens = (obj["estimated_tokens"] as? NSNumber)?.intValue ?? 0
        if estimatedTokens != tokens { estimatedTokens = tokens }
    }
}

// MARK: - 4c. Isolated Pairing & Client Devices Store

@MainActor
@Observable
final class PairingStore {
    var activeSession: PairingSessionInfo? = nil
    var pendingRequests: [PendingPairingRequest] = []
    var pairedClients: [PairedClientInfo] = []
    var activePromptRequest: PendingPairingRequest? = nil
    var nowTick: Date = Date()

    @ObservationIgnored var seenRequestIDs: Set<String> = []
    @ObservationIgnored var countdownTask: Task<Void, Never>? = nil

    func resetTransient() {
        countdownTask?.cancel()
        countdownTask = nil
        activeSession = nil
        pendingRequests = []
        activePromptRequest = nil
        seenRequestIDs.removeAll(keepingCapacity: false)
    }
}

// MARK: - 5. Main Bridge Coordinator (@MainActor @Observable, Visibility-Aware, SSE-Driven)

@MainActor
@Observable
final class BridgeController {
    // Sub-stores for fine-grained SwiftUI observation isolation
    let stream = PhoneStreamStore()
    let vmStore = VMStore()
    let approvals = ApprovalStore()
    let activity = ActivityStore()
    let toolPacks = ToolPackStore()
    let pairing = PairingStore()

    // Navigation & UI state
    var selectedSection: SidebarSection = .tools
    var toast: String? = nil

    // Bridge lifecycle & configuration
    var isRunning: Bool = false
    var isStartingBridge: Bool = false
    var port: Int = 7740
    var bindLAN: Bool = true
    var bonjourEnabled: Bool = true
    var bonjourState: BonjourState = .off
    var suppressBonjour: Bool = false
    var authToken: String = ""

    var isBonjourAdvertising: Bool { bonjourState.isAdvertising }
    var lanIP: String = "127.0.0.1"
    var mirrorEnabled: Bool = false
    var autoStartOnLaunch: Bool = true
    var keepInMenuBarOnClose: Bool = true

    // Devices & OCR inspection
    var devices: [DiscoveredDevice] = []
    var activeTransport: String = ""
    var isObserving: Bool = false
    var showOCROverlay: Bool = false
    var observedNodes: [ObservedNode] = []
    var redactionCount: Int = 0
    var statusCaption: String = "Ready"

    // Visibility state (suspends unnecessary background work when hidden)
    var isMainWindowVisible: Bool = false
    var isMenuBarPopoverVisible: Bool = false

    @ObservationIgnored private let apiSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 30
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        return URLSession(configuration: cfg)
    }()

    @ObservationIgnored private var process: Process?
    @ObservationIgnored private var processGeneration = 0
    @ObservationIgnored private var outputPipe: Pipe?
    @ObservationIgnored private var streamClient: MJPEGStreamClient?
    @ObservationIgnored private var sseClient: SSEEventClient?
    @ObservationIgnored private var sseReconnectTask: Task<Void, Never>?
    @ObservationIgnored private var vmProgressTask: Task<Void, Never>?
    @ObservationIgnored private var visibleDevicePollTask: Task<Void, Never>?
    @ObservationIgnored private var restartTask: Task<Void, Never>?
    @ObservationIgnored private var screenDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var vmRefreshInFlight = false
    @ObservationIgnored private var deviceRefreshInFlight = false
    @ObservationIgnored private var packsRefreshInFlight = false
    @ObservationIgnored private let bonjour = BonjourAdvertiser()

    init() {
        Self.migrateLegacyDefaults()
        let defaults = UserDefaults.standard
        mirrorEnabled = defaults.bool(forKey: "vzrmcp.bridge.mirror")
        if defaults.object(forKey: "vzrmcp.bridge.bindLAN") != nil {
            bindLAN = defaults.bool(forKey: "vzrmcp.bridge.bindLAN")
        }
        if defaults.object(forKey: "vzrmcp.bridge.bonjour") != nil {
            bonjourEnabled = defaults.bool(forKey: "vzrmcp.bridge.bonjour")
        }
        let savedPort = defaults.integer(forKey: "vzrmcp.bridge.port")
        if (1024...65535).contains(savedPort) { port = savedPort }
        if defaults.object(forKey: "vzrmcp.bridge.autostart") != nil {
            autoStartOnLaunch = defaults.bool(forKey: "vzrmcp.bridge.autostart")
        }
        if defaults.object(forKey: "vzrmcp.bridge.keepInMenuBar") != nil {
            keepInMenuBarOnClose = defaults.bool(forKey: "vzrmcp.bridge.keepInMenuBar")
        }
        let savedMem = defaults.integer(forKey: "vzrmcp.vm.memoryMB")
        if savedMem >= 512 { vmStore.memoryMB = savedMem }

        lanIP = Self.detectLocalIP()
        authToken = SecureTokenStore.loadOrCreate()
        bonjour.onStateChanged = { [weak self] next in
            guard let self else { return }
            self.bonjourState = next
            if case .failed(let msg) = next {
                self.activity.appendLogs(chunk: "Bonjour _mcp._tcp failed: \(msg)")
            } else if case .advertising = next {
                self.activity.appendLogs(chunk: "Bonjour advertising _mcp._tcp on :\(self.port)")
            }
        }
        activity.appendLogs(chunk: "vzrmcp ready on \(lanIP)")
    }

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

    // MARK: Computed Helpers

    var appVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.1.0"
    }

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue {
                    try SMAppService.mainApp.register()
                    flashToast("Launch at Login enabled")
                } else {
                    try SMAppService.mainApp.unregister()
                    flashToast("Launch at Login disabled")
                }
            } catch {
                flashToast("Launch at Login unavailable: \(error.localizedDescription)")
            }
        }
    }

    var activeDevice: DiscoveredDevice? {
        devices.first(where: { $0.transport == activeTransport && $0.connected })
            ?? devices.first(where: { $0.transport == activeTransport })
            ?? devices.first(where: { $0.connected })
            ?? devices.first
    }

    var baseURL: String { "http://127.0.0.1:\(port)" }
    var consoleURL: URL { URL(string: "\(baseURL)/#token=\(authToken)")! }
    var mcpURLString: String {
        let host = bindLAN ? lanIP : "127.0.0.1"
        return "http://\(host):\(port)/mcp"
    }

    var pairingEndpointURLString: String {
        let host = bindLAN ? lanIP : "127.0.0.1"
        return "http://\(host):\(port)/api/v1/pairing/request"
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
        guard let session = pairing.activeSession else { return "" }
        let exp = Int(session.expiresAt.timeIntervalSince1970)
        return """
        {"type":"vzrmcp_mcp","version":"2","name":"vzrmcp","url":"\(mcpURLString)","pair_url":"\(pairingEndpointURLString)","pair_id":"\(session.pairID)","token":"\(session.pairSecret)","code":"\(session.code)","expires_at":\(exp)}
        """
    }

    var pairingDeepLink: String {
        guard let session = pairing.activeSession else { return "vzrmcp://pair" }
        var comps = URLComponents()
        comps.scheme = "vzrmcp"
        comps.host = "pair"
        comps.queryItems = [
            URLQueryItem(name: "v", value: "2"),
            URLQueryItem(name: "url", value: mcpURLString),
            URLQueryItem(name: "pair_url", value: pairingEndpointURLString),
            URLQueryItem(name: "pair_id", value: session.pairID),
            URLQueryItem(name: "token", value: session.pairSecret),
            URLQueryItem(name: "code", value: session.code),
            URLQueryItem(name: "name", value: "vzrmcp"),
        ]
        return comps.string ?? "vzrmcp://pair"
    }

    var localMCPKitSnippet: String {
        """
        import LocalMCPKit

        let discovery = MCPBonjourDiscovery()
        discovery.start()

        let endpoint = MCPServerEndpoint(
            name: "vzrmcp",
            url: URL(string: "\(mcpURLString)")!
        )
        let client = LocalMCPClient(endpoint: endpoint, bearerToken: "<token>")
        let info = try await client.connect()
        let tools = try await client.listTools()
        let result = try await client.callTool(name: "web_search", arguments: ["query": "Swift 6"])
        """
    }

    var isAnyUIVisible: Bool {
        isMainWindowVisible || isMenuBarPopoverVisible
    }

    // MARK: Visibility Lifecycle (Eliminates Background CPU / Battery Drain)

    func setMainWindowVisible(_ visible: Bool) {
        guard isMainWindowVisible != visible else { return }
        isMainWindowVisible = visible
        reconcileActiveWork()
    }

    func setMenuBarPopoverVisible(_ visible: Bool) {
        guard isMenuBarPopoverVisible != visible else { return }
        isMenuBarPopoverVisible = visible
        if visible {
            Task { @MainActor in
                await refreshContainerVMs()
                if isRunning {
                    await refreshApprovals()
                    await refreshPairing()
                    await refreshLinuxVM()
                }
            }
        }
        reconcileActiveWork()
    }

    func onSectionChanged(_ section: SidebarSection) {
        if selectedSection != section {
            selectedSection = section
        }
        reconcileActiveWork()
        if section == .tools && isRunning {
            Task { @MainActor in await refreshToolPacks() }
        } else if section == .overview {
            Task { @MainActor in
                await refreshLinuxVM()
                if vmStore.vm.screenAvailable {
                    await refreshLinuxVMScreen(force: false)
                }
                await refreshContainerVMs()
            }
        } else if section == .phone && isRunning {
            Task { @MainActor in await refreshDevices() }
        } else if section == .approvals && isRunning {
            Task { @MainActor in
                await refreshApprovals()
                await refreshPairing()
            }
        } else if section == .connect && isRunning {
            Task { @MainActor in
                await refreshPairing()
                if pairing.activeSession == nil || pairing.activeSession?.isExpired(at: Date()) == true {
                    await startPairingSession()
                }
            }
        }
    }

    private func reconcileActiveWork() {
        // 1. Phone MJPEG stream: ONLY run when Phone view is actually visible AND mirrorEnabled.
        let shouldStream = isRunning && mirrorEnabled && isMainWindowVisible && selectedSection == .phone && activeTransport != "virtual_demo"
        if shouldStream {
            if !stream.isStreaming && !isObserving && !activeTransport.isEmpty {
                startStream()
            }
        } else if stream.isStreaming {
            stopStream()
        }

        // 2. Gentle 30s device refresh fallback ONLY while main window is visible.
        if isRunning && isMainWindowVisible {
            if visibleDevicePollTask == nil {
                visibleDevicePollTask = Task { @MainActor [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(30))
                        guard let self, self.isRunning, self.isMainWindowVisible else { break }
                        await self.refreshDevices()
                    }
                    self?.visibleDevicePollTask = nil
                }
            }
        } else {
            visibleDevicePollTask?.cancel()
            visibleDevicePollTask = nil
        }

        // 3. VM transitional polling (ONLY during starting/building_image while UI is visible).
        reconcileVMProgressPoller()

        // 4. QR countdown tick ONLY when Connect view is visible with an active pairing session.
        reconcilePairingCountdown()
    }

    private func reconcilePairingCountdown() {
        let needsTick = isRunning
            && isMainWindowVisible
            && selectedSection == .connect
            && pairing.activeSession != nil
        if needsTick {
            if pairing.countdownTask == nil {
                pairing.nowTick = Date()
                pairing.countdownTask = Task { @MainActor [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(1))
                        guard let self, self.isRunning, self.isMainWindowVisible, self.selectedSection == .connect else { break }
                        let now = Date()
                        self.pairing.nowTick = now
                        if let sess = self.pairing.activeSession, sess.isExpired(at: now) {
                            break
                        }
                    }
                    self?.pairing.countdownTask = nil
                }
            }
        } else {
            pairing.countdownTask?.cancel()
            pairing.countdownTask = nil
        }
    }

    private func reconcileVMProgressPoller() {
        let needsPoller = isRunning && isAnyUIVisible && vmStore.vm.isBusy
        if needsPoller {
            if vmProgressTask == nil {
                vmProgressTask = Task { @MainActor [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(2200))
                        guard let self, self.isRunning, self.isAnyUIVisible else { break }
                        await self.refreshLinuxVM()
                        if self.vmStore.vm.screenAvailable && self.isMainWindowVisible && self.selectedSection == .overview {
                            await self.refreshLinuxVMScreen(force: false)
                        }
                        if !self.vmStore.vm.isBusy { break }
                    }
                    self?.vmProgressTask = nil
                }
            }
        } else {
            vmProgressTask?.cancel()
            vmProgressTask = nil
        }
    }

    // MARK: Settings Persistence

    func setBindLAN(_ enabled: Bool) {
        guard bindLAN != enabled else { return }
        bindLAN = enabled
        UserDefaults.standard.set(enabled, forKey: "vzrmcp.bridge.bindLAN")
        if isRunning {
            scheduleBridgeRestart(reason: enabled ? "Wi-Fi LAN access enabled" : "Bound to localhost only")
        }
    }

    func setBonjourEnabled(_ enabled: Bool) {
        guard bonjourEnabled != enabled else { return }
        bonjourEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "vzrmcp.bridge.bonjour")
        reconcileBonjour()
        flashToast(enabled ? "Bonjour discovery enabled" : "Bonjour discovery disabled")
    }

    private func reconcileBonjour() {
        if isRunning && bindLAN && bonjourEnabled && !suppressBonjour {
            bonjour.start(port: port, packs: toolPacks.enabledPackIDs)
        } else {
            bonjour.stop()
        }
    }

    func setPort(_ newPort: Int) {
        let clamped = min(max(newPort, 1024), 65535)
        guard port != clamped else { return }
        port = clamped
        UserDefaults.standard.set(clamped, forKey: "vzrmcp.bridge.port")
        if isRunning {
            scheduleBridgeRestart(reason: "Port changed to \(clamped)")
        }
    }

    func setAutoStart(_ enabled: Bool) {
        autoStartOnLaunch = enabled
        UserDefaults.standard.set(enabled, forKey: "vzrmcp.bridge.autostart")
    }

    func setKeepInMenuBarOnClose(_ enabled: Bool) {
        keepInMenuBarOnClose = enabled
        UserDefaults.standard.set(enabled, forKey: "vzrmcp.bridge.keepInMenuBar")
    }

    func setMirror(_ on: Bool) {
        guard mirrorEnabled != on else { return }
        mirrorEnabled = on
        UserDefaults.standard.set(on, forKey: "vzrmcp.bridge.mirror")
        if on {
            if isRunning {
                if activeTransport == "virtual_demo" {
                    showOCROverlay = true
                    Task { await observe(revealBoxes: true) }
                } else {
                    reconcileActiveWork()
                }
            } else {
                statusCaption = "Mirroring enabled · starts with the bridge"
            }
        } else {
            stopStream()
            if isRunning { statusCaption = "Bridge running · mirroring off" }
        }
    }

    func rotateToken() {
        let next = SecureTokenStore.makeCSPRNGToken()
        authToken = next
        SecureTokenStore.save(next)
        activity.record(kind: .system, symbol: "key.fill", title: "Rotated internal bridge key", detail: "Restarting bridge daemon")
        if isRunning {
            scheduleBridgeRestart(reason: "Internal bridge key rotated")
        } else {
            flashToast("Internal bridge key rotated")
        }
    }

    private func scheduleBridgeRestart(reason: String, restartVMIfRunning: Bool = false) {
        restartTask?.cancel()
        let wasVMRunning = restartVMIfRunning && vmStore.vm.isRunning
        restartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if wasVMRunning {
                await self.stopLinuxVM()
            }
            self.stop()
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self.start()
            let ready = await self.waitForBridgeHealth(timeoutSeconds: 4.0)
            guard !Task.isCancelled else { return }
            self.flashToast(reason)
            if wasVMRunning && ready {
                await self.startLinuxVM()
            }
        }
    }

    // MARK: Server Lifecycle

    func toggleBridge() {
        isRunning ? stop() : start()
    }

    func start() {
        guard !isRunning else { return }
        guard let binary = resolvePhonedBinary() else {
            statusCaption = "phoned binary not found"
            activity.appendLogs(chunk: "ERROR: Could not locate bundled phoned binary.")
            flashToast("Bundled phoned binary not found")
            return
        }

        lanIP = Self.detectLocalIP()
        let host = bindLAN ? "0.0.0.0" : "127.0.0.1"
        let proc = Process()
        proc.executableURL = binary
        proc.arguments = ["serve", "--host", host, "--port", "\(port)"]
        var env = ProcessInfo.processInfo.environment
        env["VZRMCP_AUTH"] = authToken
        env["VZRMCP_VM_MEMORY_MB"] = String(vmStore.memoryMB)
        proc.environment = env

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        self.outputPipe = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let text = String(data: data, encoding: .utf8), !text.isEmpty else { return }
            Task { @MainActor [weak self] in
                self?.activity.appendLogs(chunk: text)
            }
        }

        processGeneration += 1
        let generation = processGeneration
        proc.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.processGeneration == generation else { return }
                self.cleanupAfterStop()
                self.activity.appendLogs(chunk: "Bridge stopped")
            }
        }

        do {
            try proc.run()
            self.process = proc
            self.isRunning = true
            self.isStartingBridge = true
            self.statusCaption = "Starting bridge…"
            activity.appendLogs(chunk: "Started phoned on \(host):\(port)")
            activity.record(kind: .system, symbol: "bolt.horizontal.circle.fill", title: "Bridge started", detail: "\(host):\(port)")

            Task { @MainActor [weak self] in
                guard let self else { return }
                let ready = await self.waitForBridgeHealth(timeoutSeconds: 4.0)
                self.isStartingBridge = false
                guard self.isRunning, ready else { return }
                self.statusCaption = self.mirrorEnabled ? "Connected" : "Bridge running · mirroring off"
                self.startSSE()
                await self.refreshToolPacks()
                self.reconcileBonjour()
                await self.refreshDevices()
                await self.refreshApprovals()
                await self.refreshPairing()
                if self.selectedSection == .connect && self.pairing.activeSession == nil {
                    await self.startPairingSession()
                }
                await self.refreshLinuxVM()
                if self.vmStore.vm.screenAvailable && self.isMainWindowVisible && self.selectedSection == .overview {
                    await self.refreshLinuxVMScreen(force: true)
                }
                await self.refreshContainerVMs()
                self.reconcileActiveWork()
            }
        } catch {
            self.statusCaption = "Failed to start"
            activity.appendLogs(chunk: "ERROR: \(error.localizedDescription)")
            flashToast("Failed to start bridge: \(error.localizedDescription)")
        }
    }

    func stop() {
        restartTask?.cancel()
        restartTask = nil
        processGeneration += 1
        outputPipe?.fileHandleForReading.readabilityHandler = nil
        outputPipe = nil
        if let proc = process {
            proc.terminationHandler = nil
            proc.terminate()
            process = nil
        }
        cleanupAfterStop()
        activity.record(kind: .system, symbol: "power.circle.fill", title: "Bridge stopped")
    }

    private func cleanupAfterStop() {
        stopStream()
        stopSSE()
        bonjour.stop()
        vmProgressTask?.cancel()
        vmProgressTask = nil
        visibleDevicePollTask?.cancel()
        visibleDevicePollTask = nil
        screenDebounceTask?.cancel()
        screenDebounceTask = nil
        isRunning = false
        isStartingBridge = false
        observedNodes = []
        approvals.clear()
        pairing.resetTransient()
        vmStore.resetOnStop()
        statusCaption = "Standby"
    }

    func waitForBridgeHealth(timeoutSeconds: Double) async -> Bool {
        guard let url = URL(string: "\(baseURL)/api/v1/health") else { return false }
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline && isRunning {
            if let (_, resp) = try? await apiSession.data(from: url),
               let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                return true
            }
            try? await Task.sleep(for: .milliseconds(120))
        }
        return false
    }

    // MARK: SSE Push Listener

    private func startSSE() {
        stopSSE()
        guard isRunning, let url = URL(string: "\(baseURL)/api/v1/events") else { return }
        let client = SSEEventClient(
            onTopic: { [weak self] topic in
                Task { @MainActor [weak self] in
                    await self?.handleSSETopic(topic)
                }
            },
            onDisconnect: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.scheduleSSEReconnect()
                }
            }
        )
        sseClient = client
        client.start(url: url, bearerToken: authToken)
    }

    private func stopSSE() {
        sseReconnectTask?.cancel()
        sseReconnectTask = nil
        sseClient?.stop()
        sseClient = nil
    }

    private func scheduleSSEReconnect() {
        guard isRunning else { return }
        sseReconnectTask?.cancel()
        sseReconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, self.isRunning, !Task.isCancelled else { return }
            self.startSSE()
        }
    }

    private func handleSSETopic(_ topic: String) async {
        guard isRunning else { return }
        switch topic {
        case "approvals":
            await refreshApprovals()
        case "pairing":
            await refreshPairing()
        case "packs":
            await refreshToolPacks()
        case "devices":
            await refreshDevices()
        case "vm":
            await refreshLinuxVM()
            if vmStore.vm.screenAvailable && isMainWindowVisible && selectedSection == .overview {
                await refreshLinuxVMScreen(force: false)
            }
            if isAnyUIVisible {
                await refreshContainerVMs()
            }
        case "vm_screen":
            await refreshLinuxVM()
            if vmStore.vm.screenAvailable && isMainWindowVisible && selectedSection == .overview {
                await refreshLinuxVMScreen(force: false)
            }
        default:
            break
        }
    }

    // MARK: Phone MJPEG Stream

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
        stream.isStreaming = true
        let name = activeDevice?.name ?? activeTransport
        statusCaption = "Streaming \(name)"

        let client = MJPEGStreamClient(
            onFrame: { [weak self] img in
                Task { @MainActor [weak self] in
                    guard let self, self.stream.isStreaming else { return }
                    self.stream.recordFrame(img)
                }
            },
            onError: { [weak self] reason in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.stream.isStreaming = false
                    self.statusCaption = "Stream paused (\(reason))"
                }
            }
        )
        self.streamClient = client
        client.start(url: url, bearerToken: authToken)
    }

    func stopStream() {
        streamClient?.stop()
        streamClient = nil
        stream.isStreaming = false
    }

    // MARK: Tool Packs & Mac Workspace Folders

    func refreshToolPacks() async {
        guard isRunning, !packsRefreshInFlight else { return }
        packsRefreshInFlight = true
        defer { packsRefreshInFlight = false }
        guard let obj = await getJSON("/api/v1/packs") else { return }
        toolPacks.applyPayload(obj)
        if bonjour.isAdvertising {
            bonjour.updatePacks(toolPacks.enabledPackIDs)
        }
    }

    func setToolPack(_ id: String, enabled: Bool) async {
        guard isRunning else { return }
        guard let obj = await postJSON("/api/v1/packs", body: ["pack": id, "enabled": enabled]) else { return }
        if let err = obj["error"] as? String {
            flashToast(err)
            return
        }
        toolPacks.applyPayload(obj)
        reconcileBonjour()
        activity.record(
            kind: .system,
            symbol: enabled ? "checkmark.circle.fill" : "minus.circle",
            title: enabled ? "Enabled \(id) pack" : "Disabled \(id) pack"
        )
    }

    func addWorkspaceFolders(_ paths: [String]) async {
        guard isRunning, !paths.isEmpty else { return }
        guard let obj = await postJSON("/api/v1/workspace/folders", body: ["action": "add_many", "paths": paths]) else { return }
        if let err = obj["error"] as? String {
            flashToast(err)
            return
        }
        toolPacks.applyPayload(obj)
        flashToast(paths.count == 1 ? "Shared folder added" : "Shared folders added")
    }

    func removeWorkspaceFolder(_ path: String) async {
        guard isRunning else { return }
        guard let obj = await postJSON("/api/v1/workspace/folders", body: ["action": "remove", "path": path]) else { return }
        if let err = obj["error"] as? String {
            flashToast(err)
            return
        }
        toolPacks.applyPayload(obj)
        flashToast("Folder removed")
    }

    // MARK: Devices & Phone Actions

    func refreshDevices() async {
        guard isRunning, !deviceRefreshInFlight else { return }
        deviceRefreshInFlight = true
        defer { deviceRefreshInFlight = false }

        guard let obj = await getJSON("/api/v1/devices"),
              let list = obj["devices"] as? [[String: Any]] else { return }

        let active = obj["active_transport"] as? String ?? ""
        let parsed: [DiscoveredDevice] = list.compactMap { d in
            guard let id = d["device_id"] as? String,
                  let name = d["name"] as? String,
                  let transport = d["transport"] as? String else { return nil }
            return DiscoveredDevice(
                id: id,
                name: name,
                transport: transport,
                osVersion: d["os_version"] as? String ?? "iOS",
                connected: d["connected"] as? Bool ?? false
            )
        }
        if devices != parsed { devices = parsed }
        if activeTransport != active { activeTransport = active }
        reconcileActiveWork()
    }

    func selectDevice(_ device: DiscoveredDevice) async {
        stopStream()
        stream.reset()
        observedNodes = []
        let body: [String: Any] = (device.transport == "coredevice" || device.transport == "simctl") && device.connected
            ? ["device_id": device.id]
            : ["transport": device.transport]
        guard let resp = await postJSON("/api/v1/transport/select", body: body) else { return }
        if let err = resp["error"] as? String {
            flashToast(err)
            return
        }
        activity.record(kind: .system, symbol: device.symbol, title: "Switched device", detail: device.name)
        flashToast("Active device: \(device.name)")
        await refreshDevices()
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
            activity.record(kind: .policy, symbol: "exclamationmark.triangle.fill", title: "Observe error", detail: err)
            return
        }
        let elapsed = String(format: "%.1fs", Date().timeIntervalSince(t0))
        if let seq = resp["frame_seq"] as? Int { stream.frameSeq = seq }
        let redactions = (resp["redactions"] as? [Any])?.count ?? 0
        redactionCount = redactions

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
                x1: num(box[0]), y1: num(box[1]), x2: num(box[2]), y2: num(box[3]),
                isSecure: (e["is_secure"] as? Bool) ?? false
            )
        }
        observedNodes = parsed
        if revealBoxes || activeTransport == "virtual_demo" {
            showOCROverlay = true
        }
        if !stream.isStreaming, let b64 = resp["screenshot_b64"] as? String {
            let decoded: NSImage? = await Task.detached(priority: .userInitiated) {
                guard let data = Data(base64Encoded: b64) else { return nil }
                return decodeImageSync(data: data)
            }.value
            if let img = decoded {
                stream.liveFrame = img
            }
        }
        statusCaption = "Inspected in \(elapsed) · \(parsed.count) elements"
        activity.record(kind: .action, symbol: "viewfinder", title: "Inspected screen", detail: "\(parsed.count) elements · \(redactions) redacted (\(elapsed))")
    }

    func tapNormalized(x: Int, y: Int) async {
        stream.addRipple(nx: CGFloat(x) / 1000.0, ny: CGFloat(y) / 1000.0)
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

    func pressButton(_ button: String) async {
        guard let resp = await postJSON("/api/v1/act", body: ["action": "press_button", "button": button]) else { return }
        handleActResponse(resp, actionLabel: "Press \(button.capitalized)", replayMeta: nil)
    }

    func swipe(up: Bool) async {
        let body: [String: Any] = up
            ? ["action": "swipe", "from_x": 500, "from_y": 750, "to_x": 500, "to_y": 250, "duration_ms": 240]
            : ["action": "swipe", "from_x": 500, "from_y": 280, "to_x": 500, "to_y": 760, "duration_ms": 240]
        guard let resp = await postJSON("/api/v1/act", body: body) else { return }
        handleActResponse(resp, actionLabel: up ? "Swipe Up" : "Swipe Down", replayMeta: nil)
    }

    // MARK: Policy Firewall Approvals

    func refreshApprovals() async {
        guard isRunning else { return }
        guard let obj = await getJSON("/api/v1/approvals"),
              let list = obj["pending"] as? [[String: Any]] else { return }

        let parsed: [PendingApproval] = list.compactMap { t in
            guard let id = t["ticket_id"] as? String else { return nil }
            return PendingApproval(
                id: id,
                riskLevel: t["risk_level"] as? String ?? "HIGH_RISK",
                reason: t["reason"] as? String ?? "Requires approval",
                expectedFrameSeq: t["expected_frame_seq"] as? Int ?? 0
            )
        }
        approvals.updatePending(parsed)
        ApprovalNotifier.shared.notifyPending(parsed, appIsActive: NSApp.isActive && isMainWindowVisible)
    }

    func decideApproval(ticketID: String, approve: Bool) async {
        let replayMeta = approvals.replayMetadata[ticketID]
        _ = await postJSON("/api/v1/approvals/decide", body: ["ticket_id": ticketID, "approve": approve])
        activity.record(
            kind: .policy,
            symbol: approve ? "checkmark.shield.fill" : "xmark.shield.fill",
            title: approve ? "Approved action" : "Rejected action",
            detail: replayMeta?.label ?? ticketID,
            outcome: approve ? .approved : .rejected
        )
        if approve, let meta = replayMeta {
            let replay = await postJSON(
                "/api/v1/act",
                body: ["action": meta.action, "ref": meta.ref, "approval_ticket_id": ticketID]
            )
            if let r = replay, (r["executed"] as? Bool) == true {
                flashToast("Approved & executed")
                if activeTransport == "virtual_demo" {
                    await observe(revealBoxes: true)
                }
            } else {
                flashToast("Approved")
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
        if let tid = verdict?["ticket_id"] as? String, let meta = replayMeta {
            approvals.replayMetadata[tid] = meta
        }

        if executed {
            let msg = (resp["outcome"] as? [String: Any])?["message"] as? String ?? "Done"
            statusCaption = msg
            activity.record(kind: .action, symbol: "checkmark.circle.fill", title: actionLabel, detail: msg)
        } else if let err = resp["error"] as? String {
            statusCaption = err
            activity.record(kind: .policy, symbol: "exclamationmark.triangle.fill", title: actionLabel, detail: err)
            flashToast(err)
        } else {
            let reason = verdict?["reason"] as? String ?? "Paused by Policy Firewall"
            statusCaption = "Approval required"
            activity.record(kind: .policy, symbol: "hand.raised.fill", title: "Paused: \(actionLabel)", detail: reason, outcome: .paused)
            flashToast("Approval required — see Approvals")
            Task { await refreshApprovals() }
        }
    }

    // MARK: Linux VM

    func refreshLinuxVM() async {
        guard isRunning, !vmRefreshInFlight else { return }
        vmRefreshInFlight = true
        defer { vmRefreshInFlight = false }
        guard let obj = await getJSON("/api/v1/vm") else { return }
        applyLinuxVMPayload(obj)
        reconcileVMProgressPoller()
    }

    func refreshLinuxVMScreen(force: Bool = true) async {
        guard isRunning, vmStore.vm.screenAvailable, !vmStore.screenFetchInFlight else { return }
        if !force, vmStore.screenImage != nil, vmStore.screenRevSeen == vmStore.vm.screenRev { return }
        guard let url = URL(string: "\(baseURL)/api/v1/vm/screen?w=1280&format=jpeg") else { return }
        vmStore.screenFetchInFlight = true
        defer { vmStore.screenFetchInFlight = false }

        var req = URLRequest(url: url)
        req.setValue("image/jpeg", forHTTPHeaderField: "Accept")
        req.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        if let etag = vmStore.screenETag, vmStore.screenImage != nil {
            req.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        guard let (data, resp) = try? await apiSession.data(for: req) else { return }
        let http = resp as? HTTPURLResponse
        let status = http?.statusCode ?? 200
        if status == 304 {
            if vmStore.screenImage != nil { vmStore.screenRevSeen = vmStore.vm.screenRev }
            return
        }
        guard status == 200, !data.isEmpty else { return }
        let decoded: NSImage? = await Task.detached(priority: .userInitiated) {
            decodeImageSync(data: data)
        }.value
        guard let image = decoded else { return }
        vmStore.screenImage = image
        vmStore.screenETag = http?.value(forHTTPHeaderField: "ETag")
        vmStore.screenRevSeen = vmStore.vm.screenRev
    }

    /// Seamless start: if the bridge is currently stopped, starts the bridge first
    /// instead of silently doing nothing.
    func startLinuxVM() async {
        if !isRunning {
            start()
            let ready = await waitForBridgeHealth(timeoutSeconds: 4.0)
            guard ready else {
                flashToast("Could not start bridge for Linux VM")
                return
            }
        }
        if let obj = await postJSON("/api/v1/vm/start", body: [:]) {
            applyLinuxVMPayload(obj)
            if let err = obj["error"] as? String {
                flashToast(err)
                activity.record(kind: .vm, symbol: "exclamationmark.triangle.fill", title: "Linux VM start failed", detail: err)
            } else if let msg = obj["message"] as? String {
                flashToast(msg)
                activity.record(kind: .vm, symbol: "play.circle.fill", title: "Linux VM starting", detail: msg)
            }
        }
        reconcileVMProgressPoller()
        await refreshContainerVMs()
    }

    func stopLinuxVM() async {
        guard isRunning else { return }
        if let obj = await postJSON("/api/v1/vm/stop", body: [:]) {
            applyLinuxVMPayload(obj)
            vmStore.screenImage = nil
            vmStore.screenETag = nil
            vmStore.screenRevSeen = -1
            vmStore.disarmControl()
            activity.record(kind: .vm, symbol: "stop.circle.fill", title: "Linux VM stopped")
        }
        reconcileVMProgressPoller()
        await refreshContainerVMs()
    }

    func armLinuxVMControl() async -> Bool {
        guard isRunning, vmStore.vm.isRunning,
              let obj = await postJSON("/api/v1/vm/control", body: [:]),
              let token = obj["token"] as? String, !token.isEmpty else { return false }
        let ttl = (obj["expires_in"] as? NSNumber)?.doubleValue ?? 120
        vmStore.armControl(token: token, ttlSeconds: ttl)
        return true
    }

    func sendLinuxVMInput(action: String, args: [String: Any] = [:]) async {
        guard isRunning, let token = vmStore.controlToken, !token.isEmpty else { return }
        var body: [String: Any] = ["token": token, "action": action]
        for (key, value) in args { body[key] = value }
        if let obj = await postJSON("/api/v1/vm/input", body: body), obj["ok"] as? Bool == true {
            // Coalesce rapid clicks/scrolls into a single screen fetch.
            screenDebounceTask?.cancel()
            screenDebounceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(280))
                guard let self, !Task.isCancelled else { return }
                await self.refreshLinuxVMScreen(force: true)
            }
        } else {
            vmStore.disarmControl()
            flashToast("Control session expired")
        }
    }

    func setVMMemoryMB(_ mb: Int) {
        let clamped = min(max(mb, 512), 16_384)
        guard clamped != vmStore.memoryMB else { return }
        vmStore.memoryMB = clamped
        UserDefaults.standard.set(clamped, forKey: "vzrmcp.vm.memoryMB")
        let label = vmStore.memoryLabel(clamped)
        guard isRunning else {
            flashToast("VM RAM set to \(label)")
            return
        }
        if vmStore.vm.isBuilding {
            flashToast("VM RAM set to \(label) — applies on next VM start")
            return
        }
        scheduleBridgeRestart(reason: "VM RAM updated to \(label)", restartVMIfRunning: true)
    }

    func refreshContainerVMs() async {
        guard !vmStore.containerRefreshInFlight else { return }
        vmStore.containerRefreshInFlight = true
        defer { vmStore.containerRefreshInFlight = false }

        let listed = await Task.detached(priority: .utility) { ContainerVMCLI.listEntries() }.value
        var merged = listed
        if isRunning {
            let managed = vmStore.vm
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
        if vmStore.containerVMs != merged {
            vmStore.containerVMs = merged
        }
    }

    func toggleContainerVM(_ vm: LinuxVMEntry) async {
        guard vmStore.toggleInFlight == nil, !vm.isBusy else { return }
        vmStore.toggleInFlight = vm.id
        defer { vmStore.toggleInFlight = nil }

        if vm.id == "vzrmcp-linux-vm" {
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
                flashToast("VM \(action) failed: \(detail)")
            }
        }
        await refreshContainerVMs()
        if isRunning { await refreshLinuxVM() }
    }

    func revealLinuxVMWorkspace() {
        let path = vmStore.vm.workspaceHost
        guard !path.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    private func applyLinuxVMPayload(_ obj: [String: Any]) {
        if let runtime = obj["runtime"] as? [String: Any] {
            let avail = runtime["available"] as? Bool ?? false
            let img = runtime["image_present"] as? Bool ?? false
            if vmStore.containerAvailable != avail { vmStore.containerAvailable = avail }
            if vmStore.imagePresent != img { vmStore.imagePresent = img }
        }
        guard let m = obj["machine"] as? [String: Any] else { return }
        var vm = LinuxVM()
        vm.state = m["state"] as? String ?? "not_created"
        vm.detail = m["detail"] as? String ?? ""
        vm.buildLogTail = m["build_log_tail"] as? String ?? ""
        vm.os = m["os"] as? String ?? vm.os
        vm.runtime = m["runtime"] as? String ?? vm.runtime
        vm.cpus = m["cpus"] as? Int ?? vm.cpus
        vm.memoryMB = m["memory_mb"] as? Int ?? vm.memoryMB
        vm.browser = m["browser"] as? String ?? vm.browser
        vm.browserReady = m["browser_ready"] as? Bool ?? false
        vm.browserBusy = m["browser_busy"] as? Bool ?? false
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
        let wasRunning = vmStore.vm.isRunning
        if wasRunning && !vm.isRunning {
            vmStore.screenImage = nil
            vmStore.screenETag = nil
            vmStore.screenRevSeen = -1
            vmStore.disarmControl()
        }
        if vmStore.vm != vm {
            vmStore.vm = vm
        }
    }

    // MARK: Ephemeral QR Pairing & Paired Clients

    func startPairingSession(ttlSecs: Int = 180) async {
        guard isRunning else { return }
        guard let obj = await postJSON("/api/v1/pairing/session", body: ["ttl_secs": ttlSecs]),
              let raw = obj["session"] as? [String: Any],
              let parsed = parsePairingSession(raw) else {
            return
        }
        pairing.activeSession = parsed
        pairing.nowTick = Date()
        reconcilePairingCountdown()
    }

    func cancelPairingSession() async {
        guard isRunning else { return }
        _ = await sendJSON("/api/v1/pairing/session", method: "DELETE", body: nil)
        pairing.activeSession = nil
        reconcilePairingCountdown()
    }

    func refreshPairing() async {
        guard isRunning else { return }
        if let obj = await getJSON("/api/v1/pairing/requests") {
            if let rawSess = obj["active_session"] as? [String: Any],
               let parsed = parsePairingSession(rawSess) {
                pairing.activeSession = parsed
            } else {
                pairing.activeSession = nil
            }
            let rawPending = obj["pending"] as? [[String: Any]] ?? []
            let parsedPending = rawPending.compactMap(parsePendingPairingRequest)
            let previousIDs = pairing.seenRequestIDs
            let newIDs = Set(parsedPending.map(\.id))
            pairing.pendingRequests = parsedPending
            pairing.seenRequestIDs = newIDs

            if let active = pairing.activePromptRequest, !newIDs.contains(active.id) {
                pairing.activePromptRequest = parsedPending.first
            }

            let arrivals = parsedPending.filter { !previousIDs.contains($0.id) }
            if let newest = arrivals.first {
                pairing.activePromptRequest = newest
                if !NSApp.isActive {
                    NSApp.requestUserAttention(.criticalRequest)
                }
                ApprovalNotifier.shared.notifyPairingRequests(
                    parsedPending,
                    appIsActive: NSApp.isActive && isMainWindowVisible
                )
            }
            reconcilePairingCountdown()
        }

        if let clientsObj = await getJSON("/api/v1/clients"),
           let rawClients = clientsObj["clients"] as? [[String: Any]] {
            pairing.pairedClients = rawClients.compactMap(parsePairedClient)
        }
    }

    func decidePairing(requestID: String, approve: Bool, allowedPacks: [String]) async {
        guard isRunning else { return }
        let body: [String: Any] = [
            "request_id": requestID,
            "approve": approve,
            "allowed_packs": allowedPacks,
        ]
        guard let obj = await postJSON("/api/v1/pairing/decide", body: body) else { return }
        if let err = obj["error"] as? String {
            flashToast(err)
            return
        }
        if pairing.activePromptRequest?.id == requestID {
            pairing.activePromptRequest = nil
        }
        let clientName = (obj["client"] as? [String: Any])?["name"] as? String ?? "Device"
        activity.record(
            kind: .policy,
            symbol: approve ? "checkmark.shield.fill" : "xmark.shield.fill",
            title: approve ? "Paired \(clientName)" : "Rejected pairing request",
            detail: approve ? allowedPacks.joined(separator: " · ") : requestID,
            outcome: approve ? .approved : .rejected
        )
        flashToast(approve ? "Paired \(clientName)" : "Pairing rejected")
        await refreshPairing()
    }

    func createManualClient(name: String, allowedPacks: [String]) async -> (client: PairedClientInfo, token: String)? {
        guard isRunning else { return nil }
        guard let obj = await postJSON("/api/v1/clients/create", body: [
            "name": name,
            "allowed_packs": allowedPacks,
        ]),
              obj["ok"] as? Bool == true,
              let rawClient = obj["client"] as? [String: Any],
              let client = parsePairedClient(rawClient),
              let token = obj["token"] as? String else {
            return nil
        }
        activity.record(kind: .system, symbol: "key.fill", title: "Created token for \(client.name)", detail: client.packsSummary)
        await refreshPairing()
        return (client, token)
    }

    func updateClientPacks(id: String, name: String, allowedPacks: [String]) async -> Bool {
        guard isRunning else { return false }
        guard let obj = await postJSON("/api/v1/clients/packs", body: [
            "client_id": id,
            "allowed_packs": allowedPacks,
        ]) else { return false }
        if let err = obj["error"] as? String {
            flashToast(err)
            return false
        }
        activity.record(
            kind: .policy,
            symbol: "slider.horizontal.3",
            title: "Updated packs for \(name)",
            detail: allowedPacks.joined(separator: " · "),
            outcome: .approved
        )
        flashToast("Updated packs for \(name)")
        await refreshPairing()
        return true
    }

    func revokeClient(id: String, name: String) async {
        guard isRunning else { return }
        _ = await postJSON("/api/v1/clients/revoke", body: ["client_id": id])
        activity.record(kind: .policy, symbol: "trash.fill", title: "Revoked \(name)", detail: id, outcome: .rejected)
        flashToast("Revoked \(name)")
        await refreshPairing()
    }

    func revokeAllClients() async {
        guard isRunning else { return }
        let obj = await postJSON("/api/v1/clients/revoke_all", body: [:])
        let count = (obj?["revoked_count"] as? NSNumber)?.intValue ?? 0
        activity.record(kind: .policy, symbol: "trash.fill", title: "Revoked all paired devices", detail: "\(count) removed", outcome: .rejected)
        flashToast("All paired devices revoked")
        await refreshPairing()
    }

    private func parsePairingSession(_ raw: [String: Any]) -> PairingSessionInfo? {
        guard let pairID = raw["pair_id"] as? String,
              let secret = raw["pair_secret"] as? String,
              let code = raw["code"] as? String,
              let expSecs = (raw["expires_at"] as? NSNumber)?.doubleValue else { return nil }
        return PairingSessionInfo(
            pairID: pairID,
            pairSecret: secret,
            code: code,
            expiresAt: Date(timeIntervalSince1970: expSecs),
            claimed: (raw["claimed"] as? Bool) ?? false
        )
    }

    private func parsePendingPairingRequest(_ raw: [String: Any]) -> PendingPairingRequest? {
        guard let id = raw["request_id"] as? String,
              let code = raw["verification_code"] as? String else { return nil }
        let expSecs = (raw["expires_at"] as? NSNumber)?.doubleValue ?? Date().addingTimeInterval(120).timeIntervalSince1970
        return PendingPairingRequest(
            id: id,
            clientName: raw["client_name"] as? String ?? "iOS AI Agent",
            deviceModel: raw["device_model"] as? String ?? "",
            appBundleID: raw["app_bundle_id"] as? String ?? "",
            peerIP: raw["peer_ip"] as? String ?? "",
            verificationCode: code,
            legacyMode: (raw["legacy_mode"] as? Bool) ?? false,
            expiresAt: Date(timeIntervalSince1970: expSecs)
        )
    }

    private func parsePairedClient(_ raw: [String: Any]) -> PairedClientInfo? {
        guard let id = raw["client_id"] as? String,
              let name = raw["name"] as? String else { return nil }
        let pairedSecs = (raw["paired_at"] as? NSNumber)?.doubleValue ?? 0
        let lastSecs = (raw["last_seen_at"] as? NSNumber)?.doubleValue ?? 0
        return PairedClientInfo(
            id: id,
            name: name,
            deviceModel: raw["device_model"] as? String ?? "",
            appBundleID: raw["app_bundle_id"] as? String ?? "",
            tokenPrefix: raw["token_prefix"] as? String ?? "vzc_…",
            allowedPacks: raw["allowed_packs"] as? [String] ?? [],
            pairedFromIP: raw["paired_from_ip"] as? String ?? "",
            pairedAt: Date(timeIntervalSince1970: pairedSecs),
            lastSeenAt: lastSecs > 0 ? Date(timeIntervalSince1970: lastSecs) : nil,
            lastSeenIP: raw["last_seen_ip"] as? String ?? ""
        )
    }

    private func getJSON(_ path: String) async -> [String: Any]? {
        await sendJSON(path, method: "GET", body: nil)
    }

    private func postJSON(_ path: String, body: [String: Any]) async -> [String: Any]? {
        await sendJSON(path, method: "POST", body: body)
    }

    private func sendJSON(_ path: String, method: String, body: [String: Any]?) async -> [String: Any]? {
        guard isRunning, let url = URL(string: "\(baseURL)\(path)") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        guard let (data, _) = try? await apiSession.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    // MARK: Utilities

    func copy(_ text: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        flashToast("\(label) copied")
    }

    func flashToast(_ message: String) {
        toastTask?.cancel()
        withAnimation(.easeOut(duration: 0.18)) {
            toast = message
        }
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            guard let self, !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                if self.toast == message { self.toast = nil }
            }
        }
    }

    func resolvePhonedBinary() -> URL? {
        if let bundled = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("phoned"),
           FileManager.default.isExecutableFile(atPath: bundled.path) {
            return bundled
        }
        if let envBin = ProcessInfo.processInfo.environment["VZRMCP_PHONED_BIN"],
           FileManager.default.isExecutableFile(atPath: envBin) {
            return URL(fileURLWithPath: envBin)
        }
        let cwdRel = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("target/release/phoned")
        if FileManager.default.isExecutableFile(atPath: cwdRel.path) {
            return cwdRel
        }
        return nil
    }

    private static func makeToken() -> String {
        SecureTokenStore.makeCSPRNGToken()
    }

    private static func detectLocalIP() -> String {
        var address = "127.0.0.1"
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return address }
        defer { freeifaddrs(ifaddr) }

        for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let interface = ptr.pointee
            guard interface.ifa_addr.pointee.sa_family == UInt8(AF_INET) else { continue }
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
        return address
    }
}

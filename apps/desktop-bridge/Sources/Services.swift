import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import Security
import UserNotifications

// MARK: - Cached QR Code Renderer (Shared CIContext, Never Recomputed in View.body)

@MainActor
final class QRCodeCache {
    static let shared = QRCodeCache()

    private let context = CIContext(options: [.useSoftwareRenderer: false])
    private var lastPayload: String = ""
    private var lastImage: NSImage?

    func image(for payload: String) -> NSImage? {
        if payload == lastPayload, let cached = lastImage {
            return cached
        }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        let img = NSImage(cgImage: cgImage, size: NSSize(width: 164, height: 164))
        lastPayload = payload
        lastImage = img
        return img
    }
}

// MARK: - Native MJPEG Stream Client (Background JPEG Decoding)

final class MJPEGStreamClient: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var buffer = Data()
    private var isStopped = false
    private let onFrame: @Sendable (NSImage) -> Void
    private let onError: @Sendable (String) -> Void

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

    func start(url: URL, bearerToken: String? = nil) {
        stop()
        lock.lock()
        isStopped = false
        buffer.removeAll(keepingCapacity: true)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60 * 60 * 24
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        let sess = URLSession(configuration: config, delegate: self, delegateQueue: q)
        var req = URLRequest(url: url)
        if let bearerToken, !bearerToken.isEmpty {
            req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        let t = sess.dataTask(with: req)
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
        if buffer.count > 4 * 1024 * 1024 {
            buffer.removeAll(keepingCapacity: true)
            lock.unlock()
            return
        }

        var latestJPEG: Data?
        while true {
            guard let startRange = buffer.range(of: Self.jpegSOI) else { break }
            let searchRange = startRange.upperBound..<buffer.endIndex
            guard let endRange = buffer.range(of: Self.jpegEOI, in: searchRange) else { break }
            latestJPEG = buffer.subdata(in: startRange.lowerBound..<endRange.upperBound)
            buffer.removeSubrange(buffer.startIndex..<endRange.upperBound)
        }
        lock.unlock()

        // Decode JPEG on the background delegate queue rather than MainActor.
        if let jpeg = latestJPEG, let img = decodeImageSync(data: jpeg) {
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

/// Decodes JPEG/PNG bytes into a rasterized `NSImage` off the main thread.
func decodeImageSync(data: Data) -> NSImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        return NSImage(data: data)
    }
    return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
}

// MARK: - Zero-Polling SSE Push Client (/api/v1/events)

final class SSEEventClient: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var buffer = Data()
    private var isStopped = false
    private let onTopic: @Sendable (String) -> Void
    private let onDisconnect: @Sendable () -> Void

    init(
        onTopic: @escaping @Sendable (String) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) {
        self.onTopic = onTopic
        self.onDisconnect = onDisconnect
        super.init()
    }

    func start(url: URL, bearerToken: String? = nil) {
        stop()
        lock.lock()
        isStopped = false
        buffer.removeAll(keepingCapacity: true)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 60 * 60 * 24
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .utility
        let sess = URLSession(configuration: config, delegate: self, delegateQueue: q)
        var req = URLRequest(url: url)
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let bearerToken, !bearerToken.isEmpty {
            req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        let t = sess.dataTask(with: req)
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
        if buffer.count > 256 * 1024 {
            buffer.removeAll(keepingCapacity: true)
            lock.unlock()
            return
        }
        let sep = Data("\n\n".utf8)
        var topics: [String] = []
        while let range = buffer.range(of: sep) {
            let chunk = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
            buffer.removeSubrange(buffer.startIndex..<range.upperBound)
            if let text = String(data: chunk, encoding: .utf8) {
                for line in text.split(separator: "\n") {
                    if line.hasPrefix("event:") {
                        let topic = line.dropFirst("event:".count).trimmingCharacters(in: .whitespaces)
                        if !topic.isEmpty { topics.append(topic) }
                    }
                }
            }
        }
        lock.unlock()
        for topic in topics {
            onTopic(topic)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let stopped = isStopped
        lock.unlock()
        if stopped { return }
        if let err = error as NSError?, err.code == NSURLErrorCancelled { return }
        onDisconnect()
    }
}

// MARK: - Apple Container CLI Helper (On-Demand Only, Never Unthrottled Polling)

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
        let errText = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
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

// MARK: - Local User Notifications for Background Guard Approvals

@MainActor
final class ApprovalNotifier {
    static let shared = ApprovalNotifier()
    private var requested = false
    private var notifiedIDs: Set<String> = []
    private var notifiedPairingIDs: Set<String> = []

    private var isBundledApp: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    func requestPermissionIfNeeded() {
        guard isBundledApp, !requested else { return }
        requested = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    func notifyPending(_ approvals: [PendingApproval], appIsActive: Bool) {
        let currentIDs = Set(approvals.map(\.id))
        notifiedIDs = notifiedIDs.intersection(currentIDs)
        guard isBundledApp, !appIsActive else { return }
        requestPermissionIfNeeded()
        for ticket in approvals where !notifiedIDs.contains(ticket.id) {
            notifiedIDs.insert(ticket.id)
            let content = UNMutableNotificationContent()
            content.title = "vzrmcp Approval Required (\(ticket.risk.title))"
            content.body = ticket.cleanReason
            content.sound = .default
            let req = UNNotificationRequest(identifier: "vzrmcp-\(ticket.id)", content: content, trigger: nil)
            UNUserNotificationCenter.current().add(req)
        }
    }

    func notifyPairingRequests(_ requests: [PendingPairingRequest], appIsActive: Bool) {
        let currentIDs = Set(requests.map(\.id))
        notifiedPairingIDs = notifiedPairingIDs.intersection(currentIDs)
        guard isBundledApp, !appIsActive else { return }
        requestPermissionIfNeeded()
        for item in requests where !notifiedPairingIDs.contains(item.id) {
            notifiedPairingIDs.insert(item.id)
            let content = UNMutableNotificationContent()
            content.title = "Pairing Request: \(item.clientName)"
            content.body = "Confirm code \(item.formattedCode) in vzrmcp to pair \(item.peerIP)."
            content.sound = .default
            let req = UNNotificationRequest(identifier: "vzrmcp-pair-\(item.id)", content: content, trigger: nil)
            UNUserNotificationCenter.current().add(req)
        }
    }
}

// MARK: - Private 0600 Admin Token Store (CSPRNG, Replaces Plaintext UserDefaults)

enum SecureTokenStore {
    private static var supportDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/vzrmcp", isDirectory: true)
    }

    private static var tokenURL: URL {
        supportDir.appendingPathComponent(".admin_token", isDirectory: false)
    }

    static func makeCSPRNGToken(prefix: String = "vz_") -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            fatalError("SecRandomCopyBytes failed: \(status)")
        }
        let b64 = Data(bytes)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "\(prefix)\(b64)"
    }

    static func loadOrCreate() -> String {
        if let existing = try? String(contentsOf: tokenURL, encoding: .utf8) {
            let trimmed = existing.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count >= 24 {
                enforcePrivatePermissions()
                // Remove legacy plaintext UserDefaults copy if still present.
                UserDefaults.standard.removeObject(forKey: "vzrmcp.bridge.token")
                return trimmed
            }
        }
        // Generate a fresh 256-bit admin token (legacy static QR tokens are intentionally retired).
        UserDefaults.standard.removeObject(forKey: "vzrmcp.bridge.token")
        let fresh = makeCSPRNGToken()
        save(fresh)
        return fresh
    }

    static func save(_ token: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: supportDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: supportDir.path)
        let tmp = tokenURL.appendingPathExtension("tmp")
        let data = Data(token.utf8)
        fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600])
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
        if fm.fileExists(atPath: tokenURL.path) {
            try? fm.removeItem(at: tokenURL)
        }
        try? fm.moveItem(at: tmp, to: tokenURL)
        enforcePrivatePermissions()
    }

    private static func enforcePrivatePermissions() {
        let fm = FileManager.default
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: supportDir.path)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenURL.path)
    }
}

// MARK: - Bonjour / mDNS Service Advertiser (_mcp._tcp)

enum BonjourState: Equatable {
    case off
    case starting
    case advertising
    case failed(String)

    var isAdvertising: Bool {
        if case .advertising = self { return true }
        return false
    }
}

@MainActor
final class BonjourAdvertiser: NSObject, NetServiceDelegate {
    private var service: NetService?
    private var currentPort: Int = 7740
    private var currentPacks: [String] = []
    var onStateChanged: ((BonjourState) -> Void)?

    private(set) var state: BonjourState = .off {
        didSet {
            if oldValue != state {
                onStateChanged?(state)
            }
        }
    }

    var isAdvertising: Bool { state.isAdvertising }

    func start(port: Int, packs: [String]) {
        if service != nil, currentPort == port {
            updatePacks(packs)
            return
        }
        stop()
        currentPort = port
        currentPacks = packs
        let hostName = Host.current().localizedName ?? "Mac"
        let svcName = "vzrmcp (\(hostName))"
        let svc = NetService(domain: "", type: "_mcp._tcp.", name: svcName, port: Int32(port))
        svc.delegate = self
        svc.setTXTRecord(Self.makeTXTRecord(packs: packs))
        svc.schedule(in: .main, forMode: .common)
        state = .starting
        svc.publish()
        service = svc
    }

    func updatePacks(_ packs: [String]) {
        currentPacks = packs
        service?.setTXTRecord(Self.makeTXTRecord(packs: packs))
    }

    func stop() {
        if let svc = service {
            svc.stop()
            svc.delegate = nil
            service = nil
        }
        state = .off
    }

    private static func makeTXTRecord(packs: [String]) -> Data {
        let dict: [String: Data] = [
            "path": Data("/mcp".utf8),
            "version": Data("1.0.0".utf8),
            "app": Data("vzrmcp".utf8),
            "proto": Data("streamable-http".utf8),
            "packs": Data(packs.joined(separator: ",").utf8),
        ]
        return NetService.data(fromTXTRecord: dict)
    }

    nonisolated func netServiceDidPublish(_ sender: NetService) {
        Task { @MainActor [weak self] in
            self?.state = .advertising
        }
    }

    nonisolated func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        let code = errorDict[NetService.errorCode]?.intValue ?? -1
        Task { @MainActor [weak self] in
            self?.state = .failed("Check Local Network permission in System Settings (code \(code)).")
        }
    }

    nonisolated func netServiceDidStop(_ sender: NetService) {
        Task { @MainActor [weak self] in
            if self?.state != .off {
                self?.state = .off
            }
        }
    }
}

import AppKit
import Foundation
import SwiftUI

// MARK: - Navigation

enum SidebarSection: String, CaseIterable, Identifiable, Hashable {
    case tools
    case overview
    case phone
    case approvals
    case connect
    case activity

    var id: String { rawValue }

    var title: String {
        switch self {
        case .tools: return "Tools"
        case .overview: return "Linux VM"
        case .phone: return "Phone"
        case .approvals: return "Approvals"
        case .connect: return "Connect"
        case .activity: return "Activity"
        }
    }

    var symbol: String {
        switch self {
        case .tools: return "wrench.and.screwdriver"
        case .overview: return "cpu"
        case .phone: return "iphone.gen3"
        case .approvals: return "checkmark.shield"
        case .connect: return "qrcode"
        case .activity: return "list.bullet.rectangle"
        }
    }

    var shortcutKey: KeyEquivalent {
        switch self {
        case .tools: return "1"
        case .overview: return "2"
        case .phone: return "3"
        case .approvals: return "4"
        case .connect: return "5"
        case .activity: return "6"
        }
    }
}

// MARK: - Modular Tool Packs

struct ToolPackInfo: Identifiable, Equatable, Hashable {
    let id: String
    let name: String
    let description: String
    var enabled: Bool
    let toolCount: Int
    let estimatedTokens: Int
    let tools: [String]

    var symbol: String {
        switch id {
        case "web": return "globe"
        case "mac_workspace": return "folder"
        case "linux_vm": return "cpu"
        case "phone": return "iphone.gen3"
        case "memory": return "brain.head.profile"
        case "dev_git": return "chevron.left.forwardslash.chevron.right"
        case "apple_pim": return "calendar"
        case "mac_media": return "play.rectangle"
        default: return "wrench.and.screwdriver"
        }
    }
}

// MARK: - Devices & Observation

struct DiscoveredDevice: Identifiable, Equatable, Hashable {
    let id: String
    let name: String
    let transport: String
    let osVersion: String
    let connected: Bool

    var symbol: String {
        switch transport {
        case "coredevice": return "iphone"
        case "macos_continuity_mirror": return "macbook.and.iphone"
        case "simctl": return "apps.iphone"
        default: return "sparkles"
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
        let keywords = ["pay", "buy", "delete", "transfer", "checkout", "erase", "remove", "ödeme", "satın", "sil"]
        return keywords.contains { lower.contains($0) }
    }
}

struct TapRipple: Identifiable, Equatable {
    let id: UUID
    let nx: CGFloat
    let ny: CGFloat

    init(id: UUID = UUID(), nx: CGFloat, ny: CGFloat) {
        self.id = id
        self.nx = nx
        self.ny = ny
    }
}

// MARK: - Policy Firewall Approvals

enum RiskLevel: String, Equatable, CaseIterable {
    case safe
    case low
    case medium
    case high

    init(rawRisk: String) {
        let u = rawRisk.uppercased()
        if u.contains("HIGH") { self = .high }
        else if u.contains("MEDIUM") { self = .medium }
        else if u.contains("LOW") { self = .low }
        else { self = .safe }
    }

    var title: String {
        switch self {
        case .safe: return "Safe"
        case .low: return "Low Risk"
        case .medium: return "Medium Risk"
        case .high: return "High Risk"
        }
    }

    var tint: Color { status.tint }

    var summary: String {
        switch self {
        case .safe: return "Read-only observation. Nothing on the device changes."
        case .low: return "Navigation and typing — auto-allowed with frame checks."
        case .medium: return "Side effects such as sending, posting, or installing. Pauses for approval."
        case .high: return "Payments, deletions, or sensitive apps (Passwords, Settings, Wallet). Fail-closed."
        }
    }

    var approveButtonTitle: String {
        self == .high ? "Allow Once" : "Approve"
    }
}

struct PendingApproval: Identifiable, Equatable {
    let id: String
    let riskLevel: String
    let reason: String
    let expectedFrameSeq: Int

    var risk: RiskLevel { RiskLevel(rawRisk: riskLevel) }

    var cleanReason: String {
        var s = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix(".") { s.removeLast() }
        return s.replacingOccurrences(of: "com.apple.", with: "")
    }

    var shortID: String {
        id.count <= 12 ? id : "…" + String(id.suffix(10))
    }
}

// MARK: - Activity & Logs

enum ActivityKind: String, CaseIterable, Identifiable, Equatable {
    case all
    case policy
    case action
    case vm
    case system

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return "All"
        case .policy: return "Policy"
        case .action: return "Actions"
        case .vm: return "Linux VM"
        case .system: return "System"
        }
    }

    var tint: Color { status.tint }
}

enum DecisionOutcome: Equatable {
    case none
    case approved
    case rejected
    case paused
}

struct ActivityEvent: Identifiable, Equatable {
    let id: Int
    let date: Date
    let kind: ActivityKind
    let outcome: DecisionOutcome
    let symbol: String
    let title: String
    let detail: String?
}

struct LogEntry: Identifiable, Equatable {
    let id: Int
    let date: Date
    let message: String
}

// MARK: - Linux VM

struct LinuxVMCommand: Identifiable, Equatable {
    let id: String
    let at: Double
    let source: String
    let command: String
    let exitCode: Int?
    let durationMs: Int
    let timedOut: Bool
    let ok: Bool
    let output: String

    init(
        at: Double,
        source: String,
        command: String,
        exitCode: Int?,
        durationMs: Int,
        timedOut: Bool,
        ok: Bool,
        output: String
    ) {
        self.id = "\(Int((at * 1000).rounded()))-\(source)-\(command)"
        self.at = at
        self.source = source
        self.command = command
        self.exitCode = exitCode
        self.durationMs = durationMs
        self.timedOut = timedOut
        self.ok = ok
        self.output = output
    }

    var date: Date { Date(timeIntervalSince1970: at) }

    var sourceLabel: String {
        switch source {
        case "shell", "exec": return "Shell"
        case "browser": return "Browser"
        case "write_file": return "File"
        case "control": return "Control"
        default: return source.capitalized
        }
    }

    var statusLabel: String {
        if timedOut { return "Timed Out" }
        if source == "browser" { return ok ? "OK" : "Failed" }
        if let exitCode { return exitCode == 0 ? "OK" : "Exit \(exitCode)" }
        return ok ? "OK" : "Failed"
    }

    var statusTint: Color {
        if timedOut { return .orange }
        if source == "browser" { return ok ? .green : .red }
        if let exitCode { return exitCode == 0 ? .green : .red }
        return ok ? .green : .red
    }
}

struct LinuxVM: Equatable {
    var state: String = "not_created"
    var detail: String = ""
    var buildLogTail: String = ""
    var os: String = "Linux arm64 · Debian (Python 3.12)"
    var runtime: String = "Apple container"
    var cpus: Int = 2
    var memoryMB: Int = 2048
    var browser: String = "Chromium headless · Playwright"
    var browserReady: Bool = false
    var browserBusy: Bool = false
    var browserURL: String = ""
    var browserTitle: String = ""
    var screenAvailable: Bool = false
    var screenRev: Int = 0
    var workspaceHost: String = ""
    var workspacePath: String = "/workspace"
    var container: String = "vzrmcp-linux-vm"
    var history: [LinuxVMCommand] = []

    var isRunning: Bool { state == "running" }
    var isBusy: Bool { state == "building_image" || state == "starting" }
    var isBuilding: Bool { state == "building_image" }

    var stateLabel: String {
        switch state {
        case "running": return "Running"
        case "starting": return "Starting…"
        case "building_image": return "Building Image…"
        case "stopped": return "Stopped"
        case "error": return "Error"
        default: return "Not Created"
        }
    }

    var stateTint: Color { status.tint }

    var memoryLabel: String {
        memoryMB % 1024 == 0 ? "\(memoryMB / 1024) GB" : "\(memoryMB) MB"
    }

    var pageLabel: String {
        if !browserTitle.isEmpty { return browserTitle }
        if !browserURL.isEmpty && browserURL != "about:blank" { return browserURL }
        return "Blank Page"
    }
}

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
        case "running": return "Running"
        case "stopped", "not_created", "not created": return "Stopped"
        case "building_image": return "Building…"
        case "starting": return "Starting…"
        case "error": return "Error"
        default: return state.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    var specSummary: String {
        var parts = [statusText]
        if cpus > 0 { parts.append("\(cpus) CPU") }
        if memoryMB > 0 {
            let mem = memoryMB % 1024 == 0 ? "\(memoryMB / 1024) GB" : "\(memoryMB) MB"
            parts.append(mem)
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Ephemeral QR Pairing & Paired Clients

struct PairingSessionInfo: Identifiable, Equatable {
    var id: String { pairID }
    let pairID: String
    let pairSecret: String
    let code: String
    let expiresAt: Date
    let claimed: Bool

    var formattedCode: String {
        let digits = code.filter(\.isNumber)
        guard digits.count == 6 else { return code }
        let idx = digits.index(digits.startIndex, offsetBy: 3)
        return "\(digits[..<idx]) · \(digits[idx...])"
    }

    func remainingSeconds(at now: Date) -> Int {
        max(0, Int(expiresAt.timeIntervalSince(now).rounded(.down)))
    }

    func isExpired(at now: Date) -> Bool {
        expiresAt <= now
    }

    func formattedCountdown(at now: Date) -> String {
        let secs = remainingSeconds(at: now)
        let m = secs / 60
        let s = secs % 60
        return String(format: "%d:%02d", m, s)
    }
}

struct PendingPairingRequest: Identifiable, Equatable {
    let id: String
    let clientName: String
    let deviceModel: String
    let appBundleID: String
    let peerIP: String
    let verificationCode: String
    let legacyMode: Bool
    let expiresAt: Date

    var formattedCode: String {
        let digits = verificationCode.filter(\.isNumber)
        guard digits.count == 6 else { return verificationCode }
        let idx = digits.index(digits.startIndex, offsetBy: 3)
        return "\(digits[..<idx]) · \(digits[idx...])"
    }

    var subtitle: String {
        var parts: [String] = []
        if !deviceModel.isEmpty { parts.append(deviceModel) }
        if !peerIP.isEmpty { parts.append(peerIP) }
        if parts.isEmpty { parts.append("Local network") }
        return parts.joined(separator: " · ")
    }
}

struct PairedClientInfo: Identifiable, Equatable {
    let id: String
    let name: String
    let deviceModel: String
    let appBundleID: String
    let tokenPrefix: String
    let allowedPacks: [String]
    let pairedFromIP: String
    let pairedAt: Date
    let lastSeenAt: Date?
    let lastSeenIP: String

    var packsSummary: String {
        allowedPacks.isEmpty ? "All enabled packs" : allowedPacks.joined(separator: " · ")
    }
}

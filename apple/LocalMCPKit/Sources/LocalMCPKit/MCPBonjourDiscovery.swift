import Foundation
import Observation

/// Zero-config Bonjour browser for `_mcp._tcp.` servers on the local Wi-Fi network.
///
/// Requires `NSLocalNetworkUsageDescription` and `NSBonjourServices` (`_mcp._tcp`) in
/// your iOS app's `Info.plist`. 100% App-Store-safe.
@MainActor
@Observable
public final class MCPBonjourDiscovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    public private(set) var discoveredServers: [MCPServerEndpoint] = []
    public private(set) var isSearching: Bool = false
    public private(set) var lastError: String?

    @ObservationIgnored private let browser = NetServiceBrowser()
    @ObservationIgnored private var resolving: [NetService] = []
    @ObservationIgnored private var servicesByKey: [String: MCPServerEndpoint] = [:]

    public override init() {
        super.init()
        browser.delegate = self
    }

    public func start(serviceType: String = "_mcp._tcp.") {
        stop()
        lastError = nil
        servicesByKey.removeAll()
        discoveredServers = []
        isSearching = true
        browser.searchForServices(ofType: serviceType, inDomain: "local.")
    }

    public func stop() {
        browser.stop()
        for svc in resolving {
            svc.stop()
            svc.delegate = nil
        }
        resolving.removeAll()
        isSearching = false
    }

    private func serviceKey(_ service: NetService) -> String {
        "\(service.name)|\(service.type)|\(service.domain)"
    }

    private func handleFound(_ service: NetService) {
        if !resolving.contains(where: { serviceKey($0) == serviceKey(service) }) {
            service.delegate = self
            resolving.append(service)
            service.resolve(withTimeout: 8.0)
        }
    }

    private func handleRemoved(_ service: NetService) {
        let key = serviceKey(service)
        servicesByKey.removeValue(forKey: key)
        resolving.removeAll { serviceKey($0) == key }
        publishSorted()
    }

    private func handleResolved(_ service: NetService) {
        guard let hostRaw = service.hostName, service.port > 0 else { return }
        let host = hostRaw.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !host.isEmpty else { return }

        let txt = service.txtRecordData().map { NetService.dictionary(fromTXTRecord: $0) } ?? [:]
        func txtString(_ key: String) -> String? {
            txt[key].flatMap { String(data: $0, encoding: .utf8) }
        }

        let pathRaw = txtString("path") ?? "/mcp"
        let normalizedPath = pathRaw.hasPrefix("/") ? pathRaw : "/\(pathRaw)"
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = host
        comps.port = service.port
        comps.path = normalizedPath
        guard let url = comps.url else { return }

        let packs = txtString("packs")?
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty } ?? []

        let endpoint = MCPServerEndpoint(
            id: serviceKey(service),
            name: service.name,
            url: url,
            version: txtString("version"),
            appName: txtString("app"),
            packs: packs
        )
        servicesByKey[serviceKey(service)] = endpoint
        publishSorted()
    }

    private func publishSorted() {
        discoveredServers = servicesByKey.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    // MARK: - NetServiceBrowserDelegate

    public nonisolated func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didFind service: NetService,
        moreComing: Bool
    ) {
        nonisolated(unsafe) let svc = service
        Task { @MainActor [weak self] in
            self?.handleFound(svc)
        }
    }

    public nonisolated func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didRemove service: NetService,
        moreComing: Bool
    ) {
        nonisolated(unsafe) let svc = service
        Task { @MainActor [weak self] in
            self?.handleRemoved(svc)
        }
    }

    public nonisolated func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didNotSearch errorDict: [String: NSNumber]
    ) {
        Task { @MainActor [weak self] in
            self?.isSearching = false
            self?.lastError = "Bonjour search failed (\(errorDict))."
        }
    }

    // MARK: - NetServiceDelegate

    public nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        nonisolated(unsafe) let svc = sender
        Task { @MainActor [weak self] in
            self?.handleResolved(svc)
        }
    }

    public nonisolated func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        nonisolated(unsafe) let svc = sender
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.resolving.removeAll { self.serviceKey($0) == self.serviceKey(svc) }
        }
    }
}

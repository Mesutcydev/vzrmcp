import Foundation

/// App-Store-safe Streamable HTTP MCP client (`2025-11-25` / `2025-06-18`) for iOS 18+ and macOS 15+.
public actor LocalMCPClient {
    public let endpoint: MCPServerEndpoint
    public let bearerToken: String?
    public let clientName: String
    public let clientVersion: String

    private let session: URLSession
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private var nextID: Int = 1
    private var sessionID: String?
    private var negotiatedProtocolVersion: String = "2025-11-25"
    private(set) public var serverInfo: MCPServerInfo?

    public init(
        endpoint: MCPServerEndpoint,
        bearerToken: String? = nil,
        clientName: String = "LocalMCPKit",
        clientVersion: String = "1.0.0",
        sessionConfiguration: URLSessionConfiguration = .ephemeral
    ) {
        self.endpoint = endpoint
        self.bearerToken = bearerToken?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.clientName = clientName
        self.clientVersion = clientVersion
        sessionConfiguration.requestCachePolicy = .reloadIgnoringLocalCacheData
        sessionConfiguration.urlCache = nil
        if sessionConfiguration.timeoutIntervalForRequest <= 0 {
            sessionConfiguration.timeoutIntervalForRequest = 30
        }
        self.session = URLSession(configuration: sessionConfiguration)
    }

    public init(
        pairing: MCPPairingPayload,
        clientName: String = "LocalMCPKit",
        clientVersion: String = "1.0.0",
        sessionConfiguration: URLSessionConfiguration = .ephemeral
    ) {
        self.init(
            endpoint: pairing.endpoint,
            bearerToken: pairing.bearerToken,
            clientName: clientName,
            clientVersion: clientVersion,
            sessionConfiguration: sessionConfiguration
        )
    }

    // MARK: - Handshake

    @discardableResult
    public func connect(preferredProtocolVersion: String = "2025-11-25") async throws -> MCPServerInfo {
        let params: [String: MCPJSONValue] = [
            "protocolVersion": .string(preferredProtocolVersion),
            "capabilities": .object([:]),
            "clientInfo": [
                "name": .string(clientName),
                "version": .string(clientVersion),
            ],
        ]
        let result = try await sendRequest(method: "initialize", params: params)
        let protocolVersion = result["protocolVersion"]?.stringValue ?? preferredProtocolVersion
        let infoObj = result["serverInfo"]
        let info = MCPServerInfo(
            name: infoObj?["name"]?.stringValue ?? endpoint.name,
            version: infoObj?["version"]?.stringValue ?? "unknown",
            protocolVersion: protocolVersion
        )
        negotiatedProtocolVersion = protocolVersion
        serverInfo = info

        try? await sendNotification(method: "notifications/initialized")
        return info
    }

    public func ping() async throws {
        _ = try await sendRequest(method: "ping", params: nil)
    }

    // MARK: - Tools, Prompts & Resources

    public func listTools() async throws -> [MCPTool] {
        let result = try await sendRequest(method: "tools/list", params: nil)
        guard let toolsVal = result["tools"] else { return [] }
        return try decodeValue([MCPTool].self, from: toolsVal)
    }

    public func callTool(
        name: String,
        arguments: [String: MCPJSONValue] = [:]
    ) async throws -> MCPToolCallResult {
        let params: [String: MCPJSONValue] = [
            "name": .string(name),
            "arguments": .object(arguments),
        ]
        let result = try await sendRequest(method: "tools/call", params: params)
        let isError = result["isError"]?.boolValue ?? false
        let content: [MCPToolContent]
        if let rawContent = result["content"] {
            content = try decodeValue([MCPToolContent].self, from: rawContent)
        } else {
            content = []
        }
        return MCPToolCallResult(
            isError: isError,
            content: content,
            structuredContent: result["structuredContent"]
        )
    }

    public func listPrompts() async throws -> [MCPPrompt] {
        let result = try await sendRequest(method: "prompts/list", params: nil)
        guard let val = result["prompts"] else { return [] }
        return try decodeValue([MCPPrompt].self, from: val)
    }

    public func listResources() async throws -> [MCPResource] {
        let result = try await sendRequest(method: "resources/list", params: nil)
        guard let val = result["resources"] else { return [] }
        return try decodeValue([MCPResource].self, from: val)
    }

    // MARK: - vzrmcp Companion Endpoints

    /// Fetches unauthenticated capability metadata from `/api/v1/discovery`.
    public func fetchDiscovery() async throws -> MCPDiscoveryMetadata {
        let url = endpoint.baseURL.appendingPathComponent("api/v1/discovery")
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        let (data, response) = try await session.data(for: req)
        try validateHTTP(response, data: data)
        do {
            return try decoder.decode(MCPDiscoveryMetadata.self, from: data)
        } catch {
            throw MCPClientError.decodingFailed(error.localizedDescription)
        }
    }

    /// Lists pending Policy Firewall approvals from `/api/v1/approvals`.
    public func fetchPendingApprovals() async throws -> [MCPPendingApproval] {
        let url = endpoint.baseURL.appendingPathComponent("api/v1/approvals")
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        applyAuth(to: &req)
        let (data, response) = try await session.data(for: req)
        try validateHTTP(response, data: data)
        struct Payload: Decodable { let pending: [MCPPendingApproval] }
        do {
            return try decoder.decode(Payload.self, from: data).pending
        } catch {
            throw MCPClientError.decodingFailed(error.localizedDescription)
        }
    }

    // MARK: - JSON-RPC Transport

    private func sendRequest(
        method: String,
        params: [String: MCPJSONValue]?
    ) async throws -> MCPJSONValue {
        let id = nextID
        nextID += 1

        var body: [String: MCPJSONValue] = [
            "jsonrpc": "2.0",
            "id": .integer(Int64(id)),
            "method": .string(method),
        ]
        if let params {
            body["params"] = .object(params)
        }

        let (data, _) = try await postJSON(body)
        let decoded: [String: MCPJSONValue]
        do {
            decoded = try decoder.decode([String: MCPJSONValue].self, from: data)
        } catch {
            throw MCPClientError.decodingFailed(error.localizedDescription)
        }

        if let err = decoded["error"] {
            let code = err["code"]?.intValue ?? -1
            let message = err["message"]?.stringValue ?? "Unknown RPC error"
            throw MCPClientError.rpcError(code: code, message: message)
        }
        return decoded["result"] ?? .object([:])
    }

    private func sendNotification(method: String) async throws {
        let body: [String: MCPJSONValue] = [
            "jsonrpc": "2.0",
            "method": .string(method),
        ]
        _ = try await postJSON(body)
    }

    private func postJSON(_ payload: [String: MCPJSONValue]) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: endpoint.url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue(negotiatedProtocolVersion, forHTTPHeaderField: "Mcp-Protocol-Version")
        if let sessionID {
            req.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        }
        applyAuth(to: &req)
        req.httpBody = try encoder.encode(payload)

        let (data, response) = try await session.data(for: req)
        let http = try validateHTTP(response, data: data)
        if let sid = http.value(forHTTPHeaderField: "Mcp-Session-Id"), !sid.isEmpty {
            sessionID = sid
        }
        return (data, http)
    }

    private func applyAuth(to req: inout URLRequest) {
        if let bearerToken {
            req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
    }

    @discardableResult
    private func validateHTTP(_ response: URLResponse, data: Data) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else {
            throw MCPClientError.invalidResponse
        }
        if http.statusCode == 401 {
            throw MCPClientError.unauthorized
        }
        guard (200...299).contains(http.statusCode) else {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw MCPClientError.httpStatus(http.statusCode, text)
        }
        return http
    }

    private func decodeValue<T: Decodable>(_ type: T.Type, from value: MCPJSONValue) throws -> T {
        do {
            let data = try encoder.encode(value)
            return try decoder.decode(T.self, from: data)
        } catch {
            throw MCPClientError.decodingFailed(error.localizedDescription)
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

import Foundation

// MARK: - Sendable JSON Value

/// Type-safe, `Sendable`, `Codable` JSON representation used for MCP tool schemas and arguments.
public enum MCPJSONValue: Sendable, Equatable, Hashable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([MCPJSONValue])
    case object([String: MCPJSONValue])

    public var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let v) = self { return v }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .integer(let v): return Int(v)
        case .number(let v) where v.rounded() == v: return Int(v)
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .number(let v): return v
        case .integer(let v): return Double(v)
        default: return nil
        }
    }

    public var arrayValue: [MCPJSONValue]? {
        if case .array(let v) = self { return v }
        return nil
    }

    public var objectValue: [String: MCPJSONValue]? {
        if case .object(let v) = self { return v }
        return nil
    }

    public subscript(key: String) -> MCPJSONValue? {
        if case .object(let dict) = self { return dict[key] }
        return nil
    }

    public var anyValue: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .integer(let i): return i
        case .number(let d): return d
        case .string(let s): return s
        case .array(let arr): return arr.map(\.anyValue)
        case .object(let obj): return obj.mapValues(\.anyValue)
        }
    }
}

extension MCPJSONValue: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int64.self) {
            self = .integer(i)
        } else if let d = try? container.decode(Double.self) {
            self = .number(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([MCPJSONValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: MCPJSONValue].self) {
            self = .object(obj)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value."
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let b): try container.encode(b)
        case .integer(let i): try container.encode(i)
        case .number(let d): try container.encode(d)
        case .string(let s): try container.encode(s)
        case .array(let arr): try container.encode(arr)
        case .object(let obj): try container.encode(obj)
        }
    }
}

extension MCPJSONValue: ExpressibleByNilLiteral {
    public init(nilLiteral: ()) { self = .null }
}

extension MCPJSONValue: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension MCPJSONValue: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int64) { self = .integer(value) }
}

extension MCPJSONValue: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) { self = .number(value) }
}

extension MCPJSONValue: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
}

extension MCPJSONValue: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: MCPJSONValue...) { self = .array(elements) }
}

extension MCPJSONValue: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, MCPJSONValue)...) {
        var dict: [String: MCPJSONValue] = [:]
        for (k, v) in elements { dict[k] = v }
        self = .object(dict)
    }
}

// MARK: - Endpoints & Pairing

public struct MCPServerEndpoint: Identifiable, Sendable, Equatable, Hashable, Codable {
    public let id: String
    public let name: String
    public let url: URL
    public let version: String?
    public let appName: String?
    public let packs: [String]

    public init(
        id: String? = nil,
        name: String,
        url: URL,
        version: String? = nil,
        appName: String? = nil,
        packs: [String] = []
    ) {
        self.id = id ?? url.absoluteString
        self.name = name
        self.url = url
        self.version = version
        self.appName = appName
        self.packs = packs
    }

    /// Base HTTP origin used for REST companion endpoints (e.g. `/api/v1/discovery`).
    public var baseURL: URL {
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        comps?.path = ""
        comps?.query = nil
        comps?.fragment = nil
        return comps?.url ?? url
    }
}

/// Decodes either a vzrmcp QR JSON payload (`v2` with `pair_url`/`pair_id`/`code` or legacy `v1`)
/// or a pairing deep link (`vzrmcp://pair?...` / `mcp://pair?...`).
public struct MCPPairingPayload: Sendable, Equatable, Codable {
    public let name: String
    public let url: URL
    public let bearerToken: String?
    public let pairURL: URL?
    public let pairID: String?
    public let verificationCode: String?
    public let expiresAt: Date?

    public init(
        name: String,
        url: URL,
        bearerToken: String?,
        pairURL: URL? = nil,
        pairID: String? = nil,
        verificationCode: String? = nil,
        expiresAt: Date? = nil
    ) {
        self.name = name
        self.url = url
        self.bearerToken = bearerToken
        self.pairURL = pairURL
        self.pairID = pairID
        self.verificationCode = verificationCode
        self.expiresAt = expiresAt
    }

    public var requiresPairingHandshake: Bool {
        pairURL != nil && pairID != nil && bearerToken != nil
    }

    public var endpoint: MCPServerEndpoint {
        MCPServerEndpoint(name: name, url: url)
    }

    public static func parse(_ raw: String) -> MCPPairingPayload? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. JSON payload from QR code
        if trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) {
            guard let json = try? JSONDecoder().decode([String: MCPJSONValue].self, from: data),
                  let urlStr = json["url"]?.stringValue,
                  let parsedURL = URL(string: urlStr),
                  isHTTPURL(parsedURL) else {
                return nil
            }
            let name = json["name"]?.stringValue ?? parsedURL.host ?? "MCP Server"
            let token = json["token"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            let pairURL = json["pair_url"]?.stringValue.flatMap { URL(string: $0) }.flatMap { isHTTPURL($0) ? $0 : nil }
            let pairID = json["pair_id"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            let code = json["code"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            let expiresAt = json["expires_at"]?.doubleValue.map { Date(timeIntervalSince1970: $0) }
            return MCPPairingPayload(
                name: name,
                url: parsedURL,
                bearerToken: token,
                pairURL: pairURL,
                pairID: pairID,
                verificationCode: code,
                expiresAt: expiresAt
            )
        }

        // 2. Pairing deep link (vzrmcp://pair?... or mcp://pair?...)
        if let comps = URLComponents(string: trimmed),
           let scheme = comps.scheme?.lowercased(),
           scheme == "vzrmcp" || scheme == "mcp" {
            let items = comps.queryItems ?? []
            guard let urlStr = items.first(where: { $0.name == "url" })?.value,
                  let parsedURL = URL(string: urlStr),
                  isHTTPURL(parsedURL) else {
                return nil
            }
            let name = items.first(where: { $0.name == "name" })?.value ?? parsedURL.host ?? "MCP Server"
            let token = items.first(where: { $0.name == "token" })?.value.flatMap { $0.isEmpty ? nil : $0 }
            let pairURL = items.first(where: { $0.name == "pair_url" })?.value.flatMap { URL(string: $0) }.flatMap { isHTTPURL($0) ? $0 : nil }
            let pairID = items.first(where: { $0.name == "pair_id" })?.value.flatMap { $0.isEmpty ? nil : $0 }
            let code = items.first(where: { $0.name == "code" })?.value.flatMap { $0.isEmpty ? nil : $0 }
            let expiresAt = items.first(where: { $0.name == "expires_at" })?.value.flatMap { Double($0) }.map { Date(timeIntervalSince1970: $0) }
            return MCPPairingPayload(
                name: name,
                url: parsedURL,
                bearerToken: token,
                pairURL: pairURL,
                pairID: pairID,
                verificationCode: code,
                expiresAt: expiresAt
            )
        }

        // 3. Plain HTTP/HTTPS MCP URL
        if let parsedURL = URL(string: trimmed), isHTTPURL(parsedURL) {
            return MCPPairingPayload(name: parsedURL.host ?? "MCP Server", url: parsedURL, bearerToken: nil)
        }

        return nil
    }

    private static func isHTTPURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return (scheme == "http" || scheme == "https") && url.host != nil
    }
}

public struct MCPDiscoveryMetadata: Sendable, Equatable, Codable {
    public let name: String
    public let version: String
    public let mcpPath: String
    public let protocolVersions: [String]
    public let authRequired: Bool
    public let enabledPacks: [String]
    public let toolCount: Int

    enum CodingKeys: String, CodingKey {
        case name
        case version
        case mcpPath = "mcp_path"
        case protocolVersions = "protocol_versions"
        case authRequired = "auth_required"
        case enabledPacks = "enabled_packs"
        case toolCount = "tool_count"
    }
}

// MARK: - MCP Protocol Models

public struct MCPServerInfo: Sendable, Equatable, Codable {
    public let name: String
    public let version: String
    public let protocolVersion: String
}

public struct MCPToolAnnotations: Sendable, Equatable, Codable {
    public let readOnlyHint: Bool?
    public let destructiveHint: Bool?
}

public struct MCPTool: Identifiable, Sendable, Equatable, Codable {
    public var id: String { name }
    public let name: String
    public let description: String
    public let inputSchema: MCPJSONValue
    public let outputSchema: MCPJSONValue?
    public let annotations: MCPToolAnnotations?

    public init(
        name: String,
        description: String,
        inputSchema: MCPJSONValue,
        outputSchema: MCPJSONValue? = nil,
        annotations: MCPToolAnnotations? = nil
    ) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.annotations = annotations
    }

    /// Exports an OpenAI / MLX / llama.cpp-compatible function tool definition.
    public func openAIFunctionDefinition() -> [String: MCPJSONValue] {
        [
            "type": "function",
            "function": [
                "name": .string(name),
                "description": .string(description),
                "parameters": inputSchema,
            ],
        ]
    }

    /// Exports an Anthropic Messages API-compatible tool definition.
    public func anthropicToolDefinition() -> [String: MCPJSONValue] {
        [
            "name": .string(name),
            "description": .string(description),
            "input_schema": inputSchema,
        ]
    }
}

public struct MCPToolContent: Sendable, Equatable, Codable {
    public let type: String
    public let text: String?
}

public struct MCPPendingApproval: Identifiable, Sendable, Equatable, Codable {
    public var id: String { ticketId }
    public let ticketId: String
    public let riskLevel: String
    public let reason: String
    public let action: String?
    public let status: String?

    enum CodingKeys: String, CodingKey {
        case ticketId = "ticket_id"
        case riskLevel = "risk_level"
        case reason
        case action
        case status
    }
}

public struct MCPToolCallResult: Sendable, Equatable {
    public let isError: Bool
    public let content: [MCPToolContent]
    public let structuredContent: MCPJSONValue?

    public var text: String {
        content.compactMap(\.text).joined(separator: "\n")
    }

    /// Extracts a vzrmcp Policy Firewall approval ticket if the call paused waiting for human review.
    public var pendingApproval: MCPPendingApproval? {
        guard let verdict = structuredContent?["verdict"],
              verdict["decision"]?.stringValue == "require_approval",
              let ticketId = verdict["ticket_id"]?.stringValue else {
            return nil
        }
        return MCPPendingApproval(
            ticketId: ticketId,
            riskLevel: verdict["risk_level"]?.stringValue ?? "MEDIUM_RISK_ACTION",
            reason: verdict["reason"]?.stringValue ?? "Approval required in vzrmcp.",
            action: nil,
            status: "pending"
        )
    }
}

public struct MCPPrompt: Identifiable, Sendable, Equatable, Codable {
    public var id: String { name }
    public let name: String
    public let description: String?
}

public struct MCPResource: Identifiable, Sendable, Equatable, Codable {
    public var id: String { uri }
    public let uri: String
    public let name: String
    public let description: String?
    public let mimeType: String?
}

// MARK: - Errors

public enum MCPClientError: Error, LocalizedError, Sendable, Equatable {
    case invalidResponse
    case unauthorized
    case pairingRejected
    case pairingExpired
    case pairingFailed(String)
    case httpStatus(Int, String)
    case rpcError(code: Int, message: String)
    case decodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "Invalid response from MCP server."
        case .unauthorized:
            return "Unauthorized — check your Bearer token."
        case .pairingRejected:
            return "Pairing request was rejected on the Mac."
        case .pairingExpired:
            return "Pairing code expired — generate a new QR code on your Mac."
        case .pairingFailed(let detail):
            return detail
        case .httpStatus(let code, let detail):
            return "MCP server returned HTTP \(code): \(detail)"
        case .rpcError(let code, let message):
            return "MCP error (\(code)): \(message)"
        case .decodingFailed(let detail):
            return "Failed to decode MCP payload: \(detail)"
        }
    }
}

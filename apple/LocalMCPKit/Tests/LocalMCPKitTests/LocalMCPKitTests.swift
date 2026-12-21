import Foundation
import Testing
@testable import LocalMCPKit

@Suite(.serialized)
struct LocalMCPKitTests {
    @Test func pairingPayloadParsesQRJsonAndDeepLinks() {
        let qr = #"{"type":"vzrmcp_mcp","version":"1","name":"My Mac","url":"http://192.168.1.42:7740/mcp","token":"vz-abc123"}"#
        let parsedQR = MCPPairingPayload.parse(qr)
        #expect(parsedQR?.name == "My Mac")
        #expect(parsedQR?.url.absoluteString == "http://192.168.1.42:7740/mcp")
        #expect(parsedQR?.bearerToken == "vz-abc123")

        let link = "vzrmcp://pair?url=http%3A%2F%2F192.168.1.42%3A7740%2Fmcp&token=vz-xyz&name=Studio"
        let parsedLink = MCPPairingPayload.parse(link)
        #expect(parsedLink?.name == "Studio")
        #expect(parsedLink?.url.absoluteString == "http://192.168.1.42:7740/mcp")
        #expect(parsedLink?.bearerToken == "vz-xyz")

        #expect(MCPPairingPayload.parse("file:///etc/passwd") == nil)
        #expect(MCPPairingPayload.parse("not-a-url") == nil)
    }

    @Test func jsonValueRoundTripsAndExportsToolSchemas() throws {
        let schema: MCPJSONValue = [
            "type": "object",
            "properties": [
                "query": ["type": "string", "description": "Search text"],
            ],
            "required": ["query"],
        ]
        let data = try JSONEncoder().encode(schema)
        let decoded = try JSONDecoder().decode(MCPJSONValue.self, from: data)
        #expect(decoded == schema)

        let tool = MCPTool(
            name: "web_search",
            description: "Search the public web",
            inputSchema: schema
        )
        let openAI = tool.openAIFunctionDefinition()
        #expect(openAI["type"]?.stringValue == "function")
        #expect(openAI["function"]?["name"]?.stringValue == "web_search")

        let anthropic = tool.anthropicToolDefinition()
        #expect(anthropic["name"]?.stringValue == "web_search")
        #expect(anthropic["input_schema"] == schema)
    }

    @Test func clientNegotiatesListsCallsAndDetectsApprovalTickets() async throws {
        MockURLProtocol.reset()
        MockURLProtocol.handler = { request in
            let auth = request.value(forHTTPHeaderField: "Authorization")
            guard auth == "Bearer secret-tok" else {
                return (401, ["Content-Type": "application/json"], Data(#"{"error":"unauthorized"}"#.utf8))
            }

            let bodyData = readBody(request)
            let json = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
            let method = json["method"] as? String ?? ""
            let id = json["id"] as? Int ?? 0

            switch method {
            case "initialize":
                let resp = """
                {"jsonrpc":"2.0","id":\(id),"result":{"protocolVersion":"2025-11-25","serverInfo":{"name":"vzrmcp","version":"1.0.0"},"capabilities":{"tools":{}}}}
                """
                return (200, ["Content-Type": "application/json", "Mcp-Session-Id": "sess-42"], Data(resp.utf8))
            case "notifications/initialized":
                return (202, ["Mcp-Session-Id": "sess-42"], Data())
            case "tools/list":
                let resp = """
                {"jsonrpc":"2.0","id":\(id),"result":{"tools":[{"name":"mac_write_file","description":"Write file","inputSchema":{"type":"object"}}]}}
                """
                return (200, ["Content-Type": "application/json"], Data(resp.utf8))
            case "tools/call":
                #expect(request.value(forHTTPHeaderField: "Mcp-Session-Id") == "sess-42")
                let resp = """
                {"jsonrpc":"2.0","id":\(id),"result":{"isError":false,"content":[{"type":"text","text":"{}"}],"structuredContent":{"executed":false,"verdict":{"decision":"require_approval","ticket_id":"appr-000007","risk_level":"MEDIUM_RISK_ACTION","reason":"Write file"}}}}
                """
                return (200, ["Content-Type": "application/json"], Data(resp.utf8))
            default:
                return (200, ["Content-Type": "application/json"], Data(#"{"jsonrpc":"2.0","id":0,"result":{}}"#.utf8))
            }
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockURLProtocol.self]
        let endpoint = MCPServerEndpoint(name: "Test", url: URL(string: "http://127.0.0.1:7740/mcp")!)
        let client = LocalMCPClient(endpoint: endpoint, bearerToken: "secret-tok", sessionConfiguration: cfg)

        let info = try await client.connect()
        #expect(info.name == "vzrmcp")
        #expect(info.protocolVersion == "2025-11-25")

        let tools = try await client.listTools()
        #expect(tools.count == 1)
        #expect(tools.first?.name == "mac_write_file")

        let result = try await client.callTool(name: "mac_write_file", arguments: ["path": "Notes/a.md", "content": "hi"])
        #expect(result.isError == false)
        let ticket = result.pendingApproval
        #expect(ticket?.ticketId == "appr-000007")
        #expect(ticket?.riskLevel == "MEDIUM_RISK_ACTION")
    }

    @Test func clientReportsUnauthorizedErrorOn401() async {
        MockURLProtocol.reset()
        MockURLProtocol.handler = { _ in
            (401, ["Content-Type": "application/json"], Data(#"{"error":"Bearer token required"}"#.utf8))
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockURLProtocol.self]
        let endpoint = MCPServerEndpoint(name: "Test", url: URL(string: "http://127.0.0.1:7740/mcp")!)
        let client = LocalMCPClient(endpoint: endpoint, bearerToken: "wrong", sessionConfiguration: cfg)

        do {
            _ = try await client.connect()
            Issue.record("Expected unauthorized error")
        } catch let error as MCPClientError {
            #expect(error == .unauthorized)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }
}

private func readBody(_ request: URLRequest) -> Data {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count <= 0 { break }
        data.append(buffer, count: count)
    }
    return data
}

private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> (Int, [String: String], Data)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _handler: Handler?

    static var handler: Handler? {
        get { lock.withLock { _handler } }
        set { lock.withLock { _handler = newValue } }
    }

    static func reset() {
        handler = nil
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let h = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (status, headers, body) = h(request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty {
            client?.urlProtocol(self, didLoad: body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

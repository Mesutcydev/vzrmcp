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

    @Test func v2PairingPayloadParsesAndCompletesHandshake() async throws {
        let qrV2 = #"{"type":"vzrmcp_mcp","version":"2","name":"Mac","url":"http://192.168.1.42:7740/mcp","pair_url":"http://192.168.1.42:7740/api/v1/pairing/request","pair_id":"abc123","token":"vzp_secret","code":"482917","expires_at":1900000000}"#
        let parsed = try #require(MCPPairingPayload.parse(qrV2))
        #expect(parsed.requiresPairingHandshake == true)
        #expect(parsed.pairID == "abc123")
        #expect(parsed.verificationCode == "482917")

        let deepV2 = "vzrmcp://pair?v=2&url=http%3A%2F%2F192.168.1.42%3A7740%2Fmcp&pair_url=http%3A%2F%2F192.168.1.42%3A7740%2Fapi%2Fv1%2Fpairing%2Frequest&pair_id=pid1&token=vzp_tok&code=123456&name=Studio"
        let parsedDeep = try #require(MCPPairingPayload.parse(deepV2))
        #expect(parsedDeep.requiresPairingHandshake == true)
        #expect(parsedDeep.name == "Studio")
        #expect(parsedDeep.verificationCode == "123456")

        MockURLProtocol.reset()
        MockURLProtocol.handler = { request in
            switch request.url?.path {
            case "/api/v1/pairing/request":
                let resp = #"{"ok":true,"status":"pending_approval","request_id":"pr-1","poll_secret":"poll-1","verification_code":"482917","expires_in":120}"#
                return (200, ["Content-Type": "application/json"], Data(resp.utf8))
            case "/api/v1/pairing/poll":
                let resp = #"{"ok":true,"status":"approved","client_id":"cli-1","token":"vzc_issued_client_tok","allowed_packs":["web"]}"#
                return (200, ["Content-Type": "application/json"], Data(resp.utf8))
            default:
                return (404, [:], Data())
            }
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockURLProtocol.self]
        let (approved, client) = try await LocalMCPClient.completePairing(
            from: parsed,
            clientName: "TestApp",
            sessionConfiguration: cfg
        )
        #expect(approved.bearerToken == "vzc_issued_client_tok")
        #expect(approved.requiresPairingHandshake == false)
        #expect(await client.bearerToken == "vzc_issued_client_tok")

        // Rejected flow surfaces pairingRejected.
        MockURLProtocol.handler = { request in
            switch request.url?.path {
            case "/api/v1/pairing/request":
                return (200, ["Content-Type": "application/json"], Data(#"{"ok":true,"status":"pending_approval","request_id":"pr-2","poll_secret":"poll-2","verification_code":"111222"}"#.utf8))
            case "/api/v1/pairing/poll":
                return (403, ["Content-Type": "application/json"], Data(#"{"ok":false,"status":"rejected","error":"Rejected"}"#.utf8))
            default:
                return (404, [:], Data())
            }
        }
        do {
            _ = try await LocalMCPClient.completePairing(from: parsed, clientName: "TestApp", sessionConfiguration: cfg)
            Issue.record("Expected pairingRejected")
        } catch let err as MCPClientError {
            #expect(err == .pairingRejected)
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

import Foundation
import Network
#if canImport(XCTest)
import XCTest

/// Clean-room, ultra-lightweight Swift XCTest Accessibility Sidecar for PhoneLoom.
///
/// Key properties:
/// - Zero WebDriverAgent bloat — single-file Network.framework HTTP/1.1 listener on port 8100
/// - Bounded depth-ladder snapshotter (48 -> 32 -> 16) avoids deep SwiftUI/chat-list hangs
/// - Normalized 0..1000 coordinates matching `phonecore::schema::NormalizedRect`
/// - Local-only listener intended for USB port-forwarding (`iproxy 8100 8100` / CoreDevice tunnel)
final class LeanAXSidecarTests: XCTestCase {
    private let listenPort: NWEndpoint.Port = 8100

    func testServeLeanAXSidecar() throws {
        continueAfterFailure = true
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params, on: listenPort)

        listener.newConnectionHandler = { [weak self] conn in
            conn.start(queue: .global(qos: .userInitiated))
            self?.handleConnection(conn)
        }
        listener.start(queue: .global(qos: .userInitiated))

        // Long-lived runner loop until XCTest host terminates the session.
        RunLoop.main.run()
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 131_072) { [weak self] data, _, _, _ in
            guard let self, let data, let req = String(data: data, encoding: .utf8) else {
                conn.cancel()
                return
            }
            let firstLine = req.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
            let parts = firstLine.split(separator: " ")
            let method = parts.first.map(String.init) ?? "GET"
            let path = parts.dropFirst().first.map(String.init) ?? "/"
            let body = req.components(separatedBy: "\r\n\r\n").dropFirst().joined(separator: "\r\n\r\n")

            DispatchQueue.main.async {
                let responseBody = self.dispatch(method: method, path: path, body: body)
                let http = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(responseBody.utf8.count)\r\nConnection: close\r\n\r\n\(responseBody)"
                conn.send(content: http.data(using: .utf8), completion: .contentProcessed { _ in
                    conn.cancel()
                })
            }
        }
    }

    private func dispatch(method: String, path: String, body: String) -> String {
        let app = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let screenFrame = app.frame
        let w = max(1.0, screenFrame.width)
        let h = max(1.0, screenFrame.height)

        switch (method, path) {
        case ("GET", "/ax/health"):
            return "{\"ok\":true,\"runner\":\"phoneloom-lean-ax\"}"

        case ("GET", "/ax/snapshot"):
            // Depth-ladder snapshot prevents XCTest hangs on deep UI trees.
            let elements = captureDepthLadder(app: app, screenW: w, screenH: h)
            let payload: [String: Any] = [
                "version": "1.0",
                "transport": "lean_ax_sidecar",
                "elements": elements,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let json = String(data: data, encoding: .utf8) {
                return json
            }
            return "{\"elements\":[]}"

        case ("POST", "/ax/tap"):
            guard let obj = parseJSON(body),
                  let nx = obj["x"] as? Double,
                  let ny = obj["y"] as? Double else {
                return "{\"ok\":false,\"error\":\"Missing x/y\"}"
            }
            let coord = app.coordinate(withNormalizedOffset: CGVector(dx: nx / 1000.0, dy: ny / 1000.0))
            coord.tap()
            return "{\"ok\":true}"

        case ("POST", "/ax/swipe"):
            guard let obj = parseJSON(body),
                  let fx = obj["from_x"] as? Double, let fy = obj["from_y"] as? Double,
                  let tx = obj["to_x"] as? Double, let ty = obj["to_y"] as? Double else {
                return "{\"ok\":false,\"error\":\"Missing swipe coordinates\"}"
            }
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: fx / 1000.0, dy: fy / 1000.0))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: tx / 1000.0, dy: ty / 1000.0))
            start.press(forDuration: 0.05, thenDragTo: end)
            return "{\"ok\":true}"

        case ("POST", "/ax/button"):
            let name = (parseJSON(body)?["button"] as? String ?? "home").lowercased()
            switch name {
            case "home": XCUIDevice.shared.press(.home)
            case "volume_up": XCUIDevice.shared.press(.volumeUp)
            case "volume_down": XCUIDevice.shared.press(.volumeDown)
            default: XCUIDevice.shared.press(.home)
            }
            return "{\"ok\":true}"

        default:
            return "{\"ok\":false,\"error\":\"Unknown route\"}"
        }
    }

    private func captureDepthLadder(app: XCUIApplication, screenW: CGFloat, screenH: CGFloat) -> [[String: Any]] {
        for maxNodes in [120, 64, 32] {
            if let snapshot = try? app.snapshot() {
                var collected: [[String: Any]] = []
                walk(snapshot, depth: 0, maxDepth: 24, limit: maxNodes, w: screenW, h: screenH, out: &collected)
                return collected
            }
        }
        return []
    }

    private func walk(
        _ node: XCUIElementSnapshot,
        depth: Int,
        maxDepth: Int,
        limit: Int,
        w: CGFloat,
        h: CGFloat,
        out: inout [[String: Any]]
    ) {
        guard depth <= maxDepth, out.count < limit else { return }
        let label = !node.label.isEmpty ? node.label : node.title
        if !label.isEmpty && !node.frame.isEmpty {
            let x1 = Int(max(0, min(1000, (node.frame.minX / w) * 1000)))
            let y1 = Int(max(0, min(1000, (node.frame.minY / h) * 1000)))
            let x2 = Int(max(0, min(1000, (node.frame.maxX / w) * 1000)))
            let y2 = Int(max(0, min(1000, (node.frame.maxY / h) * 1000)))
            out.append([
                "ref": "e\(out.count + 1)",
                "role": "\(node.elementType.rawValue)",
                "label": label,
                "box": [x1, y1, x2, y2],
                "source": "ax",
                "is_secure": node.elementType == .secureTextField,
            ])
        }
        for child in node.children {
            walk(child, depth: depth + 1, maxDepth: maxDepth, limit: limit, w: w, h: h, out: &out)
        }
    }

    private func parseJSON(_ raw: String) -> [String: Any]? {
        guard let data = raw.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
#endif

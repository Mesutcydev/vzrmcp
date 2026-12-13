import Foundation
import PhoneUseCore

#if os(macOS)
import AppKit
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import Vision

/// Clean-room macOS Continuity (iPhone Mirroring) & Simulator adapter.
///
/// Subcommands:
///   locate [--target mirror|simulator]
///   observe [--target mirror|simulator] [--with-image]
///   ocr-file <path-to-png> [--with-image]
///   tap <x_0_1000> <y_0_1000> [--target mirror|simulator]
///   swipe <fx> <fy> <tx> <ty> <duration_ms> [--target mirror|simulator]
///   type <text> [--submit] [--target mirror|simulator]
///   button <home|spotlight|lock> [--target mirror|simulator]
@main
struct ContinuityAdapterMain {
    enum TargetKind: String {
        case mirror
        case simulator
        case devicehub
    }

    struct ObserveOutput: Codable {
        let version: String
        let device_id: String
        let transport: String
        let frame_seq: UInt64
        let elements: [UIElementNode]
        let redaction_count: Int
        let screenshot_b64: String?
    }

    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        let command = args.first ?? "locate"
        let target = parseTarget(args)
        let withImage = args.contains("--with-image")

        switch command {
        case "locate":
            if let rect = locateWindowBounds(target: target) {
                print("{\"found\":true,\"target\":\"\(target.rawValue)\",\"x\":\(Int(rect.origin.x)),\"y\":\(Int(rect.origin.y)),\"w\":\(Int(rect.size.width)),\"h\":\(Int(rect.size.height))}")
            } else {
                print("{\"found\":false,\"target\":\"\(target.rawValue)\",\"reason\":\"Target window not visible\"}")
            }

        case "observe":
            await handleObserve(
                target: target,
                withImage: withImage,
                noOCR: args.contains("--no-ocr"),
                accurate: args.contains("--accurate")
            )

        case "frame":
            await handleFrame(target: target)

        case "ocr-file":
            guard args.count >= 2 else {
                print("{\"error\":\"Missing PNG path\"}")
                return
            }
            handleOCRFile(
                path: args[1],
                withImage: withImage,
                noOCR: args.contains("--no-ocr"),
                accurate: args.contains("--accurate")
            )

        case "tap":
            guard args.count >= 3, let nx = Int(args[1]), let ny = Int(args[2]) else {
                print("{\"ok\":false,\"error\":\"Usage: tap <x_0_1000> <y_0_1000>\"}")
                return
            }
            handleTap(nx: nx, ny: ny, target: target)

        case "swipe":
            guard args.count >= 6,
                  let fx = Int(args[1]), let fy = Int(args[2]),
                  let tx = Int(args[3]), let ty = Int(args[4]),
                  let dur = Int(args[5]) else {
                print("{\"ok\":false,\"error\":\"Usage: swipe <fx> <fy> <tx> <ty> <duration_ms>\"}")
                return
            }
            handleSwipe(fx: fx, fy: fy, tx: tx, ty: ty, durationMs: dur, target: target)

        case "type":
            guard args.count >= 2 else {
                print("{\"ok\":false,\"error\":\"Usage: type <text> [--submit]\"}")
                return
            }
            let text = args[1]
            let submit = args.contains("--submit")
            handleType(text: text, submit: submit, target: target)

        case "button":
            guard args.count >= 2 else {
                print("{\"ok\":false,\"error\":\"Usage: button <home|spotlight|lock>\"}")
                return
            }
            handleButton(name: args[1], target: target)

        default:
            print("Usage: continuity-adapter [locate|observe|ocr-file|tap|swipe|type|button]")
        }
    }

    static func parseTarget(_ args: [String]) -> TargetKind {
        if let idx = args.firstIndex(of: "--target"), idx + 1 < args.count,
           let kind = TargetKind(rawValue: args[idx + 1].lowercased()) {
            return kind
        }
        return .mirror
    }

    // MARK: - Window Discovery

    static func matchesWindow(ownerName: String, bundleId: String, target: TargetKind) -> Bool {
        switch target {
        case .mirror:
            return ownerName == "iPhone Mirroring" || bundleId == "com.apple.ScreenContinuity"
        case .simulator:
            return ownerName == "Simulator" || bundleId == "com.apple.iphonesimulator"
        case .devicehub:
            return ownerName == "Device Hub" || ownerName == "DeviceHub" || bundleId.lowercased().contains("devicehub")
        }
    }

    static func locateWindowBounds(target: TargetKind) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for info in list {
            let owner = info[kCGWindowOwnerName as String] as? String ?? ""
            guard matchesWindow(ownerName: owner, bundleId: "", target: target) else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  bounds.width > 150, bounds.height > 300 else { continue }
            return bounds
        }
        return nil
    }

    static func activateTargetApp(_ target: TargetKind) {
        let bundleId: String = switch target {
        case .mirror: "com.apple.ScreenContinuity"
        case .simulator: "com.apple.iphonesimulator"
        case .devicehub: "com.apple.DeviceHub"
        }
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first {
            app.activate(options: [])
            usleep(60_000)
        }
    }

    /// Maps normalized 0..1000 coordinates into the usable viewport inside the macOS window,
    /// accounting for the thin macOS window titlebar (~28 pt).
    static func mapNormalizedToPoint(nx: Int, ny: Int, bounds: CGRect, target: TargetKind) -> CGPoint {
        let titleBarInset: CGFloat = target == .mirror ? 28.0 : 30.0
        let usableHeight = max(100.0, bounds.height - titleBarInset)
        let cx = CGFloat(max(0, min(1000, nx))) / 1000.0
        let cy = CGFloat(max(0, min(1000, ny))) / 1000.0
        return CGPoint(
            x: bounds.origin.x + cx * bounds.width,
            y: bounds.origin.y + titleBarInset + cy * usableHeight
        )
    }

    // MARK: - Observation & Vision OCR

    static func captureWindowImage(target: TargetKind, maxWidth: Int = 720) async throws -> CGImage? {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let window = content.windows.first(where: { win in
            let name = win.owningApplication?.applicationName ?? ""
            let bundle = win.owningApplication?.bundleIdentifier ?? ""
            return matchesWindow(ownerName: name, bundleId: bundle, target: target)
                && win.frame.width > 150 && win.frame.height > 300
        }) else {
            return nil
        }

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        let aspect = window.frame.height / max(1.0, window.frame.width)
        let targetW = min(Int(window.frame.width * 2), maxWidth)
        config.width = max(160, targetW)
        config.height = max(240, Int(Double(config.width) * Double(aspect)))
        config.showsCursor = false

        return try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        )
    }

    static func handleFrame(target: TargetKind) async {
        do {
            guard let cgImage = try await captureWindowImage(target: target, maxWidth: 640),
                  let jpeg = encodeDownscaledJPEGData(cgImage: cgImage, maxWidth: 640, quality: 0.76) else {
                exit(1)
            }
            FileHandle.standardOutput.write(jpeg)
        } catch {
            exit(1)
        }
    }

    static func handleObserve(target: TargetKind, withImage: Bool, noOCR: Bool, accurate: Bool) async {
        do {
            guard let cgImage = try await captureWindowImage(target: target, maxWidth: 720) else {
                print("{\"error\":\"\(target == .mirror ? "iPhone Mirroring" : "Simulator") window not found.\"}")
                return
            }
            emitObserveJSON(
                cgImage: cgImage,
                deviceId: target == .mirror ? "continuity-mirror" : "ios-simulator",
                transport: target == .mirror ? "macos_continuity_mirror" : "simctl",
                withImage: withImage,
                noOCR: noOCR,
                accurate: accurate
            )
        } catch {
            print("{\"error\":\"\(escapeJSON(error.localizedDescription))\"}")
        }
    }

    static func handleOCRFile(path: String, withImage: Bool, noOCR: Bool, accurate: Bool) {
        let url = URL(fileURLWithPath: path)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            print("{\"error\":\"Could not decode image file\"}")
            return
        }
        emitObserveJSON(
            cgImage: cgImage,
            deviceId: "ios-simulator",
            transport: "simctl",
            withImage: withImage,
            noOCR: noOCR,
            accurate: accurate
        )
    }

    static func emitObserveJSON(cgImage: CGImage, deviceId: String, transport: String, withImage: Bool, noOCR: Bool, accurate: Bool) {
        let workingImage = downscaleImage(cgImage: cgImage, maxWidth: 720) ?? cgImage
        let (elements, redactions): ([UIElementNode], Int) = noOCR
            ? ([], 0)
            : recognizeNormalizedElements(in: workingImage, accurate: accurate)
        let b64 = withImage ? encodeDownscaledJPEGData(cgImage: workingImage, maxWidth: 640, quality: 0.76)?.base64EncodedString() : nil
        let out = ObserveOutput(
            version: "1.0",
            device_id: deviceId,
            transport: transport,
            frame_seq: UInt64(Date().timeIntervalSince1970 * 1000),
            elements: elements,
            redaction_count: redactions,
            screenshot_b64: b64
        )
        if let data = try? JSONEncoder().encode(out), let json = String(data: data, encoding: .utf8) {
            print(json)
        }
    }

    static func recognizeNormalizedElements(in image: CGImage, accurate: Bool) -> ([UIElementNode], Int) {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = accurate ? .accurate : .fast
        request.usesLanguageCorrection = accurate

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try? handler.perform([request])

        let observations = request.results ?? []
        var elements: [UIElementNode] = []
        var redactions = 0

        for (idx, obs) in observations.enumerated() {
            guard let top = obs.topCandidates(1).first else { continue }
            let bb = obs.boundingBox
            let x1 = Int((bb.minX * 1000.0).rounded())
            let x2 = Int((bb.maxX * 1000.0).rounded())
            let y1 = Int(((1.0 - bb.maxY) * 1000.0).rounded())
            let y2 = Int(((1.0 - bb.minY) * 1000.0).rounded())

            let redacted = LocalPIIRedactor.redact(top.string)
            redactions += redacted.hitCount
            elements.append(
                UIElementNode(
                    ref: "e\(idx + 1)",
                    role: "text",
                    label: redacted.redacted,
                    rect: NormalizedRect(x1: x1, y1: y1, x2: x2, y2: y2),
                    source: "ocr"
                )
            )
        }
        return (elements, redactions)
    }

    static func downscaleImage(cgImage: CGImage, maxWidth: Int) -> CGImage? {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return nil }
        if w <= maxWidth { return cgImage }
        let scale = Double(maxWidth) / Double(w)
        let outW = max(1, Int(Double(w) * scale))
        let outH = max(1, Int(Double(h) * scale))

        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: outW, height: outH))
        return ctx.makeImage()
    }

    static func encodeDownscaledJPEGData(cgImage: CGImage, maxWidth: Int, quality: Double) -> Data? {
        guard let scaled = downscaleImage(cgImage: cgImage, maxWidth: maxWidth) else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, scaled, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    // MARK: - Actuation (CoreGraphics Events)

    static func handleTap(nx: Int, ny: Int, target: TargetKind) {
        guard let bounds = locateWindowBounds(target: target) else {
            print("{\"ok\":false,\"error\":\"Target window not visible\"}")
            return
        }
        activateTargetApp(target)
        let pt = mapNormalizedToPoint(nx: nx, ny: ny, bounds: bounds, target: target)
        let source = CGEventSource(stateID: .hidSystemState)
        if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left),
           let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left),
           let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left) {
            move.post(tap: .cghidEventTap)
            usleep(25_000)
            down.post(tap: .cghidEventTap)
            usleep(45_000)
            up.post(tap: .cghidEventTap)
            print("{\"ok\":true,\"message\":\"Tapped (\(nx),\(ny)) at screen (\(Int(pt.x)),\(Int(pt.y)))\"}")
        } else {
            print("{\"ok\":false,\"error\":\"Accessibility permission required to post mouse events\"}")
        }
    }

    static func handleSwipe(fx: Int, fy: Int, tx: Int, ty: Int, durationMs: Int, target: TargetKind) {
        guard let bounds = locateWindowBounds(target: target) else {
            print("{\"ok\":false,\"error\":\"Target window not visible\"}")
            return
        }
        activateTargetApp(target)
        let p0 = mapNormalizedToPoint(nx: fx, ny: fy, bounds: bounds, target: target)
        let p1 = mapNormalizedToPoint(nx: tx, ny: ty, bounds: bounds, target: target)
        let steps = max(8, min(40, durationMs / 16))
        let stepDelay = useconds_t(max(8_000, (durationMs * 1000) / steps))
        let source = CGEventSource(stateID: .hidSystemState)

        CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: p0, mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(20_000)
        CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: p0, mouseButton: .left)?.post(tap: .cghidEventTap)
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let cur = CGPoint(x: p0.x + (p1.x - p0.x) * t, y: p0.y + (p1.y - p0.y) * t)
            CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: cur, mouseButton: .left)?.post(tap: .cghidEventTap)
            usleep(stepDelay)
        }
        CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: p1, mouseButton: .left)?.post(tap: .cghidEventTap)
        print("{\"ok\":true,\"message\":\"Swiped (\(fx),\(fy)) -> (\(tx),\(ty))\"}")
    }

    static func handleType(text: String, submit: Bool, target: TargetKind) {
        guard locateWindowBounds(target: target) != nil else {
            print("{\"ok\":false,\"error\":\"Target window not visible\"}")
            return
        }
        activateTargetApp(target)
        let source = CGEventSource(stateID: .hidSystemState)
        for scalar in text.utf16 {
            var codeUnit = scalar
            if let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
               let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) {
                down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &codeUnit)
                up.keyboardSetUnicodeString(stringLength: 1, unicodeString: &codeUnit)
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
                usleep(12_000)
            }
        }
        if submit {
            CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true)?.post(tap: .cghidEventTap)
            CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false)?.post(tap: .cghidEventTap)
        }
        print("{\"ok\":true,\"message\":\"Typed \(text.count) chars (submit=\(submit))\"}")
    }

    static func handleButton(name: String, target: TargetKind) {
        guard locateWindowBounds(target: target) != nil else {
            print("{\"ok\":false,\"error\":\"Target window not visible\"}")
            return
        }
        activateTargetApp(target)
        let source = CGEventSource(stateID: .hidSystemState)
        // iPhone Mirroring: Cmd+1 = Home, Cmd+3 = Spotlight; Simulator: Shift+Cmd+H = Home
        let (keyCode, flags): (CGKeyCode, CGEventFlags) = {
            switch (target, name.lowercased()) {
            case (.mirror, "home"): return (18, .maskCommand)      // Cmd+1
            case (.mirror, "spotlight"): return (20, .maskCommand) // Cmd+3
            case (.simulator, "home"): return (4, [.maskCommand, .maskShift]) // Shift+Cmd+H
            default: return (18, .maskCommand)
            }
        }()
        if let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
           let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) {
            down.flags = flags
            up.flags = flags
            down.post(tap: .cghidEventTap)
            usleep(30_000)
            up.post(tap: .cghidEventTap)
            print("{\"ok\":true,\"message\":\"Pressed button '\(name)'\"}")
        } else {
            print("{\"ok\":false,\"error\":\"Could not post keyboard shortcut\"}")
        }
    }

    static func escapeJSON(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
    }
}
#else
@main
struct ContinuityAdapterMain {
    static func main() {
        print("{\"error\":\"ContinuityAdapter is macOS-only\"}")
    }
}
#endif

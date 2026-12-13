import Foundation
import PhoneUseCore

#if os(macOS)
import CoreGraphics
import ScreenCaptureKit
import Vision

/// Clean-room macOS Continuity (iPhone Mirroring) adapter using modern ScreenCaptureKit + Vision.
/// Dynamically locates `iPhone Mirroring` (`com.apple.ScreenContinuity`) without hardcoded coordinates,
/// runs local Apple Vision OCR into PhoneLoom's 0..1000 normalized grid, and applies local PII redaction.
@main
struct ContinuityAdapterMain {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        let command = args.first ?? "locate"

        switch command {
        case "locate":
            if let rect = locateMirroringWindowBounds() {
                print("{\"found\":true,\"x\":\(Int(rect.origin.x)),\"y\":\(Int(rect.origin.y)),\"w\":\(Int(rect.size.width)),\"h\":\(Int(rect.size.height))}")
            } else {
                print("{\"found\":false,\"reason\":\"iPhone Mirroring window not visible\"}")
            }
        case "observe":
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                guard let window = content.windows.first(where: { win in
                    let name = win.owningApplication?.applicationName ?? ""
                    let bundle = win.owningApplication?.bundleIdentifier ?? ""
                    return (name == "iPhone Mirroring" || bundle == "com.apple.ScreenContinuity")
                        && win.frame.width > 150 && win.frame.height > 300
                }) else {
                    print("{\"error\":\"iPhone Mirroring window not found. Open iPhone Mirroring.app first.\"}")
                    return
                }

                let filter = SCContentFilter(desktopIndependentWindow: window)
                let config = SCStreamConfiguration()
                config.width = Int(window.frame.width * 2)
                config.height = Int(window.frame.height * 2)
                config.showsCursor = false

                let cgImage = try await SCScreenshotManager.captureImage(
                    contentFilter: filter,
                    configuration: config
                )
                let (elements, redactions) = recognizeNormalizedElements(in: cgImage)
                let snapshot = ScreenSnapshotDTO(
                    deviceId: "continuity-mirror",
                    transport: "macos_continuity_mirror",
                    frameSeq: UInt64(Date().timeIntervalSince1970 * 1000),
                    activeApp: nil,
                    elements: elements,
                    redactionCount: redactions
                )
                let data = try JSONEncoder().encode(snapshot)
                if let json = String(data: data, encoding: .utf8) {
                    print(json)
                }
            } catch {
                print("{\"error\":\"\(error.localizedDescription)\"}")
            }
        default:
            print("Usage: continuity-adapter [locate|observe]")
        }
    }

    static func locateMirroringWindowBounds() -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for info in list {
            let owner = info[kCGWindowOwnerName as String] as? String ?? ""
            guard owner == "iPhone Mirroring" else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  bounds.width > 150, bounds.height > 300 else { continue }
            return bounds
        }
        return nil
    }

    static func recognizeNormalizedElements(in image: CGImage) -> ([UIElementNode], Int) {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true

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
}
#else
@main
struct ContinuityAdapterMain {
    static func main() {
        print("{\"error\":\"ContinuityAdapter is macOS-only\"}")
    }
}
#endif

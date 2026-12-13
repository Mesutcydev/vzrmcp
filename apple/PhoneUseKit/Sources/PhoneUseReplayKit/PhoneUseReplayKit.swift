import Foundation
import PhoneUseCore

/// 100% App-Store-safe ReplayKit + Consumer BLE/USB-C HID accessory protocol.
///
/// How it stays completely App Store compliant:
/// - Screen frames are captured ONLY after the user explicitly starts a system ReplayKit
///   Broadcast Extension, writing redacted metadata into an App Group ring buffer.
/// - Touches/keys are transmitted to a paired user-owned BLE/USB-C HID peripheral (e.g. an
///   ESP32-S3 dongle using iOS AssistiveTouch) — zero private APIs, zero Developer Mode.
public enum HIDCommand: Equatable, Sendable {
    case homePointer
    case tapNormalized(x: Int, y: Int)
    case swipeNormalized(fromX: Int, fromY: Int, toX: Int, toY: Int, durationMs: UInt16)
    case typeASCII(String)
    /// Instructs the BLE dongle to park/release its keyboard profile so iOS's on-screen
    /// software keyboard remains usable for the human user.
    case parkKeyboard

    /// Encodes into PhoneLoom's compact binary wire frame (`0x50 0x4C` magic header).
    public func encodeFrame() -> Data {
        var data = Data([0x50, 0x4C]) // "PL"
        switch self {
        case .homePointer:
            data.append(0x01)
        case let .tapNormalized(x, y):
            data.append(0x02)
            appendUInt16(&data, UInt16(max(0, min(1000, x))))
            appendUInt16(&data, UInt16(max(0, min(1000, y))))
        case let .swipeNormalized(fx, fy, tx, ty, dur):
            data.append(0x03)
            appendUInt16(&data, UInt16(max(0, min(1000, fx))))
            appendUInt16(&data, UInt16(max(0, min(1000, fy))))
            appendUInt16(&data, UInt16(max(0, min(1000, tx))))
            appendUInt16(&data, UInt16(max(0, min(1000, ty))))
            appendUInt16(&data, dur)
        case let .typeASCII(text):
            let bytes = Data(text.utf8.prefix(240))
            data.append(0x04)
            data.append(UInt8(bytes.count))
            data.append(bytes)
        case .parkKeyboard:
            data.append(0x05)
        }
        return data
    }

    private func appendUInt16(_ data: inout Data, _ v: UInt16) {
        data.append(UInt8((v >> 8) & 0xFF))
        data.append(UInt8(v & 0xFF))
    }
}

/// App Group shared slot metadata passed from a ReplayKit `RPBroadcastSampleHandler`
/// to the host app (e.g. Vezir App Store edition).
public struct ReplayKitSharedFrameHeader: Codable, Equatable, Sendable {
    public let frameSeq: UInt64
    public let width: Int
    public let height: Int
    public let timestampMs: UInt64

    public init(frameSeq: UInt64, width: Int, height: Int, timestampMs: UInt64) {
        self.frameSeq = frameSeq
        self.width = width
        self.height = height
        self.timestampMs = timestampMs
    }
}

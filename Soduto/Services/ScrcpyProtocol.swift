//
//  ScrcpyProtocol.swift
//  Soduto
//
//  Copyright © 2026 Soduto. All rights reserved.
//

import Foundation

/// scrcpy's wire formats, as used by the Phone Mirroring service (see protocol-extensions.md in soduto-android).
/// The phone relays the sockets of scrcpy 5.0.1's server byte for byte, so this is that server's protocol:
/// big-endian everywhere, documented in scrcpy's doc/develop.md and by its unit tests.

// MARK: - Video stream

/// Splits the video socket into its parts: the device name and codec id first, then session packets (the
/// size of the picture) and media packets (codec configuration and frames).
///
/// Feed it whatever bytes arrive, from one queue only.
final class ScrcpyVideoParser {

    struct Frame {
        /// H.264 in Annex B (start codes), as the encoder wrote it
        let data: Data
        let isKeyFrame: Bool
        let pts: Int64
    }

    var onDeviceName: ((String) -> Void)?
    var onCodec: ((UInt32) -> Void)?
    var onSession: ((_ width: Int, _ height: Int) -> Void)?
    var onConfig: ((Data) -> Void)?
    var onFrame: ((Frame) -> Void)?

    static let codecH264: UInt32 = 0x68323634

    private enum Stage { case deviceName, codec, packets }

    private var stage: Stage = .deviceName
    private var bytes: [UInt8] = []
    private var offset = 0

    func feed(_ data: Data) {
        bytes.append(contentsOf: data)
        parse()
        // Forget what's been consumed, without moving the buffer after every packet
        if offset > 1 << 16 {
            bytes.removeFirst(offset)
            offset = 0
        }
    }

    private var available: Int { bytes.count - offset }

    private func parse() {
        while true {
            switch stage {
            case .deviceName:
                guard available >= 64 else { return }
                let raw = bytes[offset..<offset + 64].prefix { $0 != 0 }
                onDeviceName?(String(decoding: raw, as: UTF8.self))
                offset += 64
                stage = .codec
            case .codec:
                guard available >= 4 else { return }
                let codec = readUInt32(at: offset)
                offset += 4
                stage = .packets
                onCodec?(codec)
            case .packets:
                guard available >= 12 else { return }
                if bytes[offset] & 0x80 != 0 {
                    // Session packet: flags, width, height
                    let width = Int(readUInt32(at: offset + 4))
                    let height = Int(readUInt32(at: offset + 8))
                    offset += 12
                    onSession?(width, height)
                    continue
                }
                let ptsAndFlags = readUInt64(at: offset)
                let size = Int(readUInt32(at: offset + 8))
                guard available >= 12 + size else { return }
                let payload = Data(bytes[offset + 12..<offset + 12 + size])
                offset += 12 + size
                if ptsAndFlags & (1 << 62) != 0 {
                    onConfig?(payload)
                } else {
                    let pts = Int64(ptsAndFlags & ((1 << 61) - 1))
                    onFrame?(Frame(data: payload, isKeyFrame: ptsAndFlags & (1 << 61) != 0, pts: pts))
                }
            }
        }
    }

    private func readUInt32(at index: Int) -> UInt32 {
        return (UInt32(bytes[index]) << 24) | (UInt32(bytes[index + 1]) << 16) | (UInt32(bytes[index + 2]) << 8) | UInt32(bytes[index + 3])
    }

    private func readUInt64(at index: Int) -> UInt64 {
        return (UInt64(readUInt32(at: index)) << 32) | UInt64(readUInt32(at: index + 4))
    }
}


// MARK: - Audio stream

/// The audio socket: a codec id, then packets with the same 12-byte header as video, each holding raw 16-bit
/// little-endian stereo PCM at 48000 Hz (the phone is asked for the `raw` codec, so nothing needs decoding).
final class ScrcpyAudioParser {

    static let codecRaw: UInt32 = 0x00726177
    static let sampleRate = 48_000
    static let channels = 2

    /// Called with the codec id; 0 or 1 means the phone isn't sending audio
    var onCodec: ((UInt32) -> Void)?
    var onSamples: ((Data) -> Void)?

    private var gotCodec = false
    private var usable = false
    private var bytes: [UInt8] = []
    private var offset = 0

    func feed(_ data: Data) {
        guard gotCodec == false || usable else { return }
        bytes.append(contentsOf: data)
        parse()
        if offset > 1 << 16 {
            bytes.removeFirst(offset)
            offset = 0
        }
    }

    private func parse() {
        if !gotCodec {
            guard bytes.count - offset >= 4 else { return }
            let codec = (UInt32(bytes[offset]) << 24) | (UInt32(bytes[offset + 1]) << 16) | (UInt32(bytes[offset + 2]) << 8) | UInt32(bytes[offset + 3])
            offset += 4
            gotCodec = true
            usable = codec == Self.codecRaw
            onCodec?(codec)
            guard usable else { return }
        }
        while bytes.count - offset >= 12 {
            let size = (Int(bytes[offset + 8]) << 24) | (Int(bytes[offset + 9]) << 16) | (Int(bytes[offset + 10]) << 8) | Int(bytes[offset + 11])
            guard bytes.count - offset >= 12 + size else { return }
            if size > 0 { onSamples?(Data(bytes[offset + 12..<offset + 12 + size])) }
            offset += 12 + size
        }
    }
}


// MARK: - H.264

enum H264 {

    /// The NAL units of an Annex B stream (with their start codes removed)
    static func nalUnits(in data: Data) -> [Data] {
        let bytes = [UInt8](data)
        var starts: [(code: Int, payload: Int)] = []
        var i = 0
        while i + 2 < bytes.count {
            if bytes[i] == 0, bytes[i + 1] == 0 {
                if bytes[i + 2] == 1 {
                    starts.append((i, i + 3))
                    i += 3
                    continue
                }
                if bytes[i + 2] == 0, i + 3 < bytes.count, bytes[i + 3] == 1 {
                    starts.append((i, i + 4))
                    i += 4
                    continue
                }
            }
            i += 1
        }
        var units: [Data] = []
        for (index, start) in starts.enumerated() {
            let end = index + 1 < starts.count ? starts[index + 1].code : bytes.count
            if start.payload < end { units.append(Data(bytes[start.payload..<end])) }
        }
        return units
    }

    static func type(of nal: Data) -> Int {
        return nal.isEmpty ? 0 : Int(nal[nal.startIndex] & 0x1f)
    }

    /// The same NAL units, each prefixed by its 4-byte length: what Core Media wants instead of start codes
    static func lengthPrefixed(_ nals: [Data]) -> Data {
        var out = Data()
        for nal in nals {
            var length = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
            out.append(nal)
        }
        return out
    }
}


// MARK: - Control messages (computer → phone)

enum ScrcpyControl {

    // KeyEvent / MotionEvent constants
    static let actionDown: UInt8 = 0
    static let actionUp: UInt8 = 1
    static let actionMove: UInt8 = 2
    static let buttonPrimary: Int32 = 1

    /// The mouse pointer: a primary-button press is injected as a finger touch
    static let pointerMouse: UInt64 = UInt64.max            // -1
    /// The two fingers of a pinch
    static let pointerFinger: UInt64 = UInt64.max - 1       // -2
    static let pointerVirtualFinger: UInt64 = UInt64.max - 2 // -3

    private enum MessageType: UInt8 {
        case injectKeycode = 0
        case injectText = 1
        case injectTouch = 2
        case injectScroll = 3
        case backOrScreenOn = 4
        case expandNotificationPanel = 5
        case getClipboard = 8
        case setDisplayPower = 10
        case setClipboard = 9
        case resetVideo = 17
        case startApp = 16
        case resizeDisplay = 21
    }

    static func key(action: UInt8, keycode: Int32, repeatCount: Int32 = 0, meta: Int32 = 0) -> Data {
        var out = header(.injectKeycode)
        out.append(action)
        out.append(int32: keycode)
        out.append(int32: repeatCount)
        out.append(int32: meta)
        return out
    }

    /// Typed text, at most 300 characters per message
    static func text(_ string: String) -> Data {
        var out = header(.injectText)
        let utf8 = Array(string.utf8.prefix(300))
        out.append(uint32: UInt32(utf8.count))
        out.append(contentsOf: utf8)
        return out
    }

    /// A touch (or mouse) event at `x`, `y` in the video's own pixels: the size must be the current video size
    static func touch(action: UInt8, pointer: UInt64, x: Int, y: Int, videoWidth: Int, videoHeight: Int,
                      pressure: Float, actionButton: Int32 = 0, buttons: Int32 = 0) -> Data {
        var out = header(.injectTouch)
        out.append(action)
        out.append(uint64: pointer)
        out.appendPosition(x: x, y: y, width: videoWidth, height: videoHeight)
        out.append(uint16: pressure >= 1 ? 0xffff : UInt16(max(0, pressure) * 65536))
        out.append(int32: actionButton)
        out.append(int32: buttons)
        return out
    }

    /// Wheel / trackpad scrolling, each axis in -16...16 (positive: up and right)
    static func scroll(x: Int, y: Int, videoWidth: Int, videoHeight: Int, horizontal: Float, vertical: Float) -> Data {
        var out = header(.injectScroll)
        out.appendPosition(x: x, y: y, width: videoWidth, height: videoHeight)
        out.append(uint16: fixedPoint(horizontal / 16))
        out.append(uint16: fixedPoint(vertical / 16))
        out.append(int32: 0)
        return out
    }

    /// Asks the server to start the video over: a configuration and a key frame follow straight away
    static func resetVideo() -> Data { header(.resetVideo) }

    /// Pulls down the phone's notification shade
    static func expandNotificationPanel() -> Data { header(.expandNotificationPanel) }

    /// Turns the phone's own screen on or off (the mirroring carries on either way)
    static func setDisplayPower(on: Bool) -> Data {
        var out = header(.setDisplayPower)
        out.append(on ? 1 : 0)
        return out
    }

    static func back(action: UInt8) -> Data {
        var out = header(.backOrScreenOn)
        out.append(action)
        return out
    }


    /// Press the phone's COPY (1) or CUT (2) key; the copied text comes back as a clipboard message
    static func getClipboard(copyKey: UInt8) -> Data {
        var out = header(.getClipboard)
        out.append(copyKey)
        return out
    }

    /// Puts `text` on the phone's clipboard, and presses PASTE if asked
    static func setClipboard(_ text: String, paste: Bool) -> Data {
        var out = header(.setClipboard)
        out.append(uint64: 0) // no acknowledgement wanted
        out.append(paste ? 1 : 0)
        let utf8 = Array(text.utf8.prefix((1 << 18) - 14))
        out.append(uint32: UInt32(utf8.count))
        out.append(contentsOf: utf8)
        return out
    }

    /// Starts an app (by package name) on the phone's virtual display
    static func startApp(_ package: String) -> Data {
        var out = header(.startApp)
        let utf8 = Array(package.utf8.prefix(255))
        out.append(UInt8(utf8.count))
        out.append(contentsOf: utf8)
        return out
    }

    /// Asks the virtual display to take this size (the server debounces and aligns it)
    static func resizeDisplay(width: Int, height: Int) -> Data {
        var out = header(.resizeDisplay)
        out.append(uint16: UInt16(clamping: width))
        out.append(uint16: UInt16(clamping: height))
        return out
    }

    private static func header(_ type: MessageType) -> Data {
        return Data([type.rawValue])
    }

    private static func fixedPoint(_ value: Float) -> UInt16 {
        let clamped = max(-1, min(1, value))
        let scaled = clamped >= 1 ? Int16.max : Int16(clamped * 32768)
        return UInt16(bitPattern: scaled)
    }
}

private extension Data {
    mutating func append(uint16 value: UInt16) {
        append(UInt8(value >> 8))
        append(UInt8(value & 0xff))
    }

    mutating func append(uint32 value: UInt32) {
        append(uint16: UInt16(value >> 16))
        append(uint16: UInt16(value & 0xffff))
    }

    mutating func append(int32 value: Int32) {
        append(uint32: UInt32(bitPattern: value))
    }

    mutating func append(uint64 value: UInt64) {
        append(uint32: UInt32(value >> 32))
        append(uint32: UInt32(value & 0xffff_ffff))
    }

    mutating func appendPosition(x: Int, y: Int, width: Int, height: Int) {
        append(int32: Int32(clamping: x))
        append(int32: Int32(clamping: y))
        append(uint16: UInt16(clamping: width))
        append(uint16: UInt16(clamping: height))
    }
}


// MARK: - Device messages (phone → computer)

/// Splits what the server writes back on its control socket. Pieces may split a message.
final class ScrcpyDeviceMessageParser {

    enum Message {
        case clipboard(String)
        case clipboardAck(UInt64)
    }

    var onMessage: ((Message) -> Void)?

    private var bytes: [UInt8] = []

    func feed(_ data: Data) {
        bytes.append(contentsOf: data)
        while let consumed = parseOne() {
            bytes.removeFirst(consumed)
        }
    }

    /// Returns how many bytes the first message took, or nil if it isn't complete yet
    private func parseOne() -> Int? {
        guard let type = bytes.first else { return nil }
        switch type {
        case 0: // clipboard: length, text
            guard bytes.count >= 5 else { return nil }
            let length = (Int(bytes[1]) << 24) | (Int(bytes[2]) << 16) | (Int(bytes[3]) << 8) | Int(bytes[4])
            guard bytes.count >= 5 + length else { return nil }
            onMessage?(.clipboard(String(decoding: bytes[5..<5 + length], as: UTF8.self)))
            return 5 + length
        case 1: // clipboard acknowledgement: sequence
            guard bytes.count >= 9 else { return nil }
            var sequence: UInt64 = 0
            for byte in bytes[1..<9] { sequence = (sequence << 8) | UInt64(byte) }
            onMessage?(.clipboardAck(sequence))
            return 9
        case 2: // UHID output: id, length, data (nothing here uses it)
            guard bytes.count >= 5 else { return nil }
            let length = (Int(bytes[3]) << 8) | Int(bytes[4])
            guard bytes.count >= 5 + length else { return nil }
            return 5 + length
        default:
            // Out of step: nothing sensible to do but start over
            bytes.removeAll()
            return nil
        }
    }
}


// MARK: - Android key codes

/// The Android key codes and meta flags for the keys the mirroring window forwards
enum AndroidKey {
    static let home: Int32 = 3
    static let back: Int32 = 4
    static let dpadUp: Int32 = 19
    static let dpadDown: Int32 = 20
    static let dpadLeft: Int32 = 21
    static let dpadRight: Int32 = 22
    static let tab: Int32 = 61
    static let enter: Int32 = 66
    static let delete: Int32 = 67
    static let forwardDelete: Int32 = 112
    static let pageUp: Int32 = 92
    static let pageDown: Int32 = 93
    static let moveHome: Int32 = 122
    static let moveEnd: Int32 = 123
    static let escape: Int32 = 111
    static let appSwitch: Int32 = 187
    static let letterA: Int32 = 29

    static let metaShift: Int32 = 0x1 | 0x40
    static let metaAlt: Int32 = 0x2 | 0x10
    static let metaCtrl: Int32 = 0x1000 | 0x2000

    /// macOS virtual key code → Android key code, for the keys that aren't typed characters
    static let byMacKeyCode: [UInt16: Int32] = [
        36: enter,          // Return
        76: enter,          // Enter (keypad)
        48: tab,
        51: delete,         // Delete (backspace)
        117: forwardDelete,
        53: back,           // Esc
        123: dpadLeft,
        124: dpadRight,
        125: dpadDown,
        126: dpadUp,
        115: moveHome,
        119: moveEnd,
        116: pageUp,
        121: pageDown,
    ]

    /// Android key code of a letter, for shortcuts (Command is sent as Control)
    static func letter(_ character: Character) -> Int32? {
        guard let scalar = character.lowercased().unicodeScalars.first, scalar.value >= 97, scalar.value <= 122 else { return nil }
        return letterA + Int32(scalar.value - 97)
    }
}

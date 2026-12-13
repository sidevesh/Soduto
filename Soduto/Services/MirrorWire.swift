//
//  MirrorWire.swift
//  Soduto
//
//  Copyright © 2026 Soduto. All rights reserved.
//

import Foundation
import Network

// This file is part of both Soduto and the Soduto Mirror helper app: it is what the two say to each other.
//
// Every mirroring window is a process of its own (so it has its own Dock icon, and its own name when it shows
// an app). Soduto keeps the phone's connection and relays: the helper connects to Soduto on the loopback
// interface, is told what to show, and sends back what to ask of the phone.

// MARK: - Settings

/// What the Mirroring tab in Settings sets: read when a window opens, so changes apply to new windows
enum MirrorSettings {
    static let frameRateKey = "MirrorFrameRate"
    static let bitrateKey = "MirrorBitrateMbps"
    static let audioKey = "MirrorAudio"
    static let keepAwakeKey = "MirrorKeepAwake"
    static let zoomKey = "MirrorZoom"
    static let screenOffKey = "MirrorScreenOff"
    /// Whether windows of apps get a name and Dock icon of their own (see MirrorNamedCopies)
    static let namedWindowsKey = "MirrorNamedWindows"

    static var frameRate: Int {
        let value = UserDefaults.standard.integer(forKey: frameRateKey)
        return value == 0 ? 60 : value
    }
    static var bitrateMbps: Int {
        let value = UserDefaults.standard.integer(forKey: bitrateKey)
        return value == 0 ? 10 : value
    }
    static var audioEnabled: Bool { UserDefaults.standard.object(forKey: audioKey) as? Bool ?? true }
    static var keepAwake: Bool { UserDefaults.standard.object(forKey: keepAwakeKey) as? Bool ?? true }
    static var screenOff: Bool { UserDefaults.standard.object(forKey: screenOffKey) as? Bool ?? false }
    static var namedWindows: Bool { UserDefaults.standard.object(forKey: namedWindowsKey) as? Bool ?? true }
    static var zoom: Double {
        let saved = UserDefaults.standard.double(forKey: zoomKey)
        return saved >= 0.5 && saved <= 2 ? saved : 1
    }
}


// MARK: - The phone's apps

/// One of the phone's apps: the package name, the name to show, and its icon (PNG) as the phone sent it
struct MirrorApp: Identifiable, Hashable, Codable {
    let id: String
    let label: String
    let icon: Data?

    static func == (lhs: MirrorApp, rhs: MirrorApp) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    /// The list the phone sends: `{"apps": [{"package", "label", "icon"(base64)}]}`
    static func parse(_ data: Data) -> [MirrorApp] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = object["apps"] as? [[String: Any]] else { return [] }
        return list.compactMap { entry in
            guard let package = entry["package"] as? String, let label = entry["label"] as? String else { return nil }
            let icon = (entry["icon"] as? String).flatMap { Data(base64Encoded: $0) }
            return MirrorApp(id: package, label: label, icon: icon)
        }
    }
}


// MARK: - Messages

/// What Soduto tells a new window: what it shows, and the settings it starts with
struct MirrorHello: Codable {
    var screen: Bool
    var deviceName: String
    var app: MirrorApp?
    var frameRate: Int
    var bitrateMbps: Int
    var keepAwake: Bool
    var screenOff: Bool
    var zoom: Double
    var audio: MirrorAudioState
}

/// The phone's sound for the windows of one phone, as Soduto plays it
struct MirrorAudioState: Codable, Equatable {
    var available: Bool
    var muted: Bool
    /// Whether sound is turned on at all (the speaker button is only there if so)
    var enabled: Bool
}

/// What the window asks of the phone when it starts (or starts again)
struct MirrorStartRequest: Codable {
    var screen: Bool
    var width: Int
    var height: Int
    var dpi: Int
    var maxFps: Int
    var bitrate: Int
    var keepAwake: Bool
}

/// The phone's status packet, as far as a window cares
struct MirrorStatusMessage: Codable {
    var state: String?
    var error: String?
    var log: String?
    var notice: String?
}


// MARK: - Framing

enum MirrorWire {

    /// A message is one byte of kind, four bytes (big-endian) of length, and the payload
    enum Kind: UInt8 {
        // Soduto to the window
        case hello = 1        // MirrorHello (JSON)
        case videoReset = 2   // a new video stream begins
        case video = 3        // raw bytes of the video stream
        case videoEnded = 4
        case status = 5       // MirrorStatusMessage (JSON)
        case deviceData = 6   // raw bytes of the phone's messages (clipboard)
        case audio = 7        // MirrorAudioState (JSON)
        case activate = 8     // bring the window forward
        case close = 9        // go away

        // The window to Soduto
        case ready = 32       // the token it was started with (UTF-8)
        case start = 33       // MirrorStartRequest (JSON)
        case control = 34     // raw scrcpy control messages
        case stop = 35
        case toggleMute = 36
        case saveZoom = 37    // the zoom, as text
        case switchToScreen = 38
    }

    static func frame(_ kind: Kind, _ payload: Data = Data()) -> Data {
        var data = Data(capacity: payload.count + 5)
        data.append(kind.rawValue)
        let length = UInt32(payload.count)
        data.append(UInt8(truncatingIfNeeded: length >> 24))
        data.append(UInt8(truncatingIfNeeded: length >> 16))
        data.append(UInt8(truncatingIfNeeded: length >> 8))
        data.append(UInt8(truncatingIfNeeded: length))
        data.append(payload)
        return data
    }

    static func encode<T: Encodable>(_ value: T) -> Data {
        (try? JSONEncoder().encode(value)) ?? Data()
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) -> T? {
        try? JSONDecoder().decode(type, from: data)
    }

    /// Cuts a stream of bytes into messages
    final class Reader {
        private var buffer = Data()

        func feed(_ data: Data) -> [(kind: UInt8, payload: Data)] {
            buffer.append(data)
            var messages: [(kind: UInt8, payload: Data)] = []
            var offset = 0
            while buffer.count - offset >= 5 {
                let start = buffer.startIndex + offset
                let length = Int(buffer[start + 1]) << 24 | Int(buffer[start + 2]) << 16 | Int(buffer[start + 3]) << 8 | Int(buffer[start + 4])
                guard buffer.count - offset - 5 >= length else { break }
                messages.append((buffer[start], Data(buffer[(start + 5)..<(start + 5 + length)])))
                offset += 5 + length
            }
            if offset > 0 { buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + offset)) }
            return messages
        }
    }
}


// MARK: - The connection

/// One end of the local connection between Soduto and a window. Messages come in on `queue`.
final class MirrorChannel: @unchecked Sendable {

    private let connection: NWConnection
    let queue = DispatchQueue(label: "soduto.mirror.channel", qos: .userInteractive)
    private let reader = MirrorWire.Reader()
    private let lock = NSLock()
    private var frameHandler: (@Sendable (UInt8, Data) -> Void)?
    private var closeHandler: (@Sendable () -> Void)?
    private var readyHandler: (@Sendable () -> Void)?
    private var finished = false

    init(connection: NWConnection) {
        self.connection = connection
    }

    /// A connection to Soduto's listener on this computer
    static func connect(port: UInt16) -> MirrorChannel {
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? 0, using: .tcp)
        return MirrorChannel(connection: connection)
    }

    /// Called on `queue` for every message
    func onFrame(_ handler: (@Sendable (UInt8, Data) -> Void)?) {
        lock.lock(); frameHandler = handler; lock.unlock()
    }

    /// Called once, on `queue`, when the connection is gone
    func onClose(_ handler: (@Sendable () -> Void)?) {
        lock.lock(); closeHandler = handler; lock.unlock()
    }

    /// Called once, on `queue`, when a connection made with `connect` is up
    func onReady(_ handler: (@Sendable () -> Void)?) {
        lock.lock(); readyHandler = handler; lock.unlock()
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.lock.lock(); let handler = self.readyHandler; self.readyHandler = nil; self.lock.unlock()
                handler?()
            case .failed, .cancelled:
                self.finish()
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveNext()
    }

    private func receiveNext() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                for message in self.reader.feed(data) {
                    self.lock.lock(); let handler = self.frameHandler; self.lock.unlock()
                    handler?(message.kind, message.payload)
                }
            }
            if isComplete || error != nil {
                self.finish()
            } else {
                self.receiveNext()
            }
        }
    }

    func send(_ kind: MirrorWire.Kind, _ payload: Data = Data()) {
        connection.send(content: MirrorWire.frame(kind, payload), completion: .contentProcessed { _ in })
    }

    func send<T: Encodable>(_ kind: MirrorWire.Kind, json value: T) {
        send(kind, MirrorWire.encode(value))
    }

    func close() {
        connection.cancel()
        finish()
    }

    private func finish() {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let handler = closeHandler
        closeHandler = nil
        frameHandler = nil
        lock.unlock()
        handler?()
    }
}

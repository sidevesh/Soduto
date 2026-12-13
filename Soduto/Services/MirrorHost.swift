//
//  MirrorHost.swift
//  Soduto
//
//  Copyright © 2026 Soduto. All rights reserved.
//

import AppKit
import Combine
import Foundation
import Network
import os

// Every mirroring window is a Soduto Mirror process of its own (see MirrorWire). This is Soduto's side of it:
// the listener the windows connect to, the starting of a window (a named copy of the helper for an app, with the
// shared helper as the fallback), and the relaying between a window and the phone.

// MARK: - Listener

/// Soduto's listener on the loopback interface. A window that is started connects here and says the token it
/// was given, which is how it is matched to what asked for it.
@MainActor
final class MirrorHostServer {

    static let shared = MirrorHostServer()

    private var listener: NWListener?
    private var port: UInt16?
    private var waiting: [@MainActor (UInt16?) -> Void] = []
    private var claims: [String: @MainActor (MirrorChannel) -> Void] = [:]
    private var claimed = Set<ObjectIdentifier>()

    /// Calls `body` with the port once the listener is up (nil if it can't be)
    func whenListening(_ body: @escaping @MainActor (UInt16?) -> Void) {
        if let port { body(port); return }
        waiting.append(body)
        if listener == nil { startListening() }
    }

    func register(token: String, _ handler: @escaping @MainActor (MirrorChannel) -> Void) {
        claims[token] = handler
    }

    func unregister(token: String) {
        claims.removeValue(forKey: token)
    }

    private func startListening() {
        let parameters = NWParameters.tcp
        // Only this computer
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        guard let listener = try? NWListener(using: parameters) else {
            finishWaiting(port: nil)
            return
        }
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            let channel = MirrorChannel(connection: connection)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.accept(channel) }
            }
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            switch state {
            case .ready:
                let port = listener?.port?.rawValue
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.listening(on: port) }
                }
            case .failed, .cancelled:
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.listenerGone() }
                }
            default:
                break
            }
        }
        listener.start(queue: .main)
    }

    private func listening(on port: UInt16?) {
        self.port = port
        finishWaiting(port: port)
    }

    private func listenerGone() {
        listener = nil
        port = nil
        finishWaiting(port: nil)
    }

    private func finishWaiting(port: UInt16?) {
        let list = waiting
        waiting = []
        for body in list { body(port) }
    }

    private func accept(_ channel: MirrorChannel) {
        channel.onFrame { [weak self, weak channel] kind, payload in
            guard kind == MirrorWire.Kind.ready.rawValue, let channel else { return }
            let token = String(decoding: payload, as: UTF8.self)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.claim(token, by: channel) }
            }
        }
        channel.start()
        // Whoever doesn't say who it is is not a window
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak channel] in
            MainActor.assumeIsolated {
                guard let self, let channel, !self.claimed.contains(ObjectIdentifier(channel)) else { return }
                channel.close()
            }
        }
    }

    private func claim(_ token: String, by channel: MirrorChannel) {
        guard let handler = claims.removeValue(forKey: token) else { channel.close(); return }
        claimed.insert(ObjectIdentifier(channel))
        handler(channel)
    }
}


// MARK: - Starting a window

/// Where the helper app is: inside Soduto
enum MirrorHelper {
    static var baseURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/Soduto Mirror.app")
    }

    static func open(_ url: URL, port: UInt16, token: String, label: String?, offset: Int,
                     completion: @escaping @MainActor (Error?) -> Void) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = true
        var arguments = ["--port", String(port), "--token", token, "--offset", String(offset)]
        if let label { arguments += ["--label", label] }
        configuration.arguments = arguments
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { completion(error) }
            }
        }
    }
}

/// One try at starting a helper: it succeeds when the helper connects, and fails if it can't be opened or doesn't
/// connect in time
@MainActor
final class MirrorLaunchAttempt {

    private let url: URL
    private let label: String?
    private let offset: Int
    private let timeout: TimeInterval
    private let token = UUID().uuidString
    private let onConnected: @MainActor (MirrorChannel) -> Void
    private let onFailed: @MainActor () -> Void
    private var finished = false
    private var timeoutWork: DispatchWorkItem?

    init(url: URL, label: String?, offset: Int, timeout: TimeInterval,
         onConnected: @escaping @MainActor (MirrorChannel) -> Void, onFailed: @escaping @MainActor () -> Void) {
        self.url = url
        self.label = label
        self.offset = offset
        self.timeout = timeout
        self.onConnected = onConnected
        self.onFailed = onFailed
    }

    func start(port: UInt16) {
        MirrorHostServer.shared.register(token: token) { [weak self] channel in self?.connected(channel) }
        MirrorHelper.open(url, port: port, token: token, label: label, offset: offset) { [weak self] error in
            if let error {
                Logger.services.error("Mirror: could not open \(self?.url.lastPathComponent ?? "", privacy: .public): \(error.localizedDescription, privacy: .public)")
                self?.fail()
            }
        }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.fail() }
        }
        timeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
    }

    func cancel() {
        finished = true
        timeoutWork?.cancel()
        MirrorHostServer.shared.unregister(token: token)
    }

    private func connected(_ channel: MirrorChannel) {
        guard !finished else { channel.close(); return }
        finished = true
        timeoutWork?.cancel()
        onConnected(channel)
    }

    private func fail() {
        guard !finished else { return }
        finished = true
        timeoutWork?.cancel()
        MirrorHostServer.shared.unregister(token: token)
        onFailed()
    }
}


// MARK: - Named copies

/// The Dock and the app switcher take an app's name from its bundle, and each bundle has one name. So a window
/// of one of the phone's apps is run from a copy of the helper that has that app's name: a few megabytes each,
/// made the first time the app is opened (and again when Soduto is updated).
@MainActor
enum MirrorNamedCopies {

    private static var folder: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Mirror Apps", isDirectory: true)
    }

    /// A stamp of the shared helper, so copies made from an older one are made again
    private static func stamp() -> String {
        let executable = MirrorHelper.baseURL.appendingPathComponent("Contents/MacOS/Soduto Mirror")
        let attributes = try? FileManager.default.attributesOfItem(atPath: executable.path)
        let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
        let date = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(size)-\(Int(date))"
    }

    private static func readInfo(at bundle: URL) -> [String: Any]? {
        let url = bundle.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any]
    }

    /// The copy of the helper for this app, made if it isn't there; nil if it couldn't be made
    static func copy(for app: MirrorApp) -> URL? {
        guard let folder else { return nil }
        let safe = String(app.id.unicodeScalars.map { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "." || scalar == "-" ? Character(scalar) : "-"
        })
        let destination = folder.appendingPathComponent("\(safe).app")
        let stamp = stamp()
        if let info = readInfo(at: destination), info["SodutoCopyStamp"] as? String == stamp, info["CFBundleName"] as? String == app.label {
            return destination
        }
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            if manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
            try manager.copyItem(at: MirrorHelper.baseURL, to: destination)
            guard var info = readInfo(at: destination) else { return nil }
            let baseIdentifier = (info["CFBundleIdentifier"] as? String) ?? "com.soduto.Soduto-Mirror"
            info["CFBundleName"] = app.label
            info["CFBundleDisplayName"] = app.label
            info["CFBundleIdentifier"] = "\(baseIdentifier).\(safe)"
            info["SodutoCopyStamp"] = stamp
            let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try data.write(to: destination.appendingPathComponent("Contents/Info.plist"))
            removeQuarantine(from: destination)
            sign(destination)
            return destination
        } catch {
            Logger.services.error("Mirror: could not make a copy of the helper for \(app.label, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// A copy written by Soduto may carry the mark that makes macOS ask whether to open a downloaded app
    private static func removeQuarantine(from bundle: URL) {
        let name = "com.apple.quarantine"
        _ = removexattr(bundle.path, name, XATTR_NOFOLLOW)
        if let enumerator = FileManager.default.enumerator(at: bundle, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator {
                _ = removexattr(url.path, name, XATTR_NOFOLLOW)
            }
        }
    }

    /// Changing the Info.plist breaks the copy's seal: this makes a new one (best effort: the copy opens without)
    private static func sign(_ bundle: URL) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["--force", "--deep", "--sign", "-", bundle.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            Logger.services.notice("Mirror: could not sign a copy of the helper: \(error.localizedDescription, privacy: .public)")
        }
    }
}


// MARK: - Self-test

/// Starts the helper once the way windows are started, to see whether macOS lets it open: the shared one, and a
/// copy with another name
@MainActor
enum MirrorSelfTest {

    struct Result {
        var shared: Bool
        var named: Bool
    }

    static func run(_ completion: @escaping @MainActor (Result) -> Void) {
        MirrorHostServer.shared.whenListening { port in
            guard let port else { completion(Result(shared: false, named: false)); return }
            probe(MirrorHelper.baseURL, label: nil, port: port, timeout: 12) { shared in
                let app = MirrorApp(id: "soduto.selftest", label: "Soduto Test", icon: nil)
                guard shared, let copy = MirrorNamedCopies.copy(for: app) else {
                    completion(Result(shared: shared, named: false))
                    return
                }
                probe(copy, label: app.label, port: port, timeout: 8) { named in
                    completion(Result(shared: shared, named: named))
                }
            }
        }
    }

    private static func probe(_ url: URL, label: String?, port: UInt16, timeout: TimeInterval, done: @escaping @MainActor (Bool) -> Void) {
        var attempt: MirrorLaunchAttempt?
        attempt = MirrorLaunchAttempt(url: url, label: label, offset: 0, timeout: timeout,
                                      onConnected: { channel in
            channel.send(.close)
            channel.close()
            attempt = nil
            done(true)
        }, onFailed: {
            attempt = nil
            done(false)
        })
        attempt?.start(port: port)
    }
}


// MARK: - Host

/// One window, as seen from Soduto: the helper process that shows it, and the session on the phone it stands for.
@MainActor
final class MirrorHost {

    let key: MirrorService.Key
    let device: Device
    let screen: Bool
    let app: MirrorApp?
    /// The phone's sound, shared by this phone's windows (nil when it is turned off in Settings)
    let audio: MirrorAudioSource?
    var onEnded: (() -> Void)?
    var onSwitchToScreen: (() -> Void)?
    private weak var service: MirrorService?
    private let offset: Int
    private var attempt: MirrorLaunchAttempt?
    private var channel: MirrorChannel?
    private var videoTask: DownloadTask?
    private var audioSubscription: AnyCancellable?
    private var ended = false
    private var stopSent = false

    init(key: MirrorService.Key, device: Device, screen: Bool, app: MirrorApp?, audio: MirrorAudioSource?, offset: Int, service: MirrorService) {
        self.key = key
        self.device = device
        self.screen = screen
        self.app = app
        self.audio = audio
        self.offset = offset
        self.service = service
    }

    // MARK: Starting

    func launch() {
        MirrorHostServer.shared.whenListening { [weak self] port in
            guard let self, !self.ended else { return }
            guard let port else { self.failed(); return }
            self.launch(port: port, named: self.app != nil && MirrorSettings.namedWindows)
        }
    }

    /// An app's window starts from a copy of the helper with the app's name; if that doesn't work out the shared
    /// helper opens it (with the app's name and icon set as far as a running process can)
    private func launch(port: UInt16, named: Bool) {
        var url = MirrorHelper.baseURL
        var usingCopy = false
        if named, let app, let copy = MirrorNamedCopies.copy(for: app) {
            url = copy
            usingCopy = true
        }
        let attempt = MirrorLaunchAttempt(url: url, label: app?.label, offset: offset, timeout: usingCopy ? 6 : 12,
                                          onConnected: { [weak self] channel in self?.connected(channel) },
                                          onFailed: { [weak self] in
            guard let self, !self.ended else { return }
            if usingCopy {
                Logger.services.notice("Mirror: the copy of the helper for an app didn't start; using the shared helper")
                self.launch(port: port, named: false)
            } else {
                self.failed()
            }
        })
        self.attempt = attempt
        attempt.start(port: port)
    }

    private func failed() {
        guard !ended else { return }
        service?.helperFailed(self)
    }

    private func connected(_ channel: MirrorChannel) {
        attempt = nil
        self.channel = channel
        channel.onFrame { [weak self] kind, payload in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.handle(kind, payload) }
            }
        }
        channel.onClose { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.helperGone() }
            }
        }
        let state = MirrorAudioState(available: audio?.hasAudio ?? false, muted: audio?.isMuted ?? false, enabled: audio != nil)
        channel.send(.hello, json: MirrorHello(screen: screen, deviceName: device.name, app: app,
                                               frameRate: MirrorSettings.frameRate, bitrateMbps: MirrorSettings.bitrateMbps,
                                               keepAwake: MirrorSettings.keepAwake, screenOff: MirrorSettings.screenOff,
                                               zoom: MirrorSettings.zoom, audio: state))
        if let audio {
            // The publishers say what the values are about to be: they are passed on as they are
            audioSubscription = Publishers.CombineLatest(audio.$hasAudio, audio.$isMuted).sink { [weak channel] available, muted in
                channel?.send(.audio, json: MirrorAudioState(available: available, muted: muted, enabled: true))
            }
        }
    }

    /// The window is closed, or its process is gone
    private func helperGone() {
        guard !ended else { return }
        onEnded?()
    }

    // MARK: From the window

    private func handle(_ rawKind: UInt8, _ payload: Data) {
        guard !ended, let kind = MirrorWire.Kind(rawValue: rawKind) else { return }
        switch kind {
        case .start:
            if let request = MirrorWire.decode(MirrorStartRequest.self, from: payload) { sendStart(request) }
        case .control:
            send(DataPacket(type: DataPacket.mirrorControlPacketType, body: [
                "data": payload.base64EncodedString() as AnyObject,
                "session": NSNumber(value: key.session),
            ]))
        case .stop:
            sendStop()
        case .toggleMute:
            audio?.toggleMute()
        case .saveZoom:
            if let zoom = Double(String(decoding: payload, as: UTF8.self)) {
                UserDefaults.standard.set(zoom, forKey: MirrorSettings.zoomKey)
            }
        case .switchToScreen:
            onSwitchToScreen?()
        default:
            break
        }
    }

    private func send(_ packet: DataPacket) {
        service?.send(packet, to: device)
    }

    private func sendStart(_ request: MirrorStartRequest) {
        send(DataPacket(type: DataPacket.mirrorRequestPacketType, body: [
            "action": "start" as AnyObject,
            "mode": (request.screen ? "screen" : "apps") as AnyObject,
            "maxSize": NSNumber(value: 1920),
            "width": NSNumber(value: request.width),
            "height": NSNumber(value: request.height),
            "dpi": NSNumber(value: request.dpi),
            "maxFps": NSNumber(value: request.maxFps),
            "bitrate": NSNumber(value: request.bitrate),
            // The sound comes in a session of its own, shared by every window
            "audio": NSNumber(value: false),
            "keepAwake": NSNumber(value: request.keepAwake),
            "session": NSNumber(value: key.session),
        ]))
    }

    private func sendStop() {
        guard !stopSent else { return }
        stopSent = true
        send(DataPacket(type: DataPacket.mirrorRequestPacketType, body: [
            "action": "stop" as AnyObject,
            "session": NSNumber(value: key.session),
        ]))
    }

    // MARK: From the phone

    func apply(status body: DataPacket.Body) {
        let status = MirrorStatusMessage(state: body["state"] as? String, error: body["error"] as? String,
                                         log: body["log"] as? String, notice: body["notice"] as? String)
        channel?.send(.status, json: status)
    }

    func receiveDeviceData(_ data: Data) {
        channel?.send(.deviceData, data)
    }

    func attachVideo(_ task: DownloadTask) {
        videoTask?.cancel()
        videoTask = task
        guard let channel else { task.cancel(); return }
        channel.send(.videoReset)
        task.start(withDataHandler: { data in
            channel.send(.video, data)
        })
    }

    func videoEnded() {
        videoTask = nil
        channel?.send(.videoEnded)
    }

    func activate() {
        channel?.send(.activate)
    }

    /// Ends the window and its session on the phone
    func close() {
        guard !ended else { return }
        ended = true
        attempt?.cancel()
        attempt = nil
        audioSubscription = nil
        videoTask?.cancel()
        videoTask = nil
        if channel != nil { sendStop() }
        channel?.send(.close)
        channel?.close()
        channel = nil
    }
}

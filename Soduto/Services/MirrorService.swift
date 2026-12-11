//
//  MirrorService.swift
//  Soduto
//
//  Copyright © 2026 Soduto. All rights reserved.
//

import AppKit
import AVFoundation
import Combine
import CoreMedia
import Foundation
import os

/// Phone Mirroring: the paired phone's apps in a window of their own, like iPhone Mirroring.
///
/// This is a Soduto protocol extension (see protocol-extensions.md in soduto-android). The Soduto Android app
/// runs scrcpy's server through Shizuku, drawing the apps on a virtual display so the phone's own screen is left
/// alone. Its video arrives here as a packet payload (a live H.264 stream), the control channel (input, clipboard,
/// starting apps, resizing) goes back and forth in packets. Other KDE Connect clients don't declare the request
/// packet, so for them the feature doesn't exist.
/// A count shared between the network thread and the video queue
private final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return bytes }
    func add(_ amount: Int) { lock.lock(); bytes += amount; lock.unlock() }
}

public class MirrorService: Service, DownloadTaskDelegate {

    // MARK: Types

    enum ActionId: ServiceAction.Id {
        case open
        case newWindow
    }

    /// One mirroring window: the phone and the session number the phone knows it by
    struct Key: Hashable {
        let device: Device.Id
        let session: Int
    }

    /// An in-flight download that is collected in memory, like the list of apps
    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func append(_ chunk: Data) { lock.lock(); data.append(chunk); lock.unlock() }
        func take() -> Data { lock.lock(); defer { lock.unlock() }; return data }
    }

    // MARK: Service

    public static let serviceId: Service.Id = "com.soduto.services.mirror"

    public let incomingCapabilities = Set<Service.Capability>([
        DataPacket.mirrorStatusPacketType,
        DataPacket.mirrorVideoPacketType,
        DataPacket.mirrorAudioPacketType,
        DataPacket.mirrorDevicePacketType,
        DataPacket.mirrorAppsPacketType,
    ])
    public let outgoingCapabilities = Set<Service.Capability>([
        DataPacket.mirrorRequestPacketType,
        DataPacket.mirrorControlPacketType,
        DataPacket.mirrorAppsRequestPacketType,
    ])

    // MARK: State (main thread)

    private var sessions: [Key: MirrorSession] = [:]
    private var windows: [Key: MirrorWindowController] = [:]
    private var nextSessionNumber: [Device.Id: Int] = [:]
    private var appsCache: [Device.Id: [MirrorSession.App]] = [:]
    private var appsRequestedAt: [Device.Id: Date] = [:]
    private var appDownloads: [Int64: (collector: Collector, deviceId: Device.Id)] = [:]
    private var videoDownloads: [Int64: Key] = [:]
    private var audioDownloads: [Int64: Device.Id] = [:]
    private var audioSources: [Device.Id: MirrorAudioSource] = [:]
    private var audioUsers: [Device.Id: Int] = [:]

    private func key(_ body: DataPacket.Body, _ device: Device) -> Key {
        Key(device: device.id, session: (body["session"] as? NSNumber)?.intValue ?? 0)
    }

    // MARK: Service methods

    public func handleDataPacket(_ dataPacket: DataPacket, fromDevice device: Device, onLink link: DeviceLink) -> Bool {
        switch dataPacket.type {
        case DataPacket.mirrorStatusPacketType:
            MainActor.assumeIsolated {
                let key = self.key(dataPacket.body, device)
                if key.session == 0 { self.audioSources[device.id]?.apply(status: dataPacket.body) }
                else { self.sessions[key]?.apply(status: dataPacket.body) }
            }
        case DataPacket.mirrorVideoPacketType:
            guard let task = dataPacket.downloadTask else { return true }
            MainActor.assumeIsolated {
                let key = self.key(dataPacket.body, device)
                guard let session = self.sessions[key] else { task.cancel(); return }
                self.videoDownloads[task.id] = key
                task.delegate = self
                session.attachVideo(task)
            }
        case DataPacket.mirrorAudioPacketType:
            guard let task = dataPacket.downloadTask else { return true }
            MainActor.assumeIsolated {
                guard let source = self.audioSources[device.id] else { task.cancel(); return }
                self.audioDownloads[task.id] = device.id
                task.delegate = self
                source.attach(task)
            }
        case DataPacket.mirrorDevicePacketType:
            if let encoded = dataPacket.body["data"] as? String, let data = Data(base64Encoded: encoded) {
                MainActor.assumeIsolated { self.sessions[self.key(dataPacket.body, device)]?.receiveDeviceData(data) }
            }
        case DataPacket.mirrorAppsPacketType:
            guard let task = dataPacket.downloadTask else { return true }
            let collector = Collector()
            MainActor.assumeIsolated {
                self.appDownloads[task.id] = (collector, device.id)
                task.delegate = self
            }
            task.start(withDataHandler: { collector.append($0) })
        default:
            return false
        }
        return true
    }

    public func setup(for device: Device) {
        // Nothing to do until a window is opened
    }

    public func cleanup(for device: Device) {
        MainActor.assumeIsolated { self.closeAll(deviceId: device.id) }
    }

    public func actions(for device: Device) -> [ServiceAction] {
        guard device.pairingStatus == .Paired else { return [] }
        guard device.incomingCapabilities.contains(DataPacket.mirrorRequestPacketType) else { return [] }
        var actions = [ServiceAction(id: ActionId.open.rawValue, title: "Mirror Phone",
                                     description: "Show and control the phone in a window",
                                     service: self, device: device, imageName: "iphone.gen3")]
        // The window list belongs to the main thread; anywhere else the menu simply doesn't offer a second window
        let open = Thread.isMainThread && MainActor.assumeIsolated { self.windows.keys.contains { $0.device == device.id } }
        if open {
            actions.append(ServiceAction(id: ActionId.newWindow.rawValue, title: "New Phone Window",
                                         description: "Open another app in a window of its own",
                                         service: self, device: device, imageName: "plus.rectangle.on.rectangle"))
        }
        return actions
    }

    public func performAction(_ id: ServiceAction.Id, forDevice device: Device, userInfo: [String: Any]?) {
        guard let action = ActionId(rawValue: id) else { return }
        MainActor.assumeIsolated { self.open(device: device, newWindow: action == .newWindow) }
    }

    // MARK: Windows and sessions

    /// Opens a mirroring window for a device: the first one, or another one when `newWindow` is set. Without it,
    /// an open window is brought forward instead. Every window is a session of its own on the phone.
    @MainActor
    func open(device: Device, newWindow: Bool = false) {
        let existing = windows.filter { $0.key.device == device.id }
        if !newWindow, let first = existing.min(by: { $0.key.session < $1.key.session }) {
            first.value.show()
            return
        }
        let number = (nextSessionNumber[device.id] ?? 0) + 1
        nextSessionNumber[device.id] = number
        let key = Key(device: device.id, session: number)
        // The phone has one audio output: one audio-only session carries it for as long as any window is open
        var audio: MirrorAudioSource?
        if MirrorSettings.audioEnabled {
            audio = audioSources[device.id] ?? MirrorAudioSource(device: device, service: self)
            audioSources[device.id] = audio
            if audioUsers[device.id, default: 0] == 0 { audio?.start() }
            audioUsers[device.id, default: 0] += 1
        }
        let session = MirrorSession(device: device, id: number, service: self, audio: audio)
        session.apps = appsCache[device.id] ?? []
        session.onNewWindow = { [weak self] in self?.open(device: device, newWindow: true) }
        session.onNeedApps = { [weak self] in self?.request(appsFor: device, minAge: 60) }
        sessions[key] = session
        let window = MirrorWindowController(session: session, offset: existing.count)
        windows[key] = window
        window.onClose = { [weak self] in self?.close(key) }
        window.show()
        let size = window.contentPixelSize
        session.start(width: size.width, height: size.height)
        window.reportSize()
        if appsCache[device.id] == nil { request(appsFor: device) }
    }

    @MainActor
    func close(_ key: Key) {
        guard let session = sessions.removeValue(forKey: key) else { return }
        session.stop()
        if let window = windows.removeValue(forKey: key) {
            window.onClose = nil
            window.close()
        }
        videoDownloads = videoDownloads.filter { $0.value != key }
        if session.audio != nil, let users = audioUsers[key.device] {
            audioUsers[key.device] = users - 1
            if users <= 1 {
                audioSources.removeValue(forKey: key.device)?.stop()
                audioUsers.removeValue(forKey: key.device)
                audioDownloads = audioDownloads.filter { $0.value != key.device }
            }
        }
    }

    @MainActor
    func closeAll(deviceId: Device.Id) {
        for key in sessions.keys where key.device == deviceId { close(key) }
        appDownloads = appDownloads.filter { $0.value.deviceId != deviceId }
        audioSources.removeValue(forKey: deviceId)?.stop()
        audioUsers.removeValue(forKey: deviceId)
        appsCache.removeValue(forKey: deviceId)
        appsRequestedAt.removeValue(forKey: deviceId)
    }

    // MARK: Packets out

    func send(_ packet: DataPacket, to device: Device) {
        device.send(packet)
    }

    /// Asks the phone for its apps, unless that was done less than `minAge` seconds ago (apps get installed and
    /// removed while the windows are open, so the Home grid asks again when it is opened)
    func request(appsFor device: Device, minAge: TimeInterval = 0) {
        if let last = appsRequestedAt[device.id], Date().timeIntervalSince(last) < minAge { return }
        appsRequestedAt[device.id] = Date()
        device.send(DataPacket(type: DataPacket.mirrorAppsRequestPacketType, body: [:]))
    }

    // MARK: DownloadTaskDelegate

    public func downloadTask(_ task: DownloadTask, finishedWithSuccess success: Bool) {
        MainActor.assumeIsolated {
            if let apps = self.appDownloads.removeValue(forKey: task.id), success {
                let list = MirrorSession.parseApps(apps.collector.take())
                self.appsCache[apps.deviceId] = list
                for (key, session) in self.sessions where key.device == apps.deviceId { session.apps = list }
            }
            if let key = self.videoDownloads.removeValue(forKey: task.id) {
                self.sessions[key]?.videoEnded()
            }
            self.audioDownloads.removeValue(forKey: task.id)
        }
    }
}


// MARK: - Session

/// What one open mirroring window shows and does: the state of the phone's side, the apps, the picture, and
/// the clipboard sync while the window is in use.
@MainActor
final class MirrorSession: ObservableObject {

    enum Phase: Equatable {
        /// Asked for, waiting for the phone to answer
        case starting
        case running
        /// The phone said no: its error code
        case failed(String)
        case ended
    }

    struct App: Identifiable, Hashable {
        let id: String // package name
        let label: String
        let icon: NSImage?
        static func == (lhs: App, rhs: App) -> Bool { lhs.id == rhs.id }
        func hash(into hasher: inout Hasher) { hasher.combine(id) }
    }

    // MARK: Published

    @Published private(set) var phase: Phase = .starting
    @Published private(set) var failureLog: String?
    @Published var apps: [App] = []
    /// The size of the picture in the phone's pixels (what touch positions are measured in)
    @Published private(set) var videoSize: CGSize = .zero
    @Published private(set) var hasPicture = false
    @Published var launcherVisible = true
    @Published var chromeVisible = true
    /// How large the apps appear: below 1 they are smaller and more fits, above 1 they are larger
    @Published private(set) var zoom: Double = {
        let saved = UserDefaults.standard.double(forKey: MirrorSettings.zoomKey)
        return saved >= 0.5 && saved <= 2 ? saved : 1
    }()
    /// The app last started here, for the window's title
    @Published private(set) var currentAppLabel: String?

    // MARK: Properties

    let device: Device
    let id: Int
    /// The phone's sound, shared by all of this phone's windows (nil when it is turned off in Settings)
    let audio: MirrorAudioSource?
    var onNewWindow: (() -> Void)?
    var onNeedApps: (() -> Void)?
    var onPreset: ((MirrorSizePreset) -> Void)?
    var onRotate: (() -> Void)?
    /// Whether this is the window the user is working in (only that one pushes the Mac's clipboard)
    var isFrontmost: (() -> Bool)?
    private var lastPoints: (width: Double, height: Double) = (0, 0)
    let renderer = MirrorVideoRenderer()
    /// The view that takes the phone's keyboard input, so focus can go back to it
    weak var inputView: NSView?
    private weak var service: MirrorService?
    private var videoTask: DownloadTask?
    private let videoQueue = DispatchQueue(label: "soduto.mirror.video", qos: .userInteractive)
    private let deviceMessages = ScrcpyDeviceMessageParser()
    private var clipboardTimer: Timer?
    private var lastPasteboardChange = NSPasteboard.general.changeCount
    private var lastResize: (width: Int, height: Int)?
    private var pendingControl = Data()
    private var flushScheduled = false

    var deviceName: String { device.name }

    init(device: Device, id: Int, service: MirrorService, audio: MirrorAudioSource?) {
        self.device = device
        self.id = id
        self.audio = audio
        self.service = service
        deviceMessages.onMessage = { [weak self] message in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.receive(message) }
            }
        }
    }

    // MARK: Lifecycle

    /// Asks the phone to start, with a virtual display this many pixels large
    func start(width: Int, height: Int) {
        phase = .starting
        lastResize = (width, height)
        service?.send(DataPacket(type: DataPacket.mirrorRequestPacketType, body: [
            "action": "start" as AnyObject,
            "width": NSNumber(value: width),
            "height": NSNumber(value: height),
            "dpi": NSNumber(value: MirrorSession.dpi),
            "maxFps": NSNumber(value: MirrorSettings.frameRate),
            "bitrate": NSNumber(value: MirrorSettings.bitrateMbps * 1_000_000),
            // The sound comes in a session of its own, shared by every window
            "audio": NSNumber(value: false),
            "keepAwake": NSNumber(value: MirrorSettings.keepAwake),
            "session": NSNumber(value: id),
        ]), to: device)
    }

    func stop() {
        pendingControl = Data()
        service?.send(DataPacket(type: DataPacket.mirrorRequestPacketType, body: [
            "action": "stop" as AnyObject,
            "session": NSNumber(value: id),
        ]), to: device)
        videoTask?.cancel()
        videoTask = nil
        clipboardTimer?.invalidate()
        clipboardTimer = nil
        phase = .ended
    }

    /// Try again after the user fixed whatever the phone complained about
    func retry(width: Int, height: Int) {
        failureLog = nil
        hasPicture = false
        start(width: width, height: height)
    }

    /// The virtual display is 320 dpi: at 2 pixels per point, a window point is one density-independent pixel,
    /// like the phone's own screen. Zooming changes how many pixels (so how many dp) the window gets.
    static let dpi = 320
    var pixelsPerPoint: Double { 2 / zoom }

    // MARK: Packets in

    func apply(status body: DataPacket.Body) {
        switch body["state"] as? String {
        case "running":
            phase = .running
            beginClipboardSync()
        case "error":
            failureLog = body["log"] as? String
            phase = .failed(body["error"] as? String ?? "unknown")
        case "idle":
            if phase == .running { phase = .ended }
        default:
            break
        }
    }

    static func parseApps(_ data: Data) -> [App] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = object["apps"] as? [[String: Any]] else { return [] }
        return list.compactMap { entry in
            guard let package = entry["package"] as? String, let label = entry["label"] as? String else { return nil }
            let icon = (entry["icon"] as? String).flatMap { Data(base64Encoded: $0) }.flatMap { NSImage(data: $0) }
            return App(id: package, label: label, icon: icon)
        }
    }

    func attachVideo(_ task: DownloadTask) {
        videoTask?.cancel()
        videoTask = task

        let parser = ScrcpyVideoParser()
        let renderer = self.renderer
        parser.onCodec = { codec in
            if codec != ScrcpyVideoParser.codecH264 { Logger.services.error("Mirror: unexpected video codec \(codec, privacy: .public)") }
        }
        parser.onSession = { [weak self] width, height in
            renderer.reset()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.videoSize = CGSize(width: width, height: height) }
            }
        }
        parser.onConfig = { renderer.configure(fromAnnexB: $0) }
        // If the Mac falls behind (asleep, busy), the bytes waiting to be read pile up. Frames can't be dropped one by
        // one (each depends on the last), so everything is skipped until the next key frame, which is asked for.
        let backlog = ByteCounter()
        var skipping = false
        parser.onFrame = { [weak self] frame in
            if backlog.value > Self.maxVideoBacklog, !skipping {
                skipping = true
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.send(ScrcpyControl.resetVideo()) }
                }
            }
            if skipping {
                guard frame.isKeyFrame, backlog.value <= Self.maxVideoBacklog else { return }
                skipping = false
            }
            let first = renderer.display(frame)
            if first {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.hasPicture = true }
                }
            }
        }
        let queue = videoQueue
        task.start(withDataHandler: { data in
            backlog.add(data.count)
            queue.async {
                parser.feed(data)
                backlog.add(-data.count)
            }
        })
    }

    /// Video bytes waiting to be read before frames are skipped: about a second and a half at 16 Mbit/s
    private static let maxVideoBacklog = 3 * 1024 * 1024

    func videoEnded() {
        videoTask = nil
        if phase == .running { phase = .ended }
    }

    func receiveDeviceData(_ data: Data) {
        deviceMessages.feed(data)
    }

    // MARK: Control

    /// Queues a control message. Messages queued within a few milliseconds leave in one packet: the phone writes
    /// them to the server's socket one after the other, which is the same as separate packets but a dragging
    /// pointer no longer costs a packet (and an encryption) for every event.
    func send(_ message: Data) {
        guard phase == .running || phase == .starting else { return }
        pendingControl.append(message)
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.004) { [weak self] in
            MainActor.assumeIsolated { self?.flushControl() }
        }
    }

    private func flushControl() {
        flushScheduled = false
        guard !pendingControl.isEmpty else { return }
        let data = pendingControl
        pendingControl = Data()
        service?.send(DataPacket(type: DataPacket.mirrorControlPacketType, body: [
            "data": data.base64EncodedString() as AnyObject,
            "session": NSNumber(value: id),
        ]), to: device)
    }

    func startApp(_ app: App) {
        send(ScrcpyControl.startApp(app.id))
        currentAppLabel = app.label
        launcherVisible = false
    }

    func goBack() {
        send(ScrcpyControl.back(action: ScrcpyControl.actionDown))
        send(ScrcpyControl.back(action: ScrcpyControl.actionUp))
    }

    func showLauncher() {
        launcherVisible = true
        onNeedApps?()
    }

    /// The window changed size: the phone's virtual display follows it
    func resize(widthPoints: CGFloat, heightPoints: CGFloat) {
        lastPoints = (Double(widthPoints), Double(heightPoints))
        let width = Int(Double(widthPoints) * pixelsPerPoint)
        let height = Int(Double(heightPoints) * pixelsPerPoint)
        guard width > 0, height > 0, lastResize?.width != width || lastResize?.height != height else { return }
        lastResize = (width, height)
        send(ScrcpyControl.resizeDisplay(width: width, height: height))
    }

    private static let zoomSteps: [Double] = [0.75, 0.9, 1, 1.15, 1.3, 1.5]

    func zoomIn() { stepZoom(+1) }
    func zoomOut() { stepZoom(-1) }
    func resetZoom() { setZoom(1) }

    private func stepZoom(_ direction: Int) {
        let steps = Self.zoomSteps
        let index = steps.enumerated().min { abs($0.element - zoom) < abs($1.element - zoom) }?.offset ?? 2
        setZoom(steps[max(0, min(steps.count - 1, index + direction))])
    }

    private func setZoom(_ value: Double) {
        guard value != zoom else { return }
        zoom = value
        UserDefaults.standard.set(value, forKey: MirrorSettings.zoomKey)
        // The window stays as it is; the phone gets a display with more or fewer pixels, so the apps scale
        lastResize = nil
        resize(widthPoints: CGFloat(lastPoints.width), heightPoints: CGFloat(lastPoints.height))
    }

    // MARK: Clipboard

    /// While the window is in use: what is copied on the Mac goes to the phone; what the phone copies comes here
    /// by itself (scrcpy's server sends every change)
    private func beginClipboardSync() {
        guard clipboardTimer == nil else { return }
        // Only what is copied from now on goes to the phone: whatever was on the clipboard before is the user's
        // business until they copy or paste in this window
        lastPasteboardChange = NSPasteboard.general.changeCount
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pushPasteboardIfChanged() }
        }
        RunLoop.main.add(timer, forMode: .common)
        clipboardTimer = timer
    }

    private func pushPasteboardIfChanged() {
        let change = NSPasteboard.general.changeCount
        guard change != lastPasteboardChange else { return }
        lastPasteboardChange = change
        pushPasteboard()
    }

    private func pushPasteboard() {
        guard NSApp.isActive, isFrontmost?() ?? true, let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        send(ScrcpyControl.setClipboard(text, paste: false))
    }

    /// Command-V in the window: the Mac's clipboard goes to the phone, then the phone pastes it
    func pasteFromMac() {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        lastPasteboardChange = NSPasteboard.general.changeCount
        send(ScrcpyControl.setClipboard(text, paste: true))
    }

    /// Command-C / Command-X: the phone presses its copy (cut) key; the text comes back as a clipboard message
    func copyOnPhone(cut: Bool) {
        send(ScrcpyControl.getClipboard(copyKey: cut ? 2 : 1))
    }

    private func receive(_ message: ScrcpyDeviceMessageParser.Message) {
        switch message {
        case .clipboard(let text):
            let pasteboard = NSPasteboard.general
            guard pasteboard.string(forType: .string) != text else { return }
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            lastPasteboardChange = pasteboard.changeCount
        case .clipboardAck:
            break
        }
    }
}


// MARK: - Settings

/// What the Mirroring tab in Settings sets: read when a window opens, so changes apply to new windows
enum MirrorSettings {
    static let frameRateKey = "MirrorFrameRate"
    static let bitrateKey = "MirrorBitrateMbps"
    static let audioKey = "MirrorAudio"
    static let keepAwakeKey = "MirrorKeepAwake"
    static let zoomKey = "MirrorZoom"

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
}


// MARK: - Audio source

/// The phone's sound for all of one phone's windows: an audio-only session on the phone (session 0) that starts
/// with the first window and ends with the last, so closing one window never cuts the sound of another.
@MainActor
final class MirrorAudioSource: ObservableObject {

    @Published private(set) var hasAudio = false
    @Published var isMuted = false

    private let device: Device
    private weak var service: MirrorService?
    private var task: DownloadTask?
    private let player = MirrorAudioPlayer()
    private let queue = DispatchQueue(label: "soduto.mirror.audio", qos: .userInteractive)

    init(device: Device, service: MirrorService) {
        self.device = device
        self.service = service
    }

    func start() {
        service?.send(DataPacket(type: DataPacket.mirrorRequestPacketType, body: [
            "action": "start" as AnyObject,
            "video": NSNumber(value: false),
            "audio": NSNumber(value: true),
            "session": NSNumber(value: 0),
        ]), to: device)
    }

    func stop() {
        service?.send(DataPacket(type: DataPacket.mirrorRequestPacketType, body: [
            "action": "stop" as AnyObject,
            "session": NSNumber(value: 0),
        ]), to: device)
        task?.cancel()
        task = nil
        player.stop()
        hasAudio = false
    }

    /// The phone's answer: if it can't capture audio there is simply no sound and no speaker button
    func apply(status body: DataPacket.Body) {
        if body["state"] as? String == "error" { hasAudio = false }
    }

    func attach(_ task: DownloadTask) {
        self.task?.cancel()
        self.task = task

        let parser = ScrcpyAudioParser()
        let player = self.player
        parser.onCodec = { [weak self] codec in
            let usable = codec == ScrcpyAudioParser.codecRaw
            if usable { player.start() }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.hasAudio = usable }
            }
        }
        parser.onSamples = { player.play($0) }
        let queue = self.queue
        task.start(withDataHandler: { data in
            queue.async { parser.feed(data) }
        })
    }

    func toggleMute() {
        isMuted.toggle()
        player.setMuted(isMuted)
    }
}


// MARK: - Audio player

/// Plays the phone's raw PCM through the Mac's speakers. Buffers are played as they arrive; if playback falls
/// behind (the network stalled and caught up), the late ones are dropped to keep the sound in step with the picture.
final class MirrorAudioPlayer: @unchecked Sendable {

    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(ScrcpyAudioParser.sampleRate),
                                       channels: AVAudioChannelCount(ScrcpyAudioParser.channels), interleaved: true)!
    private let lock = NSLock()
    private var running = false
    private var queuedFrames = 0
    /// Most audio kept waiting before the late buffers are dropped: a third of a second
    private let maxQueuedFrames = ScrcpyAudioParser.sampleRate / 3

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard !running else { return }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
            node.play()
            running = true
        } catch {
            Logger.services.error("Mirror: could not start audio playback: \(error.localizedDescription, privacy: .public)")
        }
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        guard running else { return }
        running = false
        node.stop()
        engine.stop()
        engine.detach(node)
        queuedFrames = 0
    }

    func setMuted(_ muted: Bool) {
        node.volume = muted ? 0 : 1
    }

    func play(_ samples: Data) {
        let bytesPerFrame = ScrcpyAudioParser.channels * MemoryLayout<Int16>.size
        let frames = samples.count / bytesPerFrame
        guard frames > 0 else { return }

        lock.lock()
        guard running, queuedFrames + frames <= maxQueuedFrames else {
            lock.unlock()
            return
        }
        queuedFrames += frames
        lock.unlock()

        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        samples.withUnsafeBytes { raw in
            guard let source = raw.baseAddress, let destination = buffer.audioBufferList.pointee.mBuffers.mData else { return }
            memcpy(destination, source, frames * bytesPerFrame)
        }
        node.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.queuedFrames = max(0, self.queuedFrames - frames)
            self.lock.unlock()
        }
    }
}


// MARK: - Video renderer

/// Shows the H.264 frames of the phone's video: Core Media wants length-prefixed NAL units and a format
/// description made from the stream's parameter sets, then a display layer decodes and shows them as they come.
final class MirrorVideoRenderer: @unchecked Sendable {

    let layer = AVSampleBufferDisplayLayer()

    private var formatDescription: CMVideoFormatDescription?
    private var sps: Data?
    private var pps: Data?
    private var shownAFrame = false

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
    }

    /// A new capture session (the picture size changed): drop what is queued, a configuration and key frame follow
    func reset() {
        layer.sampleBufferRenderer.flush(removingDisplayedImage: false, completionHandler: nil)
        formatDescription = nil
    }

    func configure(fromAnnexB data: Data) {
        updateParameterSets(from: H264.nalUnits(in: data))
    }

    /// Returns true for the first frame that was shown
    @discardableResult
    func display(_ frame: ScrcpyVideoParser.Frame) -> Bool {
        let nals = H264.nalUnits(in: frame.data)
        // A key frame may carry its own parameter sets
        updateParameterSets(from: nals)
        let slices = nals.filter { type in
            let t = H264.type(of: type)
            return t >= 1 && t <= 5
        }
        guard !slices.isEmpty, let formatDescription else { return false }

        let avcc = H264.lengthPrefixed(slices)
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: avcc.count, flags: 0, blockBufferOut: &block) == kCMBlockBufferNoErr,
              let block else { return false }
        let copied = avcc.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count)
        }
        guard copied == kCMBlockBufferNoErr else { return false }

        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: frame.pts, timescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        var size = avcc.count
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: formatDescription,
                                        sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sampleBuffer) == noErr,
              let sampleBuffer else { return false }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            // Live video: show each frame as soon as it is decoded
            CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            if !frame.isKeyFrame {
                CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }

        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed {
            renderer.flush()
        }
        renderer.enqueue(sampleBuffer)

        let first = !shownAFrame
        shownAFrame = true
        return first
    }

    private func updateParameterSets(from nals: [Data]) {
        var changed = false
        for nal in nals {
            switch H264.type(of: nal) {
            case 7 where nal != sps:
                sps = nal
                changed = true
            case 8 where nal != pps:
                pps = nal
                changed = true
            default:
                break
            }
        }
        guard changed || formatDescription == nil, let sps, let pps else { return }

        var description: CMFormatDescription?
        let status = sps.withUnsafeBytes { spsBytes in
            pps.withUnsafeBytes { ppsBytes -> OSStatus in
                guard let spsBase = spsBytes.bindMemory(to: UInt8.self).baseAddress,
                      let ppsBase = ppsBytes.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                let pointers = [spsBase, ppsBase]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: 2,
                                                                           parameterSetPointers: pointers, parameterSetSizes: sizes,
                                                                           nalUnitHeaderLength: 4, formatDescriptionOut: &description)
            }
        }
        if status == noErr { formatDescription = description }
        else { Logger.services.error("Mirror: could not read the video's parameter sets (\(status, privacy: .public))") }
    }
}


// MARK: - Data packets

extension DataPacket {

    static let mirrorRequestPacketType = "kdeconnect.mirror.request"
    static let mirrorControlPacketType = "kdeconnect.mirror.control"
    static let mirrorAppsRequestPacketType = "kdeconnect.mirror.apps.request"
    static let mirrorStatusPacketType = "kdeconnect.mirror.status"
    static let mirrorVideoPacketType = "kdeconnect.mirror.video"
    static let mirrorAudioPacketType = "kdeconnect.mirror.audio"
    static let mirrorDevicePacketType = "kdeconnect.mirror.device"
    static let mirrorAppsPacketType = "kdeconnect.mirror.apps"
}

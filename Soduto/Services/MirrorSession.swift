//
//  MirrorSession.swift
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

/// A count shared between the network thread and the video queue
final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return bytes }
    func add(_ amount: Int) { lock.lock(); bytes += amount; lock.unlock() }
}


// MARK: - Session

/// What one open mirroring window shows and does: the state of the phone's side, the apps, the picture, and
/// the clipboard sync while the window is in use.
@MainActor
final class MirrorSession: ObservableObject {

    /// What a window shows: the phone's apps on a virtual display of their own, or the phone's own screen
    enum Mode { case apps, screen }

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
    /// Trouble the phone reported while mirroring carries on (a code, see the notice banner)
    @Published var notice: String?
    /// Whether the phone's own screen is turned off (screen windows)
    @Published private(set) var phoneScreenOff = false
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
    let mode: Mode
    /// An app to start as soon as the phone is ready (when opened from the Phone Apps menu)
    var pendingApp: String?
    var onSwitchToScreen: (() -> Void)?
    private var screenOffSent = false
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

    init(device: Device, id: Int, service: MirrorService, audio: MirrorAudioSource?, mode: Mode = .apps) {
        self.device = device
        self.id = id
        self.mode = mode
        self.launcherVisible = mode == .apps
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
            "mode": (mode == .screen ? "screen" : "apps") as AnyObject,
            "maxSize": NSNumber(value: 1920),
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
        if let code = body["notice"] as? String { notice = code }
        switch body["state"] as? String {
        case "running":
            phase = .running
            beginClipboardSync()
            if mode == .screen, MirrorSettings.screenOff, !screenOffSent {
                screenOffSent = true
                setPhoneScreen(on: false)
            }
            if let package = pendingApp, let app = apps.first(where: { $0.id == package }) {
                pendingApp = nil
                startApp(app)
            }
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

    /// The phone's Home key, for windows of the phone's own screen
    func pressHome() {
        send(ScrcpyControl.key(action: ScrcpyControl.actionDown, keycode: AndroidKey.home))
        send(ScrcpyControl.key(action: ScrcpyControl.actionUp, keycode: AndroidKey.home))
    }

    func showRecents() {
        send(ScrcpyControl.key(action: ScrcpyControl.actionDown, keycode: AndroidKey.appSwitch))
        send(ScrcpyControl.key(action: ScrcpyControl.actionUp, keycode: AndroidKey.appSwitch))
    }

    func showNotifications() {
        send(ScrcpyControl.expandNotificationPanel())
    }

    func setPhoneScreen(on: Bool) {
        phoneScreenOff = !on
        send(ScrcpyControl.setDisplayPower(on: on))
    }

    func dismissNotice() {
        notice = nil
    }

    func goBack() {
        send(ScrcpyControl.back(action: ScrcpyControl.actionDown))
        send(ScrcpyControl.back(action: ScrcpyControl.actionUp))
    }

    func showLauncher() {
        if mode == .screen {
            pressHome()
            return
        }
        launcherVisible = true
        onNeedApps?()
    }

    /// The window changed size: the phone's virtual display follows it
    func resize(widthPoints: CGFloat, heightPoints: CGFloat) {
        // The phone's own screen has the size it has
        guard mode == .apps else { return }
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
        guard mode == .apps, value != zoom else { return }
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

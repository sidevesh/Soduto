//
//  MirrorSession.swift
//  Soduto
//
//  Copyright © 2026 Soduto. All rights reserved.
//

import AppKit
import Combine
import Foundation
import os

/// A count shared between the network thread and the video queue
final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return bytes }
    func add(_ amount: Int) { lock.lock(); bytes += amount; lock.unlock() }
}


// MARK: - Transport

/// How a window reaches the phone: through Soduto, which holds the connection (see MirrorWire)
@MainActor
protocol MirrorSessionTransport: AnyObject {
    func start(_ request: MirrorStartRequest)
    func stop()
    func control(_ data: Data)
    func toggleMute()
    func saveZoom(_ zoom: Double)
}


// MARK: - Video

/// Turns the bytes of the phone's video into pictures, on a queue of its own. If the Mac falls behind (asleep,
/// busy), the bytes waiting to be read pile up. Frames can't be dropped one by one (each depends on the last),
/// so everything is skipped until the next key frame, which is asked for.
final class MirrorVideoPipeline: @unchecked Sendable {

    private let queue = DispatchQueue(label: "soduto.mirror.video", qos: .userInteractive)
    private let backlog = ByteCounter()
    private let renderer: MirrorVideoRenderer
    private var parser: ScrcpyVideoParser?
    private var skipping = false

    /// Called on the video queue: the picture has this size (in the phone's pixels)
    var onSize: (@Sendable (Int, Int) -> Void)?
    var onFirstPicture: (@Sendable () -> Void)?
    var onFallingBehind: (@Sendable () -> Void)?

    /// Video bytes waiting to be read before frames are skipped: about a second and a half at 16 Mbit/s
    private static let maxBacklog = 3 * 1024 * 1024

    init(renderer: MirrorVideoRenderer) {
        self.renderer = renderer
    }

    /// A new stream begins
    func restart() {
        queue.async { [self] in
            parser = makeParser()
            skipping = false
        }
    }

    /// Bytes of the stream, from any thread
    func receive(_ data: Data) {
        backlog.add(data.count)
        queue.async { [self] in
            parser?.feed(data)
            backlog.add(-data.count)
        }
    }

    private func makeParser() -> ScrcpyVideoParser {
        let parser = ScrcpyVideoParser()
        let renderer = self.renderer
        parser.onCodec = { codec in
            if codec != ScrcpyVideoParser.codecH264 { Logger.services.error("Mirror: unexpected video codec \(codec, privacy: .public)") }
        }
        parser.onSession = { [weak self] width, height in
            renderer.reset()
            self?.onSize?(width, height)
        }
        parser.onConfig = { renderer.configure(fromAnnexB: $0) }
        parser.onFrame = { [weak self] frame in
            guard let self else { return }
            if self.backlog.value > Self.maxBacklog, !self.skipping {
                self.skipping = true
                self.onFallingBehind?()
            }
            if self.skipping {
                guard frame.isKeyFrame, self.backlog.value <= Self.maxBacklog else { return }
                self.skipping = false
            }
            if renderer.display(frame) { self.onFirstPicture?() }
        }
        return parser
    }
}


// MARK: - Session

/// What one open mirroring window shows and does: the state of the phone's side, the picture, and the clipboard
/// sync while the window is in use. It lives in the Soduto Mirror helper app; the phone is reached through Soduto.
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

    // MARK: Published

    @Published private(set) var phase: Phase = .starting
    @Published private(set) var failureLog: String?
    /// The size of the picture in the phone's pixels (what touch positions are measured in)
    @Published private(set) var videoSize: CGSize = .zero
    @Published private(set) var hasPicture = false
    /// Trouble the phone reported while mirroring carries on (a code, see the notice banner)
    @Published var notice: String?
    /// Whether the phone's own screen is turned off (screen windows)
    @Published private(set) var phoneScreenOff = false
    @Published var chromeVisible = true
    /// How wide the window is, in points: wide enough, and the phone lays its apps out as on a tablet
    @Published var windowWidth: CGFloat = 390
    /// How large the apps appear: below 1 they are smaller and more fits, above 1 they are larger
    @Published private(set) var zoom: Double
    /// The phone refuses taps and typing from the computer (some makers need a setting), so the window can only show
    @Published private(set) var inputBlocked = false
    /// The app last started here, for the window's title
    @Published private(set) var currentAppLabel: String?
    /// The phone's sound, as Soduto plays it
    @Published private(set) var audio: MirrorAudioState

    // MARK: Properties

    let deviceName: String
    let mode: Mode
    /// The app this window is for (windows of apps); nil mirrors the phone's own screen
    let app: MirrorApp?
    private let settings: MirrorHello
    private unowned let transport: MirrorSessionTransport
    var onSwitchToScreen: (() -> Void)?
    private var screenOffSent = false
    private var appStarted = false
    var onPreset: ((MirrorSizePreset) -> Void)?
    var onRotate: (() -> Void)?
    /// Makes the window larger or smaller (a factor), or its natural size (nil)
    var onScaleWindow: ((Double?) -> Void)?
    /// Whether this is the window the user is working in (only that one pushes the Mac's clipboard)
    var isFrontmost: (() -> Bool)?
    private var lastPoints: (width: Double, height: Double) = (0, 0)
    let renderer = MirrorVideoRenderer()
    let pipeline: MirrorVideoPipeline
    /// The view that takes the phone's keyboard input, so focus can go back to it
    weak var inputView: NSView?
    private let deviceMessages = ScrcpyDeviceMessageParser()
    private var clipboardTimer: Timer?
    private var lastPasteboardChange = NSPasteboard.general.changeCount
    private var lastResize: (width: Int, height: Int)?
    private var pendingControl = Data()
    private var flushScheduled = false

    init(hello: MirrorHello, transport: MirrorSessionTransport) {
        self.settings = hello
        self.transport = transport
        self.deviceName = hello.deviceName
        self.mode = hello.screen ? .screen : .apps
        self.app = hello.app
        self.zoom = hello.zoom >= 0.5 && hello.zoom <= 2 ? hello.zoom : 1
        self.audio = hello.audio
        self.pipeline = MirrorVideoPipeline(renderer: renderer)
        pipeline.onSize = { [weak self] width, height in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.videoSize = CGSize(width: width, height: height) }
            }
        }
        pipeline.onFirstPicture = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.hasPicture = true }
            }
        }
        pipeline.onFallingBehind = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.send(ScrcpyControl.resetVideo()) }
            }
        }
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
        // The picture's quality follows the window: what fits the pixels at this frame rate, between 6 and 20 Mbit/s
        let fps = settings.gentle ? 30 : 60
        let bitrate = settings.gentle ? 4_000_000 : min(20_000_000, max(6_000_000, Int(Double(width * height) * Double(fps) * 0.07)))
        transport.start(MirrorStartRequest(screen: mode == .screen, width: width, height: height, dpi: MirrorSession.dpi,
                                           maxFps: fps, bitrate: bitrate, keepAwake: true))
    }

    func stop() {
        pendingControl = Data()
        transport.stop()
        clipboardTimer?.invalidate()
        clipboardTimer = nil
        phase = .ended
    }

    /// Try again after the user fixed whatever the phone complained about
    func retry(width: Int, height: Int) {
        appStarted = false
        failureLog = nil
        hasPicture = false
        start(width: width, height: height)
    }

    /// The virtual display is 320 dpi: at 2 pixels per point, a window point is one density-independent pixel,
    /// like the phone's own screen. Zooming changes how many pixels (so how many dp) the window gets.
    static let dpi = 320
    var pixelsPerPoint: Double { 2 / zoom }

    // MARK: Messages in

    func apply(status: MirrorStatusMessage) {
        if let code = status.notice {
            notice = code
            if code == "input_blocked" { inputBlocked = true }
        }
        switch status.state {
        case "running":
            phase = .running
            beginClipboardSync()
            if mode == .screen, !screenOffSent {
                screenOffSent = true
                setPhoneScreen(on: false)
            }
            if let app, !appStarted {
                appStarted = true
                startApp(app)
            }
        case "error":
            failureLog = status.log
            phase = .failed(status.error ?? "unknown")
        case "idle":
            if phase == .running { phase = .ended }
        default:
            break
        }
    }

    func apply(audio state: MirrorAudioState) {
        audio = state
    }

    func videoEnded() {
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
        transport.control(data)
    }

    func startApp(_ app: MirrorApp) {
        send(ScrcpyControl.startApp(app.id))
        currentAppLabel = app.label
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

    func toggleMute() {
        transport.toggleMute()
    }

    func dismissNotice() {
        notice = nil
    }

    func goBack() {
        send(ScrcpyControl.back(action: ScrcpyControl.actionDown))
        send(ScrcpyControl.back(action: ScrcpyControl.actionUp))
    }

    /// Home, for the phone's own screen; a window of one app has no home to go to
    func goHome() {
        if mode == .screen { pressHome() }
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

    /// Apps are laid out larger or smaller; the phone's own screen has only its window made larger or smaller
    func zoomIn() { if mode == .apps { stepZoom(+1) } else { onScaleWindow?(1.15) } }
    func zoomOut() { if mode == .apps { stepZoom(-1) } else { onScaleWindow?(1 / 1.15) } }
    func resetZoom() { if mode == .apps { setZoom(1) } else { onScaleWindow?(nil) } }

    private func stepZoom(_ direction: Int) {
        let steps = Self.zoomSteps
        let index = steps.enumerated().min { abs($0.element - zoom) < abs($1.element - zoom) }?.offset ?? 2
        setZoom(steps[max(0, min(steps.count - 1, index + direction))])
    }

    private func setZoom(_ value: Double) {
        guard mode == .apps, value != zoom else { return }
        zoom = value
        transport.saveZoom(value)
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

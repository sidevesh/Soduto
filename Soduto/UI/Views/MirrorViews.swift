//
//  MirrorViews.swift
//  Soduto
//
//  Copyright © 2026 Soduto. All rights reserved.
//

import AppKit
import Combine
import SwiftUI

// MARK: - Window

/// The two shapes the window can quickly take: a phone, or a tablet in landscape
enum MirrorSizePreset {
    case phone, tablet

    /// Content size in points
    var size: NSSize {
        switch self {
        case .phone: return NSSize(width: 390, height: 844)
        case .tablet: return NSSize(width: 1000, height: 700)
        }
    }
}

/// The Phone Mirroring window, in the spirit of iPhone Mirroring: just the phone, no title bar to speak of. The
/// window buttons and the little toolbar fade away when the pointer isn't near the top, the window is resizable
/// (the phone's virtual display follows its size, so apps re-lay themselves out), and a Home button shows a grid
/// of every app on the phone to start from.
@MainActor
final class MirrorWindowController: NSObject, NSWindowDelegate {

    let session: MirrorSession
    let window: NSWindow
    var onClose: (@MainActor () -> Void)?

    private var cancellables = Set<AnyCancellable>()
    private var mouseMonitor: Any?
    private var hideWork: DispatchWorkItem?
    private var resizeWork: DispatchWorkItem?

    /// How large the window's content is, in the pixels of the phone's virtual display
    var contentPixelSize: (width: Int, height: Int) {
        let size = window.contentView?.bounds.size ?? .zero
        return (Int(Double(size.width) * session.pixelsPerPoint), Int(Double(size.height) * session.pixelsPerPoint))
    }

    /// `offset` is how many windows of this phone are already open: each new one is shifted a little
    init(session: MirrorSession, offset: Int = 0) {
        self.session = session
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 390, height: 844),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        super.init()

        window.title = session.deviceName
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.backgroundColor = .black
        window.acceptsMouseMovedEvents = true
        window.minSize = NSSize(width: 280, height: 400)
        window.collectionBehavior = [.fullScreenPrimary]
        window.contentView = NSHostingView(rootView: MirrorRootView(session: session))
        window.delegate = self
        window.center()
        if offset == 0 {
            window.setFrameAutosaveName("PhoneMirroringWindow")
        } else {
            let origin = window.frame.origin
            window.setFrameOrigin(NSPoint(x: origin.x + CGFloat(offset) * 32, y: origin.y - CGFloat(offset) * 32))
        }
        session.onPreset = { [weak self] preset in self?.apply(preset) }
        session.onRotate = { [weak self] in self?.rotate() }
        session.isFrontmost = { [weak self] in self?.window.isKeyWindow ?? false }
        session.$currentAppLabel
            .receive(on: DispatchQueue.main)
            .sink { [weak self] label in
                guard let self, let label else { return }
                self.window.title = "\(label) \u{2013} \(session.deviceName)"
            }
            .store(in: &cancellables)

        session.$chromeVisible
            .receive(on: DispatchQueue.main)
            .sink { [weak self] visible in self?.setWindowButtons(visible: visible) }
            .store(in: &cancellables)
        session.$launcherVisible
            .receive(on: DispatchQueue.main)
            .sink { [weak self] visible in
                // Back to typing into the phone once the launcher is gone
                if !visible { self?.focusPhone() }
            }
            .store(in: &cancellables)
    }

    /// Tells the session how large the window is, so zooming knows what to resize from
    func reportSize() {
        guard let size = window.contentView?.bounds.size else { return }
        session.resize(widthPoints: size.width, heightPoints: size.height)
    }

    // MARK: Shape

    /// Resizes the window's content to this size (shrunk to fit the screen), keeping its top-left corner
    private func setContentSize(_ wanted: NSSize) {
        guard let content = window.contentView?.bounds.size, let screen = window.screen ?? NSScreen.main else { return }
        let extra = NSSize(width: window.frame.width - content.width, height: window.frame.height - content.height)
        let visible = screen.visibleFrame
        let fit = min(1, (visible.width - 24 - extra.width) / wanted.width, (visible.height - 24 - extra.height) / wanted.height)
        let size = NSSize(width: (wanted.width * fit).rounded(), height: (wanted.height * fit).rounded())
        var frame = NSRect(x: window.frame.minX, y: window.frame.maxY - (size.height + extra.height),
                           width: size.width + extra.width, height: size.height + extra.height)
        frame.origin.x = min(max(frame.origin.x, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.origin.y, visible.minY), visible.maxY - frame.height)
        window.setFrame(frame, display: true, animate: true)
    }

    private func apply(_ preset: MirrorSizePreset) {
        setContentSize(preset.size)
    }

    private func rotate() {
        guard let size = window.contentView?.bounds.size else { return }
        setContentSize(NSSize(width: size.height, height: size.width))
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        startWatchingPointer()
        revealChrome(for: 3)
    }

    func close() {
        stopWatchingPointer()
        window.delegate = nil
        window.close()
    }

    // MARK: Chrome

    private func setWindowButtons(visible: Bool) {
        let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            for type in buttons {
                window.standardWindowButton(type)?.animator().alphaValue = visible ? 1 : 0
            }
        }
    }

    /// Shows the window buttons and toolbar, and hides them again after `seconds` unless the pointer stays up there
    private func revealChrome(for seconds: TimeInterval) {
        hideWork?.cancel()
        session.chromeVisible = true
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.session.chromeVisible = false }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func startWatchingPointer() {
        guard mouseMonitor == nil else { return }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window === self.window, let content = self.window.contentView else { return }
                let fromTop = content.bounds.height - event.locationInWindow.y
                if fromTop < 64 {
                    self.hideWork?.cancel()
                    if !self.session.chromeVisible { self.session.chromeVisible = true }
                } else if self.session.chromeVisible {
                    self.revealChrome(for: 1.2)
                }
            }
            return event
        }
    }

    private func stopWatchingPointer() {
        if let monitor = mouseMonitor { NSEvent.removeMonitor(monitor) }
        mouseMonitor = nil
        hideWork?.cancel()
    }

    private func focusPhone() {
        guard let view = session.inputView else { return }
        window.makeFirstResponder(view)
    }

    // MARK: NSWindowDelegate

    func windowDidResize(_ notification: Notification) {
        // The phone follows the window, a moment after the dragging stops
        resizeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let size = self.window.contentView?.bounds.size else { return }
                self.session.resize(widthPoints: size.width, heightPoints: size.height)
            }
        }
        resizeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    func windowWillClose(_ notification: Notification) {
        stopWatchingPointer()
        onClose?()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        revealChrome(for: 2)
    }
}


// MARK: - Root view

struct MirrorRootView: View {

    @ObservedObject var session: MirrorSession

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black
                MirrorVideoView(session: session)

                if session.phase == .running && session.launcherVisible {
                    // The launcher dims the picture and takes the clicks meant for it
                    MirrorLauncherView(session: session)
                        .background(Color.black.opacity(0.78))
                        .transition(.opacity)
                }

                MirrorStatusView(session: session, size: proxy.size)

                VStack {
                    MirrorToolbar(session: session, windowWidth: proxy.size.width)
                        .padding(.top, 8)
                    Spacer()
                }
            }
            .animation(.easeInOut(duration: 0.18), value: session.launcherVisible)
        }
        .ignoresSafeArea()
    }
}


// MARK: - Toolbar

/// The little capsule at the top: back, home, a switch between the phone and tablet shape, the phone's sound
/// and a menu with the rest. It is only there while the pointer is up there.
private struct MirrorToolbar: View {

    @ObservedObject var session: MirrorSession
    let windowWidth: CGFloat

    /// Wide enough that Android lays the apps out as on a tablet
    private var isTablet: Bool { windowWidth >= 600 }

    var body: some View {
        HStack(spacing: 2) {
            toolbarButton("chevron.backward", help: "Back (⌘[)") { session.goBack() }
            toolbarButton("square.grid.2x2", help: "Home (⌘1)") { session.showLauncher() }
            toolbarButton(isTablet ? "iphone.gen3" : "ipad.landscape",
                          help: isTablet ? "Phone shape" : "Tablet shape") {
                session.onPreset?(isTablet ? .phone : .tablet)
            }
            if session.hasAudio {
                toolbarButton(session.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                              help: session.isMuted ? "Unmute the phone" : "Mute the phone") { session.toggleMute() }
            }
            Menu {
                Button("Rotate") { session.onRotate?() }
                Divider()
                Button("Zoom In") { session.zoomIn() }
                Button("Actual Size") { session.resetZoom() }
                Button("Zoom Out") { session.zoomOut() }
                Divider()
                Button("New Window") { session.onNewWindow?() }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 30, height: 22)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .foregroundStyle(.white.opacity(0.9))
            .help("More")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.12)))
        .opacity(session.chromeVisible && session.phase == .running ? 1 : 0)
        .allowsHitTesting(session.chromeVisible && session.phase == .running)
        .animation(.easeInOut(duration: 0.2), value: session.chromeVisible)
    }

    private func toolbarButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 30, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white.opacity(0.9))
        .help(help)
    }
}


// MARK: - Launcher

/// Every app on the phone, to start one on the virtual display: what iPhone Mirroring's Home Screen is for
private struct MirrorLauncherView: View {

    @ObservedObject var session: MirrorSession
    @State private var query = ""
    @FocusState private var searching: Bool

    private var matches: [MirrorSession.App] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return session.apps }
        return session.apps.filter { $0.label.localizedCaseInsensitiveContains(trimmed) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search Apps", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searching)
                    .onSubmit { if let first = matches.first { session.startApp(first) } }
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal, 16)
            .padding(.top, 44)
            .padding(.bottom, 12)

            if session.apps.isEmpty {
                Spacer()
                ProgressView().controlSize(.small)
                Spacer()
            } else if matches.isEmpty {
                Spacer()
                Text("No apps match \u{201C}\(query)\u{201D}").foregroundStyle(.secondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 76, maximum: 96), spacing: 6)], spacing: 14) {
                        ForEach(matches) { app in
                            Button { session.startApp(app) } label: { AppTile(app: app) }
                                .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 20)
                }
            }
        }
        .onAppear { searching = false }
    }
}

private struct AppTile: View {
    let app: MirrorSession.App

    var body: some View {
        VStack(spacing: 5) {
            Group {
                if let icon = app.icon {
                    Image(nsImage: icon).resizable().interpolation(.high)
                } else {
                    RoundedRectangle(cornerRadius: 14).fill(.gray.opacity(0.4))
                }
            }
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .shadow(color: .black.opacity(0.35), radius: 3, y: 1)

            Text(app.label)
                .font(.system(size: 11))
                .foregroundStyle(.white)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        }
        .contentShape(Rectangle())
    }
}


// MARK: - Status

/// What to show while the phone isn't streaming yet, or can't: starting, what is left to set up, errors
private struct MirrorStatusView: View {

    @ObservedObject var session: MirrorSession
    let size: CGSize

    var body: some View {
        switch session.phase {
        case .starting:
            VStack(spacing: 10) {
                ProgressView().controlSize(.regular)
                Text("Starting \(session.deviceName)\u{2026}")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.8))
            }
        case .running:
            EmptyView()
        case .ended:
            message(title: "Mirroring ended", detail: "The phone stopped sharing its screen.", action: ("Start Again", true))
        case .failed(let code):
            failure(code)
        }
    }

    private func failure(_ code: String) -> some View {
        switch code {
        case "shizuku_not_installed":
            return AnyView(message(title: "Shizuku is needed",
                                   detail: "Phone Mirroring runs through Shizuku. Install it on the phone, start it, and allow Soduto when it asks.",
                                   action: ("Try Again", true),
                                   link: ("Get Shizuku", "https://shizuku.rikka.app/download/")))
        case "shizuku_not_running":
            return AnyView(message(title: "Start Shizuku on the phone",
                                   detail: "Open Shizuku on the phone and start it (with Wireless debugging, or root). Then try again.",
                                   action: ("Try Again", true)))
        case "shizuku_needs_permission":
            return AnyView(message(title: "Allow Soduto in Shizuku",
                                   detail: "Shizuku is asking on the phone. Tap Allow, and mirroring starts by itself.",
                                   action: ("Try Again", true)))
        case "adb_needs_pairing":
            return AnyView(message(title: "Pair Soduto with the phone",
                                   detail: "Without Shizuku, Phone Mirroring uses the phone\u{2019}s Wireless debugging. On the phone open Settings \u{2192} Developer options \u{2192} Wireless debugging \u{2192} Pair device with pairing code, then enter the code in the Soduto notification. Mirroring starts by itself. (Or install Shizuku, which needs no pairing.)",
                                   action: ("Try Again", true)))
        case "adb_unreachable":
            return AnyView(message(title: "Turn on Wireless debugging",
                                   detail: "Switch on Wireless debugging in the phone\u{2019}s Developer options. The phone has to be on Wi-Fi. Then try again.",
                                   action: ("Try Again", true)))
        case "shizuku_outdated":
            return AnyView(message(title: "Update Shizuku", detail: "The Shizuku on the phone is too old. Update it and try again.", action: ("Try Again", true)))
        case "unsupported_android":
            return AnyView(message(title: "Android 10 or later needed",
                                   detail: "Phone Mirroring needs virtual displays, which came with Android 10.", action: nil))
        case "in_use":
            return AnyView(message(title: "In use", detail: "The phone is already being mirrored to another computer.", action: ("Try Again", true)))
        default:
            return AnyView(message(title: "Couldn\u{2019}t start mirroring",
                                   detail: session.failureLog.map { String($0.suffix(400)) } ?? "The phone couldn\u{2019}t start its screen sharing (\(code)).",
                                   action: ("Try Again", true)))
        }
    }

    private func message(title: String, detail: String, action: (String, Bool)?, link: (String, String)? = nil) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "iphone.gen3").font(.system(size: 30)).foregroundStyle(.white.opacity(0.6))
            Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
            Text(detail)
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.7))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if let link, let url = URL(string: link.1) {
                    Button(link.0) { NSWorkspace.shared.open(url) }
                }
                if let action {
                    Button(action.0) {
                        session.retry(width: Int(Double(size.width) * session.pixelsPerPoint),
                                      height: Int(Double(size.height) * session.pixelsPerPoint))
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(28)
        .frame(maxWidth: 320)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 16))
    }
}


// MARK: - Video and input

struct MirrorVideoView: NSViewRepresentable {

    let session: MirrorSession

    func makeNSView(context: Context) -> MirrorVideoNSView {
        let view = MirrorVideoNSView(session: session)
        session.inputView = view
        return view
    }

    func updateNSView(_ nsView: MirrorVideoNSView, context: Context) {}
}

/// Draws the phone's picture and turns the mouse, trackpad and keyboard into touches, scrolling and key presses
/// on the phone. The pointer is a finger; right-click is Back, middle-click is Home.
final class MirrorVideoNSView: NSView {

    private weak var session: MirrorSession?
    private let videoLayer: CALayer
    private var touching = false
    private var lastTouch: (x: Int, y: Int) = (0, 0)
    private var pinchBase: Double = 0
    private var pinching = false
    private var pinchCenter: (x: Int, y: Int) = (0, 0)

    init(session: MirrorSession) {
        self.session = session
        videoLayer = session.renderer.layer
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(videoLayer)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.frame = bounds
        CATransaction.commit()
    }

    // MARK: Positions

    /// Where an event is on the phone's picture, in the picture's own pixels, clamped to the picture
    private func phonePoint(_ event: NSEvent) -> (x: Int, y: Int)? {
        guard let video = session?.videoSize, video.width > 0, video.height > 0, bounds.width > 0, bounds.height > 0 else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let scale = min(bounds.width / video.width, bounds.height / video.height)
        let originX = (bounds.width - video.width * scale) / 2
        let originY = (bounds.height - video.height * scale) / 2
        let x = Int(((point.x - originX) / scale).rounded())
        let y = Int(((point.y - originY) / scale).rounded())
        return (min(max(x, 0), Int(video.width) - 1), min(max(y, 0), Int(video.height) - 1))
    }

    private var videoSize: (width: Int, height: Int) {
        let size = session?.videoSize ?? .zero
        return (Int(size.width), Int(size.height))
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let point = phonePoint(event) else { return }
        touching = true
        lastTouch = point
        sendTouch(ScrcpyControl.actionDown, point, pressure: 1, button: ScrcpyControl.buttonPrimary, buttons: ScrcpyControl.buttonPrimary)
    }

    override func mouseDragged(with event: NSEvent) {
        guard touching, let point = phonePoint(event) else { return }
        lastTouch = point
        sendTouch(ScrcpyControl.actionMove, point, pressure: 1, button: 0, buttons: ScrcpyControl.buttonPrimary)
    }

    override func mouseUp(with event: NSEvent) {
        guard touching else { return }
        touching = false
        let point = phonePoint(event) ?? lastTouch
        sendTouch(ScrcpyControl.actionUp, point, pressure: 0, button: ScrcpyControl.buttonPrimary, buttons: 0)
    }

    override func rightMouseDown(with event: NSEvent) {
        session?.goBack()
    }

    override func otherMouseDown(with event: NSEvent) {
        session?.showLauncher()
    }

    private func sendTouch(_ action: UInt8, _ point: (x: Int, y: Int), pressure: Float, button: Int32, buttons: Int32,
                           pointer: UInt64 = ScrcpyControl.pointerMouse) {
        let size = videoSize
        session?.send(ScrcpyControl.touch(action: action, pointer: pointer, x: point.x, y: point.y,
                                          videoWidth: size.width, videoHeight: size.height,
                                          pressure: pressure, actionButton: button, buttons: buttons))
    }

    // MARK: Scrolling and pinching

    override func scrollWheel(with event: NSEvent) {
        guard let point = phonePoint(event) else { return }
        // One unit of scroll is about 64 points on the phone: a trackpad moves the content as far as the fingers
        let divisor: CGFloat = event.hasPreciseScrollingDeltas ? 64 : 1
        let vertical = Float(event.scrollingDeltaY / divisor)
        let horizontal = Float(-event.scrollingDeltaX / divisor)
        guard vertical != 0 || horizontal != 0 else { return }
        let size = videoSize
        session?.send(ScrcpyControl.scroll(x: point.x, y: point.y, videoWidth: size.width, videoHeight: size.height,
                                           horizontal: horizontal, vertical: vertical))
    }

    /// A pinch on the trackpad is two fingers moving apart or together around the pointer
    override func magnify(with event: NSEvent) {
        let size = videoSize
        guard size.width > 0 else { return }
        let spread = 120.0 // pixels between the fingers at rest
        switch event.phase {
        case .began:
            guard let point = phonePoint(event) else { return }
            pinching = true
            pinchBase = 0
            pinchCenter = point
            sendFingers(down: true, spread: spread)
        case .changed:
            guard pinching else { return }
            pinchBase += Double(event.magnification)
            sendFingers(move: true, spread: max(20, spread * (1 + pinchBase)))
        case .ended, .cancelled:
            guard pinching else { return }
            pinching = false
            sendFingers(down: false, spread: max(20, spread * (1 + pinchBase)))
        default:
            break
        }
    }

    private func sendFingers(down: Bool? = nil, move: Bool = false, spread: Double) {
        let size = videoSize
        let half = Int(spread / 2)
        let left = (x: min(max(pinchCenter.x - half, 0), size.width - 1), y: pinchCenter.y)
        let right = (x: min(max(pinchCenter.x + half, 0), size.width - 1), y: pinchCenter.y)
        if move {
            sendTouch(ScrcpyControl.actionMove, left, pressure: 1, button: 0, buttons: 0, pointer: ScrcpyControl.pointerFinger)
            sendTouch(ScrcpyControl.actionMove, right, pressure: 1, button: 0, buttons: 0, pointer: ScrcpyControl.pointerVirtualFinger)
        } else if down == true {
            sendTouch(ScrcpyControl.actionDown, left, pressure: 1, button: 0, buttons: 0, pointer: ScrcpyControl.pointerFinger)
            sendTouch(ScrcpyControl.actionDown, right, pressure: 1, button: 0, buttons: 0, pointer: ScrcpyControl.pointerVirtualFinger)
        } else {
            sendTouch(ScrcpyControl.actionUp, right, pressure: 0, button: 0, buttons: 0, pointer: ScrcpyControl.pointerVirtualFinger)
            sendTouch(ScrcpyControl.actionUp, left, pressure: 0, button: 0, buttons: 0, pointer: ScrcpyControl.pointerFinger)
        }
    }

    // MARK: Keyboard

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.type == .keyDown, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
              let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        switch key {
        case "v": session?.pasteFromMac()
        case "c": session?.copyOnPhone(cut: false)
        case "x": session?.copyOnPhone(cut: true)
        case "[": session?.goBack()
        case "1": session?.showLauncher()
        case "n": session?.onNewWindow?()
        case "r": session?.onRotate?()
        case "=", "+": session?.zoomIn()
        case "-": session?.zoomOut()
        case "0": session?.resetZoom()
        default: return false
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        sendKey(event, down: true)
    }

    override func keyUp(with event: NSEvent) {
        sendKey(event, down: false)
    }

    private func sendKey(_ event: NSEvent, down: Bool) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var meta: Int32 = 0
        if flags.contains(.shift) { meta |= AndroidKey.metaShift }
        if flags.contains(.option) { meta |= AndroidKey.metaAlt }
        if flags.contains(.control) || flags.contains(.command) { meta |= AndroidKey.metaCtrl }

        let action = down ? ScrcpyControl.actionDown : ScrcpyControl.actionUp
        // Keys that aren't characters: Return, Delete, the arrows, Esc (Back)...
        if let code = AndroidKey.byMacKeyCode[event.keyCode] {
            session?.send(ScrcpyControl.key(action: action, keycode: code, repeatCount: event.isARepeat ? 1 : 0, meta: meta))
            return
        }
        // Shortcuts: Command and Control act as Control on the phone
        if flags.contains(.command) || flags.contains(.control) {
            if let character = event.charactersIgnoringModifiers?.first, let code = AndroidKey.letter(character) {
                session?.send(ScrcpyControl.key(action: action, keycode: code, repeatCount: 0, meta: meta))
            }
            return
        }
        // Typing: send the characters themselves, so every layout and language comes out right
        guard down, let text = event.characters, !text.isEmpty else { return }
        let printable = text.filter { character in
            guard let scalar = character.unicodeScalars.first else { return false }
            // Arrow and function keys come through as private-use characters
            return !(0xF700...0xF8FF).contains(scalar.value) && scalar.value >= 0x20 && scalar.value != 0x7F
        }
        if !printable.isEmpty { session?.send(ScrcpyControl.text(String(printable))) }
    }
}

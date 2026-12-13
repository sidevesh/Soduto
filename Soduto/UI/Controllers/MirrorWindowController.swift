//
//  MirrorWindowController.swift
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

/// A window without a title bar that can still take the keyboard
private final class MirrorPhoneWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// The strip above the phone with the window buttons and the toolbar. It is a window of its own, attached above
/// the phone's window, so it sits outside the picture instead of covering it.
private final class MirrorChromePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The Phone Mirroring window, in the spirit of iPhone Mirroring: just the phone, nothing around it. When the
/// pointer goes near the top, a strip with the window buttons and a small toolbar appears above the phone (not over
/// it) and goes again when the pointer leaves. The window is resizable: the phone's virtual display follows its
/// size, so apps lay themselves out again.
@MainActor
final class MirrorWindowController: NSObject, NSWindowDelegate {

    let session: MirrorSession
    private let window: NSWindow
    private let chrome: MirrorChromePanel
    var onClose: (@MainActor () -> Void)?

    private static let chromeHeight: CGFloat = 30
    /// How near the top of the phone the pointer has to be to bring the strip up
    private static let hoverZone: CGFloat = 56

    private var cancellables = Set<AnyCancellable>()
    private var pointerTimer: Timer?
    private var lastNear = Date.distantPast
    private var resizeWork: DispatchWorkItem?
    private var dragStart: (mouse: NSPoint, origin: NSPoint)?

    /// How large the window's content is, in the pixels of the phone's virtual display
    var contentPixelSize: (width: Int, height: Int) {
        let size = window.frame.size
        return (Int(Double(size.width) * session.pixelsPerPoint), Int(Double(size.height) * session.pixelsPerPoint))
    }

    /// `offset` is how many windows of this phone are already open: each new one is shifted a little
    init(session: MirrorSession, offset: Int = 0) {
        self.session = session
        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        // Leave room above for the strip
        let height = min(844, visible.height - Self.chromeHeight - 40)
        window = MirrorPhoneWindow(contentRect: NSRect(x: 0, y: 0, width: 390, height: height),
                                   styleMask: [.resizable, .closable, .miniaturizable],
                                   backing: .buffered, defer: false)
        chrome = MirrorChromePanel(contentRect: NSRect(x: 0, y: 0, width: 390, height: Self.chromeHeight),
                                   styleMask: [.borderless, .nonactivatingPanel],
                                   backing: .buffered, defer: false)
        super.init()

        window.title = session.app?.label ?? session.deviceName
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.acceptsMouseMovedEvents = true
        window.minSize = NSSize(width: 280, height: 400)
        let host = NSHostingView(rootView: MirrorRootView(session: session))
        host.wantsLayer = true
        host.layer?.cornerRadius = 12
        host.layer?.cornerCurve = .continuous
        host.layer?.masksToBounds = true
        window.contentView = host
        window.delegate = self

        chrome.isReleasedWhenClosed = false
        chrome.isOpaque = false
        chrome.backgroundColor = .clear
        chrome.hasShadow = true
        chrome.alphaValue = 0
        chrome.ignoresMouseEvents = true
        chrome.contentView = NSHostingView(rootView: MirrorChromeBar(
            session: session,
            onClose: { [weak self] in self?.window.close() },
            onMinimize: { [weak self] in self?.window.miniaturize(nil) },
            onZoom: { [weak self] in self?.window.zoom(nil) },
            onDrag: { [weak self] in self?.dragWindow() },
            onDragEnd: { [weak self] in self?.dragStart = nil }
        ))

        window.center()
        if offset == 0 && session.mode == .screen {
            window.setFrameAutosaveName("PhoneMirroringWindow")
        } else {
            let origin = window.frame.origin
            window.setFrameOrigin(NSPoint(x: origin.x + CGFloat(offset) * 32, y: origin.y - CGFloat(offset) * 32))
        }
        keepRoomForChrome()
        window.addChildWindow(chrome, ordered: .above)
        positionChrome()
        session.windowWidth = window.frame.width

        if session.mode == .screen {
            // The phone's own screen has a shape of its own: the window takes it, and keeps it when resized
            session.$videoSize
                .receive(on: DispatchQueue.main)
                .sink { [weak self] size in self?.fit(toVideo: size) }
                .store(in: &cancellables)
        }
        session.onPreset = { [weak self] preset in self?.apply(preset) }
        session.onRotate = { [weak self] in self?.rotate() }
        session.onScaleWindow = { [weak self] factor in self?.scale(by: factor) }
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
            .sink { [weak self] visible in self?.setChrome(visible: visible) }
            .store(in: &cancellables)
    }

    /// Tells the session how large the window is, so zooming knows what to resize from
    func reportSize() {
        let size = window.frame.size
        session.resize(widthPoints: size.width, heightPoints: size.height)
    }

    // MARK: Shape

    /// Moves the window down if the strip above it wouldn't fit on the screen
    private func keepRoomForChrome() {
        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        var frame = window.frame
        let limit = visible.maxY - Self.chromeHeight
        if frame.maxY > limit {
            frame.origin.y = max(visible.minY, limit - frame.height)
            window.setFrame(frame, display: false)
        }
    }

    /// Resizes the window to this size (shrunk to fit the screen), keeping its top-left corner
    private func setContentSize(_ wanted: NSSize) {
        guard let screen = window.screen ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        let fit = min(1, (visible.width - 24) / wanted.width, (visible.height - Self.chromeHeight - 24) / wanted.height)
        let size = NSSize(width: (wanted.width * fit).rounded(), height: (wanted.height * fit).rounded())
        var frame = NSRect(x: window.frame.minX, y: window.frame.maxY - size.height, width: size.width, height: size.height)
        frame.origin.x = min(max(frame.origin.x, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.origin.y, visible.minY), visible.maxY - Self.chromeHeight - frame.height)
        window.setFrame(frame, display: true, animate: true)
    }

    /// The shape of the phone's screen (width over height), once the picture has arrived
    private var videoAspect: CGFloat?

    private func fit(toVideo size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let aspect = size.width / size.height
        guard videoAspect.map({ abs($0 - aspect) > 0.001 }) ?? true else { return }
        videoAspect = aspect
        let height = window.frame.height
        setContentSize(NSSize(width: height * aspect, height: height))
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard session.mode == .screen, let aspect = videoAspect else { return frameSize }
        return NSSize(width: frameSize.width, height: (frameSize.width / aspect).rounded())
    }

    private func apply(_ preset: MirrorSizePreset) {
        setContentSize(preset.size)
    }

    /// Makes the window larger or smaller (the phone's screen keeps its shape), or gives it its natural height
    private func scale(by factor: Double?) {
        let size = window.frame.size
        if let factor {
            setContentSize(NSSize(width: size.width * factor, height: size.height * factor))
        } else if let aspect = videoAspect {
            setContentSize(NSSize(width: 844 * aspect, height: 844))
        }
    }

    private func rotate() {
        let size = window.frame.size
        setContentSize(NSSize(width: size.height, height: size.width))
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.invalidateShadow()
        startWatchingPointer()
        revealChrome(for: 3)
    }

    func bringForward() {
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        stopWatchingPointer()
        window.delegate = nil
        window.removeChildWindow(chrome)
        chrome.orderOut(nil)
        window.close()
    }

    // MARK: Chrome

    /// The strip goes right above the phone's window, or over its top edge where the screen has no room above
    private func positionChrome() {
        let frame = window.frame
        let top = (window.screen ?? NSScreen.main)?.visibleFrame.maxY ?? (frame.maxY + Self.chromeHeight)
        let y = min(frame.maxY, top - Self.chromeHeight)
        chrome.setFrame(NSRect(x: frame.minX, y: y, width: frame.width, height: Self.chromeHeight), display: true)
    }

    private func setChrome(visible: Bool) {
        // With the strip attached the phone's own top corners go square, so the two meet without a notch between
        window.contentView?.layer?.maskedCorners = visible
            ? [.layerMinXMinYCorner, .layerMaxXMinYCorner]
            : [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        window.invalidateShadow()
        positionChrome()
        chrome.ignoresMouseEvents = !visible
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            chrome.animator().alphaValue = visible ? 1 : 0
        }
    }

    /// Shows the strip, and lets it go again after `seconds` unless the pointer stays near the top
    private func revealChrome(for seconds: TimeInterval) {
        lastNear = Date().addingTimeInterval(seconds - 1)
        if !session.chromeVisible { session.chromeVisible = true }
    }

    private func startWatchingPointer() {
        guard pointerTimer == nil else { return }
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkPointer() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pointerTimer = timer
    }

    private func stopWatchingPointer() {
        pointerTimer?.invalidate()
        pointerTimer = nil
    }

    /// Brings the strip up while the pointer is near the top of the phone or on the strip, and lets it go a moment after
    private func checkPointer() {
        guard window.isVisible, !window.isMiniaturized else { return }
        let mouse = NSEvent.mouseLocation
        let frame = window.frame
        var zone = NSRect(x: frame.minX, y: frame.maxY - Self.hoverZone, width: frame.width, height: Self.hoverZone)
        if session.chromeVisible { zone = zone.union(chrome.frame.insetBy(dx: -4, dy: -4)) }
        if zone.contains(mouse) {
            lastNear = Date()
            if !session.chromeVisible { session.chromeVisible = true }
        } else if session.chromeVisible, Date().timeIntervalSince(lastNear) > 1 {
            session.chromeVisible = false
        }
    }

    /// Moves the window along with the pointer while the strip is dragged
    private func dragWindow() {
        let mouse = NSEvent.mouseLocation
        if dragStart == nil { dragStart = (mouse, window.frame.origin) }
        guard let start = dragStart else { return }
        window.setFrameOrigin(NSPoint(x: start.origin.x + mouse.x - start.mouse.x, y: start.origin.y + mouse.y - start.mouse.y))
    }

    private func focusPhone() {
        guard let view = session.inputView else { return }
        window.makeFirstResponder(view)
    }

    // MARK: NSWindowDelegate

    func windowDidResize(_ notification: Notification) {
        positionChrome()
        session.windowWidth = window.frame.width
        // The phone follows the window, a moment after the dragging stops
        resizeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.reportSize() }
        }
        resizeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    func windowDidMove(_ notification: Notification) {
        positionChrome()
    }

    func windowWillClose(_ notification: Notification) {
        stopWatchingPointer()
        window.removeChildWindow(chrome)
        chrome.orderOut(nil)
        onClose?()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        revealChrome(for: 2)
    }
}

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
        if offset == 0 && session.mode == .apps {
            window.setFrameAutosaveName("PhoneMirroringWindow")
        } else {
            let origin = window.frame.origin
            window.setFrameOrigin(NSPoint(x: origin.x + CGFloat(offset) * 32, y: origin.y - CGFloat(offset) * 32))
        }
        if session.mode == .screen {
            // The phone's own screen has a shape of its own: the window takes it, and keeps it when resized
            session.$videoSize
                .receive(on: DispatchQueue.main)
                .sink { [weak self] size in self?.fit(toVideo: size) }
                .store(in: &cancellables)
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

    /// The shape of the phone's screen (width over height), once the picture has arrived
    private var videoAspect: CGFloat?

    private func fit(toVideo size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let aspect = size.width / size.height
        guard videoAspect.map({ abs($0 - aspect) > 0.001 }) ?? true, let content = window.contentView?.bounds.size else { return }
        videoAspect = aspect
        setContentSize(NSSize(width: content.height * aspect, height: content.height))
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard session.mode == .screen, let aspect = videoAspect, let content = window.contentView?.bounds.size else { return frameSize }
        let extra = NSSize(width: window.frame.width - content.width, height: window.frame.height - content.height)
        let width = frameSize.width - extra.width
        return NSSize(width: frameSize.width, height: (width / aspect).rounded() + extra.height)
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

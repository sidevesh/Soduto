//
//  MirrorHelperDelegate.swift
//  Soduto Mirror
//
//  Copyright © 2026 Soduto. All rights reserved.
//

import AppKit
import os

// MARK: - Launch

/// What Soduto starts the helper with: `--port`, `--token`, and for a window of an app its `--label`
struct MirrorLaunch {
    let port: UInt16
    let token: String
    let label: String?
    /// How many windows of this phone are open already, so a new one is shifted a little
    let offset: Int

    init?(arguments: [String]) {
        func value(_ name: String) -> String? {
            guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        guard let port = value("--port").flatMap({ UInt16($0) }), let token = value("--token"), !token.isEmpty else { return nil }
        self.port = port
        self.token = token
        self.label = value("--label").flatMap { $0.isEmpty ? nil : $0 }
        self.offset = value("--offset").flatMap { Int($0) } ?? 0
    }
}

/// The name the menu bar and the Dock show for this process. A copy of the helper made for one app has the app's
/// name in its Info.plist already; for the shared helper this is the best that can be done from inside.
enum MirrorProcessName {
    static func apply(_ name: String) {
        ProcessInfo.processInfo.processName = name
        if let info = Bundle.main.perform(Selector(("infoDictionary")))?.takeUnretainedValue() as? NSMutableDictionary {
            info["CFBundleName"] = name
            info["CFBundleDisplayName"] = name
        }
    }
}

/// An app's icon as a Dock icon: a rounded tile in the shape every Mac app has, with the app's icon on it
enum MirrorDockIcon {
    static func make(from data: Data) -> NSImage? {
        guard let source = NSImage(data: data) else { return nil }
        return NSImage(size: NSSize(width: 1024, height: 1024), flipped: false) { rect in
            let body = rect.insetBy(dx: 100, dy: 100)
            let path = NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185)
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowOffset = NSSize(width: 0, height: -12)
            shadow.shadowBlurRadius = 24
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
            shadow.set()
            NSColor.white.setFill()
            path.fill()
            NSGraphicsContext.restoreGraphicsState()

            NSGraphicsContext.saveGraphicsState()
            path.addClip()
            NSGraphicsContext.current?.imageInterpolation = .high
            source.draw(in: body.insetBy(dx: 80, dy: 80), from: .zero, operation: .sourceOver, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
            return true
        }
    }
}

/// Where the video pipeline is, readable from the connection's queue
private final class PipelineSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var pipeline: MirrorVideoPipeline?
    var value: MirrorVideoPipeline? {
        get { lock.lock(); defer { lock.unlock() }; return pipeline }
        set { lock.lock(); pipeline = newValue; lock.unlock() }
    }
}


// MARK: - Delegate

@MainActor
final class MirrorHelperDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, MirrorSessionTransport {

    private let launch: MirrorLaunch
    private var channel: MirrorChannel?
    private let slot = PipelineSlot()
    private var session: MirrorSession?
    private var controller: MirrorWindowController?
    private var closing = false

    init(launch: MirrorLaunch) {
        self.launch = launch
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenu(name: launch.label ?? "Soduto Mirror")
        connect()
        // Soduto has to tell this window what to show soon after it starts
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            MainActor.assumeIsolated {
                if self?.session == nil { NSApp.terminate(nil) }
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        if !closing { session?.stop() }
        channel?.close()
    }

    // MARK: Connection

    private func connect() {
        let channel = MirrorChannel.connect(port: launch.port)
        self.channel = channel
        let token = launch.token
        let slot = self.slot
        channel.onReady { [weak channel] in
            channel?.send(.ready, Data(token.utf8))
        }
        channel.onFrame { [weak self] kind, payload in
            // The picture doesn't wait for the main thread
            if kind == MirrorWire.Kind.video.rawValue { slot.value?.receive(payload); return }
            if kind == MirrorWire.Kind.videoReset.rawValue { slot.value?.restart(); return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.handle(kind, payload) }
            }
        }
        channel.onClose {
            // Soduto is gone, or has closed this window from its side
            DispatchQueue.main.async {
                MainActor.assumeIsolated { NSApp.terminate(nil) }
            }
        }
        channel.start()
    }

    private func handle(_ rawKind: UInt8, _ payload: Data) {
        guard let kind = MirrorWire.Kind(rawValue: rawKind) else { return }
        switch kind {
        case .hello:
            if let hello = MirrorWire.decode(MirrorHello.self, from: payload) { open(hello) }
        case .status:
            if let status = MirrorWire.decode(MirrorStatusMessage.self, from: payload) { session?.apply(status: status) }
        case .deviceData:
            session?.receiveDeviceData(payload)
        case .audio:
            if let state = MirrorWire.decode(MirrorAudioState.self, from: payload) { session?.apply(audio: state) }
        case .videoEnded:
            session?.videoEnded()
        case .activate:
            controller?.bringForward()
        case .close:
            NSApp.terminate(nil)
        default:
            break
        }
    }

    private func open(_ hello: MirrorHello) {
        guard session == nil else { return }
        if let label = hello.app?.label { MirrorProcessName.apply(label) }
        if let icon = hello.app?.icon, let image = MirrorDockIcon.make(from: icon) {
            NSApp.applicationIconImage = image
        }
        let session = MirrorSession(hello: hello, transport: self)
        session.onSwitchToScreen = { [weak self] in self?.channel?.send(.switchToScreen) }
        self.session = session
        slot.value = session.pipeline
        let controller = MirrorWindowController(session: session, offset: launch.offset)
        controller.onClose = { [weak self] in self?.windowClosed() }
        self.controller = controller
        installViewMenu(screen: hello.screen)
        controller.show()
        let size = controller.contentPixelSize
        session.start(width: size.width, height: size.height)
        controller.reportSize()
    }

    private func windowClosed() {
        guard !closing else { return }
        closing = true
        session?.stop()
        // Give the stop a moment to leave before the connection goes
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            MainActor.assumeIsolated { NSApp.terminate(nil) }
        }
    }

    // MARK: MirrorSessionTransport

    func start(_ request: MirrorStartRequest) { channel?.send(.start, json: request) }
    func stop() { channel?.send(.stop) }
    func control(_ data: Data) { channel?.send(.control, data) }
    func toggleMute() { channel?.send(.toggleMute) }
    func saveZoom(_ zoom: Double) { channel?.send(.saveZoom, Data(String(zoom).utf8)) }

    // MARK: Menu actions

    private enum Tag: Int { case phoneScreen = 1 }

    @objc private func goBack(_ sender: Any?) { session?.goBack() }
    @objc private func goHome(_ sender: Any?) { session?.pressHome() }
    @objc private func showRecents(_ sender: Any?) { session?.showRecents() }
    @objc private func showNotifications(_ sender: Any?) { session?.showNotifications() }
    @objc private func togglePhoneScreen(_ sender: Any?) {
        guard let session else { return }
        session.setPhoneScreen(on: session.phoneScreenOff)
    }
    @objc private func actualSize(_ sender: Any?) { session?.resetZoom() }
    @objc private func zoomIn(_ sender: Any?) { session?.zoomIn() }
    @objc private func zoomOut(_ sender: Any?) { session?.zoomOut() }
    @objc private func phoneShape(_ sender: Any?) { session?.onPreset?(.phone) }
    @objc private func tabletShape(_ sender: Any?) { session?.onPreset?(.tablet) }
    @objc private func rotate(_ sender: Any?) { session?.onRotate?() }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.tag == Tag.phoneScreen.rawValue {
            menuItem.title = (session?.phoneScreenOff ?? false) ? "Turn the Phone\u{2019}s Screen On" : "Turn the Phone\u{2019}s Screen Off"
        }
        // A phone that refuses input can only be looked at
        if menuItem.action == #selector(goBack(_:)) || menuItem.action == #selector(goHome(_:)) || menuItem.action == #selector(showRecents(_:))
            || menuItem.action == #selector(showNotifications(_:)) || menuItem.action == #selector(togglePhoneScreen(_:)) {
            return !(session?.inputBlocked ?? false)
        }
        return true
    }

    /// What the window's toolbar doesn't carry is here, as in iPhone Mirroring: the phone's screen has its keys and
    /// notifications, an app's window its shape and rotation, and both their size
    private func installViewMenu(screen: Bool) {
        let menu = NSMenu(title: "View")
        func item(_ title: String, _ action: Selector, _ key: String = "", tag: Int = 0) {
            let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            entry.target = self
            entry.tag = tag
        }
        item("Back", #selector(goBack(_:)), "[")
        if screen {
            item("Home Screen", #selector(goHome(_:)), "1")
            item("Recent Apps", #selector(showRecents(_:)), "2")
            item("Notifications", #selector(showNotifications(_:)))
            item("Turn the Phone\u{2019}s Screen Off", #selector(togglePhoneScreen(_:)), tag: Tag.phoneScreen.rawValue)
        }
        menu.addItem(.separator())
        item("Actual Size", #selector(actualSize(_:)), "0")
        item("Zoom In", #selector(zoomIn(_:)), "+")
        item("Zoom Out", #selector(zoomOut(_:)), "-")
        if !screen {
            menu.addItem(.separator())
            item("Phone Shape", #selector(phoneShape(_:)))
            item("Tablet Shape", #selector(tabletShape(_:)))
            item("Rotate", #selector(rotate(_:)), "r")
        }
        let viewItem = NSMenuItem(title: "View", action: nil, keyEquivalent: "")
        viewItem.submenu = menu
        NSApp.mainMenu?.insertItem(viewItem, at: 1)
    }

    // MARK: Menu

    private func installMenu(name: String) {
        let main = NSMenu()

        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu(title: name)
        appMenu.addItem(withTitle: "Hide \(name)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit \(name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let windowItem = NSMenuItem()
        main.addItem(windowItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.close), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.miniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.zoom(_:)), keyEquivalent: "")
        windowItem.submenu = windowMenu

        NSApp.mainMenu = main
        NSApp.windowsMenu = windowMenu
    }
}

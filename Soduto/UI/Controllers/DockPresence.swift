//
//  DockPresence.swift
//  Soduto
//
//  Copyright © 2026 Soduto. All rights reserved.
//

import AppKit

/// Soduto lives in the menu bar and has no Dock icon, but while one of its own windows (the Phone window, a
/// mirroring window) is open it should be an ordinary app: a Dock icon to find the window by, and the usual menu
/// bar. The Dock icon appears with the first such window and goes with the last; the Phone window also gives the
/// app its green Phone icon while it is open.
@MainActor
final class DockPresence {

    static let shared = DockPresence()

    private var windows = Set<ObjectIdentifier>()
    private var iconOwner: ObjectIdentifier?
    private var observers: [ObjectIdentifier: NSObjectProtocol] = [:]

    /// `window` is open: show the Dock icon (with `icon` instead of the app's own, if given) until it closes
    func enter(_ window: NSWindow, icon: NSImage? = nil) {
        let id = ObjectIdentifier(window)
        if windows.isEmpty { NSApp.setActivationPolicy(.regular) }
        windows.insert(id)
        if let icon {
            iconOwner = id
            NSApp.applicationIconImage = icon
        }
        if observers[id] == nil {
            observers[id] = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.leave(id) }
            }
        }
    }

    private func leave(_ id: ObjectIdentifier) {
        windows.remove(id)
        if let observer = observers.removeValue(forKey: id) { NotificationCenter.default.removeObserver(observer) }
        if iconOwner == id {
            iconOwner = nil
            NSApp.applicationIconImage = nil
        }
        if windows.isEmpty { NSApp.setActivationPolicy(.accessory) }
    }
}

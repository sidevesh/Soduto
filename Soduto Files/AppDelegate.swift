//
//  AppDelegate.swift
//  Soduto Files
//
//  Created by Giedrius on 2017-03-03.
//  Copyright © 2017 Soduto. All rights reserved.
//

import Cocoa
import os

@NSApplicationMain
class AppDelegate: NSObject, NSApplicationDelegate, BrowserWindowControllerDelegate {
    
    // MARK: Types
    
    struct MenuItemTags {
        // Application menu
        static let about: Int = 1
        
        // Go menu
        static let back: Int = 1001
        static let forward: Int = 1002
        static let enclosingFolder: Int = 1003
        
        // View menu
        static let toggleHiddenFiles: Int = 2001
        static let toggleThumbnails: Int = 2002
        static let foldersAlwaysFirst: Int = 2101
        
        // File menu
        static let deleteFiles: Int = 3001
        static let newFolder: Int = 3002
        static let newWindow: Int = 3003
        static let closeTabGroup: Int = 3004
        static let close: Int = 3005
        static let newTab: Int = 3006
        static let open: Int = 3007
    }
    
    struct ToolbarItemTags {
        static let backForward: Int = 50001
    }
    
    
    // MARK: Properties
    
    private(set) var browserWindowControllers: [BrowserWindowController] = []
    
    /// SFTP connections still being set up; the app must stay alive until they finish or fail
    private var pendingConnections = 0
    
    var keyBrowserWindowController: BrowserWindowController? {
        return NSApp.keyWindow?.windowController as? BrowserWindowController
    }
    
    
    // MARK: NSApplicationDelegate
    
    func applicationWillFinishLaunching(_ notification: Notification) {
        if #available(OSX 10.12, *) {
            NSWindow.allowsAutomaticWindowTabbing = true
        }
        
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleGetURLEvent(_:withReplyEvent:)), forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }
    
    func applicationDidFinishLaunching(_ aNotification: Notification) {
        // Soduto Files is launched by Soduto with an sftp:// URL. Launched any other way (e.g. from Finder),
        // there is nothing to show: quit instead of idling with no window.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.terminateIfNoWindows()
        }
    }
    
    /// Clicking the app in the Dock with no browser open would otherwise show nothing
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if browserWindowControllers.isEmpty {
            terminateIfNoWindows()
            return false
        }
        return true
    }
    
    func applicationWillTerminate(_ aNotification: Notification) {
        // Insert code here to tear down your application
    }
    
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }
    
    
    // MARK: BrowserWindowControllerDelegate
    
    func browserWindowWillClose(_ controller: BrowserWindowController) {
        guard let index = self.browserWindowControllers.firstIndex(of: controller) else { return }
        self.browserWindowControllers.remove(at: index)
        // applicationShouldTerminateAfterLastWindowClosed doesn't fire if the window closes while another
        // (e.g. an alert) is around; quit explicitly once the last browser is gone.
        DispatchQueue.main.async { [weak self] in self?.terminateIfNoWindows() }
    }
    
    
    // MARK: Actions
    
    @IBAction func showAboutWindow(_ sender: Any?) {
        AboutWindowController.showAboutWindow()
    }
    
    @IBAction func newWindow(_ sender: Any?) {
        guard let controller = self.keyBrowserWindowController else { NSSound.beep(); return }
        newBrowserWindow(with: controller.fileSystem)
    }
    
    @IBAction func newTab(_ sender: Any?) {
        guard let controller = self.keyBrowserWindowController else { NSSound.beep(); return }
        let newController = newBrowserWindow(with: controller.fileSystem)
        if #available(OSX 10.12, *) {
            if let newWindow = newController.window {
                controller.window?.addTabbedWindow(newWindow, ordered: .above)
            }
        }
    }
    
    @IBAction func closeTabGroup(_ sender: Any?) {
        guard let controller = self.keyBrowserWindowController else { NSSound.beep(); return }
        if #available(OSX 10.12, *) {
            controller.window?.tabbedWindows?.forEach { $0.close() }
        }
        else {
            controller.window?.close()
        }
    }
    
    @IBAction func close(_ sender: Any?) {
        guard let controller = self.keyBrowserWindowController else { NSSound.beep(); return }
        controller.window?.close()
    }
    
    
    // MARK: Menu
    
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.tag {
        case MenuItemTags.about: return true
        case MenuItemTags.newWindow: return keyBrowserWindowController != nil
        case MenuItemTags.newTab:
            if #available(OSX 10.12, *) {
                menuItem.isHidden = false
            }
            else {
                menuItem.isHidden = true
            }
            return keyBrowserWindowController != nil
        case MenuItemTags.closeTabGroup:
            let available = isWindowTabbed(keyBrowserWindowController?.window)
            menuItem.isHidden = !available
            return available
        case MenuItemTags.close:
            let controller = keyBrowserWindowController
            menuItem.title = isWindowTabbed(controller?.window) ? NSLocalizedString("Close Tab", comment: "menu item") : NSLocalizedString("Close Window", comment: "menu item")
            return keyBrowserWindowController != nil
        default: return false
        }
    }
    
    
    // MARK: Private
    
    @discardableResult private func newBrowserWindow(with fileSystem: FileSystem) -> BrowserWindowController {
        let windowController = BrowserWindowController(fileSystem: fileSystem)
        windowController.delegate = self
        browserWindowControllers.append(windowController)
        // `LSUIElement` keeps Soduto Files out of the Dock; it only appears there (with its menu bar)
        // while a browser window is open
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        windowController.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        return windowController
    }
    
    /// Soduto Files only exists to show browser windows; once none is left (and no connection is being
    /// set up) it leaves the Dock right away and quits.
    private func terminateIfNoWindows() {
        guard browserWindowControllers.isEmpty, pendingConnections == 0 else { return }
        NSApp.setActivationPolicy(.accessory)
        NSApp.terminate(nil)
    }
    
    private func showConnectionError(_ error: Error, deviceName: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(format: NSLocalizedString("Couldn't browse files on %@", comment: "SFTP connection failure title"), deviceName)
        // The technical error is in the log; the alert says what happened and what to try
        alert.informativeText = ConnectionFailure(error).message(deviceName: deviceName)
        alert.runModal()
    }
    
    private func isWindowTabbed(_ window: NSWindow?) -> Bool {
        if #available(OSX 10.12, *) {
            return (window?.tabbedWindows?.count ?? 0) > 1
        } else {
            return false
        }
    }
    
    @objc func handleGetURLEvent(_ event:NSAppleEventDescriptor, withReplyEvent replyEvent:NSAppleEventDescriptor) {
        guard let directObject = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue else { Logger.general.info("Failed to read direct object string value from getURL Apple event."); return }
        guard let url = URL(string: directObject) else { Logger.general.info("Failed to initialize URL from string."); return }
        
        let qtnpKeyword = UInt32(0x71746E70)
        if let propertiesData = event.paramDescriptor(forKeyword: qtnpKeyword)?.data {
            do {
                let properties = try PropertyListSerialization.propertyList(from: propertiesData, options: [], format: nil)
                print("\(properties)")
            }
            catch {
                print("\(error)")
            }
        }
        
        open(url)
    }
    
    private func open(_ url: URL) {
        guard let scheme = url.scheme else { Logger.general.info("Input URL expected to contain valid scheme part."); return }
        
        switch scheme {
        case "sftp":
            guard let host = url.host else { Logger.general.info("Input URL expected to contain valid host part."); return }
            guard let user = url.user else { Logger.general.info("Input URL expected to contain valid user part - anonymous not supported."); return }
            guard let password = url.password else { Logger.general.info("Input URL expected to contain valid password part - anonymous not supported."); return }
            let name = url.fragment ?? host
            let port: UInt16? = (url.port != nil) ? UInt16(url.port!) : nil
            let path = url.path
            
            // Create SFTP file system asynchronously
            pendingConnections += 1
            Task { @MainActor in
                defer {
                    self.pendingConnections -= 1
                    self.terminateIfNoWindows()
                }
                do {
                    let fs = try await SftpFileSystem(name: name, host: host, port: port, user: user, password: password, path: path)
                    self.newBrowserWindow(with: fs)
                } catch {
                    var urlWithoutPassword = URLComponents(url: url, resolvingAgainstBaseURL: false)
                    urlWithoutPassword?.password = nil
                    Logger.general.error("Failed to connect to SFTP at URL [\(urlWithoutPassword?.string ?? "", privacy: .public)]: \(String(describing: error), privacy: .public)")
                    self.showConnectionError(error, deviceName: name)
                }
            }
        default:
            Logger.general.info("Unsupported URL scheme: \(scheme, privacy: .public)")
        }
    }
}


// MARK: - Connection failure messages

/// Sorts an SFTP connection error into something a person can act on. Errors come from SwiftNIO and
/// Citadel, whose types aren't visible here, so they're recognised by type name and description.
private enum ConnectionFailure {
    /// Nothing answered: the phone is asleep, on another network, or not sharing files right now
    case unreachable
    /// The connection was made but the phone didn't accept the login it handed out
    case rejected
    /// Logged in, but the phone wouldn't show its storage (typically Android's All files access)
    case storageNotShared
    case other

    init(_ error: Error) {
        let text = (String(reflecting: type(of: error)) + " " + String(describing: error)).lowercased()
        func has(_ words: String...) -> Bool { words.contains { text.contains($0) } }
        if has("nioconnectionerror", "connectionrefused", "connection refused", "connecttimeout", "timedout",
               "timed out", "hostunreachable", "host is unreachable", "networkunreachable", "network is unreachable",
               "ioerror", "channelerror", "connectionreset") {
            self = .unreachable
        } else if has("authentication", "authfailed", "allauthenticationoptionsfailed", "hostkey", "host key") {
            self = .rejected
        } else if has("permission", "denied", "nosuchfile", "no such file", "rooturlinitializationfailed") {
            self = .storageNotShared
        } else {
            self = .other
        }
    }

    func message(deviceName: String) -> String {
        switch self {
        case .unreachable:
            return String(format: NSLocalizedString("Soduto couldn't reach %@. Make sure it's unlocked and on the same network as this Mac, then try again.", comment: "SFTP unreachable"), deviceName)
        case .rejected:
            return String(format: NSLocalizedString("%@ didn't accept the connection. Try again; if it keeps happening, open KDE Connect on the device and reconnect.", comment: "SFTP login rejected"), deviceName)
        case .storageNotShared:
            return String(format: NSLocalizedString("%@ didn't share its storage. On Android 11 and later, KDE Connect needs the “All files access” permission (in its Filesystem Expose plugin settings).", comment: "SFTP storage not shared"), deviceName)
        case .other:
            return String(format: NSLocalizedString("Something went wrong while connecting to %@. Try again in a moment.", comment: "SFTP connection failure"), deviceName)
        }
    }
}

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
public class MirrorService: Service, DownloadTaskDelegate {

    // MARK: Types

    enum ActionId: ServiceAction.Id {
        case open
        case newWindow
        case mirrorScreen
        case apps
        case openApp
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
        // Fetch the phone's apps now, so the Phone Apps menu has them by the time it is opened
        guard device.incomingCapabilities.contains(DataPacket.mirrorAppsRequestPacketType) else { return }
        MainActor.assumeIsolated { self.request(appsFor: device, minAge: 60) }
    }

    public func cleanup(for device: Device) {
        MainActor.assumeIsolated { self.closeAll(deviceId: device.id) }
    }

    public func actions(for device: Device) -> [ServiceAction] {
        guard device.pairingStatus == .Paired else { return [] }
        guard device.incomingCapabilities.contains(DataPacket.mirrorRequestPacketType) else { return [] }
        var actions = [
            ServiceAction(id: ActionId.open.rawValue, title: "Use Phone Apps",
                          description: "Use the phone's apps in windows on this Mac, while the phone itself stays free to use",
                          service: self, device: device, imageName: "iphone.gen3"),
            ServiceAction(id: ActionId.mirrorScreen.rawValue, title: "Mirror Phone Screen",
                          description: "Show what is on the phone's screen right now, and control it from this Mac",
                          service: self, device: device, imageName: "rectangle.on.rectangle"),
        ]
        // The window list belongs to the main thread; anywhere else the menu simply doesn't offer a second window
        let open = Thread.isMainThread && MainActor.assumeIsolated { self.windows.keys.contains { $0.device == device.id } }
        if open {
            actions.append(ServiceAction(id: ActionId.newWindow.rawValue, title: "New Phone Apps Window",
                                         description: "Open another app in a window of its own",
                                         service: self, device: device, imageName: "plus.rectangle.on.rectangle"))
        }
        // The phone's apps, to open one straight in a window of its own. The submenu is always there: while the list
        // is still coming from the phone it says so, and asks for it again.
        let apps = appList(for: device.id)
        var children = apps.map { app in
            ServiceAction(id: ActionId.openApp.rawValue, title: app.label, description: "Open \(app.label) in a window",
                          service: self, device: device, userInfo: ["package": app.package])
        }
        if children.isEmpty {
            children = [ServiceAction(id: ActionId.apps.rawValue, title: "Loading the phone\u{2019}s apps\u{2026}",
                                      description: "The list is on its way from the phone", service: self, device: device, isEnabled: false)]
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.request(appsFor: device, minAge: 5) }
            }
        }
        actions.append(ServiceAction(id: ActionId.apps.rawValue, title: "Open Phone App", description: "Open one of the phone's apps in a window",
                                     service: self, device: device, children: children, imageName: "square.grid.2x2"))
        return actions
    }

    public func performAction(_ id: ServiceAction.Id, forDevice device: Device, userInfo: [String: Any]?) {
        guard let action = ActionId(rawValue: id) else { return }
        MainActor.assumeIsolated {
            switch action {
            case .open: self.open(device: device)
            case .newWindow: self.open(device: device, newWindow: true)
            case .mirrorScreen: self.open(device: device, mode: .screen)
            case .openApp: self.open(device: device, newWindow: true, startApp: userInfo?["package"] as? String)
            case .apps: break
            }
        }
    }

    // MARK: The apps list for menus

    // The menus that list the phone's apps may be built on any thread, so the list they read is kept apart from the
    // main-thread state
    private let appListLock = NSLock()
    private var appLists: [Device.Id: [(package: String, label: String)]] = [:]

    private func appList(for deviceId: Device.Id) -> [(package: String, label: String)] {
        appListLock.lock(); defer { appListLock.unlock() }
        return appLists[deviceId] ?? []
    }

    private func setAppList(_ apps: [MirrorSession.App]?, for deviceId: Device.Id) {
        appListLock.lock(); defer { appListLock.unlock() }
        appLists[deviceId] = apps?.map { (package: $0.id, label: $0.label) }
    }

    // MARK: Windows and sessions

    /// Opens a mirroring window for a device: the first one, or another one when `newWindow` is set. Without it,
    /// an open window is brought forward instead. Every window is a session of its own on the phone.
    @MainActor
    func open(device: Device, mode: MirrorSession.Mode = .apps, newWindow: Bool = false, startApp: String? = nil) {
        let existing = windows.filter { $0.key.device == device.id }
        if !newWindow, let first = existing.filter({ sessions[$0.key]?.mode == mode }).min(by: { $0.key.session < $1.key.session }) {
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
        let session = MirrorSession(device: device, id: number, service: self, audio: audio, mode: mode)
        session.apps = appsCache[device.id] ?? []
        session.pendingApp = startApp
        session.onNewWindow = { [weak self] in self?.open(device: device, newWindow: true) }
        session.onSwitchToScreen = { [weak self] in
            self?.close(key)
            self?.open(device: device, mode: .screen)
        }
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
        setAppList(nil, for: deviceId)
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
                self.setAppList(list, for: apps.deviceId)
                for (key, session) in self.sessions where key.device == apps.deviceId { session.apps = list }
            }
            if let key = self.videoDownloads.removeValue(forKey: task.id) {
                self.sessions[key]?.videoEnded()
            }
            self.audioDownloads.removeValue(forKey: task.id)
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
    static let screenOffKey = "MirrorScreenOff"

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
    static var screenOff: Bool { UserDefaults.standard.object(forKey: screenOffKey) as? Bool ?? false }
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

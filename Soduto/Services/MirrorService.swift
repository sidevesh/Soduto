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
        case mirror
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

    private var hosts: [Key: MirrorHost] = [:]
    private var nextSessionNumber: [Device.Id: Int] = [:]
    private var appsCache: [Device.Id: [MirrorApp]] = [:]
    private var appsRequestedAt: [Device.Id: Date] = [:]
    // The task is held here: a download that nothing refers to is cancelled as soon as the packet is handled
    private var appDownloads: [Int64: (task: DownloadTask, collector: Collector, deviceId: Device.Id)] = [:]
    private var videoDownloads: [Int64: Key] = [:]
    private var audioDownloads: [Int64: Device.Id] = [:]
    private var audioSources: [Device.Id: MirrorAudioSource] = [:]
    private var audioUsers: [Device.Id: Int] = [:]
    private var gentleDevices = Set<Device.Id>()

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
                else { self.hosts[key]?.apply(status: dataPacket.body) }
            }
        case DataPacket.mirrorVideoPacketType:
            guard let task = dataPacket.downloadTask else { return true }
            MainActor.assumeIsolated {
                let key = self.key(dataPacket.body, device)
                guard let host = self.hosts[key] else { task.cancel(); return }
                self.videoDownloads[task.id] = key
                task.delegate = self
                host.attachVideo(task)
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
                MainActor.assumeIsolated { self.hosts[self.key(dataPacket.body, device)]?.receiveDeviceData(data) }
            }
        case DataPacket.mirrorAppsPacketType:
            // What the phone can do comes with its apps; a phone without app windows sends no list
            let flag = { (name: String) in (dataPacket.body[name] as? NSNumber)?.boolValue }
            setCapabilities(MirrorCapabilities(appWindows: flag("appWindows") ?? true, audio: flag("audio") ?? true), for: device.id)
            guard let task = dataPacket.downloadTask else {
                MainActor.assumeIsolated {
                    self.appsCache[device.id] = []
                    self.setAppList([], for: device.id)
                }
                return true
            }
            let collector = Collector()
            MainActor.assumeIsolated {
                self.appDownloads[task.id] = (task, collector, device.id)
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

        // The phone's apps: choosing one opens a window with just that app. While the list is still coming from the
        // phone the submenu says so, and asks for it again.
        let caps = capabilities(for: device.id)
        var children = appList(for: device.id).map { app in
            ServiceAction(id: ActionId.openApp.rawValue, title: app.label, description: "Open \(app.label) in a window of its own",
                          service: self, device: device, userInfo: ["package": app.package])
        }
        let mirrorPhone = ServiceAction(id: ActionId.mirror.rawValue, title: "Mirror Phone",
                                        description: "Show what is on the phone\u{2019}s screen, and control it from this Mac",
                                        service: self, device: device, imageName: "iphone.gen3")
        // A phone older than Android 10 has no windows for apps: its screen is all there is
        guard caps.appWindows else { return [mirrorPhone] }
        if children.isEmpty {
            children = [ServiceAction(id: ActionId.apps.rawValue, title: "Loading the phone\u{2019}s apps\u{2026}",
                                      description: "The list is on its way from the phone", service: self, device: device, isEnabled: false)]
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.request(appsFor: device, minAge: 5) }
            }
        }
        return [
            mirrorPhone,
            ServiceAction(id: ActionId.apps.rawValue, title: "Apps", description: "Open one of the phone\u{2019}s apps in a window of its own",
                          service: self, device: device, children: children, imageName: "square.grid.2x2"),
        ]
    }

    public func performAction(_ id: ServiceAction.Id, forDevice device: Device, userInfo: [String: Any]?) {
        guard let action = ActionId(rawValue: id) else { return }
        MainActor.assumeIsolated {
            switch action {
            case .mirror: self.open(device: device, app: nil)
            case .openApp:
                if let package = userInfo?["package"] as? String,
                   let app = self.appsCache[device.id]?.first(where: { $0.id == package }) {
                    self.open(device: device, app: app)
                }
            case .apps: break
            }
        }
    }

    // MARK: The apps list for menus

    // The menus that list the phone's apps may be built on any thread, so the list they read is kept apart from the
    // main-thread state
    private let appListLock = NSLock()
    private var appLists: [Device.Id: [(package: String, label: String)]] = [:]

    private var capabilityStore: [Device.Id: MirrorCapabilities] = [:]

    private func capabilities(for deviceId: Device.Id) -> MirrorCapabilities {
        appListLock.lock(); defer { appListLock.unlock() }
        return capabilityStore[deviceId] ?? MirrorCapabilities()
    }

    private func setCapabilities(_ value: MirrorCapabilities?, for deviceId: Device.Id) {
        appListLock.lock(); defer { appListLock.unlock() }
        capabilityStore[deviceId] = value
    }

    private func appList(for deviceId: Device.Id) -> [(package: String, label: String)] {
        appListLock.lock(); defer { appListLock.unlock() }
        return appLists[deviceId] ?? []
    }

    private func setAppList(_ apps: [MirrorApp]?, for deviceId: Device.Id) {
        appListLock.lock(); defer { appListLock.unlock() }
        appLists[deviceId] = apps?.map { (package: $0.id, label: $0.label) }
    }

    // MARK: Windows and sessions

    /// Opens a mirroring window for a device, of one of its apps or (without an app) of its own screen. An open
    /// window of the same is brought forward instead. Every window is a session of its own on the phone, and
    /// a Soduto Mirror process of its own on the Mac.
    @MainActor
    func open(device: Device, app: MirrorApp?) {
        let existing = hosts.filter { $0.key.device == device.id }
        // One window for the phone's screen, and one for each app: asking again brings it forward
        if let same = existing.values.first(where: { $0.app?.id == app?.id }) {
            same.activate()
            return
        }
        let number = (nextSessionNumber[device.id] ?? 0) + 1
        nextSessionNumber[device.id] = number
        let key = Key(device: device.id, session: number)
        // The phone has one audio output: one audio-only session carries it for as long as any window is open
        var audio: MirrorAudioSource?
        if capabilities(for: device.id).audio {
            audio = audioSources[device.id] ?? MirrorAudioSource(device: device, service: self)
            audioSources[device.id] = audio
            if audioUsers[device.id, default: 0] == 0 { audio?.start() }
            audioUsers[device.id, default: 0] += 1
        }
        let host = MirrorHost(key: key, device: device, screen: app == nil, app: app, audio: audio, offset: existing.count, service: self)
        host.onEnded = { [weak self] in self?.close(key) }
        host.onSwitchToScreen = { [weak self] in
            self?.close(key)
            self?.open(device: device, app: nil)
        }
        hosts[key] = host
        host.launch()
        if appsCache[device.id] == nil { request(appsFor: device) }
    }

    @MainActor
    func close(_ key: Key) {
        guard let host = hosts.removeValue(forKey: key) else { return }
        host.close()
        videoDownloads = videoDownloads.filter { $0.value != key }
        if host.audio != nil, let users = audioUsers[key.device] {
            audioUsers[key.device] = users - 1
            if users <= 1 {
                audioSources.removeValue(forKey: key.device)?.stop()
                audioUsers.removeValue(forKey: key.device)
                audioDownloads = audioDownloads.filter { $0.value != key.device }
            }
        }
    }

    func isGentle(_ device: Device) -> Bool { gentleDevices.contains(device.id) }

    func markGentle(_ device: Device) { gentleDevices.insert(device.id) }

    /// The helper app for a window wouldn't start
    @MainActor
    func helperFailed(_ host: MirrorHost) {
        close(host.key)
        let alert = NSAlert()
        alert.messageText = "Soduto Mirror couldn\u{2019}t be started"
        alert.informativeText = "The helper app that shows the phone\u{2019}s windows didn\u{2019}t open. It is part of Soduto: reinstalling Soduto from the download usually fixes this."
        alert.runModal()
    }

    @MainActor
    func closeAll(deviceId: Device.Id) {
        for key in hosts.keys where key.device == deviceId { close(key) }
        appDownloads = appDownloads.filter { $0.value.deviceId != deviceId }
        audioSources.removeValue(forKey: deviceId)?.stop()
        audioUsers.removeValue(forKey: deviceId)
        appsCache.removeValue(forKey: deviceId)
        setAppList(nil, for: deviceId)
        setCapabilities(nil, for: deviceId)
        appsRequestedAt.removeValue(forKey: deviceId)
    }

    // MARK: Packets out

    func send(_ packet: DataPacket, to device: Device) {
        device.send(packet)
    }

    /// Asks the phone for its apps, unless that was done less than `minAge` seconds ago (apps get installed and
    /// removed, so the menu asks again when it is opened and the list is old)
    func request(appsFor device: Device, minAge: TimeInterval = 0) {
        if let last = appsRequestedAt[device.id], Date().timeIntervalSince(last) < minAge { return }
        appsRequestedAt[device.id] = Date()
        device.send(DataPacket(type: DataPacket.mirrorAppsRequestPacketType, body: [:]))
    }

    // MARK: DownloadTaskDelegate

    public func downloadTask(_ task: DownloadTask, finishedWithSuccess success: Bool) {
        MainActor.assumeIsolated {
            if let apps = self.appDownloads.removeValue(forKey: task.id), success {
                let list = MirrorApp.parse(apps.collector.take())
                self.appsCache[apps.deviceId] = list
                self.setAppList(list, for: apps.deviceId)
            }
            if let key = self.videoDownloads.removeValue(forKey: task.id) {
                self.hosts[key]?.videoEnded()
            }
            self.audioDownloads.removeValue(forKey: task.id)
        }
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

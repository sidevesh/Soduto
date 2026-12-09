//
//  CallLogService.swift
//  Soduto
//
//  Copyright © 2026 Soduto. All rights reserved.
//

import Foundation
import os

/// The phone's call history, for the Recents list of the Phone window.
///
/// This is a Soduto protocol extension (see protocol-extensions.md in soduto-android): the Soduto Android app
/// answers `kdeconnect.calllog.request` with `kdeconnect.calllog`, its call log newest first. Other KDE Connect
/// clients don't declare the request packet, so for them `isSupported(by:)` is false and the Phone window just
/// keeps showing the calls this Mac saw itself.
public class CallLogService: Service, ObservableObject {

    // MARK: Types

    public struct Entry: Equatable {
        public enum Kind: String {
            case incoming, outgoing, missed, rejected, voicemail, blocked
        }

        public let number: String?
        public let name: String?
        public let kind: Kind
        public let date: Date
        /// Seconds the call was connected
        public let duration: TimeInterval
    }

    // MARK: Properties

    /// Per-device call log, newest first. Only devices that answered have an entry.
    @Published public private(set) var entries: [Device.Id: [Entry]] = [:]
    /// Devices that can give a call log (they declared `kdeconnect.calllog.request`)
    @Published public private(set) var supportedDevices: Set<Device.Id> = []

    // MARK: Service

    public static let serviceId: Service.Id = "com.soduto.services.calllog"

    public let incomingCapabilities = Set<Service.Capability>([ DataPacket.callLogPacketType ])
    public let outgoingCapabilities = Set<Service.Capability>([ DataPacket.callLogRequestPacketType ])

    public func handleDataPacket(_ dataPacket: DataPacket, fromDevice device: Device, onLink link: DeviceLink) -> Bool {
        guard dataPacket.type == DataPacket.callLogPacketType else { return false }
        let calls = dataPacket.body["calls"] as? [[String: Any]] ?? []
        entries[device.id] = calls.compactMap { Self.entry(from: $0) }
        return true
    }

    public func setup(for device: Device) {
        guard device.incomingCapabilities.contains(DataPacket.callLogRequestPacketType) else { return }
        supportedDevices.insert(device.id)
        requestHistory(for: device)
    }

    public func cleanup(for device: Device) {
        supportedDevices.remove(device.id)
        entries.removeValue(forKey: device.id)
    }

    public func actions(for device: Device) -> [ServiceAction] {
        // No supported actions
        return []
    }

    public func performAction(_ id: ServiceAction.Id, forDevice device: Device, userInfo: [String: Any]?) {
        // No supported actions
    }

    // MARK: Public methods

    public func isSupported(by device: Device) -> Bool {
        supportedDevices.contains(device.id)
    }

    /// Asks the phone for its call log; the answer replaces `entries` for it
    public func requestHistory(for device: Device, limit: Int = 100) {
        guard isSupported(by: device) || device.incomingCapabilities.contains(DataPacket.callLogRequestPacketType) else { return }
        device.send(DataPacket.callLogRequestPacket(limit: limit))
    }

    // MARK: Private methods

    private static func entry(from dictionary: [String: Any]) -> Entry? {
        guard let typeName = dictionary["type"] as? String,
              let kind = Entry.Kind(rawValue: typeName),
              let milliseconds = (dictionary["date"] as? NSNumber)?.doubleValue else { return nil }
        let number = (dictionary["number"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let name = (dictionary["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let duration = (dictionary["duration"] as? NSNumber)?.doubleValue ?? 0
        return Entry(number: number, name: name, kind: kind, date: Date(timeIntervalSince1970: milliseconds / 1000), duration: duration)
    }
}


// MARK: - Data packets

extension DataPacket {

    static let callLogPacketType = "kdeconnect.calllog"
    static let callLogRequestPacketType = "kdeconnect.calllog.request"

    /// Asks for the call log: `{ "limit": 100 }`
    static func callLogRequestPacket(limit: Int) -> DataPacket {
        return DataPacket(type: callLogRequestPacketType, body: [
            "limit": NSNumber(value: limit)
        ])
    }
}

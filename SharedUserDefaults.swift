//
//  SharedUserDefaults.swift
//  Soduto
//
//  Created by Sannidhya Roy on 04/12/22.
//  Copyright © 2022 Soduto. All rights reserved.
//

import Foundation

enum AppDefaultsStore {
    // MARK: - Bundle Identity
    
    // Extension bundle identifiers must use the main app's bundle identifier as a prefix
    // (e.g. "com.example.App.Share"). The last dot-component is stripped when running inside
    // an extension (.appex) to recover the host app's identifier.
    static let mainBundleId: String = {
        var id = Bundle.main.bundleIdentifier!
        if Bundle.main.bundleURL.pathExtension == "appex" {
            id = id.components(separatedBy: ".").dropLast().joined(separator: ".")
        }
        return id
    }()
    
    // Reverse-DNS domain prefix (everything before the final app-name component).
    // e.g. "com.example.App" → "com.example". Used as the root namespace for all stored keys
    // so that forks with different bundle IDs get their own isolated key space automatically.
    fileprivate static let base: String = mainBundleId.components(separatedBy: ".").dropLast().joined(separator: ".")
    
    // MARK: - Suite Instances
    
    static let appGroupDefaults: UserDefaults? = {
        guard let teamId = Bundle.main.object(forInfoDictionaryKey: "TeamIdentifierPrefix") as? String else {
            return nil
        }
        return UserDefaults(suiteName: teamId + mainBundleId)
    }()
    
    // MARK: - Darwin Notification Names (cross-process: main app ↔ Share Extension)
    
    enum DarwinNotifications {
        static let shareHandoff = mainBundleId + ".share.handoff"
        static let shareStatus  = mainBundleId + ".share.status"
    }
    
    // MARK: - Share Extension Communication
    
    enum ShareExtension {
        fileprivate static let base = "\(AppDefaultsStore.base).share"
        
        /// Timestamp (timeIntervalSince1970) of the last heartbeat from the main app
        /// Written periodically by the main app; read by the extension to detect crashes
        static var appLastHeartbeat: TimeInterval {
            get { appGroupDefaults?.double(forKey: "\(base).appLastHeartbeat") ?? 0 }
            set { appGroupDefaults?.set(newValue, forKey: "\(base).appLastHeartbeat") }
        }
        
        static var reachableDevices: [[String: String]] {
            get { appGroupDefaults?.object(forKey: "\(base).reachableDevices") as? [[String: String]] ?? [] }
            set { appGroupDefaults?.set(newValue, forKey: "\(base).reachableDevices") }
        }
        
        static var selectedDevice: String? {
            get { appGroupDefaults?.string(forKey: "\(base).selectedDevice") }
            set { appGroupDefaults?.set(newValue, forKey: "\(base).selectedDevice") }
        }
        
        static var fileBookmarkData: [Data]? {
            get { appGroupDefaults?.array(forKey: "\(base).fileBookmarkData") as? [Data] }
            set { appGroupDefaults?.set(newValue, forKey: "\(base).fileBookmarkData") }
        }
        
        static var sharedTexts: [String]? {
            get { appGroupDefaults?.stringArray(forKey: "\(base).sharedTexts") }
            set { appGroupDefaults?.set(newValue, forKey: "\(base).sharedTexts") }
        }
        
        /// Transfer status per device for the current share session
        /// Maps device ID -> status: "success", "failed". Written by main app, read by extension
        static var transferStatuses: [String: String]? {
            get { appGroupDefaults?.dictionary(forKey: "\(base).transferStatuses") as? [String: String] }
            set { appGroupDefaults?.set(newValue, forKey: "\(base).transferStatuses") }
        }
    }
    
    
    // MARK: - User Preferences
    
    enum Preferences {
        fileprivate static let base = "\(AppDefaultsStore.base).preferences"
        
        static let disableSharePopUpKey = "\(base).disablesharepopup"
        static var disableSharePopUp: Bool {
            get { UserDefaults.standard.bool(forKey: disableSharePopUpKey) }
            set { UserDefaults.standard.set(newValue, forKey: disableSharePopUpKey) }
        }
        
        static let deviceTypeKey = "\(base).devicetype"
        static var deviceType: Int {
            get { UserDefaults.standard.integer(forKey: deviceTypeKey) }
            set { UserDefaults.standard.set(newValue, forKey: deviceTypeKey) }
        }
        
        // MARK: Edge Control
        
        /// Hand the keyboard and mouse to a device by pushing the pointer past an edge of the main display
        enum EdgeControl {
            fileprivate static let base = "\(Preferences.base).edgecontrol"
            static let enabledKey = "\(base).enabled"
            /// `ScreenEdge.rawValue`; defaults to "right"
            static let edgeKey = "\(base).edge"
            /// Paired device to control; empty means "the connected device that supports it"
            static let deviceIdKey = "\(base).deviceId"
            
            static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
            static var edge: String { UserDefaults.standard.string(forKey: edgeKey) ?? "right" }
            static var deviceId: String { UserDefaults.standard.string(forKey: deviceIdKey) ?? "" }
        }
        
        // MARK: Bluetooth
        
        /// Connect to devices over Bluetooth as well as the network (off by default)
        enum Bluetooth {
            fileprivate static let base = "\(Preferences.base).bluetooth"
            static let enabledKey = "\(base).enabled"
            
            static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
        }
        
        // MARK: Calls
        
        /// Taking the phone's calls on this Mac over Bluetooth Hands-Free
        enum Calls {
            fileprivate static let base = "\(Preferences.base).calls"
            static let enabledKey = "\(base).enabled"
            /// Bluetooth address of the phone; empty means "the only paired phone"
            static let phoneAddressKey = "\(base).phoneAddress"
            static let silentKey = "\(base).silent"
            
            static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
            static var phoneAddress: String { UserDefaults.standard.string(forKey: phoneAddressKey) ?? "" }
            static var ringsOnMac: Bool { !UserDefaults.standard.bool(forKey: silentKey) }
        }
        
        // MARK: Control
        
        enum Control {
            fileprivate static let base = "\(Preferences.base).control"
            /// Set from the "Don't show again" box of the alert that explains other apps acting on the
            /// Mac during a control session; off by default (warn)
            static let suppressInterferenceWarningKey = "\(base).suppressInterferenceWarning"
            /// What a device's Control Device menu action opens (`ControlDeviceStyle` raw value); the
            /// screen edge always uses direct control
            static let controlDeviceStyleKey = "\(base).controlDeviceStyle"
            
            static var controlDeviceStyle: ControlDeviceStyle {
                UserDefaults.standard.string(forKey: controlDeviceStyleKey).flatMap(ControlDeviceStyle.init(rawValue:)) ?? .direct
            }
            
            static var suppressInterferenceWarning: Bool {
                get { UserDefaults.standard.bool(forKey: suppressInterferenceWarningKey) }
                set { UserDefaults.standard.set(newValue, forKey: suppressInterferenceWarningKey) }
            }
        }
        
        // MARK: Menu Bar
        
        /// What the menu bar icon shows while exactly one device is connected (otherwise the Soduto icon)
        enum MenuBar {
            fileprivate static let base = "\(Preferences.base).menubar"
            static let showDeviceIconKey = "\(base).showDeviceIcon"
            static let showBatteryKey = "\(base).showBattery"
            static let showSignalKey = "\(base).showSignal"
            
            static var showDeviceIcon: Bool { UserDefaults.standard.bool(forKey: showDeviceIconKey) }
            static var showBattery: Bool { UserDefaults.standard.bool(forKey: showBatteryKey) }
            static var showSignal: Bool { UserDefaults.standard.bool(forKey: showSignalKey) }
            static var showsDeviceStatus: Bool { showDeviceIcon || showBattery || showSignal }
        }
        
        // MARK: Service Enable/Disable
        
        enum Services {
            fileprivate static let base = "\(Preferences.base).services"
            
            enum Battery: ServiceToggle {
                static let base = "\(Services.base).battery"
            }
            
            enum Clipboard: ServiceToggle {
                static let base = "\(Services.base).clipboard"
                static let ignoredMarkersKey = "\(base).ignoredMarkers"
                static let ignoredSourceAppsKey = "\(base).ignoredSourceApps"
            }
            
            enum Contacts: ServiceIncomingToggle {
                static let base = "\(Services.base).contacts"
            }
            
            enum Digitizer: ServiceIncomingToggle {
                static let base = "\(Services.base).digitizer"
            }
            
            enum FindMy: ServiceToggle {
                static let base = "\(Services.base).findmy"
            }
            
            enum Lock: ServiceToggle {
                static let base = "\(Services.base).lock"
            }
            
            /// Media sync (MPRIS): incoming = remote players on the Mac, outgoing = Mac player on the remote device
            enum MediaPlayer: ServiceToggle {
                static let base = "\(Services.base).mpris"
            }
            
            enum MousePad: ServiceIncomingToggle {
                static let base = "\(Services.base).mousepad"
            }
            
            enum Presenter: ServiceIncomingToggle {
                static let base = "\(Services.base).presenter"
            }
            
            enum RemoteControl: ServiceOutgoingToggle {
                static let base = "\(Services.base).remotecontrol"
            }
            
            enum RunCommand: ServiceToggle {
                static let base = "\(Services.base).runcommand"
                static let commandsKey = "\(base).commands"
            }
            
            enum SMS: ServiceIncomingToggle {
                static let base = "\(Services.base).sms"
            }
            
            enum SystemVolume: ServiceToggle {
                static let base = "\(Services.base).systemvolume"
            }
            
            enum Webcam: ServiceIncomingToggle {
                static let base = "\(Services.base).webcam"
                static let fpsKey = "\(base).fps"
                static let bitrateKey = "\(base).bitrateBps"
            }
        }
    }
}


// MARK: - Service Preference Helpers

/// A service that can receive data from a remote device (incoming direction)
protocol ServiceIncomingToggle {
    /// Namespace prefix for this service, e.g. "com.soduto.preferences.services.clipboard"
    static var base: String { get }
}
extension ServiceIncomingToggle {
    static var incomingKey: String { "\(base).incoming" }
    static var incomingEnabled: Bool {
        get { UserDefaults.standard.serviceBool(incomingKey) }
        set { UserDefaults.standard.set(newValue, forKey: incomingKey) }
    }
}

/// A service that can send data to a remote device (outgoing direction)
protocol ServiceOutgoingToggle {
    /// Namespace prefix for this service, e.g. "com.soduto.preferences.services.clipboard"
    static var base: String { get }
}
extension ServiceOutgoingToggle {
    static var outgoingKey: String { "\(base).outgoing" }
    static var outgoingEnabled: Bool {
        get { UserDefaults.standard.serviceBool(outgoingKey) }
        set { UserDefaults.standard.set(newValue, forKey: outgoingKey) }
    }
}

/// Convenience alias for services with both directions
typealias ServiceToggle = ServiceIncomingToggle & ServiceOutgoingToggle

extension UserDefaults {
    /// Reads a Bool preference that defaults to `true` when not yet set
    func serviceBool(_ key: String) -> Bool { object(forKey: key) as? Bool ?? true }
}


/// What Control Device in a device's menu does
enum ControlDeviceStyle: String, CaseIterable, Identifiable {
    /// Use this Mac's mouse and keyboard on the device until Option-Escape
    case direct
    /// Open the remote control window (trackpad, keyboard and navigation buttons)
    case window
    
    var id: String { rawValue }
    
    var title: String {
        switch self {
        case .direct: return "Direct Control"
        case .window: return "Remote Control Window"
        }
    }
}

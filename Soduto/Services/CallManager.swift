//
//  CallManager.swift
//  Soduto
//
//  Copyright © 2026 Soduto. All rights reserved.
//

import AppKit
import Combine
import CoreAudio
import CoreBluetooth
import IOBluetooth
import os

/// Takes the phone's calls on this Mac, the way a Mac takes iPhone calls: an incoming-call banner with
/// Accept and Decline, a small in-call window (timer, mute, keypad, audio route, end), and calling out
/// from Messages.
///
/// It works like a car kit: this Mac connects to the phone as a Bluetooth Hands-Free (HFP) device.
/// macOS provides the Bluetooth connection and the call audio (this Mac's microphone and speakers);
/// Soduto shows and manages the call. KDE Connect's own call alerts are suppressed while this is on and
/// connected (TelephonyService asks `isHandlingCalls`), and its caller name fills in the banner.
///
/// Calls answered on the phone stay on the phone: audio is sent back to it and no window appears.
@MainActor
final class CallManager: ObservableObject {

    static let shared = CallManager()

    enum Phase: Equatable {
        case incoming
        case outgoing
        case active
    }

    struct Call: Equatable {
        var number: String?
        var phase: Phase
        var startedAt: Date?
        /// Answered or placed on this Mac (otherwise the phone handles it and Soduto stays out of the way)
        var isHere: Bool
        var isMuted = false
        var audioOnMac = true
        /// Rang us (as opposed to placed from the phone or this Mac)
        var isIncoming = false
    }

    enum ConnectionStatus: Equatable {
        case off
        case noPhone
        /// Several paired phones and none chosen in Settings (or connected right now)
        case severalPhones
        /// macOS hasn't given Soduto Bluetooth access, so no paired device is visible
        case bluetoothNotAllowed
        case connecting(String)
        case connected(String)
        case disconnected(String)
    }

    @Published private(set) var call: Call?
    @Published private(set) var connectionStatus: ConnectionStatus = .off
    @Published private(set) var callerName: String?
    @Published private(set) var callerPhoto: NSImage?
    /// The phone's own call log, when it can give one (the Soduto Android app can; stock KDE Connect can't),
    /// newest first. nil means "not available": the Phone window then lists the calls this Mac saw itself.
    @Published private(set) var phoneHistory: [CallRecord]?

    /// True while this Mac is connected as the phone's hands-free device
    var isHandlingCalls: Bool {
        if case .connected = connectionStatus { return true }
        return false
    }

    /// A short line for menus: what calling is doing right now
    var statusDescription: String {
        switch connectionStatus {
        case .off: return "Phone calls are off"
        case .noPhone: return "No phone paired with this Mac"
        case .severalPhones: return "Choose a phone in Settings"
        case .bluetoothNotAllowed: return "Bluetooth access is needed"
        case .connecting(let name): return "Connecting to \(name)…"
        case .connected(let name): return "Connected to \(name)"
        case .disconnected(let name): return "\(name) isn't connected"
        }
    }

    /// A call can be placed from this Mac right now
    var canDial: Bool { isHandlingCalls && call == nil }

    private let engine = HandsFreeEngine()
    private let ringer = Ringer()
    private let microphone = MicrophoneMute()
    private var reconnectTimer: Timer?
    private var phoneSearchTimer: Timer?
    private let connectWatcher = BluetoothConnectWatcher()
    private var defaultsObserver: NSObjectProtocol?
    private var callLogObserver: AnyCancellable?
    private var runningAddress: String?

    private init() {
        engine.onEvent = { [weak self] event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.handle(event) }
            }
        }
    }

    /// Starts or stops according to Settings › Calls; call once at launch
    func activate() {
        // A phone connecting at the Bluetooth level (in range again, or Connect in System Settings) is the
        // moment to start hands-free: macOS drops a link to a phone that no profile uses within seconds
        connectWatcher.onConnect = { [weak self] address in
            MainActor.assumeIsolated { self?.phoneDidConnect(address: address) }
        }
        CallTouchBar.shared.start()
        observePhoneHistory()
        update()
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
    }

    // MARK: Settings

    /// Hands-Free Audio Gateway, the HFP role a phone offers
    nonisolated private static var audioGatewayUUID: IOBluetoothSDPUUID { IOBluetoothSDPUUID(uuid16: BluetoothSDPUUID16(kBluetoothSDPUUID16ServiceClassHandsFreeAudioGateway.rawValue)) }
    
    /// Paired Bluetooth devices that can take the hands-free role (for the picker in Settings): phones by
    /// device class, and anything whose cached service records offer a hands-free audio gateway, since
    /// some phones report no class until macOS has seen them recently
    nonisolated static func pairedPhones() -> [(address: String, name: String)] {
        let devices = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        return devices
            .filter { device in
                device.deviceClassMajor == BluetoothDeviceClassMajor(kBluetoothDeviceClassMajorPhone)
                    || device.getServiceRecord(for: audioGatewayUUID) != nil
            }
            .compactMap { device in device.addressString.map { ($0, device.name ?? $0) } }
    }
    
    nonisolated private static var isBluetoothDenied: Bool {
        CBManager.authorization == .denied || CBManager.authorization == .restricted
    }
    
    /// The phone to use when Settings says Automatic: the only one, else the one connected right now,
    /// else the one named like a phone paired in KDE Connect
    private func automaticPhone(among phones: [(address: String, name: String)]) -> String? {
        if phones.count == 1 { return phones[0].address }
        let connected = phones.filter { IOBluetoothDevice(addressString: $0.address)?.isConnected() == true }
        if connected.count == 1 { return connected[0].address }
        let kdeNames = Set(AppDelegate.shared().deviceManager.pairedDevices
            .filter { $0.type == .Phone }.map { $0.name.lowercased() })
        let named = phones.filter { kdeNames.contains($0.name.lowercased()) }
        return named.count == 1 ? named[0].address : nil
    }
    
    private func phoneDidConnect(address: String) {
        guard AppDefaultsStore.Preferences.Calls.isEnabled else { return }
        if address == runningAddress {
            if !isHandlingCalls { engine.start(address: address) }
        } else if runningAddress == nil {
            update()
        }
    }

    private func update() {
        let prefs = AppDefaultsStore.Preferences.Calls.self
        guard prefs.isEnabled else {
            stop()
            connectionStatus = .off
            return
        }
        // Only once Calls is on: watching Bluetooth asks for Bluetooth access
        connectWatcher.start()
        let phones = Self.pairedPhones()
        let address = phones.first(where: { $0.address == prefs.phoneAddress })?.address ?? automaticPhone(among: phones)
        guard let address else {
            stop()
            connectionStatus = Self.isBluetoothDenied ? .bluetoothNotAllowed : (phones.isEmpty ? .noPhone : .severalPhones)
            // Look again now and then: the phone may be paired, or come in range, later
            if phoneSearchTimer == nil {
                phoneSearchTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.update() }
                }
            }
            return
        }
        phoneSearchTimer?.invalidate()
        phoneSearchTimer = nil
        guard address != runningAddress else { return }
        stop()
        runningAddress = address
        let name = phones.first { $0.address == address }?.name ?? address
        connectionStatus = .connecting(name)
        engine.start(address: address)
        // Reconnect while the phone is out of range or busy with another hands-free device
        reconnectTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isHandlingCalls, let address = self.runningAddress else { return }
                self.engine.start(address: address)
            }
        }
    }

    private func stop() {
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        if !AppDefaultsStore.Preferences.Calls.isEnabled {
            phoneSearchTimer?.invalidate()
            phoneSearchTimer = nil
        }
        guard runningAddress != nil else { return }
        runningAddress = nil
        engine.stop()
        endCallUI()
    }

    // MARK: Actions (from the UI)

    func accept() {
        guard var call, call.phase == .incoming else { return }
        call.isHere = true
        self.call = call
        ringer.stop()
        engine.accept()
    }

    func decline() {
        ringer.stop()
        engine.endCall()
    }

    func end() {
        engine.endCall()
    }

    func toggleMute() {
        guard var call else { return }
        call.isMuted.toggle()
        microphone.setMuted(call.isMuted)
        self.call = call
    }

    func toggleAudioRoute() {
        guard var call else { return }
        call.audioOnMac.toggle()
        if call.audioOnMac {
            engine.transferAudioToMac()
        } else {
            engine.transferAudioToPhone()
        }
        self.call = call
    }

    func sendDigit(_ digit: String) {
        engine.sendDTMF(digit)
    }

    /// Calls `number` from the phone, with the audio on this Mac
    func dial(_ number: String) {
        guard isHandlingCalls, call == nil else { return }
        call = Call(number: number, phase: .outgoing, startedAt: nil, isHere: true)
        resolveCaller(number: number)
        CallWindows.shared.showInCall()
        engine.dial(number)
    }

    /// KDE Connect's ringing packet carries the contact's name as the phone knows it
    func noteCaller(name: String?, number: String?) {
        guard call != nil else { return }
        if let name, !name.isEmpty, callerName == nil || callerName == call?.number {
            callerName = name
        }
        if call?.number == nil, let number, !number.isEmpty {
            call?.number = number
            resolveCaller(number: number)
        }
    }

    // MARK: Hands-free events

    private func handle(_ event: HandsFreeEngine.Event) {
        switch event {
        case .connected(let name):
            Logger.services.notice("Calls: connected to \(name, privacy: .public) as a hands-free device")
            connectionStatus = .connected(name)
        case .disconnected(let name):
            Logger.services.notice("Calls: hands-free connection to \(name, privacy: .public) ended")
            connectionStatus = runningAddress == nil ? .off : .disconnected(name)
            endCallUI()
        case .incoming(let number):
            if call == nil {
                call = Call(number: number, phase: .incoming, startedAt: nil, isHere: false, isIncoming: true)
                callerName = nil
                callerPhoto = nil
                CallWindows.shared.showIncoming()
                if AppDefaultsStore.Preferences.Calls.ringsOnMac {
                    ringer.start()
                }
            } else if call?.number == nil {
                call?.number = number
            }
            if let number { resolveCaller(number: number) }
        case .outgoing(let number):
            if call == nil {
                // Placed on the phone itself: it keeps the call
                call = Call(number: number, phase: .outgoing, startedAt: nil, isHere: false)
                engine.transferAudioToPhone()
            } else if call?.number == nil, let number {
                call?.number = number
                resolveCaller(number: number)
            }
        case .active:
            guard var current = call else { return }
            ringer.stop()
            current.phase = .active
            current.startedAt = current.startedAt ?? Date()
            call = current
            if current.isHere {
                engine.transferAudioToMac()
                CallWindows.shared.hideIncoming()
                CallWindows.shared.showInCall()
            } else {
                // Answered on the phone: keep the audio there, like a Mac when the iPhone picks up
                engine.transferAudioToPhone()
                CallWindows.shared.hideIncoming()
            }
        case .ended:
            endCallUI()
        }
    }

    private func endCallUI() {
        if let call {
            CallHistory.shared.record(call, name: callerName)
            // The phone writes the call to its log a moment after it ends
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                MainActor.assumeIsolated { self?.refreshPhoneHistory() }
            }
        }
        ringer.stop()
        if call?.isMuted == true {
            microphone.setMuted(false)
        }
        call = nil
        callerName = nil
        callerPhoto = nil
        CallWindows.shared.hideIncoming()
        CallWindows.shared.hideInCall()
    }

    // MARK: Phone call history

    private func observePhoneHistory() {
        guard callLogObserver == nil,
              let service = AppDelegate.shared().serviceManager.service(ofType: CallLogService.self) else { return }
        callLogObserver = service.$entries.combineLatest(service.$supportedDevices)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.updatePhoneHistory() }
            }
    }

    private func updatePhoneHistory() {
        guard let service = AppDelegate.shared().serviceManager.service(ofType: CallLogService.self),
              let device = phoneDevice(), service.isSupported(by: device) else {
            phoneHistory = nil
            return
        }
        // An empty list until the phone has answered
        phoneHistory = (service.entries[device.id] ?? []).map(CallRecord.init)
    }

    /// Asks the phone for its call log again (does nothing when it can't give one)
    func refreshPhoneHistory() {
        guard let service = AppDelegate.shared().serviceManager.service(ofType: CallLogService.self),
              let device = phoneDevice(), service.isSupported(by: device) else { return }
        service.requestHistory(for: device)
    }

    /// The KDE Connect device that is the phone we are connected to for calls
    private func phoneDevice() -> Device? {
        let app = AppDelegate.shared()
        let phoneName = (runningAddress.flatMap { IOBluetoothDevice(addressString: $0)?.name } ?? "").lowercased()
        let paired = app.deviceManager.pairedDevices
        return paired.first { $0.name.lowercased() == phoneName } ?? paired.first { $0.type == .Phone } ?? paired.first
    }

    struct DialerContact: Identifiable {
        let id: String
        let name: String
        let number: String
        /// "mobile", "home" or "work"
        let label: String?
    }

    /// The phone's synced contacts that have a number, by name, for picking someone to call. (Contacts
    /// from this Mac are left out: the index only keeps the last digits of each number, which is no
    /// good for dialing.)
    /// "mobile", "home" or "work" for each phone-contact number (keyed like `VCard.PhoneNumber.normalized`),
    /// the label the Phone app shows under a name
    func numberLabels() -> [String: String] {
        guard let contacts = AppDelegate.shared().serviceManager.service(ofType: ContactsService.self),
              let device = phoneDevice() else { return [:] }
        var labels: [String: String] = [:]
        for card in contacts.allPhoneContacts(deviceId: device.id) {
            for phone in card.phoneNumbers where !phone.normalized.isEmpty && labels[phone.normalized] == nil {
                let types = phone.types
                labels[phone.normalized] = types.contains { $0.contains("cell") || $0.contains("mobile") } ? "mobile"
                    : types.contains("home") ? "home"
                    : types.contains("work") ? "work" : "phone"
            }
        }
        return labels
    }

    func dialerContacts() -> [DialerContact] {
        guard let contacts = AppDelegate.shared().serviceManager.service(ofType: ContactsService.self),
              let device = phoneDevice() else { return [] }
        var seen = Set<String>()
        var result: [DialerContact] = []
        for card in contacts.allPhoneContacts(deviceId: device.id) {
            guard let name = card.displayName else { continue }
            for phone in card.phoneNumbers where !phone.normalized.isEmpty && seen.insert(phone.normalized).inserted {
                let types = phone.types
                let label = types.contains { $0.contains("cell") || $0.contains("mobile") } ? "mobile"
                    : types.contains("home") ? "home"
                    : types.contains("work") ? "work" : "phone"
                result.append(DialerContact(id: phone.normalized, name: name, number: phone.raw, label: label))
            }
        }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Name and photo from the phone's synced contacts or this Mac's Contacts
    private func resolveCaller(number: String) {
        guard let contacts = AppDelegate.shared().serviceManager.service(ofType: ContactsService.self) else { return }
        guard let device = phoneDevice(), let contact = contacts.lookupContact(phoneNumber: number, deviceId: device.id) else { return }
        callerName = contact.displayName
        callerPhoto = contact.photo
    }
}

// MARK: - Hands-free engine

/// The IOBluetooth hands-free device, on `BluetoothThread`. Reports events through `onEvent` (from that
/// thread) and takes commands from any thread.
final class HandsFreeEngine: NSObject, IOBluetoothHandsFreeDeviceDelegate, @unchecked Sendable {

    enum Event: Sendable {
        case connected(String)
        case disconnected(String)
        case incoming(String?)
        case outgoing(String?)
        case active
        case ended
    }

    var onEvent: (@Sendable (Event) -> Void)?

    // Bluetooth thread only
    private var handsFree: IOBluetoothHandsFreeDevice?
    private var isConnected = false
    private var callSetup = 0
    private var callActive = false
    private var lastNumber: String?

    private var deviceName: String { handsFree?.device?.name ?? "phone" }

    func start(address: String) {
        BluetoothThread.shared.perform { [self] in
            if handsFree != nil && isConnected { return }
            // Drop an earlier attempt that never connected before trying again
            handsFree?.disconnect()
            handsFree = nil
            guard let device = IOBluetoothDevice(addressString: address) else {
                Logger.services.error("Calls: no paired Bluetooth device at \(address, privacy: .public)")
                return
            }
            let device_: IOBluetoothHandsFreeDevice? = IOBluetoothHandsFreeDevice(device: device, delegate: self)
            guard let handsFree = device_ else {
                Logger.services.error("Calls: couldn't create a hands-free device for \(device.name ?? address, privacy: .public)")
                return
            }
            self.handsFree = handsFree
            Logger.services.info("Calls: connecting to \(device.name ?? address, privacy: .public) as a hands-free device")
            handsFree.connect()
        }
    }

    func stop() {
        BluetoothThread.shared.perform { [self] in
            handsFree?.disconnect()
            handsFree = nil
            isConnected = false
            callSetup = 0
            callActive = false
        }
    }

    func accept() { onBluetoothThread { $0.acceptCall() } }
    func endCall() { onBluetoothThread { $0.endCall() } }
    func dial(_ number: String) { onBluetoothThread { $0.dialNumber(number) } }
    func sendDTMF(_ digit: String) { onBluetoothThread { $0.sendDTMF(digit) } }
    func transferAudioToMac() { onBluetoothThread { $0.transferAudioToComputer() } }
    func transferAudioToPhone() { onBluetoothThread { $0.transferAudioToPhone() } }

    private func onBluetoothThread(_ action: @escaping @Sendable (IOBluetoothHandsFreeDevice) -> Void) {
        BluetoothThread.shared.perform { [self] in
            guard let handsFree else {
                Logger.services.error("Calls: not connected to the phone")
                return
            }
            action(handsFree)
        }
    }

    /// Combines the phone's "callsetup" and "call" indicators into call events
    private func reportCallState() {
        if callActive {
            onEvent?(.active)
        } else {
            switch callSetup {
            case 1: onEvent?(.incoming(lastNumber))
            case 2, 3: onEvent?(.outgoing(lastNumber))
            default:
                lastNumber = nil
                onEvent?(.ended)
            }
        }
    }

    // MARK: IOBluetoothHandsFreeDelegate

    func handsFree(_ device: IOBluetoothHandsFree!, connected status: NSNumber!) {
        if status?.intValue == Int(kIOReturnSuccess) {
            isConnected = true
            onEvent?(.connected(deviceName))
            // Ask for the current calls, in case one is already ringing or going on
            handsFree?.currentCallList()
        } else {
            Logger.services.error("Calls: hands-free connection failed (\(status?.intValue ?? -1, privacy: .public))")
            onEvent?(.disconnected(deviceName))
        }
    }

    func handsFree(_ device: IOBluetoothHandsFree!, disconnected status: NSNumber!) {
        isConnected = false
        callSetup = 0
        callActive = false
        onEvent?(.disconnected(deviceName))
    }

    func handsFree(_ device: IOBluetoothHandsFree!, scoConnectionOpened status: NSNumber!) {
        Logger.services.info("Calls: call audio connected (\(status?.intValue ?? -1, privacy: .public))")
    }

    func handsFree(_ device: IOBluetoothHandsFree!, scoConnectionClosed status: NSNumber!) {
        Logger.services.info("Calls: call audio disconnected")
    }

    // MARK: IOBluetoothHandsFreeDeviceDelegate

    func handsFree(_ device: IOBluetoothHandsFreeDevice!, isCallActive: NSNumber!) {
        callActive = (isCallActive?.intValue ?? 0) != 0
        reportCallState()
    }

    func handsFree(_ device: IOBluetoothHandsFreeDevice!, callSetupMode: NSNumber!) {
        callSetup = callSetupMode?.intValue ?? 0
        reportCallState()
    }

    func handsFree(_ device: IOBluetoothHandsFreeDevice!, incomingCallFrom number: String!) {
        lastNumber = number
        if callSetup == 1 || !callActive {
            onEvent?(.incoming(number))
        }
    }

    func handsFree(_ device: IOBluetoothHandsFreeDevice!, currentCall: [AnyHashable: Any]!) {
        // The current call list (+CLCC): its number fills in calls placed or answered on the phone
        if let number = currentCall?[IOBluetoothHandsFreeCallNumber] as? String, !number.isEmpty {
            lastNumber = number
            reportCallState()
        }
    }

    func handsFree(_ device: IOBluetoothHandsFreeDevice!, ringAttempt: NSNumber!) {
        if callSetup == 0 && !callActive {
            callSetup = 1
            reportCallState()
        }
    }
}

// MARK: - Ringer

/// Rings on this Mac while a call is incoming (the phone rings too, as with iPhone calls on a Mac)
@MainActor
private final class Ringer {
    private var timer: Timer?
    private let sound = NSSound(named: NSSound.Name("Submarine"))

    func start() {
        guard timer == nil else { return }
        sound?.play()
        timer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.sound?.play() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        sound?.stop()
    }
}

// MARK: - Microphone mute

/// Mutes this Mac's default input (the microphone carrying the call audio) during a call
private final class MicrophoneMute {
    func setMuted(_ muted: Bool) {
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var defaultInput = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &defaultInput, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return }
        var mute = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = muted ? 1 : 0
        let status = AudioObjectSetPropertyData(device, &mute, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
        if status != noErr {
            Logger.services.error("Calls: couldn't \(muted ? "mute" : "unmute", privacy: .public) the microphone (\(status, privacy: .public))")
        }
    }
}


// MARK: - Bluetooth connect notifications

/// Reports every Bluetooth device that connects to this Mac, by address, on the main thread.
final class BluetoothConnectWatcher: NSObject, @unchecked Sendable {

    var onConnect: (@Sendable (String) -> Void)?
    private var notification: IOBluetoothUserNotification?

    func start() {
        guard notification == nil else { return }
        notification = IOBluetoothDevice.register(forConnectNotifications: self, selector: #selector(deviceConnected(_:device:)))
    }

    @objc private func deviceConnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        guard let address = device.addressString else { return }
        let onConnect = self.onConnect
        DispatchQueue.main.async { onConnect?(address) }
    }
}


// MARK: - Recent calls

/// One call this Mac saw, for the Recents list in the Phone window
struct CallRecord: Codable, Identifiable, Equatable {
    enum Kind: String, Codable {
        case incoming, outgoing, missed
        /// Turned away without answering (the phone's log tells these from missed ones)
        case declined
    }

    var id = UUID()
    var number: String?
    var name: String?
    var kind: Kind
    var date: Date
    /// How long the call was connected, for calls that were
    var duration: TimeInterval?
}

extension CallRecord {
    /// An entry of the phone's own call log
    init(_ entry: CallLogService.Entry) {
        let kind: Kind
        switch entry.kind {
        case .incoming, .voicemail: kind = .incoming
        case .outgoing: kind = .outgoing
        case .missed: kind = .missed
        case .rejected, .blocked: kind = .declined
        }
        self.init(number: entry.number, name: entry.name, kind: kind, date: entry.date,
                  duration: entry.duration > 0 ? entry.duration : nil)
    }
}

/// The calls seen while this Mac was connected to the phone as its hands-free device. Bluetooth hands-free
/// gives no call history of its own, so calls made or taken on the phone while it wasn't connected are missing.
@MainActor
final class CallHistory: ObservableObject {
    static let shared = CallHistory()

    @Published private(set) var records: [CallRecord] = []

    private static let defaultsKey = "CallHistory"
    private static let limit = 100

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let saved = try? JSONDecoder().decode([CallRecord].self, from: data) {
            records = saved
        }
    }

    /// Notes a call that has just ended
    func record(_ call: CallManager.Call, name: String?) {
        let connected = call.phase == .active
        let kind: CallRecord.Kind = call.isIncoming ? (connected ? .incoming : .missed) : .outgoing
        let duration = connected ? call.startedAt.map { Date().timeIntervalSince($0) } : nil
        records.insert(CallRecord(number: call.number, name: name, kind: kind, date: Date(), duration: duration), at: 0)
        if records.count > Self.limit { records.removeLast(records.count - Self.limit) }
        save()
    }

    func remove(_ record: CallRecord) {
        records.removeAll { $0.id == record.id }
        save()
    }

    func removeAll() {
        records = []
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

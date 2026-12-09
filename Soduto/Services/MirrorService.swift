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

    private var sessions: [Device.Id: MirrorSession] = [:]
    private var windows: [Device.Id: MirrorWindowController] = [:]
    private var appDownloads: [Int64: (collector: Collector, deviceId: Device.Id)] = [:]
    private var videoDownloads: [Int64: Device.Id] = [:]
    private var audioDownloads: [Int64: Device.Id] = [:]

    // MARK: Service methods

    public func handleDataPacket(_ dataPacket: DataPacket, fromDevice device: Device, onLink link: DeviceLink) -> Bool {
        switch dataPacket.type {
        case DataPacket.mirrorStatusPacketType:
            MainActor.assumeIsolated { self.sessions[device.id]?.apply(status: dataPacket.body) }
        case DataPacket.mirrorVideoPacketType:
            guard let task = dataPacket.downloadTask else { return true }
            MainActor.assumeIsolated {
                guard let session = self.sessions[device.id] else { task.cancel(); return }
                self.videoDownloads[task.id] = device.id
                task.delegate = self
                session.attachVideo(task)
            }
        case DataPacket.mirrorAudioPacketType:
            guard let task = dataPacket.downloadTask else { return true }
            MainActor.assumeIsolated {
                guard let session = self.sessions[device.id] else { task.cancel(); return }
                self.audioDownloads[task.id] = device.id
                task.delegate = self
                session.attachAudio(task)
            }
        case DataPacket.mirrorDevicePacketType:
            if let encoded = dataPacket.body["data"] as? String, let data = Data(base64Encoded: encoded) {
                MainActor.assumeIsolated { self.sessions[device.id]?.receiveDeviceData(data) }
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
        // Nothing to do until a window is opened
    }

    public func cleanup(for device: Device) {
        MainActor.assumeIsolated { self.close(deviceId: device.id) }
    }

    public func actions(for device: Device) -> [ServiceAction] {
        guard device.pairingStatus == .Paired else { return [] }
        guard device.incomingCapabilities.contains(DataPacket.mirrorRequestPacketType) else { return [] }
        return [ServiceAction(id: ActionId.open.rawValue, title: "Mirror Phone",
                              description: "Show and control the phone in a window",
                              service: self, device: device, imageName: "iphone.gen3")]
    }

    public func performAction(_ id: ServiceAction.Id, forDevice device: Device, userInfo: [String: Any]?) {
        guard ActionId(rawValue: id) == .open else { return }
        MainActor.assumeIsolated { self.open(device: device) }
    }

    // MARK: Windows and sessions

    /// Opens the mirroring window for a device (or brings it forward), and starts the session
    @MainActor
    func open(device: Device) {
        if let window = windows[device.id] {
            window.show()
            return
        }
        let session = MirrorSession(device: device, service: self)
        sessions[device.id] = session
        let window = MirrorWindowController(session: session)
        windows[device.id] = window
        window.onClose = { [weak self] in self?.close(deviceId: device.id) }
        window.show()
        session.start(width: window.contentPixelSize.width, height: window.contentPixelSize.height)
        request(appsFor: device)
    }

    @MainActor
    func close(deviceId: Device.Id) {
        guard let session = sessions.removeValue(forKey: deviceId) else { return }
        session.stop()
        if let window = windows.removeValue(forKey: deviceId) {
            window.onClose = nil
            window.close()
        }
        appDownloads = appDownloads.filter { $0.value.deviceId != deviceId }
        videoDownloads = videoDownloads.filter { $0.value != deviceId }
        audioDownloads = audioDownloads.filter { $0.value != deviceId }
    }

    // MARK: Packets out

    func send(_ packet: DataPacket, to device: Device) {
        device.send(packet)
    }

    func request(appsFor device: Device) {
        device.send(DataPacket(type: DataPacket.mirrorAppsRequestPacketType, body: [:]))
    }

    // MARK: DownloadTaskDelegate

    public func downloadTask(_ task: DownloadTask, finishedWithSuccess success: Bool) {
        MainActor.assumeIsolated {
            if let apps = self.appDownloads.removeValue(forKey: task.id) {
                if success { self.sessions[apps.deviceId]?.apply(appsPayload: apps.collector.take()) }
            }
            if let deviceId = self.videoDownloads.removeValue(forKey: task.id) {
                self.sessions[deviceId]?.videoEnded()
            }
            self.audioDownloads.removeValue(forKey: task.id)
        }
    }
}


// MARK: - Session

/// What one open mirroring window shows and does: the state of the phone's side, the apps, the picture, and
/// the clipboard sync while the window is in use.
@MainActor
final class MirrorSession: ObservableObject {

    enum Phase: Equatable {
        /// Asked for, waiting for the phone to answer
        case starting
        case running
        /// The phone said no: its error code
        case failed(String)
        case ended
    }

    struct PhoneStatus: Equatable {
        var shizukuInstalled = false
        var shizukuRunning = false
        var shizukuPermission = false
        var sdk = 0
        var model = ""
    }

    struct App: Identifiable, Hashable {
        let id: String // package name
        let label: String
        let icon: NSImage?
        static func == (lhs: App, rhs: App) -> Bool { lhs.id == rhs.id }
        func hash(into hasher: inout Hasher) { hasher.combine(id) }
    }

    // MARK: Published

    @Published private(set) var phase: Phase = .starting
    @Published private(set) var phoneStatus = PhoneStatus()
    @Published private(set) var failureLog: String?
    @Published private(set) var apps: [App] = []
    /// The size of the picture in the phone's pixels (what touch positions are measured in)
    @Published private(set) var videoSize: CGSize = .zero
    @Published private(set) var hasPicture = false
    @Published var launcherVisible = true
    @Published var chromeVisible = true
    /// The phone's audio is on and the Mac isn't playing it
    @Published var isMuted = false
    @Published private(set) var hasAudio = false

    // MARK: Properties

    let device: Device
    let renderer = MirrorVideoRenderer()
    /// The view that takes the phone's keyboard input, so focus can go back to it
    weak var inputView: NSView?
    private weak var service: MirrorService?
    private var videoTask: DownloadTask?
    private var audioTask: DownloadTask?
    private let audioPlayer = MirrorAudioPlayer()
    private let audioQueue = DispatchQueue(label: "soduto.mirror.audio", qos: .userInteractive)
    private let videoQueue = DispatchQueue(label: "soduto.mirror.video", qos: .userInteractive)
    private let deviceMessages = ScrcpyDeviceMessageParser()
    private var clipboardTimer: Timer?
    private var lastPasteboardChange = NSPasteboard.general.changeCount
    private var lastResize: (width: Int, height: Int)?

    var deviceName: String { device.name }

    init(device: Device, service: MirrorService) {
        self.device = device
        self.service = service
        deviceMessages.onMessage = { [weak self] message in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.receive(message) }
            }
        }
    }

    // MARK: Lifecycle

    /// Asks the phone to start, with a virtual display this many pixels large
    func start(width: Int, height: Int) {
        phase = .starting
        lastResize = (width, height)
        service?.send(DataPacket(type: DataPacket.mirrorRequestPacketType, body: [
            "action": "start" as AnyObject,
            "width": NSNumber(value: width),
            "height": NSNumber(value: height),
            "dpi": NSNumber(value: MirrorSession.dpi),
            "maxFps": NSNumber(value: 60),
            "bitrate": NSNumber(value: 8_000_000),
            "audio": NSNumber(value: true),
        ]), to: device)
    }

    func stop() {
        service?.send(DataPacket(type: DataPacket.mirrorRequestPacketType, body: ["action": "stop" as AnyObject]), to: device)
        videoTask?.cancel()
        videoTask = nil
        audioTask?.cancel()
        audioTask = nil
        audioPlayer.stop()
        hasAudio = false
        clipboardTimer?.invalidate()
        clipboardTimer = nil
        phase = .ended
    }

    /// Try again after the user fixed whatever the phone complained about
    func retry(width: Int, height: Int) {
        failureLog = nil
        hasPicture = false
        start(width: width, height: height)
    }

    /// The virtual display uses 2 pixels per point at 320 dpi: a window point is one density-independent pixel,
    /// like the phone's own screen
    static let dpi = 320
    static let pixelsPerPoint = 2

    // MARK: Packets in

    func apply(status body: DataPacket.Body) {
        var newStatus = PhoneStatus()
        newStatus.shizukuInstalled = (body["shizukuInstalled"] as? NSNumber)?.boolValue ?? false
        newStatus.shizukuRunning = (body["shizukuRunning"] as? NSNumber)?.boolValue ?? false
        newStatus.shizukuPermission = (body["shizukuPermission"] as? NSNumber)?.boolValue ?? false
        newStatus.sdk = (body["sdk"] as? NSNumber)?.intValue ?? 0
        newStatus.model = body["model"] as? String ?? ""
        phoneStatus = newStatus

        switch body["state"] as? String {
        case "running":
            phase = .running
            beginClipboardSync()
        case "error":
            failureLog = body["log"] as? String
            phase = .failed(body["error"] as? String ?? "unknown")
        case "idle":
            if phase == .running { phase = .ended }
        default:
            break
        }
    }

    func apply(appsPayload data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = object["apps"] as? [[String: Any]] else { return }
        apps = list.compactMap { entry in
            guard let package = entry["package"] as? String, let label = entry["label"] as? String else { return nil }
            let icon = (entry["icon"] as? String).flatMap { Data(base64Encoded: $0) }.flatMap { NSImage(data: $0) }
            return App(id: package, label: label, icon: icon)
        }
    }

    func attachVideo(_ task: DownloadTask) {
        videoTask?.cancel()
        videoTask = task

        let parser = ScrcpyVideoParser()
        let renderer = self.renderer
        parser.onCodec = { codec in
            if codec != ScrcpyVideoParser.codecH264 { Logger.services.error("Mirror: unexpected video codec \(codec, privacy: .public)") }
        }
        parser.onSession = { [weak self] width, height in
            renderer.reset()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.videoSize = CGSize(width: width, height: height) }
            }
        }
        parser.onConfig = { renderer.configure(fromAnnexB: $0) }
        parser.onFrame = { [weak self] frame in
            let first = renderer.display(frame)
            if first {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.hasPicture = true }
                }
            }
        }
        let queue = videoQueue
        task.start(withDataHandler: { data in
            queue.async { parser.feed(data) }
        })
    }

    func attachAudio(_ task: DownloadTask) {
        audioTask?.cancel()
        audioTask = task

        let parser = ScrcpyAudioParser()
        let player = audioPlayer
        parser.onCodec = { [weak self] codec in
            let usable = codec == ScrcpyAudioParser.codecRaw
            if usable { player.start() }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.hasAudio = usable }
            }
        }
        parser.onSamples = { player.play($0) }
        let queue = audioQueue
        task.start(withDataHandler: { data in
            queue.async { parser.feed(data) }
        })
    }

    func toggleMute() {
        isMuted.toggle()
        audioPlayer.setMuted(isMuted)
    }

    func videoEnded() {
        videoTask = nil
        if phase == .running { phase = .ended }
        audioPlayer.stop()
    }

    func receiveDeviceData(_ data: Data) {
        deviceMessages.feed(data)
    }

    // MARK: Control

    func send(_ message: Data) {
        guard phase == .running || phase == .starting else { return }
        service?.send(DataPacket(type: DataPacket.mirrorControlPacketType, body: [
            "data": message.base64EncodedString() as AnyObject
        ]), to: device)
    }

    func startApp(_ app: App) {
        send(ScrcpyControl.startApp(app.id))
        launcherVisible = false
    }

    func goBack() {
        send(ScrcpyControl.back(action: ScrcpyControl.actionDown))
        send(ScrcpyControl.back(action: ScrcpyControl.actionUp))
    }

    func showLauncher() {
        launcherVisible = true
    }

    /// The window changed size: the phone's virtual display follows it
    func resize(widthPoints: CGFloat, heightPoints: CGFloat) {
        let width = Int(widthPoints) * MirrorSession.pixelsPerPoint
        let height = Int(heightPoints) * MirrorSession.pixelsPerPoint
        guard width > 0, height > 0, lastResize?.width != width || lastResize?.height != height else { return }
        lastResize = (width, height)
        send(ScrcpyControl.resizeDisplay(width: width, height: height))
    }

    // MARK: Clipboard

    /// While the window is in use: what is copied on the Mac goes to the phone; what the phone copies comes here
    /// by itself (scrcpy's server sends every change)
    private func beginClipboardSync() {
        guard clipboardTimer == nil else { return }
        lastPasteboardChange = NSPasteboard.general.changeCount
        pushPasteboard()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pushPasteboardIfChanged() }
        }
        RunLoop.main.add(timer, forMode: .common)
        clipboardTimer = timer
    }

    private func pushPasteboardIfChanged() {
        let change = NSPasteboard.general.changeCount
        guard change != lastPasteboardChange else { return }
        lastPasteboardChange = change
        pushPasteboard()
    }

    private func pushPasteboard() {
        guard NSApp.isActive, let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        send(ScrcpyControl.setClipboard(text, paste: false))
    }

    /// Command-V in the window: the Mac's clipboard goes to the phone, then the phone pastes it
    func pasteFromMac() {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        lastPasteboardChange = NSPasteboard.general.changeCount
        send(ScrcpyControl.setClipboard(text, paste: true))
    }

    /// Command-C / Command-X: the phone presses its copy (cut) key; the text comes back as a clipboard message
    func copyOnPhone(cut: Bool) {
        send(ScrcpyControl.getClipboard(copyKey: cut ? 2 : 1))
    }

    private func receive(_ message: ScrcpyDeviceMessageParser.Message) {
        switch message {
        case .clipboard(let text):
            let pasteboard = NSPasteboard.general
            guard pasteboard.string(forType: .string) != text else { return }
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            lastPasteboardChange = pasteboard.changeCount
        case .clipboardAck:
            break
        }
    }
}


// MARK: - Audio player

/// Plays the phone's raw PCM through the Mac's speakers. Buffers are played as they arrive; if playback falls
/// behind (the network stalled and caught up), the late ones are dropped to keep the sound in step with the picture.
final class MirrorAudioPlayer: @unchecked Sendable {

    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(ScrcpyAudioParser.sampleRate),
                                       channels: AVAudioChannelCount(ScrcpyAudioParser.channels), interleaved: true)!
    private let lock = NSLock()
    private var running = false
    private var queuedFrames = 0
    /// Most audio kept waiting before the late buffers are dropped: a third of a second
    private let maxQueuedFrames = ScrcpyAudioParser.sampleRate / 3

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard !running else { return }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
            node.play()
            running = true
        } catch {
            Logger.services.error("Mirror: could not start audio playback: \(error.localizedDescription, privacy: .public)")
        }
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        guard running else { return }
        running = false
        node.stop()
        engine.stop()
        engine.detach(node)
        queuedFrames = 0
    }

    func setMuted(_ muted: Bool) {
        node.volume = muted ? 0 : 1
    }

    func play(_ samples: Data) {
        let bytesPerFrame = ScrcpyAudioParser.channels * MemoryLayout<Int16>.size
        let frames = samples.count / bytesPerFrame
        guard frames > 0 else { return }

        lock.lock()
        guard running, queuedFrames + frames <= maxQueuedFrames else {
            lock.unlock()
            return
        }
        queuedFrames += frames
        lock.unlock()

        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        samples.withUnsafeBytes { raw in
            guard let source = raw.baseAddress, let destination = buffer.audioBufferList.pointee.mBuffers.mData else { return }
            memcpy(destination, source, frames * bytesPerFrame)
        }
        node.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.queuedFrames = max(0, self.queuedFrames - frames)
            self.lock.unlock()
        }
    }
}


// MARK: - Video renderer

/// Shows the H.264 frames of the phone's video: Core Media wants length-prefixed NAL units and a format
/// description made from the stream's parameter sets, then a display layer decodes and shows them as they come.
final class MirrorVideoRenderer: @unchecked Sendable {

    let layer = AVSampleBufferDisplayLayer()

    private var formatDescription: CMVideoFormatDescription?
    private var sps: Data?
    private var pps: Data?
    private var shownAFrame = false

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
    }

    /// A new capture session (the picture size changed): drop what is queued, a configuration and key frame follow
    func reset() {
        layer.sampleBufferRenderer.flush(removingDisplayedImage: false, completionHandler: nil)
        formatDescription = nil
    }

    func configure(fromAnnexB data: Data) {
        updateParameterSets(from: H264.nalUnits(in: data))
    }

    /// Returns true for the first frame that was shown
    @discardableResult
    func display(_ frame: ScrcpyVideoParser.Frame) -> Bool {
        let nals = H264.nalUnits(in: frame.data)
        // A key frame may carry its own parameter sets
        updateParameterSets(from: nals)
        let slices = nals.filter { type in
            let t = H264.type(of: type)
            return t >= 1 && t <= 5
        }
        guard !slices.isEmpty, let formatDescription else { return false }

        let avcc = H264.lengthPrefixed(slices)
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: avcc.count, flags: 0, blockBufferOut: &block) == kCMBlockBufferNoErr,
              let block else { return false }
        let copied = avcc.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count)
        }
        guard copied == kCMBlockBufferNoErr else { return false }

        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: frame.pts, timescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        var size = avcc.count
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: formatDescription,
                                        sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sampleBuffer) == noErr,
              let sampleBuffer else { return false }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            // Live video: show each frame as soon as it is decoded
            CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            if !frame.isKeyFrame {
                CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }

        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed {
            renderer.flush()
        }
        renderer.enqueue(sampleBuffer)

        let first = !shownAFrame
        shownAFrame = true
        return first
    }

    private func updateParameterSets(from nals: [Data]) {
        var changed = false
        for nal in nals {
            switch H264.type(of: nal) {
            case 7 where nal != sps:
                sps = nal
                changed = true
            case 8 where nal != pps:
                pps = nal
                changed = true
            default:
                break
            }
        }
        guard changed || formatDescription == nil, let sps, let pps else { return }

        var description: CMFormatDescription?
        let status = sps.withUnsafeBytes { spsBytes in
            pps.withUnsafeBytes { ppsBytes -> OSStatus in
                guard let spsBase = spsBytes.bindMemory(to: UInt8.self).baseAddress,
                      let ppsBase = ppsBytes.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                let pointers = [spsBase, ppsBase]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: 2,
                                                                           parameterSetPointers: pointers, parameterSetSizes: sizes,
                                                                           nalUnitHeaderLength: 4, formatDescriptionOut: &description)
            }
        }
        if status == noErr { formatDescription = description }
        else { Logger.services.error("Mirror: could not read the video's parameter sets (\(status, privacy: .public))") }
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

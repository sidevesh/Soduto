//
//  MirrorAudioSource.swift
//  Soduto
//
//  Copyright © 2026 Soduto. All rights reserved.
//

import AppKit
import Combine
import Foundation

// MARK: - Audio source

/// The phone's sound for all of one phone's windows: an audio-only session on the phone (session 0) that starts
/// with the first window and ends with the last, so closing one window never cuts the sound of another.
@MainActor
final class MirrorAudioSource: ObservableObject {

    @Published private(set) var hasAudio = false
    @Published var isMuted = false

    private let device: Device
    private weak var service: MirrorService?
    private var task: DownloadTask?
    private let player = MirrorAudioPlayer()
    private let queue = DispatchQueue(label: "soduto.mirror.audio", qos: .userInteractive)

    init(device: Device, service: MirrorService) {
        self.device = device
        self.service = service
    }

    func start() {
        service?.send(DataPacket(type: DataPacket.mirrorRequestPacketType, body: [
            "action": "start" as AnyObject,
            "video": NSNumber(value: false),
            "audio": NSNumber(value: true),
            "session": NSNumber(value: 0),
        ]), to: device)
    }

    func stop() {
        service?.send(DataPacket(type: DataPacket.mirrorRequestPacketType, body: [
            "action": "stop" as AnyObject,
            "session": NSNumber(value: 0),
        ]), to: device)
        task?.cancel()
        task = nil
        player.stop()
        hasAudio = false
    }

    /// The phone's answer: if it can't capture audio there is simply no sound and no speaker button
    func apply(status body: DataPacket.Body) {
        if body["state"] as? String == "error" { hasAudio = false }
    }

    func attach(_ task: DownloadTask) {
        self.task?.cancel()
        self.task = task

        let parser = ScrcpyAudioParser()
        let player = self.player
        parser.onCodec = { [weak self] codec in
            let usable = codec == ScrcpyAudioParser.codecRaw
            if usable { player.start() }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.hasAudio = usable }
            }
        }
        parser.onSamples = { player.play($0) }
        let queue = self.queue
        task.start(withDataHandler: { data in
            queue.async { parser.feed(data) }
        })
    }

    func toggleMute() {
        isMuted.toggle()
        player.setMuted(isMuted)
    }
}

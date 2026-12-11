//
//  MirrorMedia.swift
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

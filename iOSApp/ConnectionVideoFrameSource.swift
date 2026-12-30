// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation

/// V1.9.22: decodes the album-imported connection video into 32BGRA `CVPixelBuffer`s
/// sized for the vehicle dashboard (e.g. 1024x600) so frames can be injected directly
/// into `NinebotStreamer.submitFrame`. Nothing is rendered on the phone screen.
final class ConnectionVideoFrameSource {
    private let decodeQueue = DispatchQueue(label: "NinebotDash.connectionVideo.decode", qos: .userInitiated)
    private let lock = NSLock()
    private var reader: AVAssetReader?
    private var generation: UInt64 = 0
    private var latestSeq: UInt64 = 0
    private var latestFrame: CVPixelBuffer?
    private let maxFps: Double = 24.0
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private var pool: CVPixelBufferPool?
    private var poolSize: (Int, Int) = (0, 0)
    private var audioPlayer: AVAudioPlayer?
    private var playSound = false
    private var onLog: ((String) -> Void)?
    private func log(_ message: String) {
        lock.lock()
        let sink = onLog
        lock.unlock()
        guard let sink else { return }
        if Thread.isMainThread {
            sink(message)
        } else {
            DispatchQueue.main.async { sink(message) }
        }
    }

    /// V1.9.25: detects whether the imported video file actually carries *audible* audio.
    /// Some exported/silent MP4s contain an empty or all-zero audio track; checking only the
    /// track count falsely reports "已检测到音轨", so decode a short sample window and require
    /// at least one non-silent PCM sample. Result is cached per file path/size/mtime.
    private static let audioProbeLock = NSLock()
    private static var audioProbeCache: [String: Bool] = [:]

    static func hasAudioTrack(url: URL) -> Bool {
        let attrs = (try? FileManager.default.attributesOfItem(atPath: url.path)) as? [FileAttributeKey: Any]
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        let mtime = Int((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        let key = "\(url.path)|\(size)|\(mtime)"
        audioProbeLock.lock()
        if let cached = audioProbeCache[key] {
            audioProbeLock.unlock()
            return cached
        }
        audioProbeLock.unlock()
        let result = probeAudibleAudio(url: url)
        audioProbeLock.lock()
        if audioProbeCache.count > 32 { audioProbeCache.removeAll() }
        audioProbeCache[key] = result
        audioProbeLock.unlock()
        return result
    }

    private static func probeAudibleAudio(url: URL) -> Bool {
        let asset = AVURLAsset(url: url)
        let audioTracks = asset.tracks(withMediaType: .audio)
        guard !audioTracks.isEmpty else { return false }
        guard let track = audioTracks.first, let reader = try? AVAssetReader(asset: asset) else {
            return true // 无法建立读取器时保守视为有音轨，避免误报
        }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey as String: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey as String: 16,
            AVLinearPCMIsBigEndianKey as String: false,
            AVLinearPCMIsFloatKey as String: false,
            AVLinearPCMIsNonInterleaved as String: false
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { return true }
        let deadline = Date().addingTimeInterval(2.0)
        var buffers = 0
        while reader.status == .reading, buffers < 2000, Date() < deadline {
            guard let sample = output.copyNextSampleBuffer() else { break }
            buffers += 1
            guard let data = CMSampleBufferGetDataBuffer(sample) else { continue }
            var pointer: UnsafeMutablePointer<CChar>?
            var length = 0
            guard CMBlockBufferGetDataPointer(
                data, atOffset: 0, lengthAtOffsetOut: nil,
                totalLengthOut: &length, dataPointerOut: &pointer
            ) == kCVReturnSuccess, let base = pointer, length >= 2 else { continue }
            let count = length / 2
            let samples = UnsafeRawPointer(base).bindMemory(to: Int16.self, capacity: count)
            for i in 0..<count {
                if abs(Int(samples[i])) > 64 { // 约 -48 dBFS，过滤静音轨的编码底噪
                    reader.cancelReading()
                    return true
                }
            }
        }
        reader.cancelReading()
        return false
    }

    /// Returns the newest unconsumed frame once; `nil` when no new frame is available.
    func takeLatestFrame() -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        let frame = latestFrame
        latestFrame = nil
        return frame
    }

    var hasPendingFrame: Bool {
        lock.lock()
        defer { lock.unlock() }
        return latestFrame != nil
    }

    func start(url: URL, width: Int, height: Int, playSound: Bool,
               onLog: ((String) -> Void)? = nil, onFinish: @escaping () -> Void) {
        stop()
        let gen: UInt64
        lock.lock()
        generation += 1
        gen = generation
        self.playSound = playSound
        self.onLog = onLog
        lock.unlock()
        if playSound {
            AudioSessionCoordinator.shared.setVideoActive(true)
        }

        decodeQueue.async { [weak self] in
            guard let self else { return }
            let asset = AVURLAsset(url: url)
            guard let track = asset.tracks(withMediaType: .video).first,
                  let reader = try? AVAssetReader(asset: asset) else {
                DispatchQueue.main.async { onFinish() }
                return
            }
            let output = AVAssetReaderTrackOutput(
                track: track,
                outputSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                ]
            )
            output.alwaysCopiesSampleData = false
            reader.add(output)
            guard reader.startReading() else {
                DispatchQueue.main.async { onFinish() }
                return
            }

            self.lock.lock()
            self.reader = reader
            self.lock.unlock()

            let hostClock = CMClockGetHostTimeClock()
            var firstPTS: CMTime?
            var startHost: CMTime?
            var lastSubmitUptime: Double = -.infinity
            let minInterval = 1.0 / self.maxFps

            defer {
                reader.cancelReading()
                self.lock.lock()
                let isCurrent = self.generation == gen
                if isCurrent {
                    self.reader = nil
                    self.latestFrame = nil
                }
                self.lock.unlock()
                if isCurrent { self.stopAudio() }
                DispatchQueue.main.async {
                    guard self.lock.withLock({ self.generation == gen }) else { return }
                    onFinish()
                }
            }

            while reader.status == .reading {
                if self.lock.withLock({ self.generation != gen }) { return }
                guard let sample = output.copyNextSampleBuffer() else { break }
                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                if firstPTS == nil {
                    firstPTS = pts
                    startHost = CMClockGetTime(hostClock)
                    self.startAudioIfNeeded(url: url, gen: gen)
                }
                if let first = firstPTS, let start = startHost {
                    let targetHost = CMTimeAdd(start, CMTimeSubtract(pts, first))
                    let wait = CMTimeGetSeconds(CMTimeSubtract(targetHost, CMClockGetTime(hostClock)))
                    if wait > 0 {
                        Thread.sleep(forTimeInterval: min(wait, 0.25))
                    }
                }
                if self.lock.withLock({ self.generation != gen }) { return }
                guard let source = CMSampleBufferGetImageBuffer(sample),
                      let frame = self.cropFill(source, width: width, height: height) else { continue }
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastSubmitUptime < minInterval - 0.004 { continue }
                lastSubmitUptime = now
                self.lock.lock()
                guard self.generation == gen else {
                    self.lock.unlock()
                    return
                }
                self.latestSeq += 1
                self.latestFrame = frame
                self.lock.unlock()
            }
        }
    }

    func stop() {
        lock.lock()
        generation += 1
        let current = reader
        reader = nil
        latestFrame = nil
        lock.unlock()
        current?.cancelReading()
        stopAudio()
    }

    /// V1.9.24: plays the original audio track on the phone in sync with the first cast frame.
    /// AVAudioPlayer must be created and started on the main thread; output is forced to the
    /// phone speaker so a Bluetooth audio route to a silent head unit cannot swallow the sound.
    private func startAudioIfNeeded(url: URL, gen: UInt64) {
        let shouldPlay = lock.withLock { playSound && generation == gen }
        guard shouldPlay else { return }
        guard Self.hasAudioTrack(url: url) else {
            log("投屏视频无音轨或音轨为静音，仅投画面（请换用有声视频）")
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.lock.withLock({ self.playSound && self.generation == gen }) else { return }
            do {
                let player = try AVAudioPlayer(contentsOf: url)
                let accepted = self.lock.withLock { () -> Bool in
                    guard self.generation == gen && self.playSound else { return false }
                    self.audioPlayer = player
                    return true
                }
                guard accepted else { return }
                let prepared = player.prepareToPlay()
                let started = player.play()
                try? AVAudioSession.sharedInstance().overrideOutputAudioPort(.speaker)
                self.log("投屏视频声音已启动（prepare=\(prepared), play=\(started)，手机扬声器外放）")
            } catch {
                self.log("投屏视频声音启动失败：\(error.localizedDescription)")
            }
        }
    }

    private func stopAudio() {
        let player = lock.withLock { () -> AVAudioPlayer? in
            let current = audioPlayer
            audioPlayer = nil
            playSound = false
            return current
        }
        player?.stop()
        AudioSessionCoordinator.shared.setVideoActive(false)
        if player != nil {
            try? AVAudioSession.sharedInstance().overrideOutputAudioPort(.none)
        }
    }

    /// Center-crops the decoded frame and draws it into a pooled 32BGRA pixel buffer of the
    /// dashboard's native resolution (zero-copy later in NinebotFrameScaler).
    private func cropFill(_ source: CVPixelBuffer, width: Int, height: Int) -> CVPixelBuffer? {
        CVPixelBufferLockBaseAddress(source, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        guard let srcBase = CVPixelBufferGetBaseAddress(source) else { return nil }
        let srcW = CVPixelBufferGetWidth(source)
        let srcH = CVPixelBufferGetHeight(source)
        let srcBpr = CVPixelBufferGetBytesPerRow(source)
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let srcCtx = CGContext(
            data: srcBase,
            width: srcW,
            height: srcH,
            bitsPerComponent: 8,
            bytesPerRow: srcBpr,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ), let srcImage = srcCtx.makeImage() else { return nil }

        if poolSize != (width, height) {
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferBytesPerRowAlignmentKey: 64,
                kCVPixelBufferIOSurfacePropertiesKey: [:]
            ]
            var newPool: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &newPool) == kCVReturnSuccess,
                  let newPool else { return nil }
            pool = newPool
            poolSize = (width, height)
        }
        guard let pool else { return nil }
        var destination: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &destination) == kCVReturnSuccess,
              let dst = destination else { return nil }
        CVPixelBufferLockBaseAddress(dst, [])
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }
        guard let dstBase = CVPixelBufferGetBaseAddress(dst) else { return nil }
        let dstBpr = CVPixelBufferGetBytesPerRow(dst)
        guard let dstCtx = CGContext(
            data: dstBase,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: dstBpr,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }
        dstCtx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        dstCtx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let scale = max(Double(width) / Double(srcW), Double(height) / Double(srcH))
        let drawW = Double(srcW) * scale
        let drawH = Double(srcH) * scale
        let drawRect = CGRect(
            x: (Double(width) - drawW) / 2.0,
            y: (Double(height) - drawH) / 2.0,
            width: drawW,
            height: drawH
        )
        dstCtx.interpolationQuality = .medium
        dstCtx.draw(srcImage, in: drawRect)
        return dst
    }
}

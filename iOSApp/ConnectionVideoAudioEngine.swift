// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

#if os(iOS)
import AVFoundation
import CoreMedia
import Foundation

/// V1.9.26: separates the imported video's audio track into decoded PCM and plays it through
/// `AVAudioEngine` + `AVAudioSourceNode` — the exact same rendering path used by
/// `BrakeBeepEngine` ("刹车嘟嘟声"), instead of `AVAudioPlayer` whose output can be swallowed
/// by Bluetooth / silent head-unit audio routes when casting.
///
/// Decode happens once on the video decode queue; the real-time render callback only reads
/// raw Float memory with a lock-free cursor, so it never blocks the audio thread.
final class ConnectionVideoAudioEngine {
    private let format: AVAudioFormat
    private let pcm: UnsafeMutablePointer<Float>
    private let frameCount: Int
    private let channels: Int
    private let sampleRate: Double
    private let durationSeconds: Double
    private let cursor = UnsafeMutablePointer<Int>.allocate(capacity: 1)

    private var engine: AVAudioEngine?
    private var running = false

    /// Decodes the video's audio track to interleaved Float32 PCM (up to `maxSeconds`).
    /// Returns `nil` when the file has no usable audio track.
    static func decode(url: URL, maxSeconds: Double = 180) -> ConnectionVideoAudioEngine? {
        guard let decoded = decodePCM(url: url, maxSeconds: maxSeconds) else { return nil }
        return ConnectionVideoAudioEngine(
            pcm: decoded.pcm,
            frames: decoded.frames,
            sampleRate: decoded.sampleRate,
            channels: decoded.channels
        )
    }

    private init(pcm: UnsafeMutablePointer<Float>, frames: Int, sampleRate: Double, channels: Int) {
        self.pcm = pcm
        self.frameCount = frames
        self.sampleRate = sampleRate
        self.channels = channels
        self.durationSeconds = Double(frames) / max(1.0, sampleRate)
        self.format = AVAudioFormat(
            standardFormatWithSampleRate: sampleRate,
            channels: UInt32(channels)
        ) ?? AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        cursor.initialize(to: 0)
    }

    private struct DecodedPCM {
        let pcm: UnsafeMutablePointer<Float>
        let frames: Int
        let sampleRate: Double
        let channels: Int
    }

    private static func decodePCM(url: URL, maxSeconds: Double) -> DecodedPCM? {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .audio).first,
              let firstDesc = track.formatDescriptions.first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let desc = firstDesc as! CMFormatDescription
        guard let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee else { return nil }
        let sampleRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : 44100
        let channels = Int(max(1, asbd.mChannelsPerFrame))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey as String: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey as String: 16,
            AVLinearPCMIsBigEndianKey as String: false,
            AVLinearPCMIsFloatKey as String: false,
            AVLinearPCMIsNonInterleaved as String: false
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { return nil }

        let maxSamples = Int(sampleRate * maxSeconds) * channels
        var values: [Float] = []
        values.reserveCapacity(min(maxSamples, 2_000_000))
        while reader.status == .reading, values.count < maxSamples {
            guard let sample = output.copyNextSampleBuffer() else { break }
            guard let data = CMSampleBufferGetDataBuffer(sample) else { continue }
            var pointer: UnsafeMutablePointer<CChar>?
            var length = 0
            guard CMBlockBufferGetDataPointer(
                data, atOffset: 0, lengthAtOffsetOut: nil,
                totalLengthOut: &length, dataPointerOut: &pointer
            ) == kCVReturnSuccess, let base = pointer, length >= 2 else { continue }
            let count = length / 2
            let ints = UnsafeRawPointer(base).bindMemory(to: Int16.self, capacity: count)
            for i in 0..<count {
                let s = Int16(littleEndian: ints[i])
                values.append(Float(s) / 32768.0)
                if values.count >= maxSamples { break }
            }
        }
        reader.cancelReading()
        let frames = values.count / channels
        guard frames > 0 else { return nil }
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: values.count)
        buffer.initialize(from: values, count: values.count)
        return DecodedPCM(pcm: buffer, frames: frames, sampleRate: sampleRate, channels: channels)
    }

    /// Starts playback from the beginning through the shared `AVAudioEngine` audio path.
    func start(onLog: ((String) -> Void)? = nil) {
        guard !running else { return }
        cursor.pointee = 0
        let eng = AVAudioEngine()
        let node = AVAudioSourceNode(format: format) { [weak self] _, _, frameCount, abl -> OSStatus in
            guard let self else { return noErr }
            let buffers = UnsafeMutableAudioBufferListPointer(abl)
            let frames = Int(frameCount)
            let ch = self.channels
            let ptr = self.cursor
            let totalFrames = self.frameCount
            let pcm = self.pcm
            for frame in 0..<frames {
                let index = ptr.pointee
                let hasSample = index + ch <= totalFrames * ch
                for c in 0..<min(buffers.count, ch) {
                    guard let raw = buffers[c].mData else { continue }
                    let out = raw.assumingMemoryBound(to: Float.self)
                    out[frame] = hasSample ? pcm[index + c] : 0
                }
                if hasSample { ptr.pointee = index + ch }
            }
            return noErr
        }
        eng.attach(node)
        eng.connect(node, to: eng.mainMixerNode, format: format)
        AudioSessionCoordinator.shared.setVideoActive(true)
        do {
            try eng.start()
            engine = eng
            running = true
            let session = AVAudioSession.sharedInstance()
            try? session.overrideOutputAudioPort(.speaker)
            let route = session.currentRoute.outputs.map(\.portName).joined(separator: "/")
            onLog?("投屏视频音轨已分离，由音频引擎播放（\(Int(sampleRate))Hz · \(channels)声道 · \(String(format: "%.1f", durationSeconds))秒 · 输出：\(route.isEmpty ? "默认" : route)）")
        } catch {
            AudioSessionCoordinator.shared.setVideoActive(false)
            onLog?("投屏视频音频引擎启动失败：\(error.localizedDescription)")
        }
    }

    func stop() {
        guard running else { return }
        running = false
        engine?.stop()
        engine = nil
        cursor.pointee = 0
        AudioSessionCoordinator.shared.setVideoActive(false)
        try? AVAudioSession.sharedInstance().overrideOutputAudioPort(.none)
    }

    deinit {
        stop()
        pcm.deallocate()
        cursor.deallocate()
    }
}
#endif

// Copyright (c) 2026 NinebotDash contributors
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

#if os(iOS)
import AVFoundation
import Foundation

/// Selectable engine timbres for the acceleration sound.
/// `.motor` (the default) and `.jet` are pure synthesis. `.hellcat`, `.tractor`
/// and `.combustion` play REAL field recordings bundled as audio assets; each
/// sample is pitch-shifted with vehicle speed (tape-style) in the render loop.
enum MotorEngineSound: String, CaseIterable, Identifiable {
    case motor       // default electric motor whine (synthesized)
    case jet         // jet / airplane engine (synthesized)
    case hellcat     // big-block V8 muscle car (real recording)
    case tractor     // farm tractor chug (real recording)
    case combustion  // internal-combustion engine (real recording)

    var id: String { rawValue }

    var label: String {
        switch self {
        case .motor: return "默认 · 电机啸叫"
        case .jet: return "飞机引擎"
        case .hellcat: return "道奇 地狱猫 · 真实录音"
        case .tractor: return "拖拉机 · 真实录音"
        case .combustion: return "燃油内燃机 · 真实录音"
        }
    }

    /// Bundled recording asset name (nil for synthesized voices).
    var recordingAsset: String? {
        switch self {
        case .motor: return nil
        case .jet: return nil
        case .hellcat: return "dodge_hellcat_engine"
        case .tractor: return "tractor_engine"
        case .combustion: return "combustion_engine"
        }
    }
}

/// Synthesizes a continuous engine sound whose pitch rises with vehicle speed.
///
/// Design notes:
/// - Pure synthesis via `AVAudioSourceNode`: no bundled audio assets, no rate-adjusted player.
/// - The render block runs on a real-time audio thread and NEVER blocks: it snapshots the parameter
///   struct with `NSLock.try()`, reusing the last cached values if the lock is momentarily held.
/// - The controller feeds a speed-derived target pitch and a normalized acceleration envelope each
///   render tick; the engine smooths both (one-pole) to avoid clicks and pitch jumps.
/// - The shared `AVAudioSession` is coordinated by `AudioSessionCoordinator` so the whine coexists
///   with background keep-alive audio and is ducked while voice guidance speaks.
final class MotorWhineEngine {
    /// Value-type snapshot shared with the audio render thread.
    private struct Params {
        var targetHz: Double = 120
        var gain: Float = 0            // 0...1
        var smoothSeconds: Double = 0.12
        var sound: MotorEngineSound = .motor
    }

    private let paramsLock = NSLock()
    private var params = Params()
    private var cached = Params()      // last snapshot successfully read by the render thread

    private var engine: AVAudioEngine?
    private var isRunning = false

    private var phase: Double = 0
    private var pulsePhase: Double = 0      // slow amplitude-modulation phase (engine "putt")
    private var noiseSeed: UInt32 = 0x9E3779B9  // deterministic LCG for engine noise
    private var smoothGain: Float = 0
    private var smoothHz: Double = 120
    private var sampleRate: Double = 44100

    // Real field-recording samples, one per recorded voice, keyed by enum rawValue.
    // Decoded once on the main thread when the graph starts; the render block only
    // reads these immutable buffers, so no file I/O or allocation happens on the
    // real-time audio thread. `.motor` is intentionally absent (pure synthesis).
    private var recordedSamples: [String: [Float]] = [:]
    private var recordedSampleRates: [String: Double] = [:]
    private var samplePos: Double = 0
    private var activeSampleKey: String = ""

    /// Whether the user switch is on. When off, the controller stops calling update and we wind down.
    private var enabled = false

    // MARK: - Public control (MainActor)

    func setEnabled(_ on: Bool) {
        enabled = on
        if !on {
            setParams(Params(targetHz: cached.targetHz, gain: 0, smoothSeconds: cached.smoothSeconds, sound: cached.sound))
            scheduleStopWhenSilent()
        }
    }

    /// Feed the latest telemetry-derived sound parameters.
    /// - `targetHz`: pitch mapped from speed (Hz)
    /// - `gain`: 0...1 loudness (already includes user volume and acceleration envelope)
    /// - `sound`: selected engine timbre
    func update(targetHz: Double, gain: Float, smoothSeconds: Double = 0.12, sound: MotorEngineSound = .motor) {
        guard enabled, gain > 0 else {
            if isRunning {
                setParams(Params(targetHz: cached.targetHz, gain: 0, smoothSeconds: smoothSeconds, sound: sound))
                scheduleStopWhenSilent()
            }
            return
        }
        setParams(Params(targetHz: targetHz, gain: gain, smoothSeconds: smoothSeconds, sound: sound))
        startIfNeeded()
    }

    func stopImmediately() {
        enabled = false
        setParams(Params(targetHz: cached.targetHz, gain: 0, smoothSeconds: 0.05, sound: cached.sound))
        stopGraph()
    }

    deinit {
        // Release the shared audio session when the engine is torn down (e.g. controller deinit).
        if isRunning {
            AudioSessionCoordinator.shared.setMotorActive(false)
        }
    }

    private func setParams(_ p: Params) {
        paramsLock.lock()
        params = p
        paramsLock.unlock()
    }

    // MARK: - Graph lifecycle

    private func startIfNeeded() {
        guard !isRunning else { return }
        let eng = AVAudioEngine()
        let fmt = eng.mainMixerNode.outputFormat(forBus: 0)
        let sr = fmt.sampleRate > 0 ? fmt.sampleRate : 44100
        sampleRate = sr
        smoothHz = cached.targetHz > 0 ? cached.targetHz : 120
        smoothGain = 0
        phase = 0
        pulsePhase = 0
        noiseSeed = 0x9E3779B9
        samplePos = 0
        activeSampleKey = ""
        loadAllRecordedSamplesIfNeeded()

        let node = AVAudioSourceNode { [weak self] _, _, frameCount, abl -> OSStatus in
            guard let self else { return noErr }
            let buffers = UnsafeMutableAudioBufferListPointer(abl)
            var p = self.cached
            if self.paramsLock.try() {
                p = self.params
                self.paramsLock.unlock()
                self.cached = p
            }
            let dt = 1.0 / self.sampleRate
            let tau = max(0.001, p.smoothSeconds)
            let alpha = Float(1.0 - exp(-dt / tau))
            let frames = Int(frameCount)
            for buffer in buffers {
                guard let raw = buffer.mData else { continue }
                let samples = raw.assumingMemoryBound(to: Float.self)
                for i in 0..<frames {
                    self.smoothGain += (p.gain - self.smoothGain) * alpha
                    self.smoothHz += (p.targetHz - self.smoothHz) * Double(alpha)
                    self.phase += 2.0 * Double.pi * self.smoothHz / self.sampleRate
                    if self.phase > 2.0 * Double.pi { self.phase -= 2.0 * Double.pi }
                    let ph = self.phase

                    // Deterministic noise sample (LCG) reused by the noisy engine timbres.
                    self.noiseSeed = self.noiseSeed &* 1664525 &+ 1013904223
                    let noise = Double(self.noiseSeed >> 9) / Double(1 << 23) - 1.0  // -1...1

                    var s: Double = 0
                    switch p.sound {
                    case .motor:
                        // Default electric motor whine: bright harmonic stack + subtle tremolo.
                        s = sin(ph) + 0.34 * sin(2 * ph) + 0.12 * sin(3 * ph)
                        s *= 0.92 + 0.08 * sin(ph * 0.013)

                    case .jet:
                        // Jet engine: synthesized deep rumble + broadband hiss + turbine whistle.
                        let rumble = sin(ph * 0.5) * 0.5 + sin(ph * 0.25) * 0.3
                        let whistle = sin(ph * 5.0) * 0.18
                        s = rumble + whistle + noise * 0.22
                        s *= 0.9 + 0.1 * sin(ph * 0.007)

                    case .hellcat, .tractor, .combustion:
                        // Real field recordings, pitch-shifted with speed (see renderRecordedSample).
                        s = self.renderRecordedSample(sound: p.sound, noise: noise, ph: ph)
                    }
                    samples[i] = Float(max(-1.0, min(1.0, s))) * self.smoothGain * 0.5
                }
            }
            return noErr
        }

        eng.attach(node)
        eng.connect(node, to: eng.mainMixerNode, format: fmt)
        do {
            try eng.start()
            engine = eng
            isRunning = true
            AudioSessionCoordinator.shared.setMotorActive(true)
        } catch {
            engine = nil
            isRunning = false
        }
    }

    /// Produce one sample from the selected real recording with linear interpolation.
    /// The sample advance rate follows `smoothHz` (tape-style pitch shifting) so the
    /// engine note rises with vehicle speed. If a recording is unavailable, falls back
    /// to a lightweight synthesis characteristic of that voice.
    /// Called from the real-time render thread; touches only its own state.
    private func renderRecordedSample(sound: MotorEngineSound, noise: Double, ph: Double) -> Double {
        let key = sound.rawValue
        if activeSampleKey != key {
            activeSampleKey = key
            samplePos = 0
        }
        guard let samples = recordedSamples[key], samples.count > 1 else {
            return renderFallback(sound: sound, noise: noise, ph: ph)
        }
        let rate = max(0.7, min(2.4, smoothHz / 120.0))
        let srcRate = recordedSampleRates[key] ?? 22050
        samplePos += rate * srcRate / sampleRate
        let n = Double(samples.count)
        while samplePos >= n { samplePos -= n }
        let i0 = Int(samplePos)
        let i1 = (i0 + 1) % samples.count
        let frac = Float(samplePos - Double(i0))
        let v = samples[i0] * (1.0 - frac) + samples[i1] * frac
        return Double(v) * 0.95 + noise * 0.01
    }

    /// Synthesis fallback used only when a bundled recording cannot be decoded.
    private func renderFallback(sound: MotorEngineSound, noise: Double, ph: Double) -> Double {
        switch sound {
        case .jet:
            let rumble = sin(ph * 0.5) * 0.5 + sin(ph * 0.25) * 0.3
            let whistle = sin(ph * 5.0) * 0.18
            return (rumble + whistle + noise * 0.22) * (0.9 + 0.1 * sin(ph * 0.007))
        case .hellcat:
            pulsePhase += 2.0 * Double.pi * (smoothHz * 2.0) / sampleRate
            if pulsePhase > 2.0 * Double.pi { pulsePhase -= 2.0 * Double.pi }
            let growl = sin(ph * 0.5) * 0.55 + sin(ph) * 0.3 + sin(ph * 1.5) * 0.15
            return growl * (0.75 + 0.25 * sin(pulsePhase)) + noise * 0.06
        case .tractor:
            pulsePhase += 2.0 * Double.pi * 9.0 / sampleRate
            if pulsePhase > 2.0 * Double.pi { pulsePhase -= 2.0 * Double.pi }
            let chop = 0.35 + 0.65 * max(0, sin(pulsePhase)) * max(0, sin(pulsePhase))
            return (sin(ph * 0.5) + 0.25 * sin(ph)) * chop + noise * 0.08
        case .combustion:
            pulsePhase += 2.0 * Double.pi * 14.0 / sampleRate
            if pulsePhase > 2.0 * Double.pi { pulsePhase -= 2.0 * Double.pi }
            let firing = exp(-6.0 * (1.0 + sin(pulsePhase)))
            let harmonics = sin(ph * 0.5) * 0.4 + sin(ph) * 0.3 + sin(2 * ph) * 0.15
            return harmonics + firing * 0.4 + noise * 0.05
        case .motor:
            return sin(ph) + 0.34 * sin(2 * ph) + 0.12 * sin(3 * ph)
        }
    }

    /// Decode every bundled real-engine recording once into mono Float arrays on the
    /// calling (main) thread. Uses AVAudioFile's processing format so compressed
    /// sources (mp3) decode correctly; the render loop only reads immutable buffers.
    private func loadAllRecordedSamplesIfNeeded() {
        for sound in [MotorEngineSound.hellcat, .tractor, .combustion] {
            guard let asset = sound.recordingAsset,
                  recordedSamples[sound.rawValue] == nil,
                  let url = Bundle.main.url(forResource: asset, withExtension: "mp3")
            else { continue }
            do {
                let file = try AVAudioFile(forReading: url)
                let fmt = file.processingFormat
                let targetRate = fmt.sampleRate > 0 ? fmt.sampleRate : 22050
                guard let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(file.length)) else { continue }
                try file.read(into: buffer)
                guard let ch = buffer.floatChannelData else { continue }
                let channels = Int(fmt.channelCount)
                let frames = Int(buffer.frameLength)
                var mono = [Float](repeating: 0, count: frames)
                for i in 0..<frames {
                    var acc: Float = 0
                    for c in 0..<channels { acc += ch[c][i] }
                    mono[i] = acc / Float(max(1, channels))
                }
                // Normalize peak to ~0.9 to keep consistent loudness across voices.
                var peak: Float = 0
                for v in mono { peak = max(peak, abs(v)) }
                if peak > 0.001 {
                    let g: Float = 0.9 / peak
                    for i in 0..<mono.count { mono[i] *= g }
                }
                recordedSamples[sound.rawValue] = mono
                recordedSampleRates[sound.rawValue] = targetRate
            } catch {
                // Leave absent; render loop will use synthesis fallback for this voice.
            }
        }
    }

    private func scheduleStopWhenSilent() {
        Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: 600_000_000)
            var g: Float = 0
            self.paramsLock.lock(); g = self.params.gain; self.paramsLock.unlock()
            if g <= 0.001 { self.stopGraph() }
        }
    }

    private func stopGraph() {
        guard isRunning else { return }
        engine?.stop()
        engine = nil
        isRunning = false
        AudioSessionCoordinator.shared.setMotorActive(false)
    }
}
#endif

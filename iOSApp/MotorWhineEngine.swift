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
    case motor          // default electric motor whine (synthesized)
    case jet            // jet / airplane engine (synthesized, deep filtered roar)
    case jetClassic     // V1.8.3 first-version jet, hi-fi (de-hissed, synthesized)
    case jetScreech1    // V1.8.1 jet takeoff screech - subtle (synthesized)
    case jetScreech2    // V1.8.1 jet takeoff screech - standard (synthesized)
    case jetScreech3    // V1.8.1 jet takeoff screech - intense (synthesized)
    case hellcat        // big-block V8 muscle car (real recording)
    case tractor        // farm tractor chug (real recording)
    case combustion     // internal-combustion engine (real recording)

    var id: String { rawValue }

    var label: String {
        switch self {
        case .motor: return "默认 · 电机啸叫"
        case .jet: return "飞机引擎"
        case .jetClassic: return "飞机引擎 · 初代高音质"
        case .jetScreech1: return "飞机起飞尖叫 · 轻微"
        case .jetScreech2: return "飞机起飞尖叫 · 标准"
        case .jetScreech3: return "飞机起飞尖叫 · 强烈"
        case .hellcat: return "道奇 地狱猫 · 真实录音"
        case .tractor: return "拖拉机 · 真实录音"
        case .combustion: return "燃油内燃机 · 真实录音"
        }
    }

    /// V1.8.1 — screech voices are synthesized live (like `.motor`/`.jet`); their
    /// bundled mp3s are used for the settings "试听" preview only, not as the
    /// live looping source, so this stays nil for them.
    /// Bundled recording asset name (nil for synthesized voices).
    var recordingAsset: String? {
        switch self {
        case .motor, .jet, .jetClassic, .jetScreech1, .jetScreech2, .jetScreech3: return nil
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

    // Jet (V1.7.9 high-fidelity resynthesis) state, kept per-engine and only
    // touched on the real-time render thread. A two-pole low-pass turns the
    // raw LCG white noise into a smooth low/mid roar (removing the harsh hiss
    // that read as "static" in V1.7.8), and a DC blocker removes the subharmonic
    // bias introduced by tanh saturation so the low end stays tight.
    private var jetNoiseLP1: Double = 0
    private var jetNoiseLP2: Double = 0
    private var jetNoiseCoeff: Double = 0.1   // recomputed from sampleRate at graph start
    private var jetHPX: Double = 0
    private var jetHPY: Double = 0
    private let jetDCR: Double = 0.995

    // V1.8.3 classic-jet hi-fi state. Same 2-pole LPF + DC-block idea as `.jet`,
    // but kept in its own variables so switching voices never cross-fades state.
    private var classicLP1: Double = 0
    private var classicLP2: Double = 0
    private var classicHPX: Double = 0
    private var classicHPY: Double = 0

    // V1.8.1 jet-takeoff screech state. The screech uses its OWN slowed phase so the
    // high harmonics stay well below Nyquist even at highway speed (the main `phase`
    // tracks smoothHz which can reach ~2 kHz, where a x46 partial would alias into a
    // harsh hiss). Drive phase stays in a musical 85–200 Hz band mapped from speed.
    private var screechPhase: Double = 0
    private var screechHPX: Double = 0
    private var screechHPY: Double = 0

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
        // Jet filter coefficients / state (700 Hz two-pole low-pass at this rate).
        jetNoiseLP1 = 0
        jetNoiseLP2 = 0
        jetNoiseCoeff = 1.0 - exp(-2.0 * Double.pi * 700.0 / sampleRate)
        jetHPX = 0
        jetHPY = 0
        // Classic hi-fi filter state (same 700 Hz LPF coefficient).
        classicLP1 = 0
        classicLP2 = 0
        classicHPX = 0
        classicHPY = 0
        screechPhase = 0
        screechHPX = 0
        screechHPY = 0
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
                        // V1.7.9 high-fidelity jet: smooth filtered roar + layered turbine whine.
                        s = self.renderJetSample(ph: ph, noise: noise)

                    case .jetClassic:
                        // V1.8.3 first-version jet, hi-fi: de-hissed airflow + rumble + whistle.
                        s = self.renderJetClassicSample(ph: ph, noise: noise)

                    case .jetScreech1, .jetScreech2, .jetScreech3:
                        // V1.8.1 jet takeoff screech (S1/S2/S3) with vibrato + beat.
                        s = self.renderJetScreechSample(sound: p.sound, noise: noise)

                    case .hellcat, .tractor, .combustion:
                        // Real field recordings, pitch-shifted with speed (see renderRecordedSample).
                        s = self.renderRecordedSample(sound: p.sound, noise: noise, ph: ph)
                    }
                    // V1.8.0: unified 2x master volume. `s` is already clamped to [-1,1] and
                    // smoothGain <= 1.0, so this stays within full scale; the final clamp is a
                    // belt-and-braces guard against any transient overshoot (no distortion).
                    let out = Float(max(-1.0, min(1.0, s))) * self.smoothGain * 0.5 * PromptAudioGain.master
                    samples[i] = max(-1.0, min(1.0, out))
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

    /// V1.7.9 high-fidelity jet engine synthesis.
    /// The old V1.7.8 voice added raw LCG white noise directly (`noise * 0.22`),
    /// which produced a harsh broadband hiss perceived as "static/杂音". Here the
    /// noise is first shaped by a two-pole ~700 Hz low-pass into a smooth roar,
    /// the rumble uses three gently detuned subharmonics for natural beating,
    /// turbine whine is a small stack of higher partials, and a soft tanh
    /// saturation plus a DC blocker keep the output clean and click-free.
    /// Extracted into its own method so the real-time AVAudioSourceNode closure
    /// stays small enough for the Swift type checker.
    /// Called only from the render thread; touches only self-owned state.
    private func renderJetSample(ph: Double, noise: Double) -> Double {
        // Two-pole low-pass on raw white noise -> smooth low/mid roar (no hiss).
        jetNoiseLP1 += jetNoiseCoeff * (noise - jetNoiseLP1)
        jetNoiseLP2 += jetNoiseCoeff * (jetNoiseLP1 - jetNoiseLP2)
        let roar = jetNoiseLP2 * 3.2

        // Layered subharmonic rumble, slightly detuned for natural beating.
        let rumble = 0.42 * sin(ph * 0.5) + 0.26 * sin(ph * 0.25 + 0.3) + 0.14 * sin(ph * 0.503)
        // Turbine whine: higher partials that rise with pitch, purely tonal.
        let whine = 0.10 * sin(ph * 3.0) + 0.06 * sin(ph * 5.0) + 0.03 * sin(ph * 7.0)
        // Slow throb envelope.
        let env = 0.88 + 0.12 * sin(ph * 0.006)

        let saturated = tanh(((rumble + whine) * env + roar * 0.20) * 1.3)
        // DC blocker: strip the subharmonic/bias introduced by saturation.
        let y = saturated - jetHPX + jetDCR * jetHPY
        jetHPX = saturated
        jetHPY = y
        return y
    }

    /// V1.8.3 — hi-fi version of the first-generation jet. The user wanted the
    /// original simple timbre (two subharmonic rumbles + a single turbine whistle
    /// + the slow throb) but WITHOUT the沙沙杂音. So the body/whistle/throb envelope
    /// are kept exactly as in V1.7.5, while the RAW white noise (`noise * 0.22`)
    /// that caused the hiss is replaced by a two-pole ~700 Hz low-pass filtered
    /// airflow. A tanh soft-limiter (no hard clipping) and a DC blocker finish it,
    /// matching the clean character of `.jet` while retaining the classic shape.
    /// Extracted as its own method to keep the render closure light for the type checker.
    private func renderJetClassicSample(ph: Double, noise: Double) -> Double {
        // Two-pole LPF on raw noise -> smooth airflow (no broadband hiss).
        classicLP1 += jetNoiseCoeff * (noise - classicLP1)
        classicLP2 += jetNoiseCoeff * (classicLP1 - classicLP2)
        let airflow = classicLP2 * 1.7

        // First-version skeleton, unchanged formula.
        let rumble = sin(ph * 0.5) * 0.5 + sin(ph * 0.25) * 0.3
        let whistle = sin(ph * 5.0) * 0.18
        let env = 0.9 + 0.1 * sin(ph * 0.007)
        let pre = (rumble + whistle + airflow) * env

        // Soft saturation then DC block: no clipping, no sub-bias.
        let sat = tanh(pre * 1.3)
        let y = sat - classicHPX + jetDCR * classicHPY
        classicHPX = sat
        classicHPY = y
        return y
    }

    /// V1.8.1 — jet takeoff "尖叫/吱吱" screech synthesis (S1 subtle / S2 standard / S3 intense).
    /// Reproduces the approved试听 timbre: a low rumble bed plus a phase-modulated high
    /// turbine screech with vibrato (the "吱吱" wobble) and a close-detuned beat partner.
    ///
    /// Crucial anti-aliasing design: this voice drives its OWN phase at a musical
    /// `driveHz` (85–200 Hz, mapped from vehicle speed) rather than the main `phase`
    /// which tracks `smoothHz` up to ~2 kHz. With partials up to x46, staying under
    /// 200 Hz keeps every harmonic below ~9.2 kHz — well under the 22 kHz Nyquist —
    /// so the screech stays clean and never degenerates into hiss at high speed.
    /// Extracted as its own method to keep the render closure light for the type checker.
    /// Called only from the render thread; touches only self-owned state.
    private func renderJetScreechSample(sound: MotorEngineSound, noise: Double) -> Double {
        // Speed-derived drive in a safe musical band. smoothHz = baseHz + hzPerKmh*speed
        // (default 120 + 18*kmh). Map that to 85..200 Hz for the screech fundamental.
        let driveHz = min(200.0, max(85.0, 85.0 + (smoothHz - 120.0) * 0.05))
        screechPhase += 2.0 * Double.pi * driveHz / sampleRate
        if screechPhase > 2.0 * Double.pi { screechPhase -= 2.0 * Double.pi }
        let ph = screechPhase

        // Per-level screech parameters (match the approved preview exactly).
        let k: Double, det: Double, vib: Double, vr: Double, w: Double
        let extras: [(Double, Double)]
        switch sound {
        case .jetScreech1:
            k = 13.0; det = 0.06; vib = 1.6; vr = 0.07; w = 0.42
            extras = [(19.0, 0.45), (26.0, 0.22)]
        case .jetScreech2:
            k = 16.0; det = 0.08; vib = 2.8; vr = 0.09; w = 0.55
            extras = [(24.0, 0.55), (32.0, 0.30)]
        case .jetScreech3:
            k = 19.0; det = 0.11; vib = 4.2; vr = 0.11; w = 0.68
            extras = [(28.0, 0.65), (37.0, 0.38), (46.0, 0.20)]
        default:
            k = 16.0; det = 0.08; vib = 2.8; vr = 0.09; w = 0.55
            extras = [(24.0, 0.55), (32.0, 0.30)]
        }

        // Low rumble bed (identical across levels) keeps the engine body grounded.
        let rumble = 0.34 * sin(ph * 0.5) + 0.22 * sin(ph * 0.25 + 0.3) + 0.11 * sin(ph * 0.503)

        // Phase-modulated high screech + close detune partner -> shimmering "吱吱".
        let wobble = vib * sin(ph * vr)
        var screech = sin(ph * k + wobble) + 0.85 * sin(ph * (k + det) + wobble)
        for (hk, amp) in extras {
            screech += amp * sin(ph * hk + wobble * 0.6)
        }
        // Screech swells as the engine spools up.
        let spool = min(1.0, max(0.0, (smoothHz - 120.0) / 2160.0))
        let sw = w * (0.55 + 0.45 * spool)

        let env = 0.86 + 0.14 * sin(ph * 0.006)
        // Noise stays dark: reuse the two-pole ~700 Hz low-pass state (same coeff).
        jetNoiseLP1 += jetNoiseCoeff * (noise - jetNoiseLP1)
        jetNoiseLP2 += jetNoiseCoeff * (jetNoiseLP1 - jetNoiseLP2)
        let roar = jetNoiseLP2 * 3.2

        let saturated = tanh(((rumble + screech * sw) * env + roar * 0.14) * 1.3)
        let y = saturated - screechHPX + jetDCR * screechHPY
        screechHPX = saturated
        screechHPY = y
        return y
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
            return renderJetSample(ph: ph, noise: noise)
        case .jetClassic:
            return renderJetClassicSample(ph: ph, noise: noise)
        case .jetScreech1, .jetScreech2, .jetScreech3:
            return renderJetScreechSample(sound: sound, noise: noise)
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

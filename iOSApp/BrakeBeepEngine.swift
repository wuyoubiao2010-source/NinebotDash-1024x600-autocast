// Copyright (c) 2026 NinebotDash contributors
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

#if os(iOS)
import AVFoundation
import Foundation

/// Synthesizes a periodic "beep beep" backing alarm for braking, driven by a falling BLE speed edge.
///
/// Design notes (mirrors MotorWhineEngine):
/// - Pure synthesis via `AVAudioSourceNode`: a tone gated on/off at `beepHz` with short ramps,
///   so it sounds like "嘟…嘟…嘟" without any bundled audio asset.
/// - The real-time render block never blocks: it snapshots params with `NSLock.try()` and reuses
///   the last cached values if the lock is held.
/// - Non-@MainActor on purpose: callers may feed it from the off-screen render queue.
/// - The shared session is coordinated separately from the motor whine so the two never
///   deactivate each other's session.
final class BrakeBeepEngine {
    private struct Params {
        var toneHz: Double = 900      // pitch of each beep (Hz)
        var beepHz: Double = 3.0      // beeps per second (rhythm)
        var gain: Float = 0           // 0...1
        var smoothSeconds: Double = 0.03
    }

    private let paramsLock = NSLock()
    private var params = Params()
    private var cached = Params()

    private var engine: AVAudioEngine?
    private var isRunning = false

    private var tonePhase: Double = 0
    private var beepPhase: Double = 0
    private var smoothGain: Float = 0
    private var sampleRate: Double = 44100
    private var enabled = false

    // MARK: - Public control

    func setEnabled(_ on: Bool) {
        enabled = on
        if !on {
            setParams(Params(toneHz: cached.toneHz, beepHz: cached.beepHz, gain: 0, smoothSeconds: cached.smoothSeconds))
            scheduleStopWhenSilent()
        }
    }

    /// Feed the latest braking parameters. `gain` already includes user volume + brake envelope.
    func update(toneHz: Double, beepHz: Double, gain: Float) {
        guard enabled, gain > 0 else {
            if isRunning {
                setParams(Params(toneHz: cached.toneHz, beepHz: cached.beepHz, gain: 0, smoothSeconds: 0.03))
                scheduleStopWhenSilent()
            }
            return
        }
        let p = Params(toneHz: toneHz, beepHz: beepHz, gain: gain, smoothSeconds: 0.03)
        setParams(p)
        startIfNeeded()
    }

    func stopImmediately() {
        enabled = false
        setParams(Params(toneHz: cached.toneHz, beepHz: cached.beepHz, gain: 0, smoothSeconds: 0.02))
        stopGraph()
    }

    deinit {
        if isRunning {
            AudioSessionCoordinator.shared.setBrakeActive(false)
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
        tonePhase = 0
        beepPhase = 0
        smoothGain = 0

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
            let alpha = Float(1.0 - exp(-dt / max(0.001, p.smoothSeconds)))
            let frames = Int(frameCount)
            let duty = 0.5
            let ramp: Double = 0.08   // fraction of a beep period used for attack/release
            for buffer in buffers {
                guard let raw = buffer.mData else { continue }
                let samples = raw.assumingMemoryBound(to: Float.self)
                for i in 0..<frames {
                    self.smoothGain += (p.gain - self.smoothGain) * alpha
                    self.tonePhase += 2.0 * Double.pi * max(100, p.toneHz) / self.sampleRate
                    if self.tonePhase > 2.0 * Double.pi { self.tonePhase -= 2.0 * Double.pi }
                    self.beepPhase += dt * max(0.2, p.beepHz)
                    if self.beepPhase >= 1.0 { self.beepPhase -= 1.0 }
                    // Gate with short linear ramps to avoid clicks between beeps.
                    var gate: Double = 0
                    if self.beepPhase < duty {
                        let rise = min(1.0, self.beepPhase / ramp)
                        let fall = min(1.0, (duty - self.beepPhase) / ramp)
                        gate = max(0, min(rise, fall))
                    }
                    // Slightly square-ish timbre (fundamental + 3rd harmonic) for a clearer "嘟".
                    let wave = sin(self.tonePhase) + 0.22 * sin(3 * self.tonePhase)
                    // V1.8.0: unified 2x master volume (same gain as motor whine / preview).
                    // Peak wave ~1.22, gate <=1, smoothGain <=1 -> ~0.39 before gain; doubling
                    // keeps it near 0.78, within full scale. Final clamp guards transients.
                    let out = Float(wave * gate) * self.smoothGain * 0.32 * PromptAudioGain.master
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
            AudioSessionCoordinator.shared.setBrakeActive(true)
        } catch {
            engine = nil
            isRunning = false
        }
    }

    private func scheduleStopWhenSilent() {
        Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: 500_000_000)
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
        AudioSessionCoordinator.shared.setBrakeActive(false)
    }
}
#endif

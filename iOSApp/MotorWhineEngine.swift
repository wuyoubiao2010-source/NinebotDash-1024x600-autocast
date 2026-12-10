// Copyright (c) 2026 NinebotDash contributors
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

#if os(iOS)
import AVFoundation
import Foundation

/// Synthesizes a continuous electric-motor whine ("吱吱声") whose pitch rises with vehicle speed.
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
    }

    private let paramsLock = NSLock()
    private var params = Params()
    private var cached = Params()      // last snapshot successfully read by the render thread

    private var engine: AVAudioEngine?
    private var isRunning = false

    private var phase: Double = 0
    private var smoothGain: Float = 0
    private var smoothHz: Double = 120
    private var sampleRate: Double = 44100

    /// Whether the user switch is on. When off, the controller stops calling update and we wind down.
    private var enabled = false

    // MARK: - Public control (MainActor)

    func setEnabled(_ on: Bool) {
        enabled = on
        if !on {
            setParams(Params(targetHz: cached.targetHz, gain: 0, smoothSeconds: cached.smoothSeconds))
            scheduleStopWhenSilent()
        }
    }

    /// Feed the latest telemetry-derived sound parameters.
    /// - `targetHz`: pitch mapped from speed (Hz)
    /// - `gain`: 0...1 loudness (already includes user volume and acceleration envelope)
    func update(targetHz: Double, gain: Float, smoothSeconds: Double = 0.12) {
        guard enabled, gain > 0 else {
            if isRunning {
                setParams(Params(targetHz: cached.targetHz, gain: 0, smoothSeconds: smoothSeconds))
                scheduleStopWhenSilent()
            }
            return
        }
        setParams(Params(targetHz: targetHz, gain: gain, smoothSeconds: smoothSeconds))
        startIfNeeded()
    }

    func stopImmediately() {
        enabled = false
        setParams(Params(targetHz: cached.targetHz, gain: 0, smoothSeconds: 0.05))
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
                    var s = sin(ph) + 0.34 * sin(2 * ph) + 0.12 * sin(3 * ph)
                    s *= 0.92 + 0.08 * sin(ph * 0.013)   // subtle tremolo for motor character
                    samples[i] = Float(s) * self.smoothGain * 0.5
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

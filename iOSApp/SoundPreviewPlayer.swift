// Copyright (c) 2026 NinebotDash contributors
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

#if os(iOS)
import AVFoundation
import Foundation

/// Plays a short sample of a selectable acceleration sound so the user can
/// audition each timbre directly in the settings screen without having to ride.
///
/// This uses a plain `AVAudioPlayer` (independent of the real-time
/// `MotorWhineEngine` graph), so previewing never disturbs the live engine sound
/// or the shared audio-session coordination used while driving.
final class SoundPreviewPlayer {
    static let shared = SoundPreviewPlayer()

    private var player: AVAudioPlayer?

    /// Map a timbre to its bundled preview asset. The default motor whine is a
    /// synthesized voice, so it has a dedicated short rendered sample; the other
    /// four voices are real field recordings shared with the engine renderer.
    private func resourceName(for sound: MotorEngineSound) -> String {
        switch sound {
        case .motor:        return "motor_preview"
        case .jet:          return "jet_engine"
        case .jetClassic:   return "jet_classic"
        case .jetScreech1:  return "jet_screech_s1"
        case .jetScreech2:  return "jet_screech_s2"
        case .jetScreech3:  return "jet_screech_s3"
        case .hellcat:      return "dodge_hellcat_engine"
        case .tractor:      return "tractor_engine"
        case .combustion:   return "combustion_engine"
        }
    }

    func preview(_ sound: MotorEngineSound) {
        stop()
        let name = resourceName(for: sound)
        guard let url = Bundle.main.url(forResource: name, withExtension: "mp3") else { return }
        do {
            // Mix with others so auditioning does not interrupt background music.
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true)
            let p = try AVAudioPlayer(contentsOf: url)
            // V1.8.0: raise audition volume to the max clean level. Preview mp3s already
            // peak near full scale, so 1.0 is the loudest setting without clipping.
            p.volume = min(1.0, 0.85 * PromptAudioGain.master)
            p.prepareToPlay()
            p.play()
            player = p
        } catch {
            player = nil
        }
    }

    func stop() {
        player?.stop()
        player = nil
    }
}
#endif

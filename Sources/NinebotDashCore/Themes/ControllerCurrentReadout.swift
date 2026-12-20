// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import Foundation

// MARK: - External Controller Current Readout (Cross-Platform Theme Source)
// Auto-synced to Android Kotlin via `Tools/sync_themes.py`.
// Drawn by BOTH renderers right after the active theme, so every theme gets the same
// electrical readout (bus / phase / weak-field) without touching theme files.
// Visibility, fields, corner, scale and opacity are all driven by the snapshot config;
// the drawing itself is stateless. `--` stands for a field the protocol does not report.

/// Compact translucent card showing user-selected controller currents.
public func drawControllerCurrentReadout(canvas: DashCanvas, s: TelemetrySnapshot) {
    if !s.showCurrentReadout {
        return
    }
    let cfg = s.currentReadoutConfig
    let c = s.controllerCurrents
    if !c.hasAnyValue {
        return
    }

    // Count the fields the user wants; nothing selected means no card.
    var nf = 0.0
    if cfg.showBus {
        nf = nf + 1.0
    }
    if cfg.showPhase {
        nf = nf + 1.0
    }
    if cfg.showWeakField {
        nf = nf + 1.0
    }
    if nf < 1.0 {
        return
    }

    let sp = canvas.screen
    let scale = dClamp(cfg.scale, 0.6, 2.0)
    let h = dClamp(sp.height * 0.17, 44.0, 76.0) * scale
    let w = dMax(dClamp(sp.width * 0.36, 196.0, 308.0) * scale, nf * 66.0)

    // Corner: 0 lower-left, 1 lower-right, 2 upper-left, 3 upper-right.
    let pad = 10.0
    var x = sp.leftInset + pad
    var y = sp.height - sp.bottomInset - h - pad
    if cfg.corner == 1 || cfg.corner == 3 {
        x = sp.width - sp.rightInset - w - pad
    }
    if cfg.corner == 2 || cfg.corner == 3 {
        y = sp.topInset + pad
    }
    if y < sp.topInset + 8.0 {
        return
    }
    if x + w > sp.width - sp.rightInset - 6.0 {
        return
    }

    let alpha = dClamp(cfg.opacity, 0.15, 1.0)
    canvas.save()
    canvas.clipOutKeepouts()

    canvas.fillRect(rect: DashRect(x: x, y: y, width: w, height: h), color: rgba(7.0, 13.0, 24.0, 0.80 * alpha))
    canvas.fillRect(rect: DashRect(x: x, y: y, width: dMax(3.0, h * 0.06), height: h), color: rgba(72.0, 196.0, 255.0, 0.95 * alpha))

    let gap = dMax(8.0, h * 0.12)
    let colW = (w - gap * 2.0) / nf
    let labelSize = dClamp(h * 0.25, 11.0, 17.0)
    let valueSize = dClamp(h * 0.34, 14.0, 23.0)
    let labelY = y + h * 0.34
    let valueY = y + h * 0.76
    let dim = rgba(150.0, 172.0, 196.0, 0.92)
    let bright = rgba(235.0, 248.0, 255.0, 1.0)

    var ci = 0.0
    if cfg.showBus {
        let cx = x + gap + colW * (ci + 0.5)
        canvas.drawText(text: "母线", x: cx, y: labelY, size: labelSize, weight: DashFontWeight.medium, color: dim, align: DashTextAlign.center)
        canvas.drawText(text: c.busText, x: cx, y: valueY, size: valueSize, weight: DashFontWeight.bold, color: bright, align: DashTextAlign.center, monoDigits: true)
        ci = ci + 1.0
    }
    if cfg.showPhase {
        let cx = x + gap + colW * (ci + 0.5)
        canvas.drawText(text: "相线", x: cx, y: labelY, size: labelSize, weight: DashFontWeight.medium, color: dim, align: DashTextAlign.center)
        canvas.drawText(text: c.phaseText, x: cx, y: valueY, size: valueSize, weight: DashFontWeight.bold, color: bright, align: DashTextAlign.center, monoDigits: true)
        ci = ci + 1.0
    }
    if cfg.showWeakField {
        let cx = x + gap + colW * (ci + 0.5)
        canvas.drawText(text: "弱磁", x: cx, y: labelY, size: labelSize, weight: DashFontWeight.medium, color: dim, align: DashTextAlign.center)
        canvas.drawText(text: c.weakFieldText, x: cx, y: valueY, size: valueSize, weight: DashFontWeight.bold, color: bright, align: DashTextAlign.center, monoDigits: true)
        ci = ci + 1.0
    }

    canvas.restore()
}

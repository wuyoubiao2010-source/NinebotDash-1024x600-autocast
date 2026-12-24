// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import Foundation

// MARK: - External Controller Current Readout (Cross-Platform Theme Source)
// Auto-synced to Android Kotlin via `Tools/sync_themes.py`.
// Drawn by BOTH renderers right after the active theme, so every theme gets the same
// electrical readout (bus / phase / weak-field) without touching theme files.
// Visibility, fields, corner, fine offset, scale, text scale and opacity are all driven
// by the snapshot config; the drawing itself is stateless. `--` stands for a field the
// protocol does not report.
//
// V1.9.3: the card frame is sized FROM the text metrics, not from fixed screen
// fractions. Label/value font sizes drive every padding and gap, so the border hugs
// the glyphs and grows/shrinks in lockstep with the text-size slider — no dead space.
//
// V1.9.4: the fine nudge spans the WHOLE screen (±100% width/height) instead of
// being confined to the card's corner. Opacity now affects only the translucent
// background plate; the blue accent stripe and every label/value stay fully opaque
// so text and stripe remain crisp even at 0% background transparency.
//
// V1.9.5: textScale upper limit raised from 2.0x to 3.0x (1.5x larger). The
// settings sliders on both platforms now also accept a typed numeric value.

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
    let textScale = dClamp(cfg.textScale, 0.7, 3.0)

    // Font sizes are the single source of truth for the whole card geometry.
    // scale enlarges the card as a whole; textScale fine-tunes glyph size on top.
    let valueSize = dClamp(sp.height * 0.030, 13.0, 22.0) * textScale * scale
    let labelSize = valueSize * 0.72

    // Every gap/padding is a fraction of the font size, so the frame hugs the text.
    let padX = valueSize * 0.55
    let padY = valueSize * 0.40
    let colGap = valueSize * 0.65
    // V1.9.9: blue stripe occupies barW at the card's left edge. Text used to start
    // at x+padX, leaving a gap of (padX - barW) after the stripe. Halve that net gap
    // so the bus label hugs the stripe, without changing the card width/right padding.
    let barW = dMax(2.0, valueSize * 0.14)
    let padLeft = barW + (padX - barW) * 0.5
    let rowGap = valueSize * 0.18
    // A value reads like "123.4A" (6 glyphs, ~0.55em each); label is 2 CJK glyphs.
    let colW = dMax(valueSize * 3.4, labelSize * 2.7)
    let w = padX * 2.0 + nf * colW + (nf - 1.0) * colGap
    let h = padY * 2.0 + labelSize + rowGap + valueSize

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

    // Fine offset: continuous horizontal / vertical nudge that spans the WHOLE
    // screen. The slide range is no longer confined to the card's corner — the
    // card can be parked anywhere on screen, edge to edge, corner to corner.
    let maxOff = 1.0
    let offX = dClamp(cfg.offsetX, -maxOff, maxOff) * sp.width
    let offY = dClamp(cfg.offsetY, -maxOff, maxOff) * sp.height
    x = x + offX
    y = y + offY

    // Keep the whole card on screen (anywhere in the safe area) so a full-range
    // nudge never parks it completely off the visible canvas.
    let minX = sp.leftInset + 4.0
    let maxX = sp.width - sp.rightInset - w - 4.0
    x = dClamp(x, minX, dMax(minX, maxX))
    let minY = sp.topInset + 4.0
    let maxY = sp.height - sp.bottomInset - h - 4.0
    y = dClamp(y, minY, dMax(minY, maxY))

    // Opacity governs ONLY the translucent background plate. The blue accent
    // bar and all labels/values stay fully opaque at every opacity — so with a
    // fully transparent background the text and stripe remain crisp and legible.
    let alpha = dClamp(cfg.opacity, 0.0, 1.0)
    canvas.save()
    canvas.clipOutKeepouts()

    canvas.fillRect(rect: DashRect(x: x, y: y, width: w, height: h), color: rgba(7.0, 13.0, 24.0, 0.80 * alpha))
    canvas.fillRect(rect: DashRect(x: x, y: y, width: barW, height: h), color: rgba(72.0, 196.0, 255.0, 0.95))

    // Baseline centering: drawText treats y as the vertical center (baseline = y + capHeight/2).
    let labelY = y + padY + labelSize * 0.5
    let valueY = y + padY + labelSize + rowGap + valueSize * 0.5
    let dim = rgba(150.0, 172.0, 196.0, 0.92)
    let bright = rgba(235.0, 248.0, 255.0, 1.0)

    var ci = 0.0
    if cfg.showBus {
        let cx = x + padLeft + colW * (ci + 0.5) + colGap * ci
        // V1.9.16: show bus current as a positive magnitude plus an explicit direction
        // marker (green regen ↓ / drive ↑) instead of a negative sign.
        let busRegen = c.busIsRegen
        let busDrive = c.busIsDrive
        let busColor = busRegen ? powerRegenColor(dark: true) : bright
        let busArrow = busRegen ? "↓" : (busDrive ? "↑" : "")
        let busValue = busArrow + c.busMagnitudeText
        canvas.drawText(text: "母线", x: cx, y: labelY, size: labelSize, weight: DashFontWeight.medium, color: dim, align: DashTextAlign.center)
        canvas.drawText(text: busValue, x: cx, y: valueY, size: valueSize, weight: DashFontWeight.bold, color: busColor, align: DashTextAlign.center, monoDigits: true)
        ci = ci + 1.0
    }
    if cfg.showPhase {
        let cx = x + padLeft + colW * (ci + 0.5) + colGap * ci
        canvas.drawText(text: "相线", x: cx, y: labelY, size: labelSize, weight: DashFontWeight.medium, color: dim, align: DashTextAlign.center)
        canvas.drawText(text: c.phaseText, x: cx, y: valueY, size: valueSize, weight: DashFontWeight.bold, color: bright, align: DashTextAlign.center, monoDigits: true)
        ci = ci + 1.0
    }
    if cfg.showWeakField {
        let cx = x + padLeft + colW * (ci + 0.5) + colGap * ci
        canvas.drawText(text: "弱磁", x: cx, y: labelY, size: labelSize, weight: DashFontWeight.medium, color: dim, align: DashTextAlign.center)
        canvas.drawText(text: c.weakFieldText, x: cx, y: valueY, size: valueSize, weight: DashFontWeight.bold, color: bright, align: DashTextAlign.center, monoDigits: true)
        ci = ci + 1.0
    }

    canvas.restore()
}

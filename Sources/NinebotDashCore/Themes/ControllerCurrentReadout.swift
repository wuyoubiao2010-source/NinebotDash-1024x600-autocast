// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import Foundation

// MARK: - External Controller Current Readout (Cross-Platform Theme Source)
// Auto-synced to Android Kotlin via `Tools/sync_themes.py`.
// Drawn by BOTH renderers right after the active theme, so every theme gets the same
// three-column electrical readout (bus / phase / weak-field) without touching theme files.
// Visibility is derived purely from the snapshot; the drawing itself is stateless.

/// Compact translucent card in the bottom-left work area. `--` stands for a field the
/// connected controller protocol does not report (e.g. weak-field on BST controllers).
public func drawControllerCurrentReadout(canvas: DashCanvas, s: TelemetrySnapshot) {
    if !s.showCurrentReadout {
        return
    }
    if !s.controllerCurrents.hasAnyValue {
        return
    }

    let sp = canvas.screen
    let h = dClamp(sp.height * 0.17, 44.0, 76.0)
    let w = dClamp(sp.width * 0.36, 196.0, 308.0)
    let x = sp.leftInset + 10.0
    let y = sp.height - sp.bottomInset - h - 10.0
    if y < sp.topInset + 8.0 {
        return
    }
    if x + w > sp.width - sp.rightInset - 6.0 {
        return
    }

    canvas.save()
    canvas.clipOutKeepouts()

    canvas.fillRect(rect: DashRect(x: x, y: y, width: w, height: h), color: rgba(7.0, 13.0, 24.0, 0.80))
    canvas.fillRect(rect: DashRect(x: x, y: y, width: dMax(3.0, h * 0.06), height: h), color: rgba(72.0, 196.0, 255.0, 0.95))

    let gap = dMax(8.0, h * 0.12)
    let colW = (w - gap * 2.0) / 3.0
    let labelSize = dClamp(h * 0.25, 11.0, 17.0)
    let valueSize = dClamp(h * 0.34, 14.0, 23.0)
    let labelY = y + h * 0.34
    let valueY = y + h * 0.76
    let dim = rgba(150.0, 172.0, 196.0, 0.92)
    let bright = rgba(235.0, 248.0, 255.0, 1.0)

    let c0 = x + colW * 0.5
    let c1 = x + gap + colW * 1.5
    let c2 = x + gap * 2.0 + colW * 2.5

    canvas.drawText(text: "母线", x: c0, y: labelY, size: labelSize, weight: DashFontWeight.medium, color: dim, align: DashTextAlign.center)
    canvas.drawText(text: s.controllerCurrents.busText, x: c0, y: valueY, size: valueSize, weight: DashFontWeight.bold, color: bright, align: DashTextAlign.center, monoDigits: true)

    canvas.drawText(text: "相线", x: c1, y: labelY, size: labelSize, weight: DashFontWeight.medium, color: dim, align: DashTextAlign.center)
    canvas.drawText(text: s.controllerCurrents.phaseText, x: c1, y: valueY, size: valueSize, weight: DashFontWeight.bold, color: bright, align: DashTextAlign.center, monoDigits: true)

    canvas.drawText(text: "弱磁", x: c2, y: labelY, size: labelSize, weight: DashFontWeight.medium, color: dim, align: DashTextAlign.center)
    canvas.drawText(text: s.controllerCurrents.weakFieldText, x: c2, y: valueY, size: valueSize, weight: DashFontWeight.bold, color: bright, align: DashTextAlign.center, monoDigits: true)

    canvas.restore()
}

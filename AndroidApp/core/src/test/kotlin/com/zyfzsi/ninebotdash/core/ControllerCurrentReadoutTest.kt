// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).
// Added 2026-12-20: bus / phase / weak-field current readout tests.

package com.zyfzsi.ninebotdash.core

import com.zyfzsi.ninebotdash.core.battery.BatterySettingsConfig
import com.zyfzsi.ninebotdash.core.battery.BatterySourceKind
import com.zyfzsi.ninebotdash.core.battery.DynamicRangeEstimator
import com.zyfzsi.ninebotdash.core.battery.EnergyRangeEstimator
import com.zyfzsi.ninebotdash.core.battery.ResolvedBatteryState
import com.zyfzsi.ninebotdash.core.ble.VehicleBLETelemetry
import com.zyfzsi.ninebotdash.core.controller.APTControllerDriver
import com.zyfzsi.ninebotdash.core.controller.ExternalControllerConfig
import com.zyfzsi.ninebotdash.core.controller.ExternalControllerKind
import com.zyfzsi.ninebotdash.core.controller.ExternalControllerTelemetry
import com.zyfzsi.ninebotdash.core.controller.MockAPTFrameBuilder
import com.zyfzsi.ninebotdash.core.controller.TelemetrySourceArbiter
import com.zyfzsi.ninebotdash.core.telemetry.ControllerCurrentReadoutConfig
import com.zyfzsi.ninebotdash.core.telemetry.ControllerCurrentReading
import com.zyfzsi.ninebotdash.core.telemetry.NinebotRangeMode
import com.zyfzsi.ninebotdash.core.telemetry.TelemetrySnapshot
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ControllerCurrentReadoutTest {
    @Test
    fun aptNewProtocolMapsWeakFieldCurrent() {
        val frame = MockAPTFrameBuilder.buildA8RealtimeFrame(
            prefixBytes = byteArrayOf(0x24, 0x01),
            littleEndian = false,
            voltageVolts = 76.8,
            busCurrentAmps = 17.4,
            rpm = 600,
            mosTempC = 48,
            motorTempC = 72,
            phasePeakAmps = 0.0,
            throttleVolts = 2.15,
            gear = 3,
            iqRefRaw = 900,
            iqActRaw = -855,
            idRefRaw = -120,
            idActRaw = -115,
            appendNewline = false
        )
        val driver = APTControllerDriver(ExternalControllerKind.APT_A8)
        val cfg = ExternalControllerConfig(kind = ExternalControllerKind.APT_A8)
        val res = driver.ingestNotification(
            chunk = frame + "\r\n".toByteArray(Charsets.US_ASCII),
            current = ExternalControllerTelemetry(),
            config = cfg,
            nowMs = System.currentTimeMillis(),
            uptimeSec = 29.0
        )
        assertEquals(1, res.validFrames)
        assertEquals(17.4, res.telemetry.lineCurrentAmps ?: 0.0, 0.1)
        assertEquals(85.5, res.telemetry.phaseACurrentAmps ?: 0.0, 0.1)
        assertEquals(-11.5, res.telemetry.weakFieldCurrentAmps ?: 0.0, 0.05)
    }

    @Test
    fun arbiterFillsCurrentReadoutWhenControllerConnected() {
        val ctrl = ExternalControllerTelemetry(
            lineCurrentAmps = 18.5,
            phaseACurrentAmps = 42.0,
            weakFieldCurrentAmps = -9.5
        )
        val history = mutableListOf<Double>()
        val res = TelemetrySourceArbiter.merge(
            baseGpsSnapshot = TelemetrySnapshot(showCurrentReadout = true),
            nowUptimeSec = 10.0,
            preferNinebotBLE = false,
            ninebotConnected = false,
            ninebotTelemetry = VehicleBLETelemetry(),
            ninebotSpeedHz = 0.0,
            ninebotRangeMode = NinebotRangeMode.STANDARD,
            controllerEnabled = true,
            useControllerSpeed = false,
            controllerConnected = true,
            controllerTelemetry = ctrl,
            controllerSpeedHz = 5.0,
            speedHistory = history,
            lastHistoryUptimeSec = 0.0
        )
        assertTrue(res.snapshot.showCurrentReadout)
        assertEquals(18.5, res.snapshot.controllerCurrents.busAmps ?: 0.0, 0.01)
        assertEquals(42.0, res.snapshot.controllerCurrents.phaseAmps ?: 0.0, 0.01)
        assertEquals(-9.5, res.snapshot.controllerCurrents.weakFieldAmps ?: 0.0, 0.01)
        assertTrue(res.snapshot.controllerCurrents.hasAnyValue)

        val offline = TelemetrySourceArbiter.merge(
            baseGpsSnapshot = TelemetrySnapshot(showCurrentReadout = true),
            nowUptimeSec = 11.0,
            preferNinebotBLE = false,
            ninebotConnected = false,
            ninebotTelemetry = VehicleBLETelemetry(),
            ninebotSpeedHz = 0.0,
            ninebotRangeMode = NinebotRangeMode.STANDARD,
            controllerEnabled = true,
            useControllerSpeed = false,
            controllerConnected = false,
            controllerTelemetry = ctrl,
            controllerSpeedHz = 0.0,
            speedHistory = mutableListOf(),
            lastHistoryUptimeSec = 0.0
        )
        assertFalse(offline.snapshot.controllerCurrents.hasAnyValue)
    }

    // MARK: - V1.9.15 Hall sensor zero-drift guard (speed-independent)

    private fun mergeArbiter(
        ctrl: ExternalControllerTelemetry,
        nowUptimeSec: Double,
        useControllerSpeed: Boolean = true
    ) = TelemetrySourceArbiter.merge(
        baseGpsSnapshot = TelemetrySnapshot(showCurrentReadout = true),
        nowUptimeSec = nowUptimeSec,
        preferNinebotBLE = false,
        ninebotConnected = false,
        ninebotTelemetry = VehicleBLETelemetry(),
        ninebotSpeedHz = 0.0,
        ninebotRangeMode = NinebotRangeMode.STANDARD,
        controllerEnabled = true,
        useControllerSpeed = useControllerSpeed,
        controllerConnected = true,
        controllerTelemetry = ctrl,
        controllerSpeedHz = 5.0,
        speedHistory = mutableListOf(),
        lastHistoryUptimeSec = 0.0
    )

    @Test
    fun parkedHallZeroDriftIsClampedToZero() {
        // Screenshot case: P gear, 0 km/h, -0.7A bus current, 66.1V * -0.7A ≈ -46W regen.
        val ctrl = ExternalControllerTelemetry(
            speedKmh = 0.0,
            lastSpeedUpdatedUptimeSec = 10.0,
            packVoltageVolts = 66.1,
            lineCurrentAmps = -0.7,
            powerWatts = -44.0
        )
        val res = mergeArbiter(ctrl, 10.0)
        assertEquals(0.0, res.snapshot.speedKmh, 0.01)
        assertEquals(0.0, res.snapshot.controllerCurrents.busAmps ?: -1.0, 0.001)
        assertEquals("0.0A", res.snapshot.controllerCurrents.busText)
        assertEquals(0.0, res.snapshot.vehiclePowerWatts ?: -1.0, 0.001)
        assertEquals(0.0, res.effectiveBlePowerWatts ?: -1.0, 0.001)
    }

    @Test
    fun coastingReleasedThrottleZeroDriftIsClampedAtSpeed() {
        // V1.9.15: Hall zero offset is speed-independent; coasting with throttle released
        // at 18 km/h must clamp the same -0.7A / -44W drift to zero as when parked.
        val ctrl = ExternalControllerTelemetry(
            speedKmh = 18.0,
            lastSpeedUpdatedUptimeSec = 10.0,
            packVoltageVolts = 66.1,
            lineCurrentAmps = -0.7,
            powerWatts = -44.0
        )
        val res = mergeArbiter(ctrl, 10.0)
        assertEquals(18.0, res.snapshot.speedKmh, 0.01)
        assertEquals(0.0, res.snapshot.controllerCurrents.busAmps ?: -1.0, 0.001)
        assertEquals(0.0, res.snapshot.vehiclePowerWatts ?: -1.0, 0.001)
        assertEquals(0.0, res.effectiveBlePowerWatts ?: -1.0, 0.001)
    }

    @Test
    fun parkedPositiveHallZeroDriftAlsoClamped() {
        val ctrl = ExternalControllerTelemetry(
            speedKmh = 0.0,
            lastSpeedUpdatedUptimeSec = 10.0,
            packVoltageVolts = 66.1,
            lineCurrentAmps = 1.2,
            powerWatts = 79.0
        )
        val res = mergeArbiter(ctrl, 10.0)
        assertEquals(0.0, res.snapshot.controllerCurrents.busAmps ?: -1.0, 0.001)
        assertEquals(0.0, res.snapshot.vehiclePowerWatts ?: -1.0, 0.001)
    }

    @Test
    fun movingRegenIsNotClamped() {
        val ctrl = ExternalControllerTelemetry(
            speedKmh = 25.0,
            lastSpeedUpdatedUptimeSec = 10.0,
            packVoltageVolts = 66.1,
            lineCurrentAmps = -18.0,
            powerWatts = -1189.8
        )
        val res = mergeArbiter(ctrl, 10.0)
        assertEquals(25.0, res.snapshot.speedKmh, 0.01)
        assertEquals(-18.0, res.snapshot.controllerCurrents.busAmps ?: 0.0, 0.001)
        assertEquals(-1189.8, res.snapshot.vehiclePowerWatts ?: 0.0, 0.01)
    }

    @Test
    fun parkedCurrentBeyondDeadbandIsNotClamped() {
        val ctrl = ExternalControllerTelemetry(
            speedKmh = 0.0,
            lastSpeedUpdatedUptimeSec = 10.0,
            packVoltageVolts = 66.1,
            lineCurrentAmps = -5.0,
            powerWatts = -330.5
        )
        val res = mergeArbiter(ctrl, 10.0)
        assertEquals(-5.0, res.snapshot.controllerCurrents.busAmps ?: 0.0, 0.001)
        assertEquals(-330.5, res.snapshot.vehiclePowerWatts ?: 0.0, 0.01)
    }

    @Test
    fun clearLiveReadingsRemovesWeakFieldCurrent() {
        val cleared = ExternalControllerTelemetry(
            lineCurrentAmps = 10.0,
            phaseACurrentAmps = 20.0,
            weakFieldCurrentAmps = -7.0
        ).clearLiveReadings()
        assertNull(cleared.weakFieldCurrentAmps)
        assertNull(cleared.lineCurrentAmps)
        assertNull(cleared.phaseACurrentAmps)
    }

    @Test
    fun currentTextFormatting() {
        val reading = ControllerCurrentReading(busAmps = -0.01, phaseAmps = 37.16, weakFieldAmps = null)
        assertEquals("0.0A", reading.busText)
        assertEquals("37.2A", reading.phaseText)
        assertEquals("--", reading.weakFieldText)
        assertEquals("--", ControllerCurrentReading.format(null))
    }

    @Test
    fun readoutConfigDefaultsAndFieldSelection() {
        val def = ControllerCurrentReadoutConfig.DEFAULT
        assertTrue(def.showBus)
        assertTrue(def.showPhase)
        assertTrue(def.showWeakField)
        assertEquals(0, def.corner)
        assertEquals(0.0, def.offsetX, 0.0)
        assertEquals(0.0, def.offsetY, 0.0)
        assertEquals(1.0, def.scale, 0.0)
        assertEquals(1.0, def.textScale, 0.0)
        assertEquals(0.80, def.opacity, 0.0)
        assertEquals(4, ControllerCurrentReadoutConfig.CORNER_COUNT)
        assertEquals(1.0, ControllerCurrentReadoutConfig.MAX_OFFSET, 0.0)

        val cfg = def.copy(showBus = false, showWeakField = false, corner = 3, offsetX = -0.25, offsetY = 0.35, scale = 1.5, textScale = 1.6, opacity = 0.4)
        assertFalse(cfg.showBus)
        assertTrue(cfg.showPhase)
        assertFalse(cfg.showWeakField)
        assertEquals(3, cfg.corner)
        assertEquals(-0.25, cfg.offsetX, 0.0)
        assertEquals(0.35, cfg.offsetY, 0.0)
        assertEquals(1.6, cfg.textScale, 0.0)
    }

    @Test
    fun fineOffsetAndTextScaleSurviveSnapshotCopy() {
        val cfg = ControllerCurrentReadoutConfig(offsetX = 0.4, offsetY = -0.3, textScale = 1.8)
        val snap = TelemetrySnapshot(showCurrentReadout = true, currentReadoutConfig = cfg)
        val copy = snap.copy(wallpaper = snap.wallpaper.copy(hasWallpaper = false))
        assertEquals(0.4, copy.currentReadoutConfig.offsetX, 0.0)
        assertEquals(-0.3, copy.currentReadoutConfig.offsetY, 0.0)
        assertEquals(1.8, copy.currentReadoutConfig.textScale, 0.0)
    }

    @Test
    fun textScaleSupportsNewUpperLimit() {
        // V1.9.5: text size upper limit raised from 2.0x to 3.0x.
        val cfg = ControllerCurrentReadoutConfig(textScale = 3.0)
        val snap = TelemetrySnapshot(showCurrentReadout = true, currentReadoutConfig = cfg)
        assertEquals(3.0, snap.currentReadoutConfig.textScale, 0.0)
    }

    @Test
    fun selectedFieldValueFlags() {
        val reading = ControllerCurrentReading(busAmps = 10.0, phaseAmps = null, weakFieldAmps = -3.0)
        assertTrue(reading.hasBusValue)
        assertFalse(reading.hasPhaseValue)
        assertTrue(reading.hasWeakValue)
        assertTrue(reading.hasAnyValue)
        assertFalse(ControllerCurrentReading().hasAnyValue)
    }

    @Test
    fun configSurvivesSnapshotCopy() {
        val cfg = ControllerCurrentReadoutConfig(corner = 2, scale = 1.7, opacity = 0.35, showPhase = false)
        val snap = TelemetrySnapshot(showCurrentReadout = true, currentReadoutConfig = cfg)
        val copy = snap.copy(wallpaper = snap.wallpaper.copy(hasWallpaper = false))
        assertEquals(cfg, copy.currentReadoutConfig)
        assertEquals(2, copy.currentReadoutConfig.corner)
        assertFalse(copy.currentReadoutConfig.showPhase)
    }

    // MARK: - V1.9.7 battery SOC derived range (configurable rate)

    @Test
    fun estimatedRangeDefaultRate() {
        val bat = ResolvedBatteryState(percent = 86, sourceKind = BatterySourceKind.XIAOHA_BLE)
        assertEquals(172.0, bat.estimatedRangeKm!!, 0.0) // 86 * 2.0 default
        assertEquals(2.0, BatterySettingsConfig.DEFAULT_RANGE_KM_PER_PERCENT, 0.0)
    }

    @Test
    fun estimatedRangeCustomRate() {
        val bat = ResolvedBatteryState(percent = 100, sourceKind = BatterySourceKind.SMART_BMS)
        assertEquals(150.0, bat.estimatedRangeKm(1.5)!!, 0.0)
        assertEquals(50.0, bat.estimatedRangeKm(0.5)!!, 0.0)
    }

    @Test
    fun effectiveRangeRateHonorsToggle() {
        val off = BatterySettingsConfig(customRangeRateEnabled = false, rangeKmPerPercent = 5.0)
        assertEquals(2.0, off.effectiveRangeKmPerPercent, 0.0) // default when off
        val on = BatterySettingsConfig(customRangeRateEnabled = true, rangeKmPerPercent = 5.0)
        assertEquals(5.0, on.effectiveRangeKmPerPercent, 0.0)
    }

    @Test
    fun rangeRateClamped() {
        assertEquals(0.1, BatterySettingsConfig(rangeKmPerPercent = -3.0).normalized().rangeKmPerPercent, 0.0)
        assertEquals(20.0, BatterySettingsConfig(rangeKmPerPercent = 99.0).normalized().rangeKmPerPercent, 0.0)
    }

    @Test
    fun estimatedRangeExcludesNonPackSources() {
        assertNull(ResolvedBatteryState(percent = 90, sourceKind = BatterySourceKind.VEHICLE_BLE).estimatedRangeKm)
        assertNull(ResolvedBatteryState(percent = 90, sourceKind = BatterySourceKind.VOLTAGE_ESTIMATED).estimatedRangeKm)
        assertNull(ResolvedBatteryState(percent = 90, sourceKind = BatterySourceKind.DEMO).estimatedRangeKm)
        assertNull(ResolvedBatteryState(percent = 90, sourceKind = BatterySourceKind.NONE).estimatedRangeKm)
    }

    @Test
    fun estimatedRangeRejectsZeroAndMissingSoc() {
        assertNull(ResolvedBatteryState(percent = 0, sourceKind = BatterySourceKind.XIAOHA_BLE).estimatedRangeKm)
        assertNull(ResolvedBatteryState(percent = null, sourceKind = BatterySourceKind.SMART_BMS).estimatedRangeKm)
    }

    // MARK: - V1.9.11 dynamic range mode + estimator

    @Test
    fun rangeModeLabelReflectsMutuallyExclusiveChoice() {
        assertEquals("理论续航", BatterySettingsConfig(dynamicRangeEnabled = false).rangeModeLabel)
        assertEquals("动态续航", BatterySettingsConfig(dynamicRangeEnabled = true).rangeModeLabel)
    }

    @Test
    fun dynamicRangeEstimatorUsesRecentTwoKm() {
        val est = DynamicRangeEstimator(windowKm = 2.0)
        est.record(0.0, 100.0)
        est.record(1.0, 99.0)
        est.record(2.0, 98.0)
        est.record(5.0, 95.0)
        est.record(8.0, 92.0)
        est.record(10.0, 90.0)
        val coef = est.kmPerPercent(10.0, 90.0)
        assertNotNull(coef)
        assertEquals(1.0, coef!!, 0.001) // most recent 2 km consumed 2%
        assertEquals(90.0, 90.0 * coef, 0.001)
    }

    @Test
    fun dynamicRangeEstimatorResetsOnMileageRollback() {
        val est = DynamicRangeEstimator(windowKm = 2.0)
        est.record(10.0, 90.0)
        est.record(12.0, 88.0)
        est.record(0.5, 70.0)
        // Only the post-reset sample remains -> not enough data to derive a coefficient.
        assertNull(est.kmPerPercent(0.5, 70.0))
    }

    @Test
    fun dynamicRangeEstimatorRejectsChargeAndShortData() {
        val est = DynamicRangeEstimator(windowKm = 2.0)
        est.record(0.0, 50.0)
        est.record(3.0, 60.0)
        assertNull(est.kmPerPercent(3.0, 60.0))
        val short = DynamicRangeEstimator(windowKm = 2.0)
        short.record(0.0, 50.0)
        assertNull(short.kmPerPercent(0.1, 50.0))
    }

    // MARK: - V1.9.13 energy-integral range estimator

    @Test
    fun energyEstimatorIntegratesRealPowerIntoWhPerKm() {
        val est = EnergyRangeEstimator(windowKm = 2.0)
        var t = 0.0
        var km = 0.0
        while (km < 2.0) {
            est.integrate(1000.0, 1.0)
            est.record(km)
            t += 1.0
            km = t / 3600.0 * 20.0
        }
        est.integrate(1000.0, 1.0)
        est.record(2.0)
        val rate = est.whPerKm(2.0)
        assertNotNull(rate)
        assertEquals(53.19, rate!!, 6.0) // ~53 Wh/km at 1000 W / 20 km/h
    }

    @Test
    fun energyEstimatorRemainingRangeUsesPackEnergy() {
        val wh = EnergyRangeEstimator.remainingWh(90, 72, 32.0)
        assertNotNull(wh)
        assertEquals(2073.6, wh!!, 0.01) // 0.9 * 72 * 32
        val km = EnergyRangeEstimator.rangeKm(wh, 50.0)
        assertNotNull(km)
        assertEquals(41.47, km!!, 0.1)
        assertNull(EnergyRangeEstimator.remainingWh(0, 72, 32.0))
        assertNull(EnergyRangeEstimator.remainingWh(90, null, 32.0))
        assertNull(EnergyRangeEstimator.rangeKm(100.0, 0.0))
    }

    @Test
    fun energyEstimatorRegenAndRollbackAndInsufficientData() {
        val est = EnergyRangeEstimator(windowKm = 2.0)
        est.integrate(1000.0, 20.0)
        val afterDrive = est.cumulativeWh
        assertTrue(afterDrive > 0.0)
        est.integrate(-1000.0, 20.0) // regen credits back at 0.80
        assertTrue(est.cumulativeWh < afterDrive)
        assertTrue(est.cumulativeWh >= 0.0)
        assertNull(est.whPerKm(1.0)) // < 2 samples
        est.record(10.0)
        est.record(12.0)
        est.record(0.5)
        assertNull(est.whPerKm(0.5))
    }
}

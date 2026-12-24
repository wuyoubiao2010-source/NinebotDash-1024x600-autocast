// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).
// Added 2026-12-20: bus / phase / weak-field current readout tests.

import XCTest
@testable import NinebotDashCore

final class ControllerCurrentReadoutTests: XCTestCase {
    func testAPTNewProtocolMapsWeakFieldCurrent() {
        let frame = MockAPTFrameBuilder.buildA8RealtimeFrame(
            prefixBytes: [0x24, 0x01],
            littleEndian: false,
            voltageVolts: 76.8,
            busCurrentAmps: 17.4,
            rpm: 600,
            mosTempC: 48,
            motorTempC: 72,
            phasePeakAmps: 0.0,
            throttleVolts: 2.15,
            gear: 3,
            iqRefRaw: 900,
            iqActRaw: -855,
            idRefRaw: -120,
            idActRaw: -115,
            appendNewline: false
        )
        let driver = APTControllerDriver(kind: .aptA8)
        var telemetry = ExternalControllerTelemetry()
        let cfg = ExternalControllerConfig(kind: .aptA8)
        let res = driver.ingestNotification(
            frame + Data("\r\n".utf8), into: &telemetry,
            config: cfg, now: Date(), uptime: 29.0
        )
        XCTAssertEqual(res.validFrames, 1)
        XCTAssertEqual(telemetry.lineCurrentAmps ?? 0, 17.4, accuracy: 0.1)
        XCTAssertEqual(telemetry.phaseACurrentAmps ?? 0, 85.5, accuracy: 0.1)
        // APT d-axis actual current is encoded in 0.1 A units; -115 -> -11.5 A (field weakening).
        XCTAssertEqual(telemetry.weakFieldCurrentAmps ?? 0, -11.5, accuracy: 0.05)
    }

    func testAPTLegacyMapsWeakFieldCurrent() {
        var frame = MockAPTFrameBuilder.buildLegacyRealtimeFrame(
            head: 0xDF,
            voltageVolts: 72.0,
            busCurrentAmps: 12.5,
            rpm: 320,
            mosTempC: 45,
            motorTempC: 55,
            iqAct: 40
        )
        // Legacy idAct occupies off+25/26 as sign-magnitude little endian, 0.1 A per unit.
        // Byte 25 = magnitude (95 -> 9.5 A), byte 26 = 0x80 marks negative (field weakening).
        frame[25] = 95
        frame[26] = 0x80

        let driver = APTControllerDriver(kind: .aptLegacy)
        var telemetry = ExternalControllerTelemetry()
        let cfg = ExternalControllerConfig(kind: .aptLegacy)
        // First three legacy frames are warmup; the fourth updates live telemetry.
        let res = driver.ingestNotification(
            frame + frame + frame + frame, into: &telemetry,
            config: cfg, now: Date(), uptime: 12.0
        )
        XCTAssertGreaterThanOrEqual(res.validFrames, 4)
        XCTAssertEqual(telemetry.lineCurrentAmps ?? 0, 12.5, accuracy: 0.1)
        XCTAssertEqual(telemetry.weakFieldCurrentAmps ?? 0, -9.5, accuracy: 0.05)
    }

    func testArbiterFillsCurrentReadoutWhenControllerConnected() {
        var ctrl = ExternalControllerTelemetry()
        ctrl.lineCurrentAmps = 18.5
        ctrl.phaseACurrentAmps = 42.0
        ctrl.weakFieldCurrentAmps = -9.5
        var history: [Double] = []
        var lastAt: TimeInterval = 0
        let res = TelemetrySourceArbiter.merge(
            baseGpsSnapshot: TelemetrySnapshot(showCurrentReadout: true),
            nowUptime: 10,
            preferNinebotBLE: false,
            ninebotConnected: false,
            ninebotTelemetry: VehicleBLETelemetry(),
            ninebotSpeedHz: 0,
            controllerEnabled: true,
            useControllerSpeed: false,
            controllerConnected: true,
            controllerTelemetry: ctrl,
            controllerSpeedHz: 5,
            speedHistory: &history,
            lastHistoryUptime: &lastAt
        )
        XCTAssertTrue(res.snapshot.showCurrentReadout)
        XCTAssertEqual(res.snapshot.controllerCurrents.busAmps ?? 0, 18.5, accuracy: 0.01)
        XCTAssertEqual(res.snapshot.controllerCurrents.phaseAmps ?? 0, 42.0, accuracy: 0.01)
        XCTAssertEqual(res.snapshot.controllerCurrents.weakFieldAmps ?? 0, -9.5, accuracy: 0.01)
        XCTAssertTrue(res.snapshot.controllerCurrents.hasAnyValue)

        var emptyHistory: [Double] = []
        var emptyAt: TimeInterval = 0
        let offline = TelemetrySourceArbiter.merge(
            baseGpsSnapshot: TelemetrySnapshot(showCurrentReadout: true),
            nowUptime: 11,
            preferNinebotBLE: false,
            ninebotConnected: false,
            ninebotTelemetry: VehicleBLETelemetry(),
            ninebotSpeedHz: 0,
            controllerEnabled: true,
            useControllerSpeed: false,
            controllerConnected: false,
            controllerTelemetry: ctrl,
            controllerSpeedHz: 0,
            speedHistory: &emptyHistory,
            lastHistoryUptime: &emptyAt
        )
        XCTAssertFalse(offline.snapshot.controllerCurrents.hasAnyValue)
    }

    // MARK: - V1.9.15 Hall sensor zero-drift guard (speed-independent)

    private func arbiterMerge(
        ctrl: ExternalControllerTelemetry,
        nowUptime: TimeInterval,
        useControllerSpeed: Bool = true
    ) -> TelemetrySourceArbiter.Result {
        var history: [Double] = []
        var lastAt: TimeInterval = 0
        return TelemetrySourceArbiter.merge(
            baseGpsSnapshot: TelemetrySnapshot(showCurrentReadout: true),
            nowUptime: nowUptime,
            preferNinebotBLE: false,
            ninebotConnected: false,
            ninebotTelemetry: VehicleBLETelemetry(),
            ninebotSpeedHz: 0,
            controllerEnabled: true,
            useControllerSpeed: useControllerSpeed,
            controllerConnected: true,
            controllerTelemetry: ctrl,
            controllerSpeedHz: 5,
            speedHistory: &history,
            lastHistoryUptime: &lastAt
        )
    }

    func testParkedHallZeroDriftIsClampedToZero() {
        // Screenshot case: P gear, 0 km/h, -0.7A bus current, 66.1V * -0.7A ≈ -46W regen.
        var ctrl = ExternalControllerTelemetry()
        ctrl.speedKmh = 0
        ctrl.lastSpeedUpdatedUptime = 10
        ctrl.packVoltageVolts = 66.1
        ctrl.lineCurrentAmps = -0.7
        ctrl.powerWatts = -44.0
        let res = arbiterMerge(ctrl: ctrl, nowUptime: 10)
        XCTAssertEqual(res.snapshot.speedKmh, 0, accuracy: 0.01)
        XCTAssertEqual(res.snapshot.controllerCurrents.busAmps ?? -1, 0.0, accuracy: 0.001)
        XCTAssertEqual(res.snapshot.controllerCurrents.busText, "0.0A")
        XCTAssertEqual(res.snapshot.vehiclePowerWatts ?? -1, 0.0, accuracy: 0.001)
        XCTAssertEqual(res.effectiveBlePowerWatts ?? -1, 0.0, accuracy: 0.001)
    }

    func testCoastingReleasedThrottleZeroDriftIsClampedAtSpeed() {
        // V1.9.15: Hall zero offset is speed-independent; coasting with throttle released
        // at 18 km/h must clamp the same -0.7A / -44W drift to zero as when parked.
        var ctrl = ExternalControllerTelemetry()
        ctrl.speedKmh = 18
        ctrl.lastSpeedUpdatedUptime = 10
        ctrl.packVoltageVolts = 66.1
        ctrl.lineCurrentAmps = -0.7
        ctrl.powerWatts = -44.0
        let res = arbiterMerge(ctrl: ctrl, nowUptime: 10)
        XCTAssertEqual(res.snapshot.speedKmh, 18, accuracy: 0.01)
        XCTAssertEqual(res.snapshot.controllerCurrents.busAmps ?? -1, 0.0, accuracy: 0.001)
        XCTAssertEqual(res.snapshot.vehiclePowerWatts ?? -1, 0.0, accuracy: 0.001)
        XCTAssertEqual(res.effectiveBlePowerWatts ?? -1, 0.0, accuracy: 0.001)
    }

    func testParkedPositiveHallZeroDriftAlsoClamped() {
        var ctrl = ExternalControllerTelemetry()
        ctrl.speedKmh = 0
        ctrl.lastSpeedUpdatedUptime = 10
        ctrl.packVoltageVolts = 66.1
        ctrl.lineCurrentAmps = 1.2
        ctrl.powerWatts = 79.0
        let res = arbiterMerge(ctrl: ctrl, nowUptime: 10)
        XCTAssertEqual(res.snapshot.controllerCurrents.busAmps ?? -1, 0.0, accuracy: 0.001)
        XCTAssertEqual(res.snapshot.vehiclePowerWatts ?? -1, 0.0, accuracy: 0.001)
    }

    func testMovingRegenIsNotClamped() {
        // Genuine regen while coasting/braking must survive the parked guard.
        var ctrl = ExternalControllerTelemetry()
        ctrl.speedKmh = 25
        ctrl.lastSpeedUpdatedUptime = 10
        ctrl.packVoltageVolts = 66.1
        ctrl.lineCurrentAmps = -18.0
        ctrl.powerWatts = -1189.8
        let res = arbiterMerge(ctrl: ctrl, nowUptime: 10)
        XCTAssertEqual(res.snapshot.speedKmh, 25, accuracy: 0.01)
        XCTAssertEqual(res.snapshot.controllerCurrents.busAmps ?? 0, -18.0, accuracy: 0.001)
        XCTAssertEqual(res.snapshot.vehiclePowerWatts ?? 0, -1189.8, accuracy: 0.01)
    }

    func testParkedCurrentBeyondDeadbandIsNotClamped() {
        // A large current at standstill (e.g. stall / bench test) is outside the ±2 A deadband.
        var ctrl = ExternalControllerTelemetry()
        ctrl.speedKmh = 0
        ctrl.lastSpeedUpdatedUptime = 10
        ctrl.packVoltageVolts = 66.1
        ctrl.lineCurrentAmps = -5.0
        ctrl.powerWatts = -330.5
        let res = arbiterMerge(ctrl: ctrl, nowUptime: 10)
        XCTAssertEqual(res.snapshot.controllerCurrents.busAmps ?? 0, -5.0, accuracy: 0.001)
        XCTAssertEqual(res.snapshot.vehiclePowerWatts ?? 0, -330.5, accuracy: 0.01)
    }

    func testClearLiveReadingsRemovesWeakFieldCurrent() {
        var tel = ExternalControllerTelemetry()
        tel.lineCurrentAmps = 10
        tel.phaseACurrentAmps = 20
        tel.weakFieldCurrentAmps = -7
        tel.clearLiveReadings()
        XCTAssertNil(tel.weakFieldCurrentAmps)
        XCTAssertNil(tel.lineCurrentAmps)
        XCTAssertNil(tel.phaseACurrentAmps)
    }

    func testCurrentTextFormatting() {
        let reading = ControllerCurrentReading(busAmps: -0.01, phaseAmps: 37.16, weakFieldAmps: nil)
        XCTAssertEqual(reading.busText, "0.0A")
        XCTAssertEqual(reading.phaseText, "37.2A")
        XCTAssertEqual(reading.weakFieldText, "--")
        XCTAssertEqual(ControllerCurrentReading.format(nil), "--")
    }

    func testReadoutConfigDefaultsAndFieldSelection() {
        let def = ControllerCurrentReadoutConfig.default
        XCTAssertTrue(def.showBus)
        XCTAssertTrue(def.showPhase)
        XCTAssertTrue(def.showWeakField)
        XCTAssertEqual(def.corner, 0)
        XCTAssertEqual(def.offsetX, 0.0)
        XCTAssertEqual(def.offsetY, 0.0)
        XCTAssertEqual(def.scale, 1.0)
        XCTAssertEqual(def.textScale, 1.0)
        XCTAssertEqual(def.opacity, 0.80)
        XCTAssertEqual(ControllerCurrentReadoutConfig.cornerCount, 4)
        XCTAssertEqual(ControllerCurrentReadoutConfig.maxOffset, 1.0)

        var cfg = ControllerCurrentReadoutConfig.default
        cfg.showBus = false
        cfg.showWeakField = false
        cfg.corner = 3
        cfg.offsetX = -0.25
        cfg.offsetY = 0.35
        cfg.scale = 1.5
        cfg.textScale = 1.6
        cfg.opacity = 0.4
        XCTAssertFalse(cfg.showBus)
        XCTAssertTrue(cfg.showPhase)
        XCTAssertFalse(cfg.showWeakField)
        XCTAssertEqual(cfg.corner, 3)
        XCTAssertEqual(cfg.offsetX, -0.25)
        XCTAssertEqual(cfg.offsetY, 0.35)
        XCTAssertEqual(cfg.textScale, 1.6)
    }

    func testFineOffsetAndTextScaleSurviveSnapshotCopy() {
        var cfg = ControllerCurrentReadoutConfig.default
        cfg.offsetX = 0.4
        cfg.offsetY = -0.3
        cfg.textScale = 1.8
        var snap = TelemetrySnapshot(showCurrentReadout: true, currentReadoutConfig: cfg)
        snap.maxScaleKmh = 25.0
        let derived = snap.withDashboardSpeedLimit()
        XCTAssertEqual(derived.currentReadoutConfig.offsetX, 0.4)
        XCTAssertEqual(derived.currentReadoutConfig.offsetY, -0.3)
        XCTAssertEqual(derived.currentReadoutConfig.textScale, 1.8)
    }

    func testTextScaleSupportsNewUpperLimit() {
        // V1.9.5: text size upper limit raised from 2.0x to 3.0x.
        var cfg = ControllerCurrentReadoutConfig.default
        cfg.textScale = 3.0
        let derived = TelemetrySnapshot(showCurrentReadout: true, currentReadoutConfig: cfg)
            .withDashboardSpeedLimit()
        XCTAssertEqual(derived.currentReadoutConfig.textScale, 3.0)
    }

    func testSelectedFieldValueFlags() {
        let reading = ControllerCurrentReading(busAmps: 10.0, phaseAmps: nil, weakFieldAmps: -3.0)
        XCTAssertTrue(reading.hasBusValue)
        XCTAssertFalse(reading.hasPhaseValue)
        XCTAssertTrue(reading.hasWeakValue)
        XCTAssertTrue(reading.hasAnyValue)
        XCTAssertFalse(ControllerCurrentReading().hasAnyValue)
    }

    func testConfigSurvivesRendererCopy() {
        var cfg = ControllerCurrentReadoutConfig.default
        cfg.corner = 2
        cfg.scale = 1.7
        cfg.opacity = 0.35
        cfg.showPhase = false
        let snap = TelemetrySnapshot(showCurrentReadout: true, currentReadoutConfig: cfg)
        // The renderer derives effectiveSnapshot via withDashboardSpeedLimit(); config must survive.
        let effective = snap.withDashboardSpeedLimit()
        XCTAssertEqual(effective.currentReadoutConfig, cfg)
        XCTAssertEqual(effective.currentReadoutConfig.corner, 2)
        XCTAssertFalse(effective.currentReadoutConfig.showPhase)
    }

    // MARK: - V1.9.7 battery SOC derived range (configurable rate)

    func testEstimatedRangeDefaultRate() {
        let bat = ResolvedBatteryState(percent: 86, sourceKind: .xiaohaBLE)
        XCTAssertEqual(bat.estimatedRangeKm, 172.0) // 86 * 2.0 default
        XCTAssertEqual(BatterySettingsConfig.defaultRangeKmPerPercent, 2.0)
    }

    func testEstimatedRangeCustomRate() {
        let bat = ResolvedBatteryState(percent: 100, sourceKind: .smartBMS)
        XCTAssertEqual(bat.estimatedRangeKm(kmPerPercent: 1.5), 150.0)
        XCTAssertEqual(bat.estimatedRangeKm(kmPerPercent: 0.5), 50.0)
    }

    func testEffectiveRangeRateHonorsToggle() {
        let off = BatterySettingsConfig(customRangeRateEnabled: false, rangeKmPerPercent: 5.0)
        XCTAssertEqual(off.effectiveRangeKmPerPercent, 2.0) // default when off
        let on = BatterySettingsConfig(customRangeRateEnabled: true, rangeKmPerPercent: 5.0)
        XCTAssertEqual(on.effectiveRangeKmPerPercent, 5.0)
    }

    func testRangeRateClamped() {
        let low = BatterySettingsConfig(rangeKmPerPercent: -3.0)
        XCTAssertEqual(low.rangeKmPerPercent, 0.1)
        let high = BatterySettingsConfig(rangeKmPerPercent: 99.0)
        XCTAssertEqual(high.rangeKmPerPercent, 20.0)
    }

    func testEstimatedRangeExcludesNonPackSources() {
        XCTAssertNil(ResolvedBatteryState(percent: 90, sourceKind: .vehicleBLE).estimatedRangeKm)
        XCTAssertNil(ResolvedBatteryState(percent: 90, sourceKind: .voltageEstimated).estimatedRangeKm)
        XCTAssertNil(ResolvedBatteryState(percent: 90, sourceKind: .demo).estimatedRangeKm)
        XCTAssertNil(ResolvedBatteryState(percent: 90, sourceKind: .none).estimatedRangeKm)
    }

    func testEstimatedRangeRejectsZeroAndMissingSoc() {
        XCTAssertNil(ResolvedBatteryState(percent: 0, sourceKind: .xiaohaBLE).estimatedRangeKm)
        XCTAssertNil(ResolvedBatteryState(percent: nil, sourceKind: .smartBMS).estimatedRangeKm)
    }

    // MARK: - V1.9.11 dynamic range mode + estimator

    func testRangeModeLabelReflectsMutuallyExclusiveChoice() {
        let theoretical = BatterySettingsConfig(dynamicRangeEnabled: false)
        XCTAssertEqual(theoretical.rangeModeLabel, "理论续航")
        let dynamic = BatterySettingsConfig(dynamicRangeEnabled: true)
        XCTAssertEqual(dynamic.rangeModeLabel, "动态续航")
    }

    func testDynamicRangeEstimatorUsesRecentTwoKm() {
        var est = DynamicRangeEstimator(windowKm: 2.0)
        // Drove from 0 km @ 100% to 10 km @ 90% over the samples.
        est.record(distanceKm: 0.0, percent: 100.0)
        est.record(distanceKm: 1.0, percent: 99.0)
        est.record(distanceKm: 2.0, percent: 98.0)
        est.record(distanceKm: 5.0, percent: 95.0)
        est.record(distanceKm: 8.0, percent: 92.0)
        est.record(distanceKm: 10.0, percent: 90.0)
        // Most recent 2 km: 8->10 km consumed 2%, so coefficient = 1.0 km/1%.
        let coef = est.kmPerPercent(currentDistanceKm: 10.0, currentPercent: 90.0)
        XCTAssertNotNil(coef)
        XCTAssertEqual(coef!, 1.0, accuracy: 0.001)
        // Remaining range = 90% * 1.0 = 90 km
        XCTAssertEqual(90.0 * coef!, 90.0, accuracy: 0.001)
    }

    func testDynamicRangeEstimatorResetsOnMileageRollback() {
        var est = DynamicRangeEstimator(windowKm: 2.0)
        est.record(distanceKm: 10.0, percent: 90.0)
        est.record(distanceKm: 12.0, percent: 88.0)
        est.record(distanceKm: 0.5, percent: 70.0) // trip reset / new vehicle
        XCTAssertEqual(est.samples.count, 1)
        XCTAssertNil(est.kmPerPercent(currentDistanceKm: 0.5, currentPercent: 70.0))
    }

    func testDynamicRangeEstimatorRejectsChargeAndShortData() {
        var est = DynamicRangeEstimator(windowKm: 2.0)
        est.record(distanceKm: 0.0, percent: 50.0)
        est.record(distanceKm: 3.0, percent: 60.0) // charging, SOC rose
        XCTAssertNil(est.kmPerPercent(currentDistanceKm: 3.0, currentPercent: 60.0))
        var short = DynamicRangeEstimator(windowKm: 2.0)
        short.record(distanceKm: 0.0, percent: 50.0)
        XCTAssertNil(short.kmPerPercent(currentDistanceKm: 0.1, currentPercent: 50.0))
    }

    // MARK: - V1.9.13 energy-integral range estimator

    func testEnergyEstimatorIntegratesRealPowerIntoWhPerKm() {
        var est = EnergyRangeEstimator(windowKm: 2.0)
        // Cruise at 1000 W electrical for 2 km. At 20 km/h that is 360 s.
        // Energy drawn = 1000/0.94 * 360/3600 = 106.38... Wh over 2 km.
        var t = 0.0
        var km = 0.0
        while km < 2.0 {
            est.integrate(powerWatts: 1000.0, dtSeconds: 1.0)
            est.record(distanceKm: km)
            t += 1.0
            km = t / 3600.0 * 20.0
        }
        est.integrate(powerWatts: 1000.0, dtSeconds: 1.0)
        est.record(distanceKm: 2.0)
        let rate = est.whPerKm(currentDistanceKm: 2.0)
        XCTAssertNotNil(rate)
        // 1000/0.94 Wh per (20 km/h) hour => ~53.19 Wh/km
        XCTAssertEqual(rate!, 53.19, accuracy: 6.0)
    }

    func testEnergyEstimatorRemainingRangeUsesPackEnergy() {
        // 90% of a 72V 32Ah pack => 0.9 * 72 * 32 = 2073.6 Wh.
        let wh = EnergyRangeEstimator.remainingWh(percent: 90, nominalVoltage: 72, capacityAh: 32)
        XCTAssertNotNil(wh)
        XCTAssertEqual(wh!, 2073.6, accuracy: 0.01)
        // At 50 Wh/km => ~41.47 km.
        let km = EnergyRangeEstimator.rangeKm(remainingWh: wh!, whPerKm: 50.0)
        XCTAssertNotNil(km)
        XCTAssertEqual(km!, 41.47, accuracy: 0.1)
        XCTAssertNil(EnergyRangeEstimator.remainingWh(percent: 0, nominalVoltage: 72, capacityAh: 32))
        XCTAssertNil(EnergyRangeEstimator.remainingWh(percent: 90, nominalVoltage: nil, capacityAh: 32))
        XCTAssertNil(EnergyRangeEstimator.rangeKm(remainingWh: 100, whPerKm: 0))
    }

    func testEnergyEstimatorRegenAndRollbackAndInsufficientData() {
        var est = EnergyRangeEstimator(windowKm: 2.0)
        // Discharge then regen: regen credits back at 0.80, never negative net.
        est.integrate(powerWatts: 1000.0, dtSeconds: 20.0) // +5.9 Wh
        let afterDrive = est.cumulativeWh
        XCTAssertGreaterThan(afterDrive, 0.0)
        est.integrate(powerWatts: -1000.0, dtSeconds: 20.0) // -4.4 Wh (0.80 credit)
        XCTAssertLessThan(est.cumulativeWh, afterDrive)
        XCTAssertGreaterThanOrEqual(est.cumulativeWh, 0.0)
        // Insufficient data (< 2 samples) -> nil rate.
        XCTAssertNil(est.whPerKm(currentDistanceKm: 1.0))
        // Mileage rollback clears the window.
        est.record(distanceKm: 10.0)
        est.record(distanceKm: 12.0)
        est.record(distanceKm: 0.5)
        XCTAssertEqual(est.samples.count, 1)
        XCTAssertEqual(est.cumulativeWh, 0.0)
    }
}

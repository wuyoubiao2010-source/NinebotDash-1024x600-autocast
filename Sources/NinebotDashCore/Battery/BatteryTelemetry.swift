// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

import Foundation

/// Active resolved source supplying the dashboard's vehicle battery readout.
public enum BatterySourceKind: String, Codable, Sendable, Equatable {
    case none = "none"
    case demo = "demo"
    case vehicleBLE = "vehicle_ble"
    case smartBMS = "smart_bms"
    case xiaohaBLE = "xiaoha_ble"
    case voltageEstimated = "voltage_estimated"

    public var shortTag: String {
        switch self {
        case .none: return "电量"
        case .demo: return "电量"
        case .vehicleBLE: return "电量"
        case .smartBMS: return "BMS"
        case .xiaohaBLE: return "小哈"
        case .voltageEstimated: return "估算"
        }
    }
}

/// Nominal voltage platform selection for voltage-based SOC simulation.
public enum BatteryVoltagePlatform: String, CaseIterable, Codable, Sendable, Identifiable {
    case auto48Or72 = "auto_48_72"
    case v48 = "48v"
    case v60 = "60v"
    case v72 = "72v"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto48Or72: return "自动判断 (48V / 60V / 72V)"
        case .v48: return "48V"
        case .v60: return "60V"
        case .v72: return "72V"
        }
    }

    public var fixedNominalVoltage: Int? {
        switch self {
        case .auto48Or72: return nil
        case .v48: return 48
        case .v60: return 60
        case .v72: return 72
        }
    }
}

/// Battery chemistry curve used when simulating SOC from live voltage + Ah capacity.
public enum BatteryChemistry: String, CaseIterable, Codable, Sendable, Identifiable {
    case ternaryLithium = "ncm"
    case lfp = "lfp"
    case leadAcid = "lead_acid"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .ternaryLithium: return "三元锂 (NCM)"
        case .lfp: return "磷酸铁锂 (LFP)"
        case .leadAcid: return "铅酸电池"
        }
    }
}

/// Persisted user settings for abstracted battery telemetry.
public struct BatterySettingsConfig: Codable, Sendable, Equatable {
    public var xiaohaEnabled: Bool
    public var xiaohaBoundPrefix: String?
    public var xiaohaBoundDeviceID: String?
    public var xiaohaScanIntervalSec: Double
    public var voltagePlatform: BatteryVoltagePlatform
    public var batteryChemistry: BatteryChemistry
    public var batteryCapacityAh: Double
    public var forceVoltageSimulation: Bool
    public var preferIntegratedSOC: Bool
    /// V1.9.7: custom remaining-range rate (theoretical range). When off, a fixed
    /// 2.0 km per 1% is used; when on, `rangeKmPerPercent` (user input) is used.
    public var customRangeRateEnabled: Bool
    public var rangeKmPerPercent: Double
    /// V1.9.11: range mode selector. When true, remaining range is computed
    /// dynamically from the most recent 2 km of real driving vs. battery drop;
    /// when false, the theoretical rate (`effectiveRangeKmPerPercent`) is used.
    /// Dynamic and theoretical are mutually exclusive.
    public var dynamicRangeEnabled: Bool

    /// Default km of range per 1% SOC (used when custom rate is off).
    public static let defaultRangeKmPerPercent: Double = 2.0

    /// Effective km per 1% SOC honoring the toggle (theoretical mode).
    public var effectiveRangeKmPerPercent: Double {
        customRangeRateEnabled ? rangeKmPerPercent : Self.defaultRangeKmPerPercent
    }

    /// Screen label for the range field reflecting the active mode.
    public var rangeModeLabel: String {
        dynamicRangeEnabled ? "动态续航" : "理论续航"
    }

    public init(
        xiaohaEnabled: Bool = false,
        xiaohaBoundPrefix: String? = nil,
        xiaohaBoundDeviceID: String? = nil,
        xiaohaScanIntervalSec: Double = 20.0,
        voltagePlatform: BatteryVoltagePlatform = .auto48Or72,
        batteryChemistry: BatteryChemistry = .ternaryLithium,
        batteryCapacityAh: Double = 32.0,
        forceVoltageSimulation: Bool = false,
        preferIntegratedSOC: Bool = false,
        customRangeRateEnabled: Bool = false,
        rangeKmPerPercent: Double = 2.0,
        dynamicRangeEnabled: Bool = false
    ) {
        self.xiaohaEnabled = xiaohaEnabled
        self.xiaohaBoundPrefix = xiaohaBoundPrefix?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().nilIfEmpty
        self.xiaohaBoundDeviceID = xiaohaBoundDeviceID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.xiaohaScanIntervalSec = min(max(xiaohaScanIntervalSec, 15.0), 60.0)
        self.voltagePlatform = voltagePlatform
        self.batteryChemistry = batteryChemistry
        self.batteryCapacityAh = min(max(batteryCapacityAh, 5.0), 300.0)
        self.forceVoltageSimulation = forceVoltageSimulation
        self.preferIntegratedSOC = preferIntegratedSOC
        self.customRangeRateEnabled = customRangeRateEnabled
        self.rangeKmPerPercent = min(max(rangeKmPerPercent, 0.1), 20.0)
        self.dynamicRangeEnabled = dynamicRangeEnabled
    }

    private enum CodingKeys: String, CodingKey {
        case xiaohaEnabled, xiaohaBoundPrefix, xiaohaBoundDeviceID, xiaohaScanIntervalSec,
             voltagePlatform, batteryChemistry, batteryCapacityAh,
             forceVoltageSimulation, preferIntegratedSOC,
             customRangeRateEnabled, rangeKmPerPercent, dynamicRangeEnabled
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            xiaohaEnabled: try c.decodeIfPresent(Bool.self, forKey: .xiaohaEnabled) ?? false,
            xiaohaBoundPrefix: try c.decodeIfPresent(String.self, forKey: .xiaohaBoundPrefix),
            xiaohaBoundDeviceID: try c.decodeIfPresent(String.self, forKey: .xiaohaBoundDeviceID),
            xiaohaScanIntervalSec: try c.decodeIfPresent(Double.self, forKey: .xiaohaScanIntervalSec) ?? 20.0,
            voltagePlatform: try c.decodeIfPresent(BatteryVoltagePlatform.self, forKey: .voltagePlatform) ?? .auto48Or72,
            batteryChemistry: try c.decodeIfPresent(BatteryChemistry.self, forKey: .batteryChemistry) ?? .ternaryLithium,
            batteryCapacityAh: try c.decodeIfPresent(Double.self, forKey: .batteryCapacityAh) ?? 32.0,
            forceVoltageSimulation: try c.decodeIfPresent(Bool.self, forKey: .forceVoltageSimulation) ?? false,
            preferIntegratedSOC: try c.decodeIfPresent(Bool.self, forKey: .preferIntegratedSOC) ?? false,
            customRangeRateEnabled: try c.decodeIfPresent(Bool.self, forKey: .customRangeRateEnabled) ?? false,
            rangeKmPerPercent: try c.decodeIfPresent(Double.self, forKey: .rangeKmPerPercent) ?? 2.0,
            dynamicRangeEnabled: try c.decodeIfPresent(Bool.self, forKey: .dynamicRangeEnabled) ?? false
        )
    }

    public static let `default` = BatterySettingsConfig()
}

/// Parsed Xiaoha lithium battery BLE broadcast sample (e.g. `HBB1000000001SOC046`).
public struct XiaohaBatteryReading: Sendable, Equatable {
    public let percent: Int
    public let devicePrefix: String
    public let rawName: String
    public let deviceID: String
    public let rssi: Int
    public let advertisedServiceUUIDs: [String]
    public let observedAt: Date
    public let observedUptime: TimeInterval

    public init(
        percent: Int,
        devicePrefix: String,
        rawName: String,
        deviceID: String,
        rssi: Int,
        advertisedServiceUUIDs: [String] = [],
        observedAt: Date = Date(),
        observedUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        self.percent = min(max(percent, 0), 100)
        self.devicePrefix = devicePrefix
        self.rawName = rawName
        self.deviceID = deviceID
        self.rssi = rssi
        self.advertisedServiceUUIDs = advertisedServiceUUIDs
        self.observedAt = observedAt
        self.observedUptime = observedUptime
    }
}

/// Unified battery telemetry output consumed by `TelemetrySnapshot`, UI status cards, and HTTP preview.
public struct ResolvedBatteryState: Sendable, Equatable {
    public var percent: Int?
    public var voltageVolts: Double?
    public var sourceKind: BatterySourceKind
    public var nominalVoltage: Int?
    public var isEstimated: Bool
    public var alwaysShowVoltage: Bool
    public var xiaohaDeviceName: String?
    public var xiaohaAgeSec: TimeInterval?
    public var bmsDeviceName: String?
    public var bmsProtocolLabel: String?
    public var bmsCurrentAmps: Double?
    public var bmsDeltaCellMv: Int?

    public init(
        percent: Int? = nil,
        voltageVolts: Double? = nil,
        sourceKind: BatterySourceKind = .none,
        nominalVoltage: Int? = nil,
        isEstimated: Bool = false,
        alwaysShowVoltage: Bool = false,
        xiaohaDeviceName: String? = nil,
        xiaohaAgeSec: TimeInterval? = nil,
        bmsDeviceName: String? = nil,
        bmsProtocolLabel: String? = nil,
        bmsCurrentAmps: Double? = nil,
        bmsDeltaCellMv: Int? = nil
    ) {
        self.percent = percent.map { min(max($0, 0), 100) }
        self.voltageVolts = voltageVolts
        self.sourceKind = sourceKind
        self.nominalVoltage = nominalVoltage
        self.isEstimated = isEstimated
        self.alwaysShowVoltage = alwaysShowVoltage
        self.xiaohaDeviceName = xiaohaDeviceName
        self.xiaohaAgeSec = xiaohaAgeSec
        self.bmsDeviceName = bmsDeviceName
        self.bmsProtocolLabel = bmsProtocolLabel
        self.bmsCurrentAmps = bmsCurrentAmps
        self.bmsDeltaCellMv = bmsDeltaCellMv
    }

    public var hasAnyData: Bool {
        percent != nil || voltageVolts != nil
    }

    /// V1.9.7: estimated remaining range derived from a real battery pack's SOC.
    /// Default rule: every 1% of state-of-charge equals 2.0 km. A custom km-per-1%
    /// rate can be supplied by the caller (user-configurable in battery settings).
    /// Only BMS / Xiaoha broadcast battery sources feed this estimate. The factory
    /// Ninebot BLE range register is kept as-is (fallback), and voltage-estimated
    /// SOC is intentionally excluded because it is not a measured pack reading.
    public static let defaultKmPerBatteryPercent: Double = BatterySettingsConfig.defaultRangeKmPerPercent

    /// Uses the configurable rate from `BatterySettingsConfig.effectiveRangeKmPerPercent`.
    public func estimatedRangeKm(kmPerPercent: Double) -> Double? {
        guard sourceKind == .smartBMS || sourceKind == .xiaohaBLE,
              let p = percent, p > 0 else { return nil }
        return Double(p) * kmPerPercent
    }

    /// Convenience using the default rate (2.0 km per 1%).
    public var estimatedRangeKm: Double? {
        estimatedRangeKm(kmPerPercent: Self.defaultKmPerBatteryPercent)
    }

    /// Concise human-readable status summary for mobile app UI and diagnostic logs.
    public var summaryText: String {
        let pctPart: String? = percent.map { isEstimated ? "~\($0)%" : "\($0)%" }
        let voltPart: String? = voltageVolts.map { String(format: "%.1fV", $0) }
        switch sourceKind {
        case .none:
            return "无电量（未连接蓝牙）"
        case .demo:
            if let v = voltPart, let p = pctPart { return "模拟 \(p) (\(v))" }
            return "模拟 \(pctPart ?? "--")"
        case .smartBMS:
            let prefix = isEstimated ? "BMS 估算" : "BMS"
            if let v = voltPart, let p = pctPart { return "\(prefix) \(p) | 电压 \(v)" }
            if let p = pctPart { return "\(prefix) \(p)" }
            return voltPart.map { "BMS 电压 \($0)" } ?? "BMS --"
        case .xiaohaBLE:
            if let v = voltPart, let p = pctPart { return "小哈 \(p) | 电压 \(v)" }
            return "小哈 \(pctPart ?? "--")"
        case .vehicleBLE:
            if let v = voltPart, let p = pctPart { return "电量 \(p) | 电压 \(v)" }
            return "电量 \(pctPart ?? "--")"
        case .voltageEstimated:
            let nomTag = nominalVoltage.map { "\($0)V" } ?? ""
            if let v = voltPart, let p = pctPart {
                return nomTag.isEmpty ? "电压 \(v) | 估算 \(p)" : "电压 \(v) (\(nomTag)) | 估算 \(p)"
            }
            return voltPart.map { "电压 \($0)" } ?? "无电量"
        }
    }
}

/// V1.9.11 dynamic-range sampling estimator.
///
/// Computes a `km per 1%` coefficient from the most recent real driving distance
/// and the matching battery-percent drop, then derives remaining range from the
/// current SOC. Samples are pure value types so the logic is fully unit-testable.
public struct DynamicRangeSample: Sendable, Equatable, Codable {
    public let distanceKm: Double
    public let percent: Double

    public init(distanceKm: Double, percent: Double) {
        self.distanceKm = max(0.0, distanceKm)
        self.percent = min(max(percent, 0.0), 100.0)
    }
}

public struct DynamicRangeEstimator: Sendable, Equatable {
    /// Real driving distance window (km) used for the coefficient (default 2 km).
    public var windowKm: Double
    public private(set) var samples: [DynamicRangeSample]
    public let maxSamples: Int

    public init(windowKm: Double = 2.0, maxSamples: Int = 512) {
        self.windowKm = min(max(windowKm, 0.2), 20.0)
        self.maxSamples = max(16, maxSamples)
        self.samples = []
    }

    /// Records a (distance, SOC) sample. Returns false when ignored.
    /// A mileage rollback (trip reset / vehicle swap) clears the window.
    @discardableResult
    public mutating func record(distanceKm: Double, percent: Double) -> Bool {
        guard distanceKm >= 0.0, percent > 0.0, percent <= 100.0 else { return false }
        if let last = samples.last {
            if distanceKm < last.distanceKm - 0.5 {
                samples.removeAll()
            } else if abs(distanceKm - last.distanceKm) < 0.01 && abs(percent - last.percent) < 0.01 {
                return false
            }
        }
        samples.append(DynamicRangeSample(distanceKm: distanceKm, percent: percent))
        if samples.count > maxSamples {
            samples.removeFirst(samples.count - maxSamples)
        }
        return true
    }

    /// Coefficient in km per 1% SOC from the most recent `windowKm` of driving.
    /// Returns nil when there is not enough distance / battery drop to be reliable.
    public func kmPerPercent(currentDistanceKm: Double, currentPercent: Double) -> Double? {
        guard currentPercent > 0.0, samples.count >= 2 else { return nil }
        let target = currentDistanceKm - windowKm
        var anchor: DynamicRangeSample? = nil
        for s in samples where s.distanceKm <= target { anchor = s }
        if anchor == nil, let first = samples.first, first.distanceKm < currentDistanceKm {
            anchor = first
        }
        guard let a = anchor else { return nil }
        let driven = currentDistanceKm - a.distanceKm
        let consumed = a.percent - currentPercent
        guard driven >= 0.2, consumed >= 0.2 else { return nil }
        let rate = driven / consumed
        guard rate.isFinite, rate > 0.0 else { return nil }
        return min(max(rate, 0.1), 20.0)
    }

    public mutating func reset() { samples.removeAll() }
}

// MARK: - V1.9.13 Energy-integral range estimator

/// One energy sample: odometer anchor plus the cumulative net energy consumed
/// up to that point. Values are pure data so the estimator is fully testable.
public struct EnergyRangeSample: Sendable, Equatable, Codable {
    public let distanceKm: Double
    public let cumulativeWh: Double

    public init(distanceKm: Double, cumulativeWh: Double) {
        self.distanceKm = max(0.0, distanceKm)
        self.cumulativeWh = max(0.0, cumulativeWh)
    }
}

/// V1.9.13: precise dynamic range from REAL motor power instead of inferring
/// consumption from a distance / SOC-percent ratio.
///
/// Method:
///  1. Integrate live power over time into net energy: `Wh += P * dt / 3600`.
///     Discharge is divided by efficiency (0.94) and regen credited back at 0.80,
///     mirroring `VoltageBatteryEstimator`'s energy model so SOC and Wh stay consistent.
///  2. Record (odometer km, cumulative Wh) samples; keep a rolling window (default 2 km).
///  3. Energy rate = ΔWh / Δkm over the window → Wh per km (real-world consumption).
///  4. Remaining Wh = SOC% × nominalVoltage × capacityAh (pack energy model).
///  5. Remaining km = remaining Wh / energy rate.
///
/// Falls back to the caller's distance/SOC estimator when power is unavailable or
/// the window has insufficient data.
public struct EnergyRangeEstimator: Sendable, Equatable {
    /// Driving window (km) used to compute the Wh/km energy rate (default 2 km).
    public var windowKm: Double
    public private(set) var samples: [EnergyRangeSample]
    public private(set) var cumulativeWh: Double
    public let maxSamples: Int

    /// Discharge conversion efficiency; pack draws more chemical Wh than motor Wh.
    public static let dischargeEfficiency: Double = 0.94
    /// Regen recovery efficiency; only part of braking energy returns to the pack.
    public static let regenEfficiency: Double = 0.80

    public init(windowKm: Double = 2.0, maxSamples: Int = 512) {
        self.windowKm = min(max(windowKm, 0.2), 20.0)
        self.maxSamples = max(16, maxSamples)
        self.samples = []
        self.cumulativeWh = 0.0
    }

    /// Integrate a real power reading over `dtSeconds`. Only positive dt is accepted.
    /// Positive power = discharge (÷ efficiency); negative = regen (× recovery).
    @discardableResult
    public mutating func integrate(powerWatts: Double?, dtSeconds: Double) -> Bool {
        guard let p = powerWatts, dtSeconds > 0, dtSeconds <= 30.0, p.isFinite else { return false }
        let effective = p >= 0 ? (p / Self.dischargeEfficiency) : (p * Self.regenEfficiency)
        cumulativeWh = max(0.0, cumulativeWh + effective * dtSeconds / 3600.0)
        return true
    }

    /// Record an odometer anchor at the current cumulative energy. A mileage
    /// rollback (trip reset / vehicle swap) clears the whole window.
    @discardableResult
    public mutating func record(distanceKm: Double) -> Bool {
        guard distanceKm >= 0.0 else { return false }
        if let last = samples.last {
            if distanceKm < last.distanceKm - 0.5 {
                reset()
            } else if abs(distanceKm - last.distanceKm) < 0.01 {
                return false
            }
        }
        samples.append(EnergyRangeSample(distanceKm: distanceKm, cumulativeWh: cumulativeWh))
        if samples.count > maxSamples {
            samples.removeFirst(samples.count - maxSamples)
        }
        return true
    }

    /// Real energy rate (Wh per km) over the most recent `windowKm` of driving.
    /// Returns nil when there is not enough distance / energy to be reliable.
    public func whPerKm(currentDistanceKm: Double) -> Double? {
        guard currentDistanceKm > 0.0, samples.count >= 2 else { return nil }
        let target = currentDistanceKm - windowKm
        var anchor: EnergyRangeSample? = nil
        for s in samples where s.distanceKm <= target { anchor = s }
        if anchor == nil, let first = samples.first, first.distanceKm < currentDistanceKm {
            anchor = first
        }
        guard let a = anchor else { return nil }
        let driven = currentDistanceKm - a.distanceKm
        let usedWh = cumulativeWh - a.cumulativeWh
        guard driven >= 0.2, usedWh > 0.0 else { return nil }
        let rate = usedWh / driven
        guard rate.isFinite, rate > 0.0 else { return nil }
        return min(max(rate, 20.0), 800.0) // plausible e-bike range: 20~800 Wh/km
    }

    /// Remaining usable pack energy in Wh from a measured SOC percentage.
    public static func remainingWh(percent: Int, nominalVoltage: Int?, capacityAh: Double) -> Double? {
        guard percent > 0, let v = nominalVoltage, v >= 24 else { return nil }
        let cap = min(max(capacityAh, 5.0), 300.0)
        return Double(percent) / 100.0 * Double(v) * cap
    }

    /// Remaining range (km) from remaining energy and the measured energy rate.
    public static func rangeKm(remainingWh: Double, whPerKm: Double) -> Double? {
        guard whPerKm > 0.0, remainingWh > 0.0 else { return nil }
        let km = remainingWh / whPerKm
        guard km.isFinite, km > 0.0 else { return nil }
        return min(max(km, 0.0), 2000.0)
    }

    public mutating func reset() {
        samples.removeAll()
        cumulativeWh = 0.0
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

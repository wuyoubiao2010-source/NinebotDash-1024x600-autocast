// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

package com.zyfzsi.ninebotdash.core.battery

import java.util.Locale

/** Active resolved source supplying the dashboard's vehicle battery readout. */
enum class BatterySourceKind(val rawValue: String, val shortTag: String) {
    NONE("none", "电量"),
    DEMO("demo", "电量"),
    VEHICLE_BLE("vehicle_ble", "电量"),
    SMART_BMS("smart_bms", "BMS"),
    XIAOHA_BLE("xiaoha_ble", "小哈"),
    VOLTAGE_ESTIMATED("voltage_estimated", "估算");

    companion object {
        fun fromRaw(raw: String?): BatterySourceKind =
            entries.firstOrNull { it.rawValue == raw } ?: NONE
    }
}

/** Nominal voltage platform selection for voltage-based SOC simulation. */
enum class BatteryVoltagePlatform(val rawValue: String, val displayName: String, val fixedNominalVoltage: Int?) {
    AUTO_48_OR_72("auto_48_72", "自动判断 (48V / 60V / 72V)", null),
    V48("48v", "48V", 48),
    V60("60v", "60V", 60),
    V72("72v", "72V", 72);

    companion object {
        fun fromRaw(raw: String?): BatteryVoltagePlatform =
            entries.firstOrNull { it.rawValue == raw } ?: AUTO_48_OR_72
    }
}

/** Battery chemistry curve used when simulating SOC from live voltage + Ah capacity. */
enum class BatteryChemistry(val rawValue: String, val displayName: String) {
    TERNARY_LITHIUM("ncm", "三元锂 (NCM)"),
    LFP("lfp", "磷酸铁锂 (LFP)"),
    LEAD_ACID("lead_acid", "铅酸电池");

    companion object {
        fun fromRaw(raw: String?): BatteryChemistry =
            entries.firstOrNull { it.rawValue == raw } ?: TERNARY_LITHIUM
    }
}

/** Persisted user settings for abstracted battery telemetry. */
data class BatterySettingsConfig(
    val xiaohaEnabled: Boolean = false,
    val xiaohaBoundPrefix: String? = null,
    val xiaohaBoundDeviceID: String? = null,
    val xiaohaScanIntervalSec: Double = 20.0,
    val voltagePlatform: BatteryVoltagePlatform = BatteryVoltagePlatform.AUTO_48_OR_72,
    val batteryChemistry: BatteryChemistry = BatteryChemistry.TERNARY_LITHIUM,
    val batteryCapacityAh: Double = 32.0,
    val forceVoltageSimulation: Boolean = false,
    val preferIntegratedSOC: Boolean = false,
    /** V1.9.7: theoretical range rate. When off, fixed 2.0 km per 1%; when on, use [rangeKmPerPercent]. */
    val customRangeRateEnabled: Boolean = false,
    val rangeKmPerPercent: Double = DEFAULT_RANGE_KM_PER_PERCENT,
    /** V1.9.11: dynamic vs theoretical range mode (mutually exclusive). */
    val dynamicRangeEnabled: Boolean = false
) {
    val effectiveRangeKmPerPercent: Double
        get() = if (customRangeRateEnabled) rangeKmPerPercent else DEFAULT_RANGE_KM_PER_PERCENT

    /** Screen label for the range field reflecting the active mode. */
    val rangeModeLabel: String
        get() = if (dynamicRangeEnabled) "动态续航" else "理论续航"

    fun normalized(): BatterySettingsConfig = copy(
        xiaohaBoundPrefix = xiaohaBoundPrefix?.trim()?.uppercase()?.takeIf { it.isNotEmpty() },
        xiaohaBoundDeviceID = xiaohaBoundDeviceID?.trim()?.takeIf { it.isNotEmpty() },
        xiaohaScanIntervalSec = xiaohaScanIntervalSec.coerceIn(15.0, 60.0),
        batteryCapacityAh = batteryCapacityAh.coerceIn(5.0, 300.0),
        rangeKmPerPercent = rangeKmPerPercent.coerceIn(0.1, 20.0)
    )

    companion object {
        const val DEFAULT_RANGE_KM_PER_PERCENT: Double = 2.0
        val DEFAULT = BatterySettingsConfig()
    }
}

/** Parsed Xiaoha lithium battery BLE broadcast sample (e.g. `HBB1000000001SOC046`). */
data class XiaohaBatteryReading(
    val percent: Int,
    val devicePrefix: String,
    val rawName: String,
    val deviceID: String,
    val rssi: Int,
    val advertisedServiceUUIDs: List<String> = emptyList(),
    val observedAtMs: Long = System.currentTimeMillis(),
    val observedUptimeSec: Double = System.nanoTime() / 1_000_000_000.0
)

/** Unified battery telemetry output consumed by `TelemetrySnapshot`, UI status cards, and HTTP preview. */
data class ResolvedBatteryState(
    val percent: Int? = null,
    val voltageVolts: Double? = null,
    val sourceKind: BatterySourceKind = BatterySourceKind.NONE,
    val nominalVoltage: Int? = null,
    val isEstimated: Boolean = false,
    val alwaysShowVoltage: Boolean = false,
    val xiaohaDeviceName: String? = null,
    val xiaohaAgeSec: Double? = null,
    val bmsDeviceName: String? = null,
    val bmsProtocolLabel: String? = null,
    val bmsCurrentAmps: Double? = null,
    val bmsDeltaCellMv: Int? = null
) {
    val hasAnyData: Boolean get() = percent != null || voltageVolts != null

    /** V1.9.7: estimated range from a real battery pack SOC. Rate is configurable
     * (default 2.0 km per 1%). Only BMS / Xiaoha sources feed the estimate; factory
     * BLE register range is kept as fallback, voltage-estimated SOC is excluded. */
    fun estimatedRangeKm(kmPerPercent: Double): Double? =
        if ((sourceKind == BatterySourceKind.SMART_BMS ||
             sourceKind == BatterySourceKind.XIAOHA_BLE) &&
            percent != null && percent!! > 0)
            percent!! * kmPerPercent
        else
            null

    /** Convenience using the default rate (2.0 km per 1%). */
    val estimatedRangeKm: Double?
        get() = estimatedRangeKm(DEFAULT_KM_PER_BATTERY_PERCENT)

    companion object {
        const val DEFAULT_KM_PER_BATTERY_PERCENT: Double = BatterySettingsConfig.DEFAULT_RANGE_KM_PER_PERCENT
    }

    val summaryText: String
        get() {
            val pctPart = percent?.let { if (isEstimated) "~$it%" else "$it%" }
            val voltPart = voltageVolts?.let { String.format(Locale.US, "%.1fV", it) }
            return when (sourceKind) {
                BatterySourceKind.NONE -> "无电量（未连接蓝牙）"
                BatterySourceKind.DEMO -> when {
                    voltPart != null && pctPart != null -> "模拟 $pctPart ($voltPart)"
                    else -> "模拟 ${pctPart ?: "--"}"
                }
                BatterySourceKind.SMART_BMS -> {
                    val prefix = if (isEstimated) "BMS 估算" else "BMS"
                    when {
                        voltPart != null && pctPart != null -> "$prefix $pctPart | 电压 $voltPart"
                        pctPart != null -> "$prefix $pctPart"
                        voltPart != null -> "BMS 电压 $voltPart"
                        else -> "BMS --"
                    }
                }
                BatterySourceKind.XIAOHA_BLE -> when {
                    voltPart != null && pctPart != null -> "小哈 $pctPart | 电压 $voltPart"
                    else -> "小哈 ${pctPart ?: "--"}"
                }
                BatterySourceKind.VEHICLE_BLE -> when {
                    voltPart != null && pctPart != null -> "电量 $pctPart | 电压 $voltPart"
                    else -> "电量 ${pctPart ?: "--"}"
                }
                BatterySourceKind.VOLTAGE_ESTIMATED -> {
                    val nomTag = nominalVoltage?.let { "${it}V" } ?: ""
                    when {
                        voltPart != null && pctPart != null ->
                            if (nomTag.isEmpty()) "电压 $voltPart | 估算 $pctPart"
                            else "电压 $voltPart ($nomTag) | 估算 $pctPart"
                        voltPart != null -> "电压 $voltPart"
                        else -> "无电量"
                    }
                }
            }
        }
}

/** V1.9.11 dynamic-range sampling estimator. Mirrors the Swift implementation. */
data class DynamicRangeSample(val distanceKm: Double, val percent: Double) {
    init {
        require(distanceKm >= 0.0) { "distanceKm must be >= 0" }
    }
}

class DynamicRangeEstimator(
    var windowKm: Double = 2.0,
    val maxSamples: Int = 512
) {
    private val samples = ArrayDeque<DynamicRangeSample>()

    init {
        require(windowKm in 0.2..20.0) { "windowKm must be in 0.2..20" }
        require(maxSamples >= 16) { "maxSamples must be >= 16" }
    }

    /** Records a (distance, SOC) sample. Returns false when ignored. */
    fun record(distanceKm: Double, percent: Double): Boolean {
        if (distanceKm < 0.0 || percent <= 0.0 || percent > 100.0) return false
        val last = samples.lastOrNull()
        if (last != null) {
            if (distanceKm < last.distanceKm - 0.5) {
                samples.clear()
            } else if (kotlin.math.abs(distanceKm - last.distanceKm) < 0.01 &&
                kotlin.math.abs(percent - last.percent) < 0.01
            ) {
                return false
            }
        }
        samples.addLast(DynamicRangeSample(distanceKm, percent))
        while (samples.size > maxSamples) samples.removeFirst()
        return true
    }

    /** Coefficient in km per 1% SOC from the most recent [windowKm] of driving. */
    fun kmPerPercent(currentDistanceKm: Double, currentPercent: Double): Double? {
        if (currentPercent <= 0.0 || samples.size < 2) return null
        val target = currentDistanceKm - windowKm
        var anchor: DynamicRangeSample? = null
        for (s in samples) if (s.distanceKm <= target) anchor = s
        if (anchor == null) {
            val first = samples.firstOrNull()
            if (first != null && first.distanceKm < currentDistanceKm) anchor = first
        }
        val a = anchor ?: return null
        val driven = currentDistanceKm - a.distanceKm
        val consumed = a.percent - currentPercent
        if (driven < 0.2 || consumed < 0.2) return null
        val rate = driven / consumed
        if (!rate.isFinite() || rate <= 0.0) return null
        return rate.coerceIn(0.1, 20.0)
    }

    fun reset() { samples.clear() }
}

/** V1.9.13: one (odometer km, cumulative Wh) energy sample. */
data class EnergyRangeSample(val distanceKm: Double, val cumulativeWh: Double) {
    init {
        require(distanceKm >= 0.0) { "distanceKm must be >= 0" }
    }
}

/**
 * V1.9.13: precise dynamic range from REAL motor power instead of inferring
 * consumption from a distance / SOC-percent ratio. Mirrors the Swift implementation.
 *
 * 1. Integrate live power over time: Wh += P * dt / 3600 (discharge / 0.94, regen * 0.80).
 * 2. Record (odometer km, cumulative Wh) samples in a rolling window (default 2 km).
 * 3. Energy rate = dWh / dkm over the window (Wh per km).
 * 4. Remaining Wh = SOC% * nominalVoltage * capacityAh.
 * 5. Remaining km = remaining Wh / energy rate.
 */
class EnergyRangeEstimator(
    var windowKm: Double = 2.0,
    val maxSamples: Int = 512
) {
    private val samples = ArrayDeque<EnergyRangeSample>()
    var cumulativeWh: Double = 0.0
        private set

    companion object {
        const val DISCHARGE_EFFICIENCY: Double = 0.94
        const val REGEN_EFFICIENCY: Double = 0.80

        /** Remaining usable pack energy in Wh from a measured SOC percentage. */
        fun remainingWh(percent: Int, nominalVoltage: Int?, capacityAh: Double): Double? {
            if (percent <= 0 || nominalVoltage == null || nominalVoltage < 24) return null
            val cap = capacityAh.coerceIn(5.0, 300.0)
            return percent / 100.0 * nominalVoltage * cap
        }

        /** Remaining range (km) from remaining energy and measured energy rate. */
        fun rangeKm(remainingWh: Double, whPerKm: Double): Double? {
            if (whPerKm <= 0.0 || remainingWh <= 0.0) return null
            val km = remainingWh / whPerKm
            if (!km.isFinite() || km <= 0.0) return null
            return km.coerceIn(0.0, 2000.0)
        }
    }

    init {
        require(windowKm in 0.2..20.0) { "windowKm must be in 0.2..20" }
        require(maxSamples >= 16) { "maxSamples must be >= 16" }
    }

    /** Integrate a real power reading over [dtSeconds]. */
    fun integrate(powerWatts: Double?, dtSeconds: Double): Boolean {
        if (powerWatts == null || dtSeconds <= 0.0 || dtSeconds > 30.0 || !powerWatts.isFinite()) return false
        val effective = if (powerWatts >= 0) powerWatts / DISCHARGE_EFFICIENCY
                        else powerWatts * REGEN_EFFICIENCY
        cumulativeWh = maxOf(0.0, cumulativeWh + effective * dtSeconds / 3600.0)
        return true
    }

    /** Record an odometer anchor. A mileage rollback clears the window. */
    fun record(distanceKm: Double): Boolean {
        if (distanceKm < 0.0) return false
        val last = samples.lastOrNull()
        if (last != null) {
            if (distanceKm < last.distanceKm - 0.5) {
                reset()
            } else if (kotlin.math.abs(distanceKm - last.distanceKm) < 0.01) {
                return false
            }
        }
        samples.addLast(EnergyRangeSample(distanceKm, cumulativeWh))
        while (samples.size > maxSamples) samples.removeFirst()
        return true
    }

    /** Real energy rate (Wh per km) over the most recent [windowKm]. */
    fun whPerKm(currentDistanceKm: Double): Double? {
        if (currentDistanceKm <= 0.0 || samples.size < 2) return null
        val target = currentDistanceKm - windowKm
        var anchor: EnergyRangeSample? = null
        for (s in samples) if (s.distanceKm <= target) anchor = s
        if (anchor == null) {
            val first = samples.firstOrNull()
            if (first != null && first.distanceKm < currentDistanceKm) anchor = first
        }
        val a = anchor ?: return null
        val driven = currentDistanceKm - a.distanceKm
        val usedWh = cumulativeWh - a.cumulativeWh
        if (driven < 0.2 || usedWh <= 0.0) return null
        val rate = usedWh / driven
        if (!rate.isFinite() || rate <= 0.0) return null
        return rate.coerceIn(20.0, 800.0)
    }

    fun reset() {
        samples.clear()
        cumulativeWh = 0.0
    }
}

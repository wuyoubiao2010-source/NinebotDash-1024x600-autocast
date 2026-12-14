// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

package com.zyfzsi.ninebotdash.core.bms

import java.util.Locale

import com.zyfzsi.ninebotdash.core.ble.BLEDiscoveredDevice
import kotlin.math.roundToInt

/**
 * Strictly read-only BLE driver for BYD (比亚迪) two-wheeler lithium battery Bluetooth BMS modules
 * whose advertised name starts with `FD` (e.g. `FDA90705`). Exact 1:1 Kotlin port of Swift
 * `BYDBMSDriver.swift`. Protocol reverse engineered from the "亚迪智电" WeChat mini-program and
 * validated with Python (Bleak) + Web BLE in the open-source `yu1745/ble-battery` project.
 *
 * - Nordic UART Service `6E400001-B5A3-F393-E0A9-E50E24DCCA9E`, Write `6E400002`, Notify `6E400003`.
 * - Commands and responses are ASCII hex TEXT. Command: "F403" + addr(4) + byteCount(2) + crc(4),
 *   e.g. "F40310003C9445". CRC = byte-swapped Modbus CRC-16 over raw [F4,03,hi,lo,count].
 * - Response: "F403" + byteCount(2) + data(2*n) + crc(4); CRC covers all bytes including F403.
 * - One cycle reads 124 bytes from 0x1000 in blocks (60/60/4 with 32/20/12/4 fallback).
 * - Single request in flight; response placed at its command's absolute offset with a byte mask,
 *   robust against retries / out-of-order / device chunk-size differences.
 */
class BYDBMSDriver : BMSDriver {
    companion object {
        const val SERVICE_UUID = "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"
        const val WRITE_UUID = "6E400002-B5A3-F393-E0A9-E50E24DCCA9E"
        const val NOTIFY_UUID = "6E400003-B5A3-F393-E0A9-E50E24DCCA9E"

        val BLE_PROFILE = BMSBLEProfile(
            preferredServiceUUIDs = listOf(SERVICE_UUID),
            fallbackServiceUUIDs = emptyList(),
            preferredNotifyUUIDs = listOf(NOTIFY_UUID),
            preferredWriteUUIDs = listOf(WRITE_UUID),
            nameHintPrefixes = listOf("FD"),
            manufacturerIds = emptyList(),
            skipMtuRequest = true,
            allowAnyNotifyCharacteristicFallback = true
        )

        const val REGISTER_BASE_ADDRESS = 0x1000
        const val TOTAL_REGISTER_BYTES = 124
        val CHUNK_SIZES = listOf(60, 32, 20, 12, 4)
        const val REQUEST_TIMEOUT_SEC = 1.5
        const val PROTOCOL_LABEL = "比亚迪两轮锂电 (FD/F403)"

        /** CRC-16/Modbus rendered byte-swapped as 4 uppercase hex chars (matches the device). */
        fun crc16Hex(bytes: ByteArray): String {
            val crc = BMSChecksum.crc16Modbus(bytes, 0, bytes.size)
            val swapped = ((crc and 0xFF) shl 8) or ((crc ushr 8) and 0xFF)
            return String.format(Locale.US, "%04X", swapped)
        }

        /** Builds a strictly read-only ASCII-hex F403 register read command. */
        fun makeReadCommand(address: Int, byteCount: Int): ByteArray {
            val bc = byteCount.coerceIn(0, 255)
            val payload = byteArrayOf(
                0xF4.toByte(), 0x03.toByte(),
                ((address ushr 8) and 0xFF).toByte(),
                (address and 0xFF).toByte(),
                bc.toByte()
            )
            val cmd = "F403" + String.format(Locale.US, "%04X", address and 0xFFFF) +
                String.format(Locale.US, "%02X", bc) + crc16Hex(payload)
            return cmd.toByteArray(Charsets.UTF_8)
        }

        private fun hexValue(s: String, offset: Int): Int? =
            s.substring(offset, offset + 2).toIntOrNull(16)

        fun hexToBytes(s: String): ByteArray? {
            if (s.length % 2 != 0) return null
            val out = ByteArray(s.length / 2)
            var i = 0
            while (i < s.length) {
                out[i / 2] = (s.substring(i, i + 2).toIntOrNull(16) ?: return null).toByte()
                i += 2
            }
            return out
        }

        /** Byte-exact read-only whitelist: only F403 commands our builder could produce. */
        fun isPermittedReadOnlyCommand(data: ByteArray): Boolean {
            val text = String(data, Charsets.UTF_8)
            if (text.length != 14 || !text.startsWith("F403")) return false
            val hi = hexValue(text, 4) ?: return false
            val lo = hexValue(text, 6) ?: return false
            val count = hexValue(text, 8) ?: return false
            if (count <= 0) return false
            val addr = (hi shl 8) or lo
            return makeReadCommand(addr, count).contentEquals(data)
        }

        /** Parses a complete ASCII-hex F403 response; CRC covers the whole frame including F403. */
        fun parseResponseFrame(frame: String): ByteArray? {
            if (frame.length < 10 || !frame.startsWith("F403")) return null
            val byteCount = hexValue(frame, 4) ?: return null
            if (frame.length != 10 + byteCount * 2) return null
            val body = hexToBytes(frame.substring(0, frame.length - 4)) ?: return null
            if (crc16Hex(body) != frame.takeLast(4)) return null
            return hexToBytes(frame.substring(6, frame.length - 4))
        }

        /** Decodes the full 124-byte register dump; returns null when no plausible electrical data. */
        fun decodeRegisters(
            raw: ByteArray,
            nowWallMs: Long,
            uptimeSec: Double
        ): BMSTelemetry? {
            if (raw.size < TOTAL_REGISTER_BYTES) return null
            val u16 = { o: Int -> BMSChecksum.readUInt16LE(raw, o) }
            val i16 = { o: Int -> BMSChecksum.readInt16LE(raw, o) }
            val u32 = { o: Int -> BMSChecksum.readUInt32LE(raw, o).toDouble() }

            val voltage = u16(20) / 100.0
            val current = i16(26) / 100.0
            val socRaw = u16(48) / 10.0
            val capRemain = u32(52) / 1000.0
            val capFull = u32(56) / 1000.0
            val cycles = u16(60)
            val cellCount = raw[63].toInt() and 0xFF
            val deltaMv = u16(40)

            var soc = socRaw
            if (socRaw == 0.0 && capFull > 0) soc = capRemain / capFull * 100.0

            val validVoltage = if (voltage in 20.0..150.0) voltage else null
            val validCurrent = if (current in -600.0..600.0) current else null

            val cells = ArrayList<Double>()
            if (cellCount in 1..15) {
                for (i in 0 until cellCount) {
                    val mv = u16(68 + 2 * i)
                    if (mv in 500..5500) cells.add(mv / 1000.0)
                }
            }
            val temps = ArrayList<Double>()
            for (q in 0 until 4) {
                val t = i16(116 + 2 * q) / 10.0
                if (t <= -100 || t >= 100) continue
                if (q >= 2 && t == 0.0) continue
                temps.add(t)
            }
            val mosRaw = i16(32) / 10.0
            val validMos = if (mosRaw in -40.0..125.0) mosRaw else null

            if (validVoltage == null && soc <= 0) return null

            val base = BMSTelemetry(
                socPercent = if (soc > 0) soc.roundToInt().coerceIn(0, 100) else null,
                packVoltageVolts = validVoltage,
                currentAmps = validCurrent,
                remainingCapacityAh = if (capRemain > 0 && capRemain < 1000) capRemain else null,
                designCapacityAh = if (capFull > 0 && capFull < 1000) capFull else null,
                cycleCount = if (cycles > 0 && cycles < 65535) cycles else null,
                cellCount = if (cellCount in 1..15) cellCount else null,
                cellVoltagesVolts = cells,
                deltaCellMillivolts = if (deltaMv > 0 && deltaMv < 5000) deltaMv else null,
                temperaturesC = temps,
                mosfetTempC = validMos,
                detectedKind = BMSKind.BYD,
                detectedProtocolLabel = PROTOCOL_LABEL,
                deviceModel = "比亚迪两轮锂电",
                lastUpdatedMs = nowWallMs,
                lastUpdatedUptimeSec = uptimeSec
            )
            return base.withRefreshedDerivedMetrics()
        }
    }

    override val kind: BMSKind = BMSKind.BYD
    override val bleProfile: BMSBLEProfile = BLE_PROFILE

    private val asciiBuffer = StringBuilder()
    private var registerBytes = ByteArray(TOTAL_REGISTER_BYTES)
    private var receivedMask = BooleanArray(TOTAL_REGISTER_BYTES)
    private var receivedCount = 0
    private var chunkSizeIndex = 0
    private var blockIndex = 0
    private var pendingAddress = REGISTER_BASE_ADDRESS
    private var awaitingResponse = false
    private var awaitSinceUptimeSec: Double? = null
    private var roundCompleteUptimeSec: Double? = null
    private var hasValidReading = false

    init { reset() }

    override fun reset() {
        asciiBuffer.setLength(0)
        clearRound()
        chunkSizeIndex = 0
        blockIndex = 0
        hasValidReading = false
    }

    private fun clearRound() {
        registerBytes = ByteArray(TOTAL_REGISTER_BYTES)
        receivedMask = BooleanArray(TOTAL_REGISTER_BYTES)
        receivedCount = 0
        pendingAddress = REGISTER_BASE_ADDRESS
        roundCompleteUptimeSec = null
    }

    override fun matchConfidence(device: BLEDiscoveredDevice): Int {
        val name = device.name.trim().uppercase()
        if (!name.startsWith("FD")) return 0
        var score = 95
        if (device.advertisedServiceUUIDs.any { BMSChecksum.uuidMatches(it, SERVICE_UUID) }) score += 5
        return score
    }

    private val currentChunkSize: Int get() = CHUNK_SIZES[chunkSizeIndex]

    private fun prepareCommandForBlock(block: Int): ByteArray {
        val offset = block * currentChunkSize
        val remaining = TOTAL_REGISTER_BYTES - offset
        val count = maxOf(0, minOf(currentChunkSize, remaining))
        pendingAddress = (REGISTER_BASE_ADDRESS + offset) and 0xFFFF
        return makeReadCommand(pendingAddress, count)
    }

    override fun initialHandshakeFrames(): List<ByteArray> {
        reset()
        awaitingResponse = true
        awaitSinceUptimeSec = null
        return listOf(prepareCommandForBlock(0))
    }

    override fun nextPollFrames(
        uptimeSec: Double,
        connectedAtUptimeSec: Double,
        lastValidFrameUptimeSec: Double?,
        lastPollUptimeSec: Double?,
        pollIntervalSec: Double
    ): List<ByteArray> {
        if (awaitingResponse) {
            if (awaitSinceUptimeSec == null) awaitSinceUptimeSec = uptimeSec
            if (uptimeSec - awaitSinceUptimeSec!! < REQUEST_TIMEOUT_SEC) return emptyList()
            if (receivedCount == 0 && !hasValidReading && chunkSizeIndex < CHUNK_SIZES.size - 1) {
                chunkSizeIndex++
                blockIndex = 0
                asciiBuffer.setLength(0)
            }
            awaitSinceUptimeSec = uptimeSec
            return listOf(prepareCommandForBlock(blockIndex))
        }

        if (receivedCount >= TOTAL_REGISTER_BYTES) {
            val completeAt = roundCompleteUptimeSec ?: connectedAtUptimeSec
            if (uptimeSec - completeAt < pollIntervalSec) return emptyList()
            clearRound()
            blockIndex = 0
        }
        awaitingResponse = true
        awaitSinceUptimeSec = uptimeSec
        return listOf(prepareCommandForBlock(blockIndex))
    }

    override fun ingestNotification(
        chunk: ByteArray,
        telemetry: BMSTelemetry,
        nowWallMs: Long,
        uptimeSec: Double
    ): Pair<BMSTelemetry, BMSDecodeResult> {
        var result = BMSDecodeResult()
        if (chunk.isEmpty()) return telemetry to result
        asciiBuffer.append(String(chunk, Charsets.US_ASCII))
        if (asciiBuffer.length > 4096) {
            asciiBuffer.delete(0, asciiBuffer.length - 512)
            result = result.copy(droppedBytes = result.droppedBytes + 4096 - 512)
        }

        var outTelemetry = telemetry
        while (true) {
            val idx = asciiBuffer.indexOf("F403")
            if (idx < 0) {
                if (asciiBuffer.length > 3) asciiBuffer.delete(0, asciiBuffer.length - 3)
                break
            }
            if (idx > 0) {
                asciiBuffer.delete(0, idx)
                result = result.copy(droppedBytes = result.droppedBytes + idx)
            }
            if (asciiBuffer.length < 6) break
            val byteCount = hexValue(asciiBuffer.substring(4, 6), 0)
            if (byteCount == null || byteCount <= 0) {
                asciiBuffer.delete(0, 4)
                result = result.copy(droppedBytes = result.droppedBytes + 4)
                continue
            }
            val totalLen = 10 + byteCount * 2
            if (asciiBuffer.length < totalLen) break

            val frameText = asciiBuffer.substring(0, totalLen)
            asciiBuffer.delete(0, totalLen)
            val payload = parseResponseFrame(frameText)
            if (payload == null) {
                result = result.copy(droppedBytes = result.droppedBytes + 4)
                continue
            }

            result = result.copy(validFrames = result.validFrames + 1)
            awaitingResponse = false
            awaitSinceUptimeSec = null

            val offset = pendingAddress - REGISTER_BASE_ADDRESS
            if (offset < 0 || offset + payload.size > TOTAL_REGISTER_BYTES) {
                result = result.copy(diagnosticMessage = "比亚迪响应块超出寄存器范围，已丢弃")
                continue
            }
            for ((i, byte) in payload.withIndex()) {
                val pos = offset + i
                if (!receivedMask[pos]) {
                    receivedMask[pos] = true
                    receivedCount++
                }
                registerBytes[pos] = byte
            }

            if (receivedCount >= TOTAL_REGISTER_BYTES) {
                val dump = registerBytes.copyOf()
                clearRound()
                blockIndex = 0
                roundCompleteUptimeSec = uptimeSec
                val decoded = decodeRegisters(dump, nowWallMs, uptimeSec)
                if (decoded != null) {
                    hasValidReading = true
                    outTelemetry = decoded
                    result = result.copy(
                        telemetryUpdated = true,
                        detectedKind = BMSKind.BYD,
                        protocolLabel = PROTOCOL_LABEL
                    )
                } else {
                    result = result.copy(diagnosticMessage = "比亚迪寄存器数据无有效电量读数，已忽略该帧")
                }
            } else {
                blockIndex++
            }
        }
        return outTelemetry to result
    }
}

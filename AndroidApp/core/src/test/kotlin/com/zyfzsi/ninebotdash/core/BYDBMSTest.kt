// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

package com.zyfzsi.ninebotdash.core

import java.util.Locale

import com.zyfzsi.ninebotdash.core.ble.BLEDiscoveredDevice
import com.zyfzsi.ninebotdash.core.bms.BMSDecodeResult
import com.zyfzsi.ninebotdash.core.bms.BYDBMSDriver
import com.zyfzsi.ninebotdash.core.bms.BMSTelemetry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Tests for the BYD (比亚迪) two-wheeler lithium battery driver (1:1 port of Swift BYDBMSTests). */
class BYDBMSTest {

    private fun putU16(b: ByteArray, off: Int, v: Int) {
        b[off] = (v and 0xFF).toByte(); b[off + 1] = ((v ushr 8) and 0xFF).toByte()
    }
    private fun putI16(b: ByteArray, off: Int, v: Int) = putU16(b, off, v and 0xFFFF)
    private fun putU32(b: ByteArray, off: Int, v: Long) {
        for (k in 0..3) b[off + k] = ((v ushr (8 * k)) and 0xFF).toByte()
    }

    private fun makeRegisters(): ByteArray {
        val b = ByteArray(BYDBMSDriver.TOTAL_REGISTER_BYTES)
        putU16(b, 20, 5110); putI16(b, 24, -16); putI16(b, 26, -1500)
        putU16(b, 48, 1000); putU32(b, 52, 20_000); putU32(b, 56, 24_000)
        putU16(b, 60, 7); b[63] = 15
        for (i in 0 until 15) putU16(b, 68 + 2 * i, 3405)
        putI16(b, 116, 241); putI16(b, 32, 260)
        return b
    }

    private fun canonicalResponse(payload: ByteArray): String {
        val body = "F403" + String.format(Locale.US, "%02X", payload.size) +
            payload.joinToString("") { String.format(Locale.US, "%02X", it) }
        return body + BYDBMSDriver.crc16Hex(BYDBMSDriver.hexToBytes(body)!!)
    }

    private fun commandAddrAndCount(cmd: ByteArray): Pair<Int, Int> {
        val t = String(cmd, Charsets.UTF_8)
        val hi = t.substring(4, 6).toInt(16)
        val lo = t.substring(6, 8).toInt(16)
        return ((hi shl 8) or lo) to t.substring(8, 10).toInt(16)
    }

    @Test
    fun commandVectorsAndWhitelist() {
        assertEquals("F40310003C9445", String(BYDBMSDriver.makeReadCommand(0x1000, 60), Charsets.UTF_8))
        assertEquals("F403103C3C8545", String(BYDBMSDriver.makeReadCommand(0x103C, 60), Charsets.UTF_8))
        assertTrue(BYDBMSDriver.isPermittedReadOnlyCommand(BYDBMSDriver.makeReadCommand(0x1000, 60)))
        assertFalse(BYDBMSDriver.isPermittedReadOnlyCommand("F40310003C0000".toByteArray()))
        assertFalse(BYDBMSDriver.isPermittedReadOnlyCommand("F41010003C9445".toByteArray()))
    }

    @Test
    fun responseFrameFraming() {
        val payload = makeRegisters().copyOfRange(0, 60)
        assertEquals(payload.toList(), BYDBMSDriver.parseResponseFrame(canonicalResponse(payload))?.toList())
        val bad = canonicalResponse(ByteArray(4) { 0x11 }).toCharArray()
        bad[bad.lastIndex] = if (bad.last() == '0') '1' else '0'
        assertEquals(null, BYDBMSDriver.parseResponseFrame(String(bad)))
    }

    @Test
    fun decodeRegistersFullFields() {
        val t = BYDBMSDriver.decodeRegisters(makeRegisters(), 1000L, 10.0)
        assertNotNull(t)
        assertEquals(100, t!!.socPercent)
        assertEquals(51.1, t.packVoltageVolts!!, 0.01)
        assertEquals(-15.0, t.currentAmps!!, 0.01)
        assertEquals(24.0, t.designCapacityAh!!, 0.01)
        assertEquals(20.0, t.remainingCapacityAh!!, 0.01)
        assertEquals(7, t.cycleCount)
        assertEquals(15, t.cellCount)
        assertEquals(15, t.cellVoltagesVolts.size)
        assertEquals(3.405, t.cellVoltagesVolts.first(), 0.001)
        assertEquals(26.0, t.mosfetTempC!!, 0.01)
        assertEquals(24.1, t.temperaturesC.first(), 0.01)
        assertEquals(BYDBMSDriver.PROTOCOL_LABEL, t.detectedProtocolLabel)
    }

    @Test
    fun socFallbackFromCapacity() {
        val b = makeRegisters()
        putU16(b, 48, 0)
        val t = BYDBMSDriver.decodeRegisters(b, 1000L, 10.0)
        assertNotNull(t)
        assertEquals(83, t!!.socPercent)
    }

    @Test
    fun driverReassemblesBlocksIntoTelemetry() {
        val driver = BYDBMSDriver()
        val registers = makeRegisters()
        var telemetry = BMSTelemetry()
        var cmd = driver.initialHandshakeFrames()[0]
        assertEquals("F40310003C9445", String(cmd, Charsets.UTF_8))
        var served = 0
        var lastResult = BMSDecodeResult()
        while (served < BYDBMSDriver.TOTAL_REGISTER_BYTES) {
            val (addr, count) = commandAddrAndCount(cmd)
            val off = addr - BYDBMSDriver.REGISTER_BASE_ADDRESS
            val payload = registers.copyOfRange(off, off + count)
            val frame = canonicalResponse(payload).toByteArray(Charsets.UTF_8)
            val half = frame.size / 2
            driver.ingestNotification(frame.copyOfRange(0, half), telemetry, 1000L, 11.0).let { telemetry = it.first }
            val (nextT, res) = driver.ingestNotification(frame.copyOfRange(half, frame.size), telemetry, 1000L, 11.0)
            telemetry = nextT; lastResult = res
            assertTrue(res.validFrames > 0)
            served += count
            if (served < BYDBMSDriver.TOTAL_REGISTER_BYTES) {
                val next = driver.nextPollFrames(20.0, 0.0, 11.0, null, 3.0)
                assertEquals(1, next.size)
                cmd = next[0]
            }
        }
        assertTrue(lastResult.telemetryUpdated)
        assertEquals(100, telemetry.socPercent)
        assertEquals(51.1, telemetry.packVoltageVolts!!, 0.01)
        assertEquals(15, telemetry.cellVoltagesVolts.size)
    }

    @Test
    fun matchConfidenceByName() {
        assertTrue(BYDBMSDriver().matchConfidence(
            BLEDiscoveredDevice(id = "FD-A", name = "FDA90705", rssi = -50, advertisesNUS = false)) > 0)
        assertEquals(0, BYDBMSDriver().matchConfidence(
            BLEDiscoveredDevice(id = "X", name = "OTHER", rssi = -50, advertisesNUS = false)))
    }
}

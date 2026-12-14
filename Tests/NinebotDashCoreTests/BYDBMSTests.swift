// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).

#if canImport(XCTest)
import XCTest
@testable import NinebotDashCore

/// Tests for the BYD (比亚迪) two-wheeler lithium battery driver.
/// Protocol vectors are taken from the reverse-engineered "亚迪智电" implementation validated in
/// `yu1745/ble-battery` (Python Bleak + Web BLE real-device captures).
final class BYDBMSTests: XCTestCase {

    private static func putU16(_ b: inout [UInt8], _ off: Int, _ v: UInt16) {
        b[off] = UInt8(v & 0xFF); b[off + 1] = UInt8(v >> 8)
    }
    private static func putI16(_ b: inout [UInt8], _ off: Int, _ v: Int16) {
        putU16(&b, off, UInt16(bitPattern: v))
    }
    private static func putU32(_ b: inout [UInt8], _ off: Int, _ v: UInt32) {
        b[off] = UInt8(v & 0xFF); b[off + 1] = UInt8((v >> 8) & 0xFF)
        b[off + 2] = UInt8((v >> 16) & 0xFF); b[off + 3] = UInt8((v >> 24) & 0xFF)
    }

    /// Builds a 124-byte register dump with fully controlled fields matching BYD F403 map.
    private static func makeRegisters(
        voltageCentivolts: UInt16 = 5110,
        avgCurrentCentiA: Int16 = -16,
        currentCentiA: Int16 = -1500,
        socDeci: UInt16 = 1000,
        capRemainMah: UInt32 = 20_000,
        capFullMah: UInt32 = 24_000,
        cycles: UInt16 = 7,
        cellCount: Int = 15,
        cellMv: UInt16 = 3405,
        temp0DeciC: Int16 = 241
    ) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: BYDBMSDriver.totalRegisterBytes)
        putU16(&b, 20, voltageCentivolts)
        putI16(&b, 24, avgCurrentCentiA)
        putI16(&b, 26, currentCentiA)
        putU16(&b, 48, socDeci)
        putU32(&b, 52, capRemainMah)
        putU32(&b, 56, capFullMah)
        putU16(&b, 60, cycles)
        b[63] = UInt8(cellCount)
        for i in 0..<cellCount { putU16(&b, 68 + 2 * i, cellMv) }
        putI16(&b, 116, temp0DeciC)
        putI16(&b, 32, 260) // MOS temp 26.0C
        return b
    }

    /// Builds a canonical ASCII-hex F403 response frame: "F403" + byteCount(2) + data(2*n) + crc(4).
    /// Per the device protocol, CRC covers the entire frame bytes including the F403 prefix, and is
    /// rendered byte-swapped (matching BYDBMSDriver.crc16Hex).
    private static func makeCanonicalResponse(payload: [UInt8]) -> String {
        let countHex = String(format: "%02X", payload.count)
        let payloadHex = payload.map { String(format: "%02X", $0) }.joined()
        let body = "F403" + countHex + payloadHex
        let bodyBytes = BYDBMSDriver.hexToBytes(body)!
        return body + BYDBMSDriver.crc16Hex(bodyBytes)
    }

    // MARK: - Command generation

    func testMakeReadCommandMatchesKnownVector() {
        let cmd = BYDBMSDriver.makeReadCommand(address: 0x1000, byteCount: 60)
        XCTAssertEqual(String(bytes: cmd, encoding: .utf8), "F40310003C9445")
        let cmd2 = BYDBMSDriver.makeReadCommand(address: 0x103C, byteCount: 60)
        XCTAssertEqual(String(bytes: cmd2, encoding: .utf8), "F403103C3C8545")
    }

    func testReadOnlyWhitelist() {
        XCTAssertTrue(BYDBMSDriver.isPermittedReadOnlyCommand(
            BYDBMSDriver.makeReadCommand(address: 0x1000, byteCount: 60)))
        // Tampered CRC must be rejected.
        XCTAssertFalse(BYDBMSDriver.isPermittedReadOnlyCommand(Data("F40310003C0000".utf8)))
        // Write-like function code must never be treated as permitted.
        XCTAssertFalse(BYDBMSDriver.isPermittedReadOnlyCommand(Data("F41010003C9445".utf8)))
    }

    // MARK: - ASCII response framing

    func testParseResponseFrameValid() {
        let registers = Self.makeRegisters()
        let payload = Array(registers[0..<60])
        let canonical = Self.makeCanonicalResponse(payload: payload)
        XCTAssertEqual(BYDBMSDriver.parseResponseFrame(canonical), payload)
    }

    func testParseResponseFrameRejectsBadCRC() {
        var canonical = Array(Self.makeCanonicalResponse(payload: [UInt8](repeating: 0x11, count: 4)))
        let last = canonical.index(canonical.endIndex, offsetBy: -1)
        canonical[last] = canonical[last] == "0" ? "1" : "0"
        XCTAssertNil(BYDBMSDriver.parseResponseFrame(String(canonical)))
    }

    // MARK: - Register decoding

    func testDecodeRegistersFullFields() {
        let registers = Self.makeRegisters()
        var telemetry = BMSTelemetry()
        let ok = BYDBMSDriver.decodeRegisters(
            registers, into: &telemetry, now: Date(), uptime: 10)
        XCTAssertTrue(ok)
        XCTAssertEqual(telemetry.socPercent, 100)
        XCTAssertEqual(telemetry.packVoltageVolts ?? -1, 51.1, accuracy: 0.01)
        XCTAssertEqual(telemetry.currentAmps ?? -1, -15.0, accuracy: 0.01)
        XCTAssertEqual(telemetry.designCapacityAh ?? -1, 24.0, accuracy: 0.01)
        XCTAssertEqual(telemetry.remainingCapacityAh ?? -1, 20.0, accuracy: 0.01)
        XCTAssertEqual(telemetry.cycleCount, 7)
        XCTAssertEqual(telemetry.cellCount, 15)
        XCTAssertEqual(telemetry.cellVoltagesVolts.count, 15)
        XCTAssertEqual(telemetry.cellVoltagesVolts.first ?? -1, 3.405, accuracy: 0.001)
        XCTAssertEqual(telemetry.mosfetTempC ?? -1, 26.0, accuracy: 0.01)
        XCTAssertEqual(telemetry.temperaturesC.first ?? -1, 24.1, accuracy: 0.01)
        XCTAssertEqual(telemetry.detectedKind, .byd)
        XCTAssertEqual(telemetry.detectedProtocolLabel, BYDBMSDriver.protocolLabel)
        XCTAssertNotNil(telemetry.lastUpdatedAt)
    }

    func testDecodeSOCFallbackFromCapacity() {
        var registers = Self.makeRegisters()
        Self.putU16(&registers, 48, 0) // SOC register = 0
        var telemetry = BMSTelemetry()
        let ok = BYDBMSDriver.decodeRegisters(registers, into: &telemetry, now: Date(), uptime: 10)
        XCTAssertTrue(ok)
        // 20Ah / 24Ah * 100 = 83.3% -> rounds to 83
        XCTAssertEqual(telemetry.socPercent, 83)
    }

    func testDecodeRejectsEmptyFrame() {
        let empty = [UInt8](repeating: 0, count: BYDBMSDriver.totalRegisterBytes)
        var telemetry = BMSTelemetry()
        XCTAssertFalse(BYDBMSDriver.decodeRegisters(empty, into: &telemetry, now: Date(), uptime: 10))
    }

    // MARK: - End-to-end block reassembly via driver state machine

    /// Parses the address and byte count encoded in a command like "F40310003C9445".
    private static func commandAddrAndCount(_ cmd: Data) -> (UInt16, Int) {
        let t = String(bytes: cmd, encoding: .utf8)!
        let hi = Int(String(t.dropFirst(4).prefix(2)), radix: 16)!
        let lo = Int(String(t.dropFirst(6).prefix(2)), radix: 16)!
        let addr = UInt16(hi << 8 | lo)
        let count = Int(String(t.dropFirst(8).prefix(2)), radix: 16)!
        return (addr, count)
    }

    func testDriverReassemblesBlocksIntoTelemetry() {
        let driver = BYDBMSDriver()
        var telemetry = BMSTelemetry()
        let registers = Self.makeRegisters()

        // Simulate a full BLE session: for each command the driver issues, serve exactly the
        // register slice at that command's address, delivered in two halves to test ASCII buffering.
        var cmd = driver.initialHandshakeFrames()[0]
        XCTAssertEqual(String(bytes: cmd, encoding: .utf8), "F40310003C9445")
        var served = 0
        var lastResult = BMSDecodeResult()
        while served < BYDBMSDriver.totalRegisterBytes {
            let (addr, count) = Self.commandAddrAndCount(cmd)
            let off = Int(addr) - Int(BYDBMSDriver.registerBaseAddress)
            let payload = Array(registers[off..<(off + count)])
            let frameBytes = Array(Self.makeCanonicalResponse(payload: payload).utf8)
            let half = frameBytes.count / 2
            _ = driver.ingestNotification(Data(frameBytes[0..<half]), into: &telemetry, now: Date(), uptime: 11)
            lastResult = driver.ingestNotification(Data(frameBytes[half...]), into: &telemetry, now: Date(), uptime: 11)
            XCTAssertGreaterThan(lastResult.validFrames, 0)
            served += count
            if served < BYDBMSDriver.totalRegisterBytes {
                // Advance the driver to issue the next block command (past request timeout).
                let next = driver.nextPollFrames(
                    uptime: 20, connectedAtUptime: 0, lastValidFrameUptime: 11,
                    lastPollUptime: nil, pollIntervalSec: 3)
                XCTAssertEqual(next.count, 1)
                cmd = next[0]
            }
        }
        XCTAssertTrue(lastResult.telemetryUpdated, "final block should complete 124B dump")
        XCTAssertEqual(telemetry.socPercent, 100)
        XCTAssertEqual(telemetry.packVoltageVolts ?? -1, 51.1, accuracy: 0.01)
        XCTAssertEqual(telemetry.cellVoltagesVolts.count, 15)
    }

    // MARK: - Device name matching

    func testMatchConfidenceByName() {
        var device = BLEDiscoveredDevice(
            id: "FD-A", name: "FDA90705", rssi: -50, advertisesNUS: false, advertisedServiceUUIDs: [])
        XCTAssertGreaterThan(BYDBMSDriver().matchConfidence(for: device), 0)

        device = BLEDiscoveredDevice(
            id: "X", name: "OTHER", rssi: -50, advertisesNUS: false, advertisedServiceUUIDs: [])
        XCTAssertEqual(BYDBMSDriver().matchConfidence(for: device), 0)
    }
}
#endif

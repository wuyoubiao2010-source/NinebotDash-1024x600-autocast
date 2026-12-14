// Copyright (c) 2026 Fancy (zyfzsi) <https://github.com/zyfzsi/NinebotDash>
// SPDX-License-Identifier: GPL-3.0-only
// Licensed under the GNU General Public License v3.0 with additional terms under Section 7 (see NOTICE).
//
// Strictly read-only BLE driver for BYD (比亚迪) two-wheeler lithium battery Bluetooth BMS modules
// whose advertised name starts with `FD` (e.g. `FDA90705`). Protocol was reverse engineered from the
// "亚迪智电" WeChat mini-program and validated with Python (Bleak) + Web BLE in the open-source
// `yu1745/ble-battery` project. The mini-program's server-side device-association check is only for
// display; register reads via F403 need no authentication and are fully local.
//
// Protocol notes:
// - Nordic UART Service `6E400001-B5A3-F393-E0A9-E50E24DCCA9E`, Write `6E400002`, Notify `6E400003`.
// - Commands AND responses are ASCII hex TEXT (not raw binary). Command format:
//     "F403" + addrHi(2) + addrLo(2) + byteCount(2) + crc16ModbusLE(4)   e.g. "F40310003C9445"
//   CRC is computed over the raw bytes [F4,03,hi,lo,count] with Modbus poly 0xA001 (init 0xFFFF),
//   then emitted byte-swapped as 4 uppercase hex chars.
// - Response format: "F403" + byteCount(2) + data(2*byteCount hex) + crc16(4). CRC covers the raw
//   bytes of everything except the trailing 4 CRC hex chars. Responses may be split across several
//   BLE notifications, so ASCII characters are reassembled in a stream buffer before framing.
// - One read cycle fetches 124 bytes from 0x1000. Blocks: 60 + 60 + 4 (with 32/20/12/4 fallback).
// - Single request in flight; strictly read-only function code 0xF4/0x03 (read registers). Never
//   emits any write / calibration / unlock / reboot command.

import Foundation

public final class BYDBMSDriver: BMSDriver {
    // MARK: - Static protocol constants

    public static let serviceUUID = "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"
    public static let writeUUID = "6E400002-B5A3-F393-E0A9-E50E24DCCA9E"
    public static let notifyUUID = "6E400003-B5A3-F393-E0A9-E50E24DCCA9E"

    public static let bleProfileStatic = BMSBLEProfile(
        preferredServiceUUIDs: [serviceUUID],
        fallbackServiceUUIDs: [],
        preferredNotifyUUIDs: [notifyUUID],
        preferredWriteUUIDs: [writeUUID],
        nameHintPrefixes: ["FD"],
        manufacturerIDs: [],
        skipMtuRequest: true,
        allowAnyNotifyCharacteristicFallback: true
    )

    public static let registerBaseAddress: UInt16 = 0x1000
    public static let totalRegisterBytes = 124
    public static let chunkSizes: [Int] = [60, 32, 20, 12, 4]
    public static let requestTimeoutSec: TimeInterval = 1.5
    public static let protocolLabel = "比亚迪两轮锂电 (FD/F403)"

    // MARK: - Static helpers (also used by unit tests)

    /// CRC-16/Modbus rendered byte-swapped as 4 uppercase hex characters (matches the device).
    public static func crc16Hex(_ bytes: [UInt8]) -> String {
        let crc = BMSChecksum.crc16Modbus(bytes[...])
        let swapped = ((crc & 0xFF) << 8) | ((crc >> 8) & 0xFF)
        return String(format: "%04X", swapped)
    }

    /// Builds a strictly read-only ASCII-hex F403 register read command.
    public static func makeReadCommand(address: UInt16, byteCount: Int) -> Data {
        let bc = UInt8(clamping: byteCount)
        let payload: [UInt8] = [0xF4, 0x03, UInt8(address >> 8), UInt8(address & 0xFF), bc]
        let cmd = "F403" + String(format: "%04X", address) + String(format: "%02X", bc) + crc16Hex(payload)
        return Data(cmd.utf8)
    }

    /// Byte-exact read-only whitelist: only F403 commands our builder could produce are permitted.
    public static func isPermittedReadOnlyCommand(_ data: Data) -> Bool {
        guard let text = String(bytes: data, encoding: .utf8), text.count == 14, text.hasPrefix("F403") else {
            return false
        }
        guard let addrHi = hexValue(text, at: 4),
              let addrLo = hexValue(text, at: 6),
              let count = hexValue(text, at: 8),
              count > 0 else { return false }
        let addr = UInt16(addrHi << 8 | addrLo)
        return makeReadCommand(address: addr, byteCount: count) == data
    }

    private static func hexValue(_ s: String, at offset: Int) -> Int? {
        let a = s.index(s.startIndex, offsetBy: offset)
        let b = s.index(a, offsetBy: 2)
        return Int(String(s[a..<b]), radix: 16)
    }

    public static func hexToBytes(_ s: String) -> [UInt8]? {
        guard s.count % 2 == 0 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(s.count / 2)
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            guard let v = UInt8(String(s[i..<j]), radix: 16) else { return nil }
            out.append(v)
            i = j
        }
        return out
    }

    /// Parses a complete ASCII-hex F403 response frame and returns its payload bytes, or nil on any
    /// framing / CRC error. Response: "F403" + byteCount(2) + data(2*byteCount) + crc(4).
    public static func parseResponseFrame(_ frame: String) -> [UInt8]? {
        guard frame.count >= 10, frame.hasPrefix("F403") else { return nil }
        guard let byteCount = hexValue(frame, at: 4) else { return nil }
        guard frame.count == 10 + byteCount * 2 else { return nil }
        let bodyHex = String(frame.prefix(frame.count - 4))
        guard let body = hexToBytes(bodyHex) else { return nil }
        guard crc16Hex(body) == String(frame.suffix(4)) else { return nil }
        let payloadHex = String(frame.dropFirst(6).dropLast(4))
        return hexToBytes(payloadHex)
    }

    /// Decodes the full 124-byte register dump into normalized telemetry. Returns false when the
    /// payload carries no plausible electrical data (protects AutoDetect from false positives).
    @discardableResult
    public static func decodeRegisters(
        _ raw: [UInt8],
        into telemetry: inout BMSTelemetry,
        now: Date,
        uptime: TimeInterval
    ) -> Bool {
        guard raw.count >= totalRegisterBytes else { return false }

        let voltage = Double(BMSChecksum.readUInt16LE(raw, at: 20)) / 100.0
        let current = Double(BMSChecksum.readInt16LE(raw, at: 26)) / 100.0
        let socRaw = Double(BMSChecksum.readUInt16LE(raw, at: 48)) / 10.0
        let capRemain = Double(BMSChecksum.readUInt32LE(raw, at: 52)) / 1000.0
        let capFull = Double(BMSChecksum.readUInt32LE(raw, at: 56)) / 1000.0
        let cycles = Int(BMSChecksum.readUInt16LE(raw, at: 60))
        let cellCount = Int(raw[63])
        let deltaMv = Int(BMSChecksum.readUInt16LE(raw, at: 40))

        // SOC fallback: when the SOC register is 0 but capacity is known, derive from capacity ratio.
        var soc = socRaw
        if socRaw == 0, capFull > 0 {
            soc = capRemain / capFull * 100.0
        }

        let validVoltage: Double? = (20.0...150.0).contains(voltage) ? voltage : nil
        let validCurrent: Double? = (-600.0...600.0).contains(current) ? current : nil

        var cells: [Double] = []
        if (1...15).contains(cellCount) {
            for i in 0..<cellCount {
                let mv = Int(BMSChecksum.readUInt16LE(raw, at: 68 + 2 * i))
                if (500...5500).contains(mv) { cells.append(Double(mv) / 1000.0) }
            }
        }

        var temps: [Double] = []
        for q in 0..<4 {
            let t = Double(BMSChecksum.readInt16LE(raw, at: 116 + 2 * q)) / 10.0
            if t <= -100 || t >= 100 { continue }
            if q >= 2, t == 0 { continue }
            temps.append(t)
        }
        let mosRaw = Double(BMSChecksum.readInt16LE(raw, at: 32)) / 10.0
        let validMos: Double? = (-40.0...125.0).contains(mosRaw) ? mosRaw : nil

        // Require at least one plausible electrical reading before trusting the frame.
        guard validVoltage != nil || soc > 0 else { return false }

        telemetry.socPercent = soc > 0 ? min(max(Int(soc.rounded()), 0), 100) : nil
        telemetry.packVoltageVolts = validVoltage
        telemetry.currentAmps = validCurrent
        telemetry.dischargePowerWatts = nil
        telemetry.remainingCapacityAh = (capRemain > 0 && capRemain < 1000) ? capRemain : nil
        telemetry.designCapacityAh = (capFull > 0 && capFull < 1000) ? capFull : nil
        telemetry.cycleCount = (cycles > 0 && cycles < 65_535) ? cycles : nil
        telemetry.cellCount = (1...15).contains(cellCount) ? cellCount : nil
        telemetry.cellVoltagesVolts = cells
        telemetry.minCellVolts = nil
        telemetry.maxCellVolts = nil
        telemetry.deltaCellMillivolts = (deltaMv > 0 && deltaMv < 5000) ? deltaMv : nil
        telemetry.temperaturesC = temps
        telemetry.mosfetTempC = validMos
        telemetry.detectedKind = .byd
        telemetry.detectedProtocolLabel = Self.protocolLabel
        telemetry.deviceModel = "比亚迪两轮锂电"
        telemetry.lastUpdatedAt = now
        telemetry.lastUpdatedUptime = uptime
        telemetry.refreshDerivedMetrics()
        return true
    }

    // MARK: - Instance state

    public var kind: BMSKind { .byd }
    public var bleProfile: BMSBLEProfile { Self.bleProfileStatic }

    /// Stream buffer of ASCII characters from notify packets (commands/responses are text).
    private var asciiBuffer: [UInt8] = []
    /// 124-byte register image assembled by absolute address. Each in-flight command writes its
    /// response into the slice starting at its own request address, which makes reassembly robust
    /// against out-of-order chunks, retries and device-side chunk-size differences.
    private var registerBytes: [UInt8] = [UInt8](repeating: 0, count: BYDBMSDriver.totalRegisterBytes)
    private var receivedMask: [Bool] = [Bool](repeating: false, count: BYDBMSDriver.totalRegisterBytes)
    private var receivedCount = 0
    private var chunkSizeIndex = 0
    private var blockIndex = 0
    private var pendingAddress: UInt16 = BYDBMSDriver.registerBaseAddress
    private var awaitingResponse = false
    private var awaitSinceUptime: TimeInterval?
    private var roundCompleteUptime: TimeInterval?
    private var hasValidReading = false

    public init() {
        reset()
    }

    public func reset() {
        asciiBuffer.removeAll(keepingCapacity: true)
        clearRound()
        chunkSizeIndex = 0
        blockIndex = 0
        hasValidReading = false
    }

    private func clearRound() {
        registerBytes = [UInt8](repeating: 0, count: BYDBMSDriver.totalRegisterBytes)
        receivedMask = [Bool](repeating: false, count: BYDBMSDriver.totalRegisterBytes)
        receivedCount = 0
        pendingAddress = Self.registerBaseAddress
        roundCompleteUptime = nil
    }

    public func matchConfidence(for device: BLEDiscoveredDevice) -> Int {
        let name = device.name.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard name.hasPrefix("FD") else { return 0 }
        var score = 95
        if device.advertisedServiceUUIDs.contains(where: { BMSChecksum.uuidMatches($0, expected: Self.serviceUUID) }) {
            score += 5
        }
        return score
    }

    public func onConnected(deviceName: String, activeServiceUUID: String?) {
        // BYD is selected explicitly by protocol; no name/service based re-ordering needed.
    }

    // MARK: - Read-only command scheduling

    private var currentChunkSize: Int { Self.chunkSizes[chunkSizeIndex] }

    private func prepareCommand(forBlock block: Int) -> Data {
        let offset = block * currentChunkSize
        let remaining = Self.totalRegisterBytes - offset
        let count = max(0, min(currentChunkSize, remaining))
        let addr = Self.registerBaseAddress + UInt16(offset)
        pendingAddress = addr
        return Self.makeReadCommand(address: addr, byteCount: count)
    }

    public func initialHandshakeFrames() -> [Data] {
        reset()
        awaitingResponse = true
        awaitSinceUptime = nil
        return [prepareCommand(forBlock: 0)]
    }

    public func nextPollFrames(
        uptime: TimeInterval,
        connectedAtUptime: TimeInterval,
        lastValidFrameUptime: TimeInterval?,
        lastPollUptime: TimeInterval?,
        pollIntervalSec: TimeInterval
    ) -> [Data] {
        if awaitingResponse {
            if awaitSinceUptime == nil { awaitSinceUptime = uptime }
            guard (uptime - awaitSinceUptime!) >= Self.requestTimeoutSec else { return [] }
            // Nothing received at all: degrade block size once to cope with small-MTU modules.
            if receivedCount == 0, !hasValidReading, chunkSizeIndex < Self.chunkSizes.count - 1 {
                chunkSizeIndex += 1
                blockIndex = 0
                asciiBuffer.removeAll(keepingCapacity: true)
            }
            awaitSinceUptime = uptime
            return [prepareCommand(forBlock: blockIndex)]
        }

        if receivedCount >= Self.totalRegisterBytes {
            let completeAt = roundCompleteUptime ?? connectedAtUptime
            guard (uptime - completeAt) >= pollIntervalSec else { return [] }
            clearRound()
            blockIndex = 0
        }
        awaitingResponse = true
        awaitSinceUptime = uptime
        return [prepareCommand(forBlock: blockIndex)]
    }

    // MARK: - Response ingestion

    public func ingestNotification(
        _ chunk: Data,
        into telemetry: inout BMSTelemetry,
        now: Date,
        uptime: TimeInterval
    ) -> BMSDecodeResult {
        var result = BMSDecodeResult()
        guard !chunk.isEmpty else { return result }
        asciiBuffer.append(contentsOf: chunk)
        if asciiBuffer.count > 4096 {
            let drop = asciiBuffer.count - 512
            asciiBuffer.removeFirst(drop)
            result.droppedBytes += drop
        }

        while let frameStart = findFrameStart(in: asciiBuffer) {
            if frameStart > 0 {
                asciiBuffer.removeFirst(frameStart)
                result.droppedBytes += frameStart
            }
            guard asciiBuffer.count >= 6 else { break }
            let countText = String(decoding: asciiBuffer[4..<6], as: UTF8.self)
            guard let byteCount = Self.hexValue(countText, at: 0), byteCount > 0 else {
                asciiBuffer.removeFirst(4)
                result.droppedBytes += 4
                continue
            }
            let totalLen = 10 + byteCount * 2
            guard asciiBuffer.count >= totalLen else { break }

            let frameBytes = Array(asciiBuffer[0..<totalLen])
            asciiBuffer.removeFirst(totalLen)
            guard let frameText = String(bytes: frameBytes, encoding: .ascii),
                  let payload = Self.parseResponseFrame(frameText) else {
                result.droppedBytes += 4
                continue
            }

            result.validFrames += 1
            awaitingResponse = false
            awaitSinceUptime = nil

            // Place payload at the absolute register offset of the command we issued.
            let offset = Int(pendingAddress) - Int(Self.registerBaseAddress)
            guard offset >= 0, offset + payload.count <= Self.totalRegisterBytes else {
                result.diagnosticMessage = "比亚迪响应块超出寄存器范围，已丢弃"
                continue
            }
            for (i, byte) in payload.enumerated() {
                let idx = offset + i
                if !receivedMask[idx] {
                    receivedMask[idx] = true
                    receivedCount += 1
                }
                registerBytes[idx] = byte
            }

            if receivedCount >= Self.totalRegisterBytes {
                let dump = registerBytes
                clearRound()
                blockIndex = 0
                roundCompleteUptime = uptime
                if Self.decodeRegisters(dump, into: &telemetry, now: now, uptime: uptime) {
                    hasValidReading = true
                    result.telemetryUpdated = true
                    result.detectedKind = .byd
                    result.protocolLabel = Self.protocolLabel
                } else {
                    result.diagnosticMessage = "比亚迪寄存器数据无有效电量读数，已忽略该帧"
                }
            } else {
                blockIndex += 1
            }
        }
        return result
    }

    private func findFrameStart(in buf: [UInt8]) -> Int? {
        guard buf.count >= 4 else { return nil }
        let magic: [UInt8] = [0x46, 0x34, 0x30, 0x33] // "F403"
        var i = 0
        while i + 4 <= buf.count {
            if buf[i] == magic[0], buf[i + 1] == magic[1], buf[i + 2] == magic[2], buf[i + 3] == magic[3] {
                return i
            }
            i += 1
        }
        return nil
    }
}

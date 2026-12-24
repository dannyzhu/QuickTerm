import Foundation

/// ZMODEM frame type identifiers (lrzsz / Forsberg ZMODEM specification).
enum ZFrameType: UInt8, Equatable, Sendable {
    case zrqinit = 0x00     // Request receive init (sent by remote sz -> download)
    case zrinit = 0x01      // Receive init (sent by remote rz -> upload, or receiver ready)
    case zsinit = 0x02      // Send init sequence (optional)
    case zack = 0x03        // ACK to ZCRCQ / ZCRCW / ZSINIT
    case zfile = 0x04       // File name and metadata from sender
    case zskip = 0x05       // Skip this file (sent by receiver, e.g. rz without -y)
    case znak = 0x06        // Last packet was garbled
    case zabort = 0x07      // Abort batch transfers
    case zfin = 0x08        // Finish session
    case zrpos = 0x09       // Resume data trans at this position
    case zdata = 0x0A       // Data packet(s) follow
    case zeof = 0x0B        // End of file
    case zferr = 0x0C       // Fatal Read or Write error Detected
    case zcrc = 0x0D        // Request for file CRC and response
    case zchallenge = 0x0E  // Receiver's Challenge
    case zcompl = 0x0F      // Request is complete
    case zcan = 0x10        // Other end canned session with CAN*5
    case zfreecnt = 0x11    // Request for free bytes on filesystem
    case zcommand = 0x12    // Command from sending program
}

/// ZMODEM data subpacket frame-end bytes following ZDLE (0x18).
enum ZFrameEnd: UInt8, Equatable, Sendable {
    case zcrce = 0x68 // 'h': CRC next, frame ends, header packet follows
    case zcrcg = 0x69 // 'i': CRC next, frame continues nonstop
    case zcrcq = 0x6A // 'j': CRC next, frame continues, ZACK expected
    case zcrcw = 0x6B // 'k': CRC next, ZACK expected, end of frame
}

/// Capability flags carried in `ZRINIT` byte `ZF0` (header byte index 3).
enum ZRInitFlags {
    static let canfdx: UInt8  = 0x01 // Full duplex
    static let canovio: UInt8 = 0x02 // Can overlap disk I/O with serial I/O
    static let canbrk: UInt8  = 0x04 // Can send a break signal
    static let canfc32: UInt8 = 0x20 // Can use 32-bit CRC (ZBIN32)
    static let escctl: UInt8  = 0x40 // Expects all control chars to be escaped
    static let esc8: UInt8    = 0x80 // Expects 8th bit to be escaped
}

/// Fast table-driven CRC-16/XMODEM and IEEE 802.3 CRC-32 used by ZMODEM.
enum ZModemCRC {
    private static let table16: [UInt16] = {
        var table = [UInt16](repeating: 0, count: 256)
        for i in 0..<256 {
            var crc = UInt16(i) << 8
            for _ in 0..<8 {
                if (crc & 0x8000) != 0 {
                    crc = (crc << 1) ^ 0x1021
                } else {
                    crc <<= 1
                }
            }
            table[i] = crc
        }
        return table
    }()

    private static let table32: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var crc = UInt32(i)
            for _ in 0..<8 {
                if (crc & 1) != 0 {
                    crc = (crc >> 1) ^ 0xEDB88320
                } else {
                    crc >>= 1
                }
            }
            table[i] = crc
        }
        return table
    }()

    /// CRC-16/XMODEM (poly 0x1021, init 0x0000), serialized big-endian on the wire.
    static func crc16XModem(_ data: Data, appending extra: UInt8? = nil) -> UInt16 {
        var crc: UInt16 = 0
        data.withUnsafeBytes { raw in
            for byte in raw {
                let idx = Int(((crc >> 8) ^ UInt16(byte)) & 0xFF)
                crc = (crc << 8) ^ table16[idx]
            }
        }
        if let extra {
            let idx = Int(((crc >> 8) ^ UInt16(extra)) & 0xFF)
            crc = (crc << 8) ^ table16[idx]
        }
        return crc
    }

    /// Standard IEEE 802.3 CRC-32 (zlib.crc32), serialized little-endian on the wire.
    static func crc32IEEE(_ data: Data, appending extra: UInt8? = nil, seed: UInt32 = 0) -> UInt32 {
        var crc = ~seed
        data.withUnsafeBytes { raw in
            for byte in raw {
                let idx = Int((crc ^ UInt32(byte)) & 0xFF)
                crc = (crc >> 8) ^ table32[idx]
            }
        }
        if let extra {
            let idx = Int((crc ^ UInt32(extra)) & 0xFF)
            crc = (crc >> 8) ^ table32[idx]
        }
        return ~crc
    }
}

/// ZDLE escaping and subpacket framing helpers.
enum ZModemZDLE {
    static let zpad: UInt8  = 0x2A // '*'
    static let zdle: UInt8  = 0x18 // Ctrl-X (CAN)
    static let zbin: UInt8  = 0x41 // 'A'
    static let zhex: UInt8  = 0x42 // 'B'
    static let zbin32: UInt8 = 0x43 // 'C'
    static let zrub0: UInt8 = 0x6C // 'l' -> 0x7F
    static let zrub1: UInt8 = 0x6D // 'm' -> 0xFF
    static let xon: UInt8   = 0x11
    static let xoff: UInt8  = 0x13

    /// Standard lrzsz abort sequence: 8 x CAN + 10 x BS + NUL.
    static let abortSequence = Data([
        0x18, 0x18, 0x18, 0x18, 0x18, 0x18, 0x18, 0x18,
        0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08, 0x08,
        0x00,
    ])

    /// Whether `byte` is a bare flow-control character that ZMODEM strips when unescaped.
    static func isIgnoredFlowControl(_ byte: UInt8) -> Bool {
        let low = byte & 0x7F
        return low == xon || low == xoff
    }

    static func appendEscaped(_ byte: UInt8, to out: inout Data, escapeControl: Bool) {
        if escapeControl {
            if byte == 0x7F {
                out.append(zdle)
                out.append(zrub0)
                return
            }
            if byte == 0xFF {
                out.append(zdle)
                out.append(zrub1)
                return
            }
            if (byte & 0x60) == 0 {
                out.append(zdle)
                out.append(byte ^ 0x40)
                return
            }
            out.append(byte)
            return
        }

        // Always escape ZDLE, DLE, XON, XOFF (and high-bit variants), plus CR (0x0D / 0x8D)
        // so binary uploads can never form an OpenSSH `\r~.` disconnect sequence.
        switch byte {
        case 0x18, 0x98, 0x10, 0x90, 0x11, 0x91, 0x13, 0x93, 0x0D, 0x8D:
            out.append(zdle)
            out.append(byte ^ 0x40)
        default:
            out.append(byte)
        }
    }

    static func encode(_ data: Data, escapeControl: Bool) -> Data {
        var out = Data()
        out.reserveCapacity(data.count + data.count / 16 + 16)
        data.withUnsafeBytes { raw in
            for byte in raw {
                appendEscaped(byte, to: &out, escapeControl: escapeControl)
            }
        }
        return out
    }

    static func encodeSubpacket(
        _ payload: Data,
        frameEnd: ZFrameEnd,
        useCRC32: Bool,
        escapeControl: Bool
    ) -> Data {
        var out = Data()
        out.reserveCapacity(payload.count + payload.count / 16 + 16)
        payload.withUnsafeBytes { raw in
            for byte in raw {
                appendEscaped(byte, to: &out, escapeControl: escapeControl)
            }
        }
        out.append(zdle)
        out.append(frameEnd.rawValue)

        if useCRC32 {
            let crc = ZModemCRC.crc32IEEE(payload, appending: frameEnd.rawValue)
            appendEscaped(UInt8(crc & 0xFF), to: &out, escapeControl: escapeControl)
            appendEscaped(UInt8((crc >> 8) & 0xFF), to: &out, escapeControl: escapeControl)
            appendEscaped(UInt8((crc >> 16) & 0xFF), to: &out, escapeControl: escapeControl)
            appendEscaped(UInt8((crc >> 24) & 0xFF), to: &out, escapeControl: escapeControl)
        } else {
            let crc = ZModemCRC.crc16XModem(payload, appending: frameEnd.rawValue)
            appendEscaped(UInt8((crc >> 8) & 0xFF), to: &out, escapeControl: escapeControl)
            appendEscaped(UInt8(crc & 0xFF), to: &out, escapeControl: escapeControl)
        }
        if frameEnd == .zcrcw {
            out.append(xon)
        }
        return out
    }
}

/// A decoded 5-byte ZMODEM header (frame type + 4 payload bytes).
struct ZModemHeader: Equatable, Sendable {
    var type: ZFrameType
    var p0: UInt8
    var p1: UInt8
    var p2: UInt8
    var p3: UInt8

    init(type: ZFrameType, p0: UInt8 = 0, p1: UInt8 = 0, p2: UInt8 = 0, p3: UInt8 = 0) {
        self.type = type
        self.p0 = p0
        self.p1 = p1
        self.p2 = p2
        self.p3 = p3
    }

    init(type: ZFrameType, position: UInt32) {
        self.type = type
        self.p0 = UInt8(position & 0xFF)
        self.p1 = UInt8((position >> 8) & 0xFF)
        self.p2 = UInt8((position >> 16) & 0xFF)
        self.p3 = UInt8((position >> 24) & 0xFF)
    }

    /// 32-bit file position / offset (little-endian).
    var position: UInt32 {
        UInt32(p0) | (UInt32(p1) << 8) | (UInt32(p2) << 16) | (UInt32(p3) << 24)
    }

    /// Receiver buffer length in `ZRINIT` (`0` means nonstop streaming).
    var rxBufferLength: UInt16 {
        UInt16(p0) | (UInt16(p1) << 8)
    }

    /// Flags byte `ZF1` (header byte index 2).
    var zf1: UInt8 { p2 }

    /// Flags byte `ZF0` (header byte index 3).
    var zf0: UInt8 { p3 }

    var rawBytes: Data {
        Data([type.rawValue, p0, p1, p2, p3])
    }

    /// Encode as a ZHEX (`**\x18B`) header.
    func encodeHex() -> Data {
        let payload = rawBytes
        let crc = ZModemCRC.crc16XModem(payload)
        var all = payload
        all.append(UInt8((crc >> 8) & 0xFF))
        all.append(UInt8(crc & 0xFF))

        let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
        var out = Data([ZModemZDLE.zpad, ZModemZDLE.zpad, ZModemZDLE.zdle, ZModemZDLE.zhex])
        out.reserveCapacity(22)
        for byte in all {
            out.append(hexDigits[Int(byte >> 4)])
            out.append(hexDigits[Int(byte & 0x0F)])
        }
        out.append(0x0D)
        out.append(0x8A)
        if type != .zack && type != .zfin {
            out.append(ZModemZDLE.xon)
        }
        return out
    }

    /// Encode as a ZBIN (`*\x18A`) or ZBIN32 (`*\x18C`) header.
    func encodeBin(useCRC32: Bool, escapeControl: Bool) -> Data {
        let payload = rawBytes
        var out = Data([
            ZModemZDLE.zpad,
            ZModemZDLE.zdle,
            useCRC32 ? ZModemZDLE.zbin32 : ZModemZDLE.zbin,
        ])
        out.reserveCapacity(20)
        for byte in payload {
            ZModemZDLE.appendEscaped(byte, to: &out, escapeControl: escapeControl)
        }
        if useCRC32 {
            let crc = ZModemCRC.crc32IEEE(payload)
            ZModemZDLE.appendEscaped(UInt8(crc & 0xFF), to: &out, escapeControl: escapeControl)
            ZModemZDLE.appendEscaped(UInt8((crc >> 8) & 0xFF), to: &out, escapeControl: escapeControl)
            ZModemZDLE.appendEscaped(UInt8((crc >> 16) & 0xFF), to: &out, escapeControl: escapeControl)
            ZModemZDLE.appendEscaped(UInt8((crc >> 24) & 0xFF), to: &out, escapeControl: escapeControl)
        } else {
            let crc = ZModemCRC.crc16XModem(payload)
            ZModemZDLE.appendEscaped(UInt8((crc >> 8) & 0xFF), to: &out, escapeControl: escapeControl)
            ZModemZDLE.appendEscaped(UInt8(crc & 0xFF), to: &out, escapeControl: escapeControl)
        }
        return out
    }
}

/// Parsed `ZFILE` metadata subpacket.
struct ZModemFileMetadata: Equatable, Sendable {
    var filename: String
    var size: Int64
    var modificationDate: Date?
    var modeOctal: UInt16?
    var filesRemaining: Int
    var bytesRemaining: Int64

    /// Strip directory components and control characters from an untrusted remote filename.
    static func sanitizedFilename(from raw: String) -> String {
        let normalized = raw.replacingOccurrences(of: "\\", with: "/")
        let base = (normalized as NSString).lastPathComponent
        let cleaned = String(base.unicodeScalars.filter { scalar in
            let v = scalar.value
            return v >= 0x20 && v != 0x7F && v != 0x2F // disallow control chars and '/'
        }).trimmingCharacters(in: .whitespacesAndNewlines)

        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "download"
        }
        return cleaned
    }

    /// Parse `<filename>\0<size> <mtime_octal> <mode_octal> <serial> <files_rem> <bytes_rem>\0`.
    static func parse(_ data: Data) -> ZModemFileMetadata {
        let nulIndex = data.firstIndex(of: 0) ?? data.endIndex
        let nameData = data[data.startIndex..<nulIndex]
        let rawName = String(data: nameData, encoding: .utf8)
            ?? String(data: nameData, encoding: .isoLatin1)
            ?? "download"
        let filename = sanitizedFilename(from: rawName)

        var size: Int64 = 0
        var modDate: Date? = nil
        var mode: UInt16? = nil
        var filesRemaining = 1
        var bytesRemaining: Int64 = 0

        if nulIndex < data.endIndex {
            let afterNul = data.index(after: nulIndex)
            let restEnd = data[afterNul...].firstIndex(of: 0) ?? data.endIndex
            if afterNul < restEnd,
               let info = String(data: data[afterNul..<restEnd], encoding: .utf8) {
                let parts = info.split(separator: " ", omittingEmptySubsequences: true)
                if parts.count >= 1, let parsedSize = Int64(parts[0]), parsedSize >= 0 {
                    size = parsedSize
                }
                if parts.count >= 2, let mtimeOctal = UInt64(parts[1], radix: 8), mtimeOctal > 0 {
                    modDate = Date(timeIntervalSince1970: TimeInterval(mtimeOctal))
                }
                if parts.count >= 3, let parsedMode = UInt16(parts[2], radix: 8) {
                    mode = parsedMode
                }
                if parts.count >= 5, let rem = Int(parts[4]), rem > 0 {
                    filesRemaining = rem
                }
                if parts.count >= 6, let remBytes = Int64(parts[5]), remBytes >= 0 {
                    bytesRemaining = remBytes
                }
            }
        }

        return ZModemFileMetadata(
            filename: filename,
            size: size,
            modificationDate: modDate,
            modeOctal: mode,
            filesRemaining: filesRemaining,
            bytesRemaining: bytesRemaining
        )
    }

    /// Encode a `ZFILE` payload subpacket for upload (`rz`).
    func encodePayload() -> Data {
        var out = Data(filename.utf8)
        out.append(0)
        let mtime = max(Int64(modificationDate?.timeIntervalSince1970 ?? 0), 0)
        let mtimeOct = String(mtime, radix: 8)
        let modeOct = String(modeOctal ?? 0o100644, radix: 8)
        let meta = "\(max(size, 0)) \(mtimeOct) \(modeOct) 0 \(max(filesRemaining, 1)) \(max(bytesRemaining, max(size, 0)))"
        out.append(contentsOf: meta.utf8)
        out.append(0)
        return out
    }
}

/// Incremental byte-stream parser for ZMODEM headers, data subpackets, abort sequences, and `"OO"`.
final class ZModemStreamParser {
    enum Event: Equatable {
        case header(ZModemHeader, isCRC32: Bool)
        case subpacket(Data, ZFrameEnd)
        case crcError(ZFrameEnd?)
        case aborted
        case ooFinished(trailingBytes: Data)
    }

    private enum Mode {
        case header(HeaderState)
        case subpacket(SubpacketState)
        case expectingOO(OOState)
    }

    private enum HeaderState {
        case idle
        case sawPad
        case sawZdle
        case readingHex([UInt8])
        case readingBin(useCRC32: Bool, bytes: [UInt8], escaped: Bool)
    }

    private struct SubpacketState {
        let useCRC32: Bool
        let single: Bool
        var payload = Data()
        var escaped = false
        var frameEnd: ZFrameEnd? = nil
        var crcBytes: [UInt8] = []
        var crcEscaped = false
    }

    private struct OOState {
        var matchedO = 0
        var prefix = Data()
    }

    private var mode: Mode = .header(.idle)
    private var consecutiveCan = 0

    func reset() {
        mode = .header(.idle)
        consecutiveCan = 0
    }

    /// Discard any remaining in-flight `ZDATA` subpackets until the next ZMODEM header arrives.
    func discardSubpacketsUntilNextHeader() {
        mode = .header(.idle)
    }

    /// Switch to waiting for remote `"OO"` ("Over and Out") after sending final `ZFIN`.
    func expectOverAndOut() {
        mode = .expectingOO(OOState())
        consecutiveCan = 0
    }

    /// Feed raw PTY bytes and return all protocol events produced.
    func feed(_ data: Data) -> [Event] {
        var events: [Event] = []
        let bytes = [UInt8](data)
        var i = 0

        while i < bytes.count {
            let b = bytes[i]
            i += 1

            // Handle Over-and-Out separately: any bytes after "OO" belong to the shell prompt.
            if case .expectingOO(var oo) = mode {
                if oo.matchedO == 0 {
                    if b == 0x4F { // 'O'
                        oo.matchedO = 1
                        mode = .expectingOO(oo)
                    } else if b == 0x11 || b == 0x91 || b == 0x0D || b == 0x0A || b == 0x8A || b == 0x00 {
                        oo.prefix.append(b)
                        mode = .expectingOO(oo)
                    } else {
                        // Remote exited without "OO" and printed normal output immediately.
                        var trailing = oo.prefix
                        trailing.append(b)
                        if i < bytes.count {
                            trailing.append(contentsOf: bytes[i...])
                        }
                        mode = .header(.idle)
                        events.append(.ooFinished(trailingBytes: trailing))
                        return events
                    }
                } else {
                    if b == 0x4F { // second 'O'
                        let trailing = i < bytes.count ? Data(bytes[i...]) : Data()
                        mode = .header(.idle)
                        events.append(.ooFinished(trailingBytes: trailing))
                        return events
                    } else {
                        var trailing = oo.prefix
                        trailing.append(0x4F)
                        trailing.append(b)
                        if i < bytes.count {
                            trailing.append(contentsOf: bytes[i...])
                        }
                        mode = .header(.idle)
                        events.append(.ooFinished(trailingBytes: trailing))
                        return events
                    }
                }
                continue
            }

            // Detect 5 consecutive CAN (0x18) abort sequence anywhere in the stream.
            if b == ZModemZDLE.zdle {
                consecutiveCan += 1
                if consecutiveCan >= 5 {
                    consecutiveCan = 0
                    mode = .header(.idle)
                    events.append(.aborted)
                    continue
                }
            } else if !ZModemZDLE.isIgnoredFlowControl(b) {
                consecutiveCan = 0
            }

            switch mode {
            case .header(let hs):
                handleHeaderByte(b, state: hs, events: &events)

            case .subpacket(var sp):
                handleSubpacketByte(b, state: &sp, events: &events)

            case .expectingOO:
                break
            }
        }

        return events
    }

    private func handleHeaderByte(_ b: UInt8, state: HeaderState, events: inout [Event]) {
        switch state {
        case .idle:
            if b == ZModemZDLE.zpad {
                mode = .header(.sawPad)
            }

        case .sawPad:
            if b == ZModemZDLE.zpad {
                // Additional ZPADs are allowed (`**` or more).
                mode = .header(.sawPad)
            } else if b == ZModemZDLE.zdle {
                mode = .header(.sawZdle)
            } else {
                mode = .header(.idle)
            }

        case .sawZdle:
            switch b {
            case ZModemZDLE.zhex:
                mode = .header(.readingHex([]))
            case ZModemZDLE.zbin:
                mode = .header(.readingBin(useCRC32: false, bytes: [], escaped: false))
            case ZModemZDLE.zbin32:
                mode = .header(.readingBin(useCRC32: true, bytes: [], escaped: false))
            case ZModemZDLE.zpad:
                mode = .header(.sawPad)
            default:
                mode = .header(.idle)
            }

        case .readingHex(var nibbles):
            if ZModemZDLE.isIgnoredFlowControl(b) { return }
            guard let nib = Self.hexValue(b) else {
                mode = b == ZModemZDLE.zpad ? .header(.sawPad) : .header(.idle)
                return
            }
            nibbles.append(nib)
            if nibbles.count < 14 {
                mode = .header(.readingHex(nibbles))
                return
            }
            var decoded = [UInt8](repeating: 0, count: 7)
            for j in 0..<7 {
                decoded[j] = (nibbles[j * 2] << 4) | nibbles[j * 2 + 1]
            }
            finishHeader(decoded: decoded, useCRC32: false, events: &events)

        case .readingBin(let useCRC32, var rawBytes, let escaped):
            if ZModemZDLE.isIgnoredFlowControl(b) { return }
            if !escaped {
                if b == ZModemZDLE.zdle {
                    mode = .header(.readingBin(useCRC32: useCRC32, bytes: rawBytes, escaped: true))
                    return
                }
                rawBytes.append(b)
            } else {
                guard let unescaped = Self.unescapeZdleDataByte(b) else {
                    mode = .header(.idle)
                    return
                }
                rawBytes.append(unescaped)
            }
            let targetCount = useCRC32 ? 9 : 7
            if rawBytes.count < targetCount {
                mode = .header(.readingBin(useCRC32: useCRC32, bytes: rawBytes, escaped: false))
                return
            }
            finishHeader(decoded: rawBytes, useCRC32: useCRC32, events: &events)
        }
    }

    private func finishHeader(decoded: [UInt8], useCRC32: Bool, events: inout [Event]) {
        let headerData = Data(decoded[0..<5])
        let crcValid: Bool
        if useCRC32 {
            let expected = ZModemCRC.crc32IEEE(headerData)
            let got = UInt32(decoded[5])
                | (UInt32(decoded[6]) << 8)
                | (UInt32(decoded[7]) << 16)
                | (UInt32(decoded[8]) << 24)
            crcValid = (expected == got)
        } else {
            let expected = ZModemCRC.crc16XModem(headerData)
            let got = (UInt16(decoded[5]) << 8) | UInt16(decoded[6])
            crcValid = (expected == got)
        }

        guard crcValid, let frameType = ZFrameType(rawValue: decoded[0]) else {
            mode = .header(.idle)
            events.append(.crcError(nil))
            return
        }

        let header = ZModemHeader(
            type: frameType,
            p0: decoded[1],
            p1: decoded[2],
            p2: decoded[3],
            p3: decoded[4]
        )

        switch frameType {
        case .zfile, .zsinit, .zcommand:
            mode = .subpacket(SubpacketState(useCRC32: useCRC32, single: true))
        case .zdata:
            mode = .subpacket(SubpacketState(useCRC32: useCRC32, single: false))
        default:
            mode = .header(.idle)
        }

        events.append(.header(header, isCRC32: useCRC32))
    }

    private func handleSubpacketByte(_ b: UInt8, state: inout SubpacketState, events: inout [Event]) {
        if ZModemZDLE.isIgnoredFlowControl(b) {
            mode = .subpacket(state)
            return
        }

        if let frameEnd = state.frameEnd {
            // Reading the 2-byte CRC16 or 4-byte CRC32 following ZDLE + frameEnd.
            if !state.crcEscaped {
                if b == ZModemZDLE.zdle {
                    state.crcEscaped = true
                    mode = .subpacket(state)
                    return
                }
                state.crcBytes.append(b)
            } else {
                guard let decoded = Self.unescapeZdleDataByte(b) else {
                    mode = .header(.idle)
                    events.append(.crcError(frameEnd))
                    return
                }
                state.crcEscaped = false
                state.crcBytes.append(decoded)
            }

            let expectedLen = state.useCRC32 ? 4 : 2
            if state.crcBytes.count < expectedLen {
                mode = .subpacket(state)
                return
            }

            let valid: Bool
            if state.useCRC32 {
                let expected = ZModemCRC.crc32IEEE(state.payload, appending: frameEnd.rawValue)
                let got = UInt32(state.crcBytes[0])
                    | (UInt32(state.crcBytes[1]) << 8)
                    | (UInt32(state.crcBytes[2]) << 16)
                    | (UInt32(state.crcBytes[3]) << 24)
                valid = (expected == got)
            } else {
                let expected = ZModemCRC.crc16XModem(state.payload, appending: frameEnd.rawValue)
                let got = (UInt16(state.crcBytes[0]) << 8) | UInt16(state.crcBytes[1])
                valid = (expected == got)
            }

            let finishedFrame = state.single || frameEnd == .zcrce || frameEnd == .zcrcw
            if finishedFrame {
                mode = .header(.idle)
            } else {
                mode = .subpacket(SubpacketState(useCRC32: state.useCRC32, single: false))
            }

            if valid {
                events.append(.subpacket(state.payload, frameEnd))
            } else {
                events.append(.crcError(frameEnd))
            }
            return
        }

        // Reading payload bytes.
        if !state.escaped {
            if b == ZModemZDLE.zdle {
                state.escaped = true
            } else {
                state.payload.append(b)
            }
            mode = .subpacket(state)
            return
        }

        state.escaped = false
        if let frameEnd = ZFrameEnd(rawValue: b) {
            state.frameEnd = frameEnd
            mode = .subpacket(state)
            return
        }
        if let decoded = Self.unescapeZdleDataByte(b) {
            state.payload.append(decoded)
            mode = .subpacket(state)
            return
        }
        // Unexpected escape code inside subpacket -> treat as CRC error and resync.
        mode = .header(.idle)
        events.append(.crcError(nil))
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x61...0x66: return byte - 0x61 + 10
        case 0x41...0x46: return byte - 0x41 + 10
        default: return nil
        }
    }

    private static func unescapeZdleDataByte(_ byte: UInt8) -> UInt8? {
        switch byte {
        case ZModemZDLE.zrub0: return 0x7F
        case ZModemZDLE.zrub1: return 0xFF
        default:
            if (byte & 0x60) == 0x40 {
                return byte ^ 0x40
            }
            return nil
        }
    }
}

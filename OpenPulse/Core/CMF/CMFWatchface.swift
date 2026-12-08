import Foundation

/// A watch-face package for CMF / Nothing watches (the `.bin` files the official app installs).
///
/// Layout (multi-byte fields little-endian):
/// ```
/// header[36]  : crcHeader:u32 | 01 00 00 (00|02) | name (NUL-terminated) … | bodyLen:u32 @0x18 | resLen:u32 @0x1C | crcRes:u32 @0x20
/// tree        : 0x20 | treeLen:u16 | tree[treeLen]
/// resources   : resLen bytes
/// footer[36]  : identical copy of the header
/// ```
/// `crcHeader` covers bytes 4..<36 plus the tree section, `crcRes` covers the resources.
/// Both use a "raw" CRC-32 (reflected 0xEDB88320, init 0, no final XOR).
/// Format notes come from the Gadgetbridge project's protocol research; this is an independent Swift description.
struct CMFWatchface: Equatable {
    static let headerSize = 36
    static let maxSize = 32 * 1024 * 1024

    let name: String
    let bytes: [UInt8]

    enum ParseError: Error, LocalizedError, Equatable {
        case tooSmall, tooLarge, notAWatchface, sizeMismatch, damaged

        var errorDescription: String? {
            switch self {
            case .tooSmall: return "The file is too small to be a watch face."
            case .tooLarge: return "The file is larger than 32 MB."
            case .notAWatchface: return "This isn't a CMF watch-face file (.bin from the CMF Watch app)."
            case .sizeMismatch: return "The watch-face file is incomplete or cut off."
            case .damaged: return "The watch-face file is damaged (checksum mismatch)."
            }
        }
    }

    init(_ bytes: [UInt8]) throws {
        let h = Self.headerSize
        let len = bytes.count
        guard len >= h * 2 + 3 else { throw ParseError.tooSmall }
        guard len <= Self.maxSize else { throw ParseError.tooLarge }
        guard bytes[4] == 0x01, bytes[5] == 0x00, bytes[6] == 0x00, bytes[7] == 0x00 || bytes[7] == 0x02 else {
            throw ParseError.notAWatchface
        }
        guard Array(bytes[(len - h)...]) == Array(bytes[0..<h]) else { throw ParseError.notAWatchface }

        func u32(_ o: Int) -> UInt32 {
            UInt32(bytes[o]) | UInt32(bytes[o + 1]) << 8 | UInt32(bytes[o + 2]) << 16 | UInt32(bytes[o + 3]) << 24
        }
        let crcHeader = u32(0x00), bodyLen = Int(u32(0x18)), resLen = Int(u32(0x1c)), crcRes = u32(0x20)
        guard bodyLen == len - h else { throw ParseError.sizeMismatch }
        guard bytes[h] == 0x20 else { throw ParseError.notAWatchface }
        let treeLen = Int(bytes[h + 1]) | Int(bytes[h + 2]) << 8
        let treeSection = 3 + treeLen
        let resStart = h + treeSection
        guard resStart + resLen == len - h else { throw ParseError.sizeMismatch }
        guard Self.rawCRC(bytes[4..<(h + treeSection)]) == crcHeader,
              Self.rawCRC(bytes[resStart..<(resStart + resLen)]) == crcRes else { throw ParseError.damaged }

        let nameBytes = bytes[8..<0x18].prefix { $0 != 0 }
        let decoded = String(decoding: nameBytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = decoded.isEmpty ? "Watch face" : decoded
        self.bytes = bytes
    }

    /// CRC-32, reflected polynomial 0xEDB88320, initial value 0, no final XOR.
    static func rawCRC<C: Collection>(_ data: C) -> UInt32 where C.Element == UInt8 {
        var crc: UInt32 = 0
        for b in data {
            crc ^= UInt32(b)
            for _ in 0..<8 { crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        return crc
    }
}

/// Pure helpers for the watch-face transfer. The watch drives the transfer:
/// 1. phone → INIT_1 `[A5]`, watch → INIT_1_REPLY `[01]`
/// 2. phone → INIT_2 `A5 | size:u32BE | id:u32BE`, watch → INIT_2_REPLY `[01]`
/// 3. watch → CHUNK_REQUEST `offset:u32BE | length:u32BE | progress:u8`, phone → CHUNK_WRITE (plaintext bytes)
/// 4. watch → FINISH_ACK_1 `[status]`, phone → FINISH_ACK_2 `[A5]`
enum CMFWatchfaceTransfer {
    struct ChunkRequest: Equatable {
        let offset: Int
        let length: Int
        let progress: Int
    }

    static func init2Payload(size: Int, id: UInt32) -> [UInt8] {
        var w = ByteWriter()
        w.u8(0xA5)
        w.u32BE(UInt32(size))
        w.u32BE(id)
        return w.bytes
    }

    static func chunkRequest(_ payload: [UInt8]) -> ChunkRequest? {
        var r = ByteReader(payload)
        guard let offset = try? r.u32BE(), let length = try? r.u32BE() else { return nil }
        let progress = (try? r.u8()).map(Int.init) ?? 0
        return ChunkRequest(offset: Int(offset), length: Int(length), progress: min(progress, 100))
    }

    /// The bytes to answer a request with, clamped to the file.
    static func slice(_ file: [UInt8], for request: ChunkRequest) -> [UInt8] {
        let start = min(max(request.offset, 0), file.count)
        let end = min(start + max(request.length, 0), file.count)
        return Array(file[start..<end])
    }
}

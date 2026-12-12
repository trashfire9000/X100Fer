import Foundation

/// Little-endian binary serialization helpers matching Fujifilm's PTP/IP-USB wire format.
public struct BinaryWriter {
    public private(set) var data: Data

    public init(capacity: Int = 64) {
        self.data = Data(capacity: capacity)
    }

    public mutating func writeUInt8(_ value: UInt8) {
        data.append(value)
    }

    public mutating func writeUInt16(_ value: UInt16) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    public mutating func writeUInt32(_ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    public mutating func writeUInt64(_ value: UInt64) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    public mutating func writeBytes(_ bytes: Data) {
        data.append(bytes)
    }

    /// Writes a fixed-size UTF-16LE null-terminated buffer (used by Fujifilm InitCommandRequest).
    public mutating func writeFixedUTF16LE(_ string: String, byteLength: Int) {
        var buffer = Data(count: byteLength)
        let maxChars = max(0, (byteLength / 2) - 1)
        var offset = 0
        for unit in string.utf16.prefix(maxChars) {
            buffer[offset] = UInt8(unit & 0xFF)
            buffer[offset + 1] = UInt8((unit >> 8) & 0xFF)
            offset += 2
        }
        // Remaining bytes are already zero (null terminator + padding).
        data.append(buffer)
    }
}

public enum BinaryReadError: Error, LocalizedError, Equatable {
    case unexpectedEndOfData(needed: Int, remaining: Int)

    public var errorDescription: String? {
        switch self {
        case let .unexpectedEndOfData(needed, remaining):
            return "Unexpected end of binary payload (needed \(needed) bytes, had \(remaining))."
        }
    }
}

public struct BinaryReader {
    public let data: Data
    public private(set) var offset: Int

    public init(_ data: Data, offset: Int = 0) {
        self.data = data
        self.offset = offset
    }

    public var remaining: Int {
        max(0, data.count - offset)
    }

    public mutating func readUInt8() throws -> UInt8 {
        guard remaining >= 1 else {
            throw BinaryReadError.unexpectedEndOfData(needed: 1, remaining: remaining)
        }
        let value = data[data.startIndex + offset]
        offset += 1
        return value
    }

    public mutating func readUInt16() throws -> UInt16 {
        guard remaining >= 2 else {
            throw BinaryReadError.unexpectedEndOfData(needed: 2, remaining: remaining)
        }
        let i = data.startIndex + offset
        let value = UInt16(data[i]) | (UInt16(data[i + 1]) << 8)
        offset += 2
        return value
    }

    public mutating func readUInt32() throws -> UInt32 {
        guard remaining >= 4 else {
            throw BinaryReadError.unexpectedEndOfData(needed: 4, remaining: remaining)
        }
        let i = data.startIndex + offset
        let value = UInt32(data[i])
            | (UInt32(data[i + 1]) << 8)
            | (UInt32(data[i + 2]) << 16)
            | (UInt32(data[i + 3]) << 24)
        offset += 4
        return value
    }

    public mutating func readBytes(_ count: Int) throws -> Data {
        guard remaining >= count else {
            throw BinaryReadError.unexpectedEndOfData(needed: count, remaining: remaining)
        }
        let start = data.startIndex + offset
        let slice = data[start..<(start + count)]
        offset += count
        return Data(slice)
    }

    /// Reads an ISO 15740 PTP string: 1-byte character count (including NUL) followed by UTF-16LE code units.
    public mutating func readPTPString() throws -> String {
        let charCount = Int(try readUInt8())
        if charCount == 0 {
            return ""
        }
        let byteCount = charCount * 2
        let raw = try readBytes(byteCount)
        var units: [UInt16] = []
        units.reserveCapacity(charCount)
        for idx in stride(from: 0, to: byteCount, by: 2) {
            let unit = UInt16(raw[idx]) | (UInt16(raw[idx + 1]) << 8)
            if unit == 0 {
                break
            }
            units.append(unit)
        }
        return String(decoding: units, as: UTF16.self)
    }

    /// Reads a null-terminated UTF-16LE string from the remaining bytes (used by InitCommandAck).
    public mutating func readNullTerminatedUTF16LE() -> String {
        var units: [UInt16] = []
        while remaining >= 2 {
            let i = data.startIndex + offset
            let unit = UInt16(data[i]) | (UInt16(data[i + 1]) << 8)
            offset += 2
            if unit == 0 {
                break
            }
            units.append(unit)
        }
        return String(decoding: units, as: UTF16.self)
    }
}

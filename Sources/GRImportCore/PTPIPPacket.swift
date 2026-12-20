import Foundation

public enum PTPError: Error, LocalizedError, Equatable {
    case invalidPacket
    case invalidDataset
    case unexpectedTransaction
    case rejected(UInt32)
    case operationFailed(UInt16)
    case disconnected
    case invalidAddress
    case busy
    case unsupported

    public var errorDescription: String? {
        switch self {
        case .invalidPacket: "Invalid PTP/IP packet."
        case .invalidDataset: "Invalid PTP object dataset."
        case .unexpectedTransaction: "PTP/IP transaction identity mismatch."
        case .rejected(let code): "Camera declined PTP/IP initialization (\(String(format: "0x%08x", code)))."
        case .operationFailed(let code): "PTP operation failed (\(String(format: "0x%04x", code)))."
        case .disconnected: "PTP/IP connection closed or timed out."
        case .invalidAddress: "Specify the camera's local IPv4 address."
        case .busy: "A camera transaction is already in progress."
        case .unsupported: "The camera does not support this operation."
        }
    }
}

extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }
}

struct PTPReader {
    let data: Data
    private(set) var offset = 0
    var remaining: Int { data.count - offset }
    init(_ data: Data) { self.data = Data(data) }

    mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, count <= remaining else { throw PTPError.invalidDataset }
        defer { offset += count }
        return data.subdata(in: offset..<(offset + count))
    }

    mutating func u8() throws -> UInt8 { try take(1)[0] }
    mutating func u16() throws -> UInt16 {
        let bytes = try take(2)
        return UInt16(bytes[0]) | UInt16(bytes[1]) << 8
    }
    mutating func u32() throws -> UInt32 {
        let bytes = try take(4)
        return bytes.enumerated().reduce(0) { $0 | UInt32($1.element) << ($1.offset * 8) }
    }
    mutating func u64() throws -> UInt64 {
        let bytes = try take(8)
        return bytes.enumerated().reduce(0) { $0 | UInt64($1.element) << ($1.offset * 8) }
    }
    mutating func string() throws -> String {
        let count = Int(try u8())
        guard count > 0 else { return "" }
        let bytes = try take(count * 2)
        guard bytes.suffix(2) == Data([0, 0]),
              let value = String(data: bytes.dropLast(2), encoding: .utf16LittleEndian),
              !value.contains("\0") else { throw PTPError.invalidDataset }
        return value
    }
    mutating func array16() throws -> [UInt16] {
        let count = Int(try u32())
        guard count <= remaining / 2, count <= 65536 else { throw PTPError.invalidDataset }
        return try (0..<count).map { _ in try u16() }
    }
    mutating func array32() throws -> [UInt32] {
        let count = Int(try u32())
        guard count <= remaining / 4, count <= 1_000_000 else { throw PTPError.invalidDataset }
        return try (0..<count).map { _ in try u32() }
    }
}

struct PTPIPPacket: Equatable, Sendable {
    static let maximumLength = 64 * 1024 * 1024
    let type: UInt32
    let payload: Data

    func encoded() -> Data {
        var bytes = Data()
        bytes.appendLE(UInt32(payload.count + 8))
        bytes.appendLE(type)
        bytes.append(payload)
        return bytes
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count >= 8 else { throw PTPError.invalidPacket }
        var reader = PTPReader(data)
        let length = Int(try reader.u32())
        guard length >= 8, length <= maximumLength, length == data.count else { throw PTPError.invalidPacket }
        return Self(type: try reader.u32(), payload: try reader.take(length - 8))
    }

    static func initCommand(guid: UUID, name: String) -> Self {
        var identifier = guid.uuid
        var payload = Swift.withUnsafeBytes(of: &identifier) { Data($0) }
        for code in name.utf16 { payload.appendLE(code) }
        payload.appendLE(UInt16(0))
        payload.appendLE(UInt32(0x00010000))
        return Self(type: 1, payload: payload)
    }

    static func initEvent(connection: UInt32) -> Self {
        var payload = Data()
        payload.appendLE(connection)
        return Self(type: 3, payload: payload)
    }

    static func operation(code: UInt16, transaction: UInt32, parameters: [UInt32] = []) -> Self {
        var payload = Data()
        payload.appendLE(UInt32(1)) // Read/no outgoing data phase.
        payload.appendLE(code)
        payload.appendLE(transaction)
        for parameter in parameters { payload.appendLE(parameter) }
        return Self(type: 6, payload: payload)
    }

    func checkResponse(transaction: UInt32) throws -> [UInt32] {
        guard type == 7, payload.count >= 6, (payload.count - 6) % 4 == 0 else { throw PTPError.invalidPacket }
        var reader = PTPReader(payload)
        let code = try reader.u16()
        guard try reader.u32() == transaction else { throw PTPError.unexpectedTransaction }
        guard code == 0x2001 else { throw PTPError.operationFailed(code) }
        var parameters = [UInt32]()
        while reader.remaining > 0 { parameters.append(try reader.u32()) }
        return parameters
    }
}

struct PTPDataCollector {
    let transaction: UInt32
    let limit: Int
    private var expected: Int?
    private var received = Data()
    private var ended = false

    mutating func accept(_ packet: PTPIPPacket) throws {
        var reader = PTPReader(packet.payload)
        guard try reader.u32() == transaction else { throw PTPError.unexpectedTransaction }
        guard !ended else { throw PTPError.invalidPacket }
        switch packet.type {
        case 9:
            guard expected == nil, reader.remaining == 8 else { throw PTPError.invalidPacket }
            let size = try reader.u64()
            guard size <= UInt64(limit) else { throw PTPError.invalidPacket }
            expected = Int(size)
        case 10, 12:
            guard let expected, reader.remaining <= expected - received.count else { throw PTPError.invalidPacket }
            if packet.type == 12 {
                guard received.count + reader.remaining == expected else { throw PTPError.invalidPacket }
                ended = true
            }
            received.append(try reader.take(reader.remaining))
        default: throw PTPError.invalidPacket
        }
    }

    func complete() throws -> Data {
        guard expected == nil || ended else { throw PTPError.invalidPacket }
        return received
    }
}

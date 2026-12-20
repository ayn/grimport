import Foundation
import Network

private final class PTPConnection: Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "GRImport.PTPIP")

    init(host: String) {
        connection = NWConnection(host: NWEndpoint.Host(host), port: 15740, using: .tcp)
    }

    private func deadline(_ seconds: Int?) -> Task<Void, Never>? {
        guard let seconds else { return nil }
        return Task.detached { [connection] in
            do { try await Task.sleep(for: .seconds(seconds)); connection.cancel() }
            catch { }
        }
    }

    func start() async throws {
        let timer = deadline(20)
        defer { timer?.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.stateUpdateHandler = { [connection] state in
                    switch state {
                    case .ready:
                        connection.stateUpdateHandler = nil
                        continuation.resume()
                    case .failed(let error):
                        connection.stateUpdateHandler = nil
                        continuation.resume(throwing: error)
                    case .cancelled:
                        connection.stateUpdateHandler = nil
                        continuation.resume(throwing: PTPError.disconnected)
                    default: break
                    }
                }
                connection.start(queue: queue)
            }
        } onCancel: { connection.cancel() }
    }

    func send(_ packet: PTPIPPacket) async throws {
        let timer = deadline(20)
        defer { timer?.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.send(content: packet.encoded(), completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                })
            }
        } onCancel: { connection.cancel() }
    }

    func receive(timeout: Int? = 30) async throws -> PTPIPPacket {
        let timer = deadline(timeout)
        defer { timer?.cancel() }
        return try await withTaskCancellationHandler {
            var header = PTPReader(try await exact(8))
            let length = Int(try header.u32())
            let type = try header.u32()
            guard length >= 8, length <= PTPIPPacket.maximumLength else { throw PTPError.invalidPacket }
            return PTPIPPacket(type: type, payload: try await exact(length - 8))
        } onCancel: { connection.cancel() }
    }

    private func exact(_ length: Int) async throws -> Data {
        var bytes = Data()
        bytes.reserveCapacity(length)
        while bytes.count < length {
            let amount = min(length - bytes.count, 256 * 1024)
            let chunk: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: amount, maximumLength: amount) { data, _, _, error in
                    if let error { continuation.resume(throwing: error) }
                    else if let data, !data.isEmpty { continuation.resume(returning: data) }
                    else { continuation.resume(throwing: PTPError.disconnected) }
                }
            }
            bytes.append(chunk)
        }
        return bytes
    }

    func cancel() { connection.cancel() }
}

/// A read-only PTP/IP session for the Canon protocol feasibility test.
/// Network operations are serialized and data sizes are bounded before use.
public actor PTPIPSession {
    private let command: PTPConnection
    private let event: PTPConnection
    private let guid: UUID
    private var nextTransaction: UInt32 = 1
    private var opened = false
    private var inFlight = false
    private var eventTask: Task<Void, Never>?

    public init(host: String, initiator: UUID) throws {
        guard Self.isLocalIPv4(host) else { throw PTPError.invalidAddress }
        command = PTPConnection(host: host)
        event = PTPConnection(host: host)
        guid = initiator
    }

    static func isLocalIPv4(_ host: String) -> Bool {
        guard let address = IPv4Address(host) else { return false }
        let bytes = Array(address.rawValue)
        return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1])) ||
            (bytes[0] == 192 && bytes[1] == 168) || (bytes[0] == 169 && bytes[1] == 254)
    }

    public func open() async throws {
        guard !opened, !inFlight else { throw PTPError.busy }
        inFlight = true
        defer { inFlight = false }
        do {
            try await command.start()
            try await command.send(.initCommand(guid: guid, name: "GRImport"))
            let ack = try await command.receive(timeout: 60)
            if ack.type == 5 {
                var reader = PTPReader(ack.payload)
                throw PTPError.rejected(try reader.u32())
            }
            guard ack.type == 2 else { throw PTPError.invalidPacket }
            var reader = PTPReader(ack.payload)
            let number = try reader.u32()
            try await event.start()
            try await event.send(.initEvent(connection: number))
            let eventAck = try await event.receive()
            guard eventAck.type == 4 else { throw PTPError.invalidPacket }
            eventTask = Task { [event] in
                do {
                    while !Task.isCancelled {
                        let packet = try await event.receive(timeout: nil)
                        if packet.type == 13 { try await event.send(PTPIPPacket(type: 14, payload: Data())) }
                    }
                } catch { event.cancel() }
            }
            _ = try await operation(0x1002, transaction: 0, parameters: [1], limit: 1024)
            opened = true
        } catch {
            shutdown()
            throw error
        }
    }

    /// Only enumerating, metadata, thumbnail, original and partial-read operations are available.
    func read(_ opcode: UInt16, parameters: [UInt32] = [], limit: Int = 8 * 1024 * 1024) async throws -> (data: Data, parameters: [UInt32]) {
        let allowed: Set<UInt16> = [0x1001, 0x1004, 0x1005, 0x1007, 0x1008, 0x1009, 0x100a, 0x101b,
                                   0x9101, 0x9102, 0x9103, 0x9104, 0x9107, 0x9108, 0x9109, 0x910a]
        guard allowed.contains(opcode), parameters.count <= 5, limit > 0, limit <= 128 * 1024 * 1024 else { throw PTPError.unsupported }
        guard opened, !inFlight else { throw PTPError.busy }
        inFlight = true
        defer { inFlight = false }
        let transaction = nextTransaction
        nextTransaction &+= 1
        do { return try await operation(opcode, transaction: transaction, parameters: parameters, limit: limit) }
        catch let error as PTPError {
            // A status rejection ends a transaction cleanly; other protocol failures invalidate the session.
            if case .operationFailed = error { throw error }
            shutdown()
            throw error
        } catch { shutdown(); throw error }
    }

    private func operation(_ code: UInt16, transaction: UInt32, parameters: [UInt32], limit: Int) async throws -> (data: Data, parameters: [UInt32]) {
        try await command.send(.operation(code: code, transaction: transaction, parameters: parameters))
        var collector = PTPDataCollector(transaction: transaction, limit: limit)
        while true {
            try Task.checkCancellation()
            let packet = try await command.receive()
            switch packet.type {
            case 7:
                let response = try packet.checkResponse(transaction: transaction)
                return (try collector.complete(), response)
            case 9, 10, 12: try collector.accept(packet)
            case 8: continue // Event notification; the read-only diagnostic does not act on it.
            case 13: try await command.send(PTPIPPacket(type: 14, payload: Data()))
            default: throw PTPError.invalidPacket
            }
        }
    }

    public func close() async {
        if opened, !inFlight {
            inFlight = true
            _ = try? await operation(0x1003, transaction: nextTransaction, parameters: [], limit: 1024)
            inFlight = false
        }
        shutdown()
    }

    private func shutdown() {
        opened = false
        eventTask?.cancel()
        eventTask = nil
        event.cancel()
        command.cancel()
    }
}

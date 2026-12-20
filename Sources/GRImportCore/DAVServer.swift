import Foundation
import Network

/// Small HTTP/1.1 listener for the read-only local volume experiment.
/// One request per connection; no remote binding or write methods.
public final class DAVServer: Sendable {
    private let listener: NWListener
    private let volume: DAVVolume

    public init(volume: DAVVolume) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        self.volume = volume
    }

    public func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [volume] connection in
            RequestConnection(connection: connection, volume: volume).start()
        }
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    if let port = listener.port { continuation.resume(returning: port.rawValue) }
                    else { continuation.resume(throwing: CameraError.invalidResponse) }
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                case .cancelled:
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: CancellationError())
                default: break
                }
            }
            listener.start(queue: DispatchQueue(label: "GRImport.DAV.listener"))
        }
    }

    public func stop() { listener.cancel() }
    deinit { listener.cancel() }
}

private final class RequestConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let volume: DAVVolume
    // Only the connection's serial queue accesses mutable request state.
    private let queue = DispatchQueue(label: "GRImport.DAV.request")
    private var input = Data()
    private var continued = false

    init(connection: NWConnection, volume: DAVVolume) {
        self.connection = connection
        self.volume = volume
    }

    func start() {
        connection.start(queue: queue)
        queue.async { self.receive() }
        queue.asyncAfter(deadline: .now() + 300) { [connection] in connection.cancel() }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, complete, error in
            if let error { _ = error; connection.cancel(); return }
            if let data { input.append(data) }
            guard input.count <= 96 * 1024 else { send(DAVResponse(status: 413)); return }
            if process() { return }
            if complete { connection.cancel() } else { receive() }
        }
    }

    /// Returns true after sending a response. Otherwise wait for more request bytes.
    private func process() -> Bool {
        guard let separator = input.range(of: Data([13, 10, 13, 10])) else {
            if input.count > 32 * 1024 { send(DAVResponse(status: 413)); return true }
            return false
        }
        guard separator.lowerBound <= 32 * 1024,
              let head = String(data: input.prefix(separator.lowerBound), encoding: .utf8) else {
            send(DAVResponse(status: 400)); return true
        }
        let lines = head.components(separatedBy: "\r\n")
        let request = lines[0].split(separator: " ")
        guard request.count == 3, request[2] == "HTTP/1.1" || request[2] == "HTTP/1.0" else {
            send(DAVResponse(status: 400)); return true
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let pair = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, !pair[0].isEmpty else { send(DAVResponse(status: 400)); return true }
            let key = pair[0].lowercased()
            let value = pair[1].trimmingCharacters(in: .whitespaces)
            if key == "content-length", let previous = headers[key], previous != value {
                send(DAVResponse(status: 400)); return true
            }
            headers[key] = value
        }
        guard headers["transfer-encoding"] == nil,
              let bodyLength = Int(headers["content-length"] ?? "0"), bodyLength >= 0, bodyLength <= 64 * 1024 else {
            send(DAVResponse(status: 400)); return true
        }
        if input.count < separator.upperBound + bodyLength {
            if headers["expect"]?.lowercased() == "100-continue", !continued {
                continued = true
                connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent)
            }
            return false
        }
        let method = String(request[0])
        let target = String(request[1])
        Task { [self] in
            let response = await volume.respond(method: method, target: target, headers: headers)
            queue.async { self.send(response) }
        }
        return true
    }

    private func send(_ response: DAVResponse) {
        let reasons = [200: "OK", 206: "Partial Content", 207: "Multi-Status", 400: "Bad Request",
                       403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed", 413: "Content Too Large",
                       416: "Range Not Satisfiable", 500: "Internal Server Error", 503: "Service Unavailable"]
        var headers = response.headers
        headers["Content-Length"] = headers["Content-Length"] ?? String(response.body.count)
        headers["Connection"] = "close"
        let head = "HTTP/1.1 \(response.status) \(reasons[response.status] ?? "Error")\r\n" + headers.sorted(by: { $0.key < $1.key }).map { "\($0.key): \($0.value)\r\n" }.joined() + "\r\n"
        connection.send(content: Data(head.utf8), completion: .contentProcessed { [connection] error in
            guard error == nil, !response.body.isEmpty else { connection.cancel(); return }
            connection.send(content: response.body, completion: .contentProcessed { _ in connection.cancel() })
        })
    }
}

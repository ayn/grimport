import Foundation
import Network
import XCTest
@testable import GRImportCore

final class DownloadProgressTests: XCTestCase {
    @MainActor
    func testSlowHTTPDownloadReportsBytesBeforeCompletion() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "GRImport.SlowHTTP")
        defer { listener.cancel() }
        let chunk = Data(repeating: 0x45, count: 256 * 1024)
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, _, _ in
                var first = Data("HTTP/1.1 200 OK\r\nContent-Length: \(chunk.count * 2)\r\nConnection: close\r\n\r\n".utf8)
                first.append(chunk)
                connection.send(content: first, completion: .contentProcessed { _ in
                    queue.asyncAfter(deadline: .now() + .milliseconds(800)) {
                        connection.send(content: chunk, completion: .contentProcessed { _ in connection.cancel() })
                    }
                })
            }
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    if let port = listener.port { continuation.resume(returning: port.rawValue) }
                    else { continuation.resume(throwing: CameraError.invalidResponse) }
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let events = ProgressEvents()
        let request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/original")!)
        let (file, _) = try await DownloadProgress().download(session: session, request: request,
                                                             expected: Int64(chunk.count * 2)) { bytes, expected in
            events.append(bytes: bytes, expected: expected)
        }
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertEqual(try Data(contentsOf: file), chunk + chunk)
        XCTAssertTrue(events.values().contains { $0.bytes > 0 && $0.bytes < Int64(chunk.count * 2) })
    }
}

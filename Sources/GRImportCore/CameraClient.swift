import CryptoKit
import Foundation

public enum Storage: String, Sendable, CaseIterable {
    case internalMemory = "in"
    case card = "sd1"
}

public enum CameraError: Error, LocalizedError, Equatable {
    case unsafeName
    case invalidResponse
    case httpStatus(Int)
    case invalidOriginal
    case incompleteDownload
    case existingFile
    case cameraChanged

    public var errorDescription: String? {
        switch self {
        case .unsafeName: "Invalid camera file or directory name."
        case .invalidResponse: "Unexpected camera response."
        case .httpStatus(let status): "Camera returned HTTP \(status)."
        case .invalidOriginal: "Downloaded content does not match the requested original format."
        case .incompleteDownload: "The download length did not match the expected size."
        case .existingFile: "The destination file already exists."
        case .cameraChanged: "The camera changed since this volume was mounted."
        }
    }
}

public struct Photo: Hashable, Sendable {
    public let storage: Storage
    public let directory: String
    public let filename: String

    public init(storage: Storage, directory: String, filename: String) throws {
        for name in [directory, filename] {
            guard name.utf8.count <= 255,
                  name.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._-]*\z"#, options: .regularExpression) != nil else {
                throw CameraError.unsafeName
            }
        }
        self.storage = storage
        self.directory = directory
        self.filename = filename
    }
}

public enum FileVariant: Sendable, Equatable {
    case original
    case thumbnail
}

public struct TransferReceipt: Sendable {
    public let file: URL
    public let bytes: Int64
    public let expectedBytes: Int64?
    public let metadataBytes: Int64?
    public let seconds: Double
    public let sha256: String
}

public struct RangeResult: Sendable {
    public let status: Int
    public let contentRange: String?
    public let bytes: Int64
    public let supported: Bool
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

final class DownloadProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDownloadTask?
    private var cancelled = false

    func cancel() {
        let active = lock.withLock {
            cancelled = true
            return task
        }
        active?.cancel()
    }

    func download(session: URLSession, request: URLRequest, expected: Int64?,
                  report: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> (URL, URLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.downloadTask(with: request) { temporary, response, error in
                    if let error { continuation.resume(throwing: error); return }
                    guard let temporary, let response else {
                        continuation.resume(throwing: CameraError.invalidResponse)
                        return
                    }
                    let destination = FileManager.default.temporaryDirectory.appendingPathComponent("grimport-transfer-\(UUID().uuidString)")
                    do {
                        // The completion-handler URL is valid only during the callback.
                        try FileManager.default.moveItem(at: temporary, to: destination)
                        continuation.resume(returning: (destination, response))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
                let shouldCancel = lock.withLock {
                    self.task = task
                    return cancelled
                }
                if shouldCancel { task.cancel() }
                task.resume()
                // Foundation's task counters are safe to observe while the OS streams to disk.
                Task {
                    var previous: Int64 = 0
                    while task.state != .completed && task.state != .canceling {
                        let bytes = task.countOfBytesReceived
                        if bytes > previous {
                            previous = bytes
                            let responseSize = task.countOfBytesExpectedToReceive
                            report(bytes, expected ?? (responseSize > 0 ? responseSize : nil))
                        }
                        try? await Task.sleep(for: .milliseconds(200))
                    }
                }
            }
        } onCancel: {
            self.cancel()
        }
    }
}

struct CameraPhotoMetadata: Decodable, Sendable {
    let errCode: Int
    let size: Int64
    let datetime: String?
}

struct CameraIdentity: Equatable, Sendable {
    let model: String
    let serial: String
}

public final class CameraClient: Sendable {
    private let session: URLSession

    public convenience init() { self.init(configuration: .ephemeral) }

    // Tests can install a synthetic URLProtocol. Production uses only the camera-local endpoint.
    init(configuration: URLSessionConfiguration) {
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.connectionProxyDictionary = [:]
        configuration.httpMaximumConnectionsPerHost = 2
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 300
        session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    private static func request(_ path: String, query: [URLQueryItem] = []) -> URLRequest {
        var components = URLComponents()
        components.scheme = "http"
        components.host = "192.168.0.1"
        components.path = path
        if !query.isEmpty { components.queryItems = query }
        var request = URLRequest(url: components.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }

    static func fileRequest(_ photo: Photo, variant: FileVariant) -> URLRequest {
        var query = [URLQueryItem(name: "storage", value: photo.storage.rawValue)]
        if variant == .thumbnail { query.append(URLQueryItem(name: "size", value: "thumb")) }
        return request("/v1/photos/\(photo.directory)/\(photo.filename)", query: query)
    }

    private static func checked(_ response: URLResponse, status: Int = 200) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw CameraError.invalidResponse }
        guard http.statusCode == status else { throw CameraError.httpStatus(http.statusCode) }
        return http
    }

    private func data(_ request: URLRequest) async throws -> Data {
        let (contents, response) = try await session.data(for: request)
        _ = try Self.checked(response)
        guard contents.count <= 16 * 1024 * 1024 else { throw CameraError.invalidResponse }
        return contents
    }

    public func ping() async throws { _ = try await data(Self.request("/v1/ping")) }

    public func properties() async throws -> Data { try await data(Self.request("/v1/props")) }

    func identity() async throws -> CameraIdentity {
        struct Properties: Decodable {
            let errCode: Int
            let model: String
            let serialNo: String
        }
        let properties = try JSONDecoder().decode(Properties.self, from: await self.properties())
        guard properties.errCode == 200, properties.model.hasPrefix("RICOH GR"),
              !properties.serialNo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CameraError.invalidResponse
        }
        return CameraIdentity(model: properties.model, serial: properties.serialNo)
    }

    func openStatusChannel() -> CameraStatusChannel {
        let url = URL(string: "ws://192.168.0.1/v1/changes")!
        return CameraStatusChannel(socket: session.webSocketTask(with: url))
    }

    public func thumbnailData(_ photo: Photo) async throws -> Data {
        let contents = try await data(Self.fileRequest(photo, variant: .thumbnail))
        try Self.validateOriginal(prefix: contents.prefix(16), filename: "thumbnail.jpg",
                                  length: Int64(contents.count), expectedLength: nil)
        return contents
    }

    public func metadata(_ photo: Photo) async throws -> Data {
        try await data(Self.request("/v1/photos/\(photo.directory)/\(photo.filename)/info", query: [
            URLQueryItem(name: "storage", value: photo.storage.rawValue)
        ]))
    }

    func photoOrientation(_ photo: Photo) async throws -> Int? {
        struct Orientation: Decodable {
            let errCode: Int
            let orientation: Int?
        }
        let info = try JSONDecoder().decode(Orientation.self, from: await metadata(photo))
        guard info.errCode == 200 else { throw CameraError.invalidResponse }
        return info.orientation.flatMap { (1...8).contains($0) ? $0 : nil }
    }

    func photoMetadata(_ photo: Photo) async throws -> CameraPhotoMetadata {
        let info = try JSONDecoder().decode(CameraPhotoMetadata.self, from: await metadata(photo))
        guard info.errCode == 200, info.size > 0 else { throw CameraError.invalidResponse }
        return info
    }

    public func originalSize(_ photo: Photo) async throws -> Int64 {
        try await photoMetadata(photo).size
    }

    public func list(_ storage: Storage) async throws -> [Photo] {
        let listing = try await data(Self.request("/v1/photos", query: [URLQueryItem(name: "storage", value: storage.rawValue)]))
        return try Self.parseListing(listing, storage: storage)
    }

    static func parseListing(_ data: Data, storage: Storage) throws -> [Photo] {
        struct Listing: Decodable {
            struct Directory: Decodable { let name: String; let files: [String] }
            let dirs: [Directory]
        }
        let listing = try JSONDecoder().decode(Listing.self, from: data)
        let photos = try listing.dirs.flatMap { dir in
            try dir.files.map { try Photo(storage: storage, directory: dir.name, filename: $0) }
        }
        guard Set(photos).count == photos.count else { throw CameraError.invalidResponse }
        return photos
    }

    static func validRange(status: Int, contentRange: String?, actualBytes: Int64) -> Bool {
        guard status == 206, actualBytes == 1024, let contentRange,
              contentRange.hasPrefix("bytes 0-1023/"),
              let total = Int64(contentRange.dropFirst("bytes 0-1023/".count)) else { return false }
        return total >= 1024
    }

    public func probeRange(_ photo: Photo) async throws -> RangeResult {
        var request = Self.fileRequest(photo, variant: .original)
        request.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        let (file, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: file) }
        guard let http = response as? HTTPURLResponse else { throw CameraError.invalidResponse }
        let bytes = try Self.fileSize(file)
        let range = http.value(forHTTPHeaderField: "Content-Range")
        return RangeResult(status: http.statusCode, contentRange: range, bytes: bytes,
                           supported: Self.validRange(status: http.statusCode, contentRange: range, actualBytes: bytes))
    }

    private static func fileSize(_ file: URL) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard let size = attributes[.size] as? NSNumber else { throw CameraError.invalidResponse }
        return size.int64Value
    }

    static func validateOriginal(prefix: Data, filename: String, length: Int64, expectedLength: Int64?) throws {
        guard length > 0, expectedLength == nil || expectedLength == length else {
            throw CameraError.incompleteDownload
        }
        let extensionName = (filename as NSString).pathExtension.lowercased()
        switch extensionName {
        case "dng":
            let header = Array(prefix.prefix(4))
            guard [[UInt8](arrayLiteral: 0x49, 0x49, 0x2a, 0), [0x4d, 0x4d, 0, 0x2a],
                   [0x49, 0x49, 0x2b, 0], [0x4d, 0x4d, 0, 0x2b]].contains(header) else {
                throw CameraError.invalidOriginal
            }
        case "jpg", "jpeg":
            guard prefix.starts(with: [0xff, 0xd8, 0xff]) else { throw CameraError.invalidOriginal }
        case "mov", "mp4":
            guard prefix.count >= 8, prefix[4..<8] == Data("ftyp".utf8) else { throw CameraError.invalidOriginal }
        default: throw CameraError.invalidOriginal
        }
    }

    public func download(_ photo: Photo, variant: FileVariant = .original, into directory: URL,
                         onProgress: (@Sendable (Int64, Int64?) -> Void)? = nil) async throws -> TransferReceipt {
        let manager = FileManager.default
        let name = variant == .thumbnail ? photo.filename + ".thumb.jpg" : photo.filename
        let destination = directory.appendingPathComponent(name, isDirectory: false)
        guard !manager.fileExists(atPath: destination.path) else { throw CameraError.existingFile }
        let started = Date()
        let metadataBytes = variant == .original ? try await originalSize(photo) : nil
        onProgress?(0, metadataBytes)
        let request = Self.fileRequest(photo, variant: variant)
        let temporary: URL
        let response: URLResponse
        if let onProgress {
            (temporary, response) = try await DownloadProgress().download(session: session, request: request,
                                                                          expected: metadataBytes, report: onProgress)
        } else {
            (temporary, response) = try await session.download(for: request)
        }
        defer { try? manager.removeItem(at: temporary) }
        let http = try Self.checked(response)
        let bytes = try Self.fileSize(temporary)
        let expected = http.expectedContentLength >= 0 ? http.expectedContentLength : nil
        guard metadataBytes == nil || metadataBytes == bytes else { throw CameraError.incompleteDownload }
        let handle = try FileHandle(forReadingFrom: temporary)
        defer { try? handle.close() }
        let prefix = try handle.read(upToCount: 16) ?? Data()
        try Self.validateOriginal(prefix: prefix, filename: name, length: bytes, expectedLength: expected)
        try handle.seek(toOffset: 0)
        var digest = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty { digest.update(data: chunk) }
        try Task.checkCancellation()
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let staging = directory.appendingPathComponent(".grimport-\(UUID().uuidString).partial")
        defer { try? manager.removeItem(at: staging) }
        try manager.copyItem(at: temporary, to: staging)
        if let modified = http.value(forHTTPHeaderField: "Last-Modified") {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            if let date = formatter.date(from: modified) {
                try manager.setAttributes([.modificationDate: date], ofItemAtPath: staging.path)
            }
        }
        try Task.checkCancellation()
        // A hard link publishes the completed file atomically and fails if the name already exists.
        try manager.linkItem(at: staging, to: destination)
        onProgress?(bytes, metadataBytes ?? expected)
        return TransferReceipt(file: destination, bytes: bytes, expectedBytes: expected, metadataBytes: metadataBytes,
                               seconds: Date().timeIntervalSince(started), sha256: digest.finalize().map { String(format: "%02x", $0) }.joined())
    }
}


/// Optional read-only camera event connection. Its failure does not prevent
/// HTTP transfers, and event payloads are neither stored nor logged.
final class CameraStatusChannel: Sendable {
    private let socket: URLSessionWebSocketTask
    private let receiveTask: Task<Void, Never>

    init(socket: URLSessionWebSocketTask) {
        self.socket = socket
        socket.maximumMessageSize = 64 * 1024
        socket.resume()
        receiveTask = Task {
            do {
                while !Task.isCancelled { _ = try await socket.receive() }
            } catch {}
            socket.cancel(with: .normalClosure, reason: nil)
        }
    }

    func stop() {
        receiveTask.cancel()
        socket.cancel(with: .normalClosure, reason: nil)
    }

    deinit { stop() }
}

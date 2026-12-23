import CoreGraphics
import Foundation

public struct CameraCapture: Identifiable, Sendable {
    public let id: String
    public let files: [Photo]
    public var name: String { (files[0].filename as NSString).deletingPathExtension }
    public var storage: Storage { files[0].storage }

    public func originals(format: LiveSelection.Format) -> [Photo] {
        switch format {
        case .both: return files
        case .raw: return files.filter { ($0.filename as NSString).pathExtension.lowercased() == "dng" }
        case .jpeg: return files.filter { ["jpg", "jpeg"].contains(($0.filename as NSString).pathExtension.lowercased()) }
        }
    }
}

/// A read-only snapshot of one connected camera, with thumbnails kept separate
/// from the originals staged for Lightroom.
public struct PickerSession: Sendable {
    public let captures: [CameraCapture]
    private let client: CameraClient
    private let identity: CameraIdentity
    private let ensureLink: @Sendable () async throws -> Void

    public static func connect(client: CameraClient = CameraClient()) async throws -> PickerSession {
        try await connect(client: client, expectedIdentity: nil)
    }

    static func connect(client: CameraClient, expectedIdentity: CameraIdentity?,
                        ensureLink: @escaping @Sendable () async throws -> Void = {}) async throws -> PickerSession {
        try await ensureLink()
        let identity = try await client.identity()
        guard expectedIdentity == nil || expectedIdentity == identity else { throw CameraError.cameraChanged }
        var photos: [Photo] = []
        for storage in Storage.allCases {
            photos += try await client.list(storage).filter { LiveSelection.all.includes($0) }
        }
        guard try await client.identity() == identity else { throw CameraError.cameraChanged }
        let grouped = Dictionary(grouping: photos) { photo in
            let stem = (photo.filename as NSString).deletingPathExtension.lowercased()
            return "\(photo.storage.rawValue)/\(photo.directory)/\(stem)"
        }
        let captures = grouped.map { key, files in
            CameraCapture(id: key, files: files.sorted { $0.filename < $1.filename })
        }.sorted { $0.id > $1.id }
        return PickerSession(captures: captures, client: client, identity: identity, ensureLink: ensureLink)
    }

    private func previewPhoto(captureID: String) throws -> Photo {
        guard let capture = captures.first(where: { $0.id == captureID }),
              let photo = capture.originals(format: .jpeg).first ?? capture.files.first else {
            throw CameraError.invalidResponse
        }
        return photo
    }

    public func thumbnail(captureID: String) async throws -> Data {
        let photo = try previewPhoto(captureID: captureID)
        try await checkCamera()
        let preview = try await client.thumbnailData(photo)
        try await checkCamera()
        return preview
    }

    public func previewImage(captureID: String) async throws -> CGImage? {
        let photo = try previewPhoto(captureID: captureID)
        try await checkCamera()
        let data = try await client.thumbnailData(photo)
        let orientation: Int?
        if PreviewImage.hasEmbeddedOrientation(data) {
            orientation = nil
        } else {
            // Orientation is optional and older firmware may not return it.
            orientation = try? await client.photoOrientation(photo)
        }
        try Task.checkCancellation()
        try await checkCamera()
        return PreviewImage.decode(data, fallbackOrientation: orientation)
    }

    public func stage(captureIDs: Set<String>, format: LiveSelection.Format, into root: URL,
                      onProgress: @Sendable (Int, Int) async -> Void = { _, _ in },
                      onFileProgress: @escaping @Sendable (Int, Int64, Int64?) -> Void = { _, _, _ in },
                      onRetry: @Sendable (Int) async -> Void = { _ in }) async throws -> URL {
        let selected = captures.filter { captureIDs.contains($0.id) }
        guard !selected.isEmpty, selected.count == captureIDs.count else { throw CameraError.invalidResponse }
        let photos = selected.flatMap { $0.originals(format: format) }
        guard !photos.isEmpty else { throw CameraError.invalidResponse }
        try await checkCamera()
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let batchID = UUID().uuidString
        let staging = root.appendingPathComponent(".\(batchID).partial")
        let destination = root.appendingPathComponent(batchID)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }
        for (index, photo) in photos.enumerated() {
            try Task.checkCancellation()
            let folder = staging.appendingPathComponent(photo.storage.rawValue)
                .appendingPathComponent("DCIM").appendingPathComponent(photo.directory)
            try await transfer(photo, into: folder, onProgress: { received, expected in
                onFileProgress(index, received, expected)
            }, onRetry: { await onRetry(index) })
            await onProgress(index + 1, photos.count)
        }
        try Task.checkCancellation()
        try manager.moveItem(at: staging, to: destination)
        return destination
    }

    private func transfer(_ photo: Photo, into folder: URL,
                          onProgress: @escaping @Sendable (Int64, Int64?) -> Void,
                          onRetry: @Sendable () async -> Void) async throws {
        for attempt in 0..<3 {
            try Task.checkCancellation()
            var receipt: TransferReceipt?
            do {
                try await checkCamera()
                receipt = try await client.download(photo, into: folder, onProgress: onProgress)
                try await checkCamera()
                return
            } catch let error as URLError where attempt < 2 && Self.isRetryable(error) {
                // The camera may have disconnected during the post-transfer
                // identity check. Remove only this staged copy before retrying.
                if let receipt { try FileManager.default.removeItem(at: receipt.file) }
                try Task.checkCancellation()
                await onRetry()
                try await Task.sleep(for: .seconds(attempt + 1))
            }
        }
    }

    private static func isRetryable(_ error: URLError) -> Bool {
        [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost].contains(error.code)
    }

    private func checkCamera() async throws {
        try await ensureLink()
        guard try await client.identity() == identity else { throw CameraError.cameraChanged }
    }
}

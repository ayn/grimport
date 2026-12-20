import Foundation

/// Per-mount disk cache. A camera file is fetched once for simultaneous readers.
public actor OriginalCache {
    private struct Cached {
        let file: URL
        let size: Int
        var access: UInt64
    }

    private struct Pending {
        let task: Task<URL, Error>
        var readers: Int
    }

    private let folder: URL
    private let maximumBytes: Int
    private let download: @Sendable (Photo, URL) async throws -> URL
    private var completed: [Photo: Cached] = [:]
    private var pending: [Photo: Pending] = [:]
    private var access: UInt64 = 0

    public init(maximumBytes: Int = 2 * 1024 * 1024 * 1024,
                download: @escaping @Sendable (Photo, URL) async throws -> URL) throws {
        guard maximumBytes > 0 else { throw CameraError.invalidResponse }
        self.maximumBytes = maximumBytes
        self.download = download
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("grimport-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    public func read(_ photo: Photo, size: Int, range: Range<Int>) async throws -> Data {
        guard size > 0, size <= maximumBytes, range.lowerBound >= 0, range.upperBound <= size else {
            throw CameraError.invalidResponse
        }
        if completed[photo] != nil {
            return try readCached(photo, range: range)
        }

        if pending[photo] == nil {
            let destination = folder.appendingPathComponent(UUID().uuidString)
            let task = Task { [download] in
                do {
                    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false,
                                                           attributes: [.posixPermissions: 0o700])
                    let file = try await download(photo, destination)
                    let values = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                    guard file == destination.appendingPathComponent(photo.filename),
                          values.isRegularFile == true, values.isSymbolicLink == false,
                          values.fileSize == size else { throw CameraError.incompleteDownload }
                    return file
                } catch {
                    try? FileManager.default.removeItem(at: destination)
                    throw error
                }
            }
            pending[photo] = Pending(task: task, readers: 0)
        }
        pending[photo]!.readers += 1
        defer {
            pending[photo]!.readers -= 1
            if pending[photo]!.readers == 0 { pending.removeValue(forKey: photo) }
            evict()
        }
        let file = try await pending[photo]!.task.value
        if completed[photo] == nil {
            completed[photo] = Cached(file: file, size: size, access: access)
        }
        return try readCached(photo, range: range)
    }

    private func readCached(_ photo: Photo, range: Range<Int>) throws -> Data {
        guard let entry = completed[photo] else { throw CameraError.invalidResponse }
        access += 1
        completed[photo]!.access = access
        let handle = try FileHandle(forReadingFrom: entry.file)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(range.lowerBound))
        guard let data = try handle.read(upToCount: range.count), data.count == range.count else {
            throw CameraError.incompleteDownload
        }
        return data
    }

    private func evict() {
        var total = completed.values.reduce(0) { $0 + $1.size }
        for (photo, entry) in completed.sorted(by: { $0.value.access < $1.value.access }) {
            guard total > maximumBytes else { break }
            guard pending[photo] == nil else { continue }
            do {
                try FileManager.default.removeItem(at: entry.file.deletingLastPathComponent())
                completed.removeValue(forKey: photo)
                total -= entry.size
            } catch {
                // A failed removal remains accounted for and can be retried after the next read.
            }
        }
    }
}

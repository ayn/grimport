import Foundation

public struct DAVResponse: Sendable {
    public let status: Int
    public var headers: [String: String] = [:]
    public var body = Data()
}

/// Single-session read-only volume with local or lazily fetched original files.
public struct DAVVolume: Sendable {
    public let root: String
    private let entries: [String: Entry]
    private let allow = "OPTIONS, PROPFIND, GET, HEAD"

    private struct Entry: Sendable {
        let name: String
        let read: (@Sendable (Range<Int>) async throws -> Data)?
        let length: Int
        let modified: Date
        let contentType: String
        var isDirectory: Bool { read == nil }
    }

    public init(files: [URL], session: String = UUID().uuidString) throws {
        guard session.range(of: #"\A[A-Za-z0-9-]+\z"#, options: .regularExpression) != nil,
              session.utf8.count <= 128, !files.isEmpty else { throw CameraError.unsafeName }
        root = "/\(session)/"
        let now = Date()
        var entries = [String: Entry]()
        for (path, name) in [(root, "RICOH GR IV"), (root + "DCIM/", "DCIM"), (root + "DCIM/100RICOH/", "100RICOH")] {
            entries[path] = Entry(name: name, read: nil, length: 0, modified: now, contentType: "httpd/unix-directory")
        }
        for file in files {
            let filename = file.lastPathComponent
            _ = try Photo(storage: .card, directory: "100RICOH", filename: filename)
            let ext = file.pathExtension.lowercased()
            guard ["dng", "jpg", "jpeg"].contains(ext), !filename.lowercased().hasSuffix(".thumb.jpg") else {
                throw CameraError.invalidOriginal
            }
            let value = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
            guard value.isRegularFile == true, value.isSymbolicLink == false,
                  let size = value.fileSize, size > 0, size <= 128 * 1024 * 1024 else {
                throw CameraError.invalidOriginal
            }
            let path = root + "DCIM/100RICOH/" + filename
            guard entries[path] == nil else { throw CameraError.existingFile }
            entries[path] = Entry(name: filename, read: { range in try Self.readFile(file, range: range) }, length: size,
                                  modified: value.contentModificationDate ?? now,
                                  contentType: ext == "dng" ? "image/x-adobe-dng" : "image/jpeg")
        }
        self.entries = entries
    }

    public init(photos: [Photo: Int], cache: OriginalCache, session: String = UUID().uuidString) throws {
        guard session.range(of: #"\A[A-Za-z0-9-]+\z"#, options: .regularExpression) != nil,
              session.utf8.count <= 128 else { throw CameraError.unsafeName }
        root = "/\(session)/"
        let now = Date()
        var entries: [String: Entry] = [:]
        func directory(_ path: String, name: String) {
            entries[path] = Entry(name: name, read: nil, length: 0, modified: now, contentType: "httpd/unix-directory")
        }
        directory(root, name: "RICOH GR IV")
        for (photo, size) in photos {
            let ext = (photo.filename as NSString).pathExtension.lowercased()
            guard ["dng", "jpg", "jpeg"].contains(ext), !photo.filename.lowercased().hasSuffix(".thumb.jpg"),
                  size > 0, size <= 128 * 1024 * 1024 else { throw CameraError.invalidOriginal }
            let storage = root + photo.storage.rawValue + "/"
            let dcim = storage + "DCIM/"
            let folder = dcim + photo.directory + "/"
            directory(storage, name: photo.storage.rawValue)
            directory(dcim, name: "DCIM")
            directory(folder, name: photo.directory)
            entries[folder + photo.filename] = Entry(name: photo.filename,
                read: { range in try await cache.read(photo, size: size, range: range) },
                length: size, modified: now, contentType: ext == "dng" ? "image/x-adobe-dng" : "image/jpeg")
        }
        self.entries = entries
    }

    public static func live(client: CameraClient,
                            onIndexed: @Sendable (Int) -> Void = { _ in },
                            onTransfer: @escaping @Sendable (Int64, Double) -> Void = { _, _ in }) async throws -> DAVVolume {
        try await client.ping()
        let identity = try await client.identity()
        var files: [Photo: Int] = [:]
        for storage in Storage.allCases {
            for photo in try await client.list(storage) {
                let ext = (photo.filename as NSString).pathExtension.lowercased()
                guard ["dng", "jpg", "jpeg"].contains(ext), !photo.filename.lowercased().hasSuffix(".thumb.jpg") else { continue }
                let size = try await client.originalSize(photo)
                guard size <= 128 * 1024 * 1024 else { throw CameraError.invalidOriginal }
                files[photo] = Int(size)
            }
        }
        guard try await client.identity() == identity else { throw CameraError.cameraChanged }
        let cache = try OriginalCache { photo, folder in
            guard try await client.identity() == identity else { throw CameraError.cameraChanged }
            let receipt = try await client.download(photo, into: folder)
            guard try await client.identity() == identity else { throw CameraError.cameraChanged }
            onTransfer(receipt.bytes, receipt.seconds)
            return receipt.file
        }
        onIndexed(files.count)
        return try DAVVolume(photos: files, cache: cache)
    }

    private static func readFile(_ file: URL, range: Range<Int>) throws -> Data {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(range.lowerBound))
        guard let data = try handle.read(upToCount: range.count), data.count == range.count else {
            throw CameraError.incompleteDownload
        }
        return data
    }

    private func path(_ target: String) -> String? {
        guard target.hasPrefix(root), !target.contains("?"), !target.contains("#"),
              let decoded = target.removingPercentEncoding else { return nil }
        if entries[decoded] != nil { return decoded }
        return entries[decoded + "/"] != nil ? decoded + "/" : nil
    }

    public func respond(method: String, target: String, headers: [String: String]) async -> DAVResponse {
        guard let key = path(target), let entry = entries[key] else { return DAVResponse(status: 404) }
        switch method {
        case "OPTIONS": return DAVResponse(status: 200, headers: ["DAV": "1", "Allow": allow, "MS-Author-Via": "DAV"])
        case "PROPFIND":
            guard let depth = headers["depth"], depth == "0" || depth == "1" else { return DAVResponse(status: 403) }
            let paths = depth == "1" && entry.isDirectory ? [key] + children(of: key) : [key]
            let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><D:multistatus xmlns:D=\"DAV:\">" + paths.map { properties(path: $0, entry: entries[$0]!) }.joined() + "</D:multistatus>"
            return DAVResponse(status: 207, headers: ["Content-Type": "application/xml; charset=utf-8"], body: Data(xml.utf8))
        case "HEAD", "GET":
            let fields = ["Content-Type": entry.contentType, "Content-Length": String(entry.length),
                          "Last-Modified": Self.httpDate(entry.modified), "ETag": Self.etag(entry), "Accept-Ranges": "bytes"]
            guard let read = entry.read, method == "GET" else { return DAVResponse(status: 200, headers: fields) }
            var range = 0..<entry.length
            var responseHeaders = fields
            var status = 200
            if let value = headers["range"] {
                guard let parsed = Self.parseRange(value, length: entry.length) else {
                    return DAVResponse(status: 416, headers: ["Content-Range": "bytes */\(entry.length)"])
                }
                range = parsed
                responseHeaders["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(entry.length)"
                responseHeaders["Content-Length"] = String(range.count)
                status = 206
            }
            do {
                let data = try await read(range)
                guard data.count == range.count else { return DAVResponse(status: 500) }
                return DAVResponse(status: status, headers: responseHeaders, body: data)
            } catch { return DAVResponse(status: 503) }
        default: return DAVResponse(status: 405, headers: ["Allow": allow])
        }
    }

    private func children(of parent: String) -> [String] {
        entries.keys.filter { key in
            guard key != parent, key.hasPrefix(parent) else { return false }
            let remainder = key.dropFirst(parent.count).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return !remainder.contains("/")
        }.sorted()
    }

    private func properties(path: String, entry: Entry) -> String {
        let format = ISO8601DateFormatter()
        return """
        <D:response><D:href>\(path)</D:href><D:propstat><D:prop>
        <D:displayname>\(entry.name)</D:displayname>
        <D:resourcetype>\(entry.isDirectory ? "<D:collection/>" : "")</D:resourcetype>
        <D:getcontentlength>\(entry.length)</D:getcontentlength>
        <D:getcontenttype>\(entry.contentType)</D:getcontenttype>
        <D:getlastmodified>\(Self.httpDate(entry.modified))</D:getlastmodified>
        <D:creationdate>\(format.string(from: entry.modified))</D:creationdate>
        <D:getetag>\(Self.etag(entry))</D:getetag><D:supportedlock/><D:lockdiscovery/>
        </D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
        """
    }

    private static func httpDate(_ date: Date) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return format.string(from: date)
    }

    private static func etag(_ entry: Entry) -> String {
        "\"\(entry.length)-\(Int(entry.modified.timeIntervalSince1970))\""
    }

    static func parseRange(_ header: String, length: Int) -> Range<Int>? {
        guard header.hasPrefix("bytes="), length > 0 else { return nil }
        let bounds = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2 else { return nil }
        if bounds[0].isEmpty {
            guard let suffix = Int(bounds[1]), suffix > 0 else { return nil }
            return max(0, length - min(length, suffix))..<length
        }
        guard let start = Int(bounds[0]), start >= 0, start < length else { return nil }
        if bounds[1].isEmpty { return start..<length }
        guard let end = Int(bounds[1]), end >= start else { return nil }
        return start..<(min(end, length - 1) + 1)
    }
}

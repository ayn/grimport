import Foundation

/// Restricts the visible files without changing the camera or the native import dialog.
public struct LiveSelection: Sendable {
    public enum Format: String, Sendable {
        case both, raw, jpeg
    }

    public let format: Format
    public let latestCaptures: Int?
    public static let all = LiveSelection(format: .both, maximum: nil)

    private init(format: Format, maximum: Int?) {
        self.format = format
        latestCaptures = maximum
    }

    public init(format: Format = .both, latestCaptures: Int? = nil) throws {
        guard latestCaptures.map({ $0 > 0 }) ?? true else { throw CameraError.invalidResponse }
        self.init(format: format, maximum: latestCaptures)
    }

    func includes(_ photo: Photo) -> Bool {
        let ext = (photo.filename as NSString).pathExtension.lowercased()
        if photo.filename.lowercased().hasSuffix(".thumb.jpg") { return false }
        switch format {
        case .both: return ["dng", "jpg", "jpeg"].contains(ext)
        case .raw: return ext == "dng"
        case .jpeg: return ["jpg", "jpeg"].contains(ext)
        }
    }

    func select(_ metadata: [Photo: CameraPhotoMetadata]) throws -> [Photo: Int] {
        guard let latestCaptures else { return metadata.mapValues { Int($0.size) } }

        // Camera times lack a zone. Compare their local calendar values, without assigning
        // them to files or interpreting them as an actual UTC capture timestamp.
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        formatter.isLenient = false
        var dated: [(photo: Photo, size: Int, date: Date)] = []
        for (photo, info) in metadata {
            guard let text = info.datetime, let date = formatter.date(from: text),
                  formatter.string(from: date) == text else { throw CameraError.invalidResponse }
            dated.append((photo, Int(info.size), date))
        }

        func captureKey(_ photo: Photo) -> String {
            let stem = (photo.filename as NSString).deletingPathExtension.lowercased()
            return "\(photo.storage.rawValue)/\(photo.directory)/\(stem)"
        }
        let captures = Dictionary(grouping: dated) { captureKey($0.photo) }
        let ordered = captures.compactMap { key, photos in
            photos.map(\.date).max().map { (key: key, photos: photos, date: $0) }
        }.sorted {
            if $0.date != $1.date { return $0.date > $1.date }
            return $0.key > $1.key
        }
        let visible = ordered.prefix(latestCaptures).flatMap(\.photos)
        return Dictionary(uniqueKeysWithValues: visible.map { ($0.photo, $0.size) })
    }
}

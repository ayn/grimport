import Foundation

public struct PTPObjectInfo: Sendable {
    public let handle: UInt32
    public let storage: UInt32
    public let format: UInt16
    public let size: UInt32
    public let filename: String
    public let captureDate: String
    public let modificationDate: String
    public let parent: UInt32
    public let associationType: UInt16
    public let width: UInt32
    public let height: UInt32

    public init(data: Data, handle: UInt32) throws {
        var reader = PTPReader(data)
        self.handle = handle
        storage = try reader.u32()
        format = try reader.u16()
        _ = try reader.u16() // Protection status
        size = try reader.u32()
        _ = try reader.u16() // Thumbnail format
        _ = try reader.u32() // Thumbnail size
        _ = try reader.u32() // Thumbnail width
        _ = try reader.u32() // Thumbnail height
        width = try reader.u32()
        height = try reader.u32()
        _ = try reader.u32() // Image bit depth
        parent = try reader.u32()
        associationType = try reader.u16()
        _ = try reader.u32() // Association description
        _ = try reader.u32() // Sequence number
        filename = try reader.string()
        captureDate = try reader.string()
        modificationDate = try reader.string()
        _ = try reader.string() // Keywords
        guard reader.remaining == 0 else { throw PTPError.invalidDataset }
    }
}

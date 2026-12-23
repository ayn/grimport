import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import GRImportCore

final class PreviewImageTests: XCTestCase {
    func testEXIFOrientationsTransformPreviewPixels() throws {
        // An asymmetric synthetic landscape with four distinct quadrants.
        // Every EXIF orientation must transform both geometry and pixels.
        let expected: [[Int]] = [
            [0, 1, 2, 3], [1, 0, 3, 2], [3, 2, 1, 0], [2, 3, 0, 1],
            [0, 2, 1, 3], [2, 0, 3, 1], [3, 1, 2, 0], [1, 3, 0, 2],
        ]
        for orientation in 1...8 {
            let data = try Self.jpeg(orientation: orientation)
            let preview = try XCTUnwrap(PreviewImage.decode(data), "EXIF \(orientation)")
            XCTAssertEqual(preview.width, orientation >= 5 ? 40 : 60, "EXIF \(orientation)")
            XCTAssertEqual(preview.height, orientation >= 5 ? 60 : 40, "EXIF \(orientation)")
            XCTAssertEqual(try quadrants(preview), expected[orientation - 1], "EXIF \(orientation)")
        }
    }

    func testPreviewWithoutOrientationKeepsOriginalGeometry() throws {
        let preview = try XCTUnwrap(PreviewImage.decode(Self.jpeg(orientation: nil)))
        XCTAssertEqual(preview.width, 60)
        XCTAssertEqual(preview.height, 40)
        XCTAssertEqual(try quadrants(preview), [0, 1, 2, 3])
        XCTAssertNil(PreviewImage.decode(Data("not an image".utf8)))
    }

    func testCameraMetadataFallbackWhenThumbnailHasNoEXIFOrientation() throws {
        let data = try Self.jpeg(orientation: nil)
        let expectations = [[0, 1, 2, 3], [1, 0, 3, 2], [3, 2, 1, 0], [2, 3, 0, 1],
                            [0, 2, 1, 3], [2, 0, 3, 1], [3, 1, 2, 0], [1, 3, 0, 2]]
        for orientation in 1...8 {
            let preview = try XCTUnwrap(PreviewImage.decode(data, fallbackOrientation: orientation))
            XCTAssertEqual(preview.width, orientation >= 5 ? 40 : 60)
            XCTAssertEqual(preview.height, orientation >= 5 ? 60 : 40)
            XCTAssertEqual(try quadrants(preview), expectations[orientation - 1])
        }
        let unknown = try XCTUnwrap(PreviewImage.decode(data, fallbackOrientation: 99))
        XCTAssertEqual(try quadrants(unknown), [0, 1, 2, 3])
    }

    func testEmbeddedOrientationTakesPriorityOverCameraMetadata() throws {
        let data = try Self.jpeg(orientation: 8)
        let preview = try XCTUnwrap(PreviewImage.decode(data, fallbackOrientation: 6))
        XCTAssertEqual(try quadrants(preview), [1, 3, 0, 2])
    }

    private static let colors: [[UInt8]] = [
        [240, 20, 20, 255], [20, 240, 20, 255],
        [20, 20, 240, 255], [240, 240, 20, 255],
    ]

    static func jpeg(orientation: Int?) throws -> Data {
        let width = 60, height = 40
        var pixels: [UInt8] = []
        for y in 0..<height {
            for x in 0..<width {
                pixels += colors[(y >= height / 2 ? 2 : 0) + (x >= width / 2 ? 1 : 0)]
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let image = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8,
                                           bitsPerPixel: 32, bytesPerRow: width * 4,
                                           space: CGColorSpaceCreateDeviceRGB(),
                                           bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                           provider: provider, decode: nil, shouldInterpolate: false,
                                           intent: .defaultIntent))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 1.0]
        if let orientation { properties[kCGImagePropertyOrientation] = orientation }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func quadrants(_ image: CGImage) throws -> [Int] {
        let width = image.width, height = image.height
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
                                              bitsPerComponent: 8, bytesPerRow: width * 4,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return [(width / 4, height / 4), (width * 3 / 4, height / 4),
                (width / 4, height * 3 / 4), (width * 3 / 4, height * 3 / 4)].map { x, y in
            let offset = (y * width + x) * 4
            return Self.colors.indices.min { lhs, rhs in
                func distance(_ index: Int) -> Int {
                    (0..<3).reduce(0) { $0 + abs(Int(pixels[offset + $1]) - Int(Self.colors[index][$1])) }
                }
                return distance(lhs) < distance(rhs)
            }!
        }
    }
}

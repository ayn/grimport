import Foundation
import XCTest
@testable import GRImportCore

private actor SyntheticDownloads {
    var calls = 0
    var failNext = false

    func failOnce() { failNext = true }

    func download(_ photo: Photo, into folder: URL) async throws -> URL {
        calls += 1
        if failNext {
            failNext = false
            throw CameraError.incompleteDownload
        }
        try await Task.sleep(for: .milliseconds(30))
        let file = folder.appendingPathComponent(photo.filename)
        try Data([0x49, 0x49, 0x2a, 0, photo.storage == .card ? 5 : 9, 6]).write(to: file)
        return file
    }
}

final class LiveVolumeTests: XCTestCase {
    @MainActor
    func testMetadataIsLazyConcurrentRangesShareOriginalAndStorageIsIsolated() async throws {
        let source = SyntheticDownloads()
        let card = try Photo(storage: .card, directory: "100RICOH", filename: "SYNTHETIC.DNG")
        let internalPhoto = try Photo(storage: .internalMemory, directory: "100RICOH", filename: card.filename)
        let cache = try OriginalCache(maximumBytes: 12) { photo, folder in
            try await source.download(photo, into: folder)
        }
        let volume = try DAVVolume(photos: [card: 6, internalPhoto: 6], cache: cache, session: "synthetic")
        let cardPath = volume.root + "sd1/DCIM/100RICOH/SYNTHETIC.DNG"
        let internalPath = volume.root + "in/DCIM/100RICOH/SYNTHETIC.DNG"
        let listing = await volume.respond(method: "PROPFIND", target: volume.root + "sd1/DCIM/100RICOH/", headers: ["depth": "1"])
        XCTAssertEqual(listing.status, 207)
        let head = await volume.respond(method: "HEAD", target: cardPath, headers: [:])
        XCTAssertEqual(head.headers["Content-Length"], "6")
        let initialCalls = await source.calls
        XCTAssertEqual(initialCalls, 0)
        async let first = volume.respond(method: "GET", target: cardPath, headers: ["range": "bytes=0-3"])
        async let second = volume.respond(method: "GET", target: cardPath, headers: ["range": "bytes=4-5"])
        let (header, tail) = await (first, second)
        XCTAssertEqual(header.body, Data([0x49, 0x49, 0x2a, 0]))
        XCTAssertEqual(tail.body, Data([5, 6]))
        let sharedCalls = await source.calls
        XCTAssertEqual(sharedCalls, 1)
        let other = await volume.respond(method: "GET", target: internalPath, headers: ["range": "bytes=4-5"])
        XCTAssertEqual(other.body, Data([9, 6]))
        let total = await source.calls
        XCTAssertEqual(total, 2)
    }

    @MainActor
    func testUnexpectedOriginalLengthIsNeverServed() async throws {
        let source = SyntheticDownloads()
        let photo = try Photo(storage: .card, directory: "100RICOH", filename: "SYNTHETIC.DNG")
        let cache = try OriginalCache(maximumBytes: 32) { photo, folder in
            try await source.download(photo, into: folder)
        }
        let volume = try DAVVolume(photos: [photo: 7], cache: cache, session: "synthetic")
        let path = volume.root + "sd1/DCIM/100RICOH/SYNTHETIC.DNG"
        for _ in 0..<2 {
            let response = await volume.respond(method: "GET", target: path, headers: ["range": "bytes=0-3"])
            XCTAssertEqual(response.status, 503)
            XCTAssertTrue(response.body.isEmpty)
        }
        let calls = await source.calls
        XCTAssertEqual(calls, 2)
    }

    @MainActor
    func testFailureIsRetryableAndEvictionDoesNotReturnWrongBytes() async throws {
        let source = SyntheticDownloads()
        let card = try Photo(storage: .card, directory: "100RICOH", filename: "SYNTHETIC.DNG")
        let internalPhoto = try Photo(storage: .internalMemory, directory: "100RICOH", filename: card.filename)
        let cache = try OriginalCache(maximumBytes: 6) { photo, folder in
            try await source.download(photo, into: folder)
        }
        let volume = try DAVVolume(photos: [card: 6, internalPhoto: 6], cache: cache, session: "synthetic")
        let cardPath = volume.root + "sd1/DCIM/100RICOH/SYNTHETIC.DNG"
        let internalPath = volume.root + "in/DCIM/100RICOH/SYNTHETIC.DNG"
        await source.failOnce()
        let failure = await volume.respond(method: "GET", target: cardPath, headers: [:])
        XCTAssertEqual(failure.status, 503)
        XCTAssertTrue(failure.body.isEmpty)
        let retry = await volume.respond(method: "GET", target: cardPath, headers: [:])
        XCTAssertEqual(retry.status, 200)
        let other = await volume.respond(method: "GET", target: internalPath, headers: [:])
        XCTAssertEqual(other.body.suffix(2), Data([9, 6]))
        let again = await volume.respond(method: "GET", target: cardPath, headers: [:])
        XCTAssertEqual(again.body.suffix(2), Data([5, 6]))
        let calls = await source.calls
        XCTAssertEqual(calls, 4)
    }
}

import Foundation
import XCTest
@testable import GRImportCore

final class DAVVolumeTests: XCTestCase {
    @MainActor
    func testLoopbackServerDeliversRangeOverHTTP() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("SYNTHETIC.DNG")
        let original = Data([0x49, 0x49, 0x2a, 0, 4, 5, 6, 7, 8, 9])
        try original.write(to: file)
        let volume = try DAVVolume(files: [file], session: "test-session")
        let server = try DAVServer(volume: volume)
        let port = try await server.start()
        defer { server.stop() }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/test-session/DCIM/100RICOH/SYNTHETIC.DNG")!)
        request.setValue("bytes=2-5", forHTTPHeaderField: "Range")
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(data, original.subdata(in: 2..<6))
    }

    func testReadOnlyListingAndRealByteRanges() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("SYNTHETIC.DNG")
        let original = Data([0x49, 0x49, 0x2a, 0, 4, 5, 6, 7, 8, 9])
        try original.write(to: file)
        let volume = try DAVVolume(files: [file], session: "test-session")
        let root = "/test-session/"
        let path = root + "DCIM/100RICOH/SYNTHETIC.DNG"

        let listing = await volume.respond(method: "PROPFIND", target: root + "DCIM/100RICOH/", headers: ["depth": "1"])
        XCTAssertEqual(listing.status, 207)
        let xml = String(decoding: listing.body, as: UTF8.self)
        XCTAssertTrue(xml.contains(path))
        XCTAssertTrue(xml.contains("<D:getcontentlength>10</D:getcontentlength>"))
        let full = await volume.respond(method: "GET", target: path, headers: [:])
        XCTAssertEqual(full.body, original)
        let partial = await volume.respond(method: "GET", target: path, headers: ["range": "bytes=2-5"])
        XCTAssertEqual(partial.status, 206)
        XCTAssertEqual(partial.headers["Content-Range"], "bytes 2-5/10")
        XCTAssertEqual(partial.body, original.subdata(in: 2..<6))
        let suffix = await volume.respond(method: "GET", target: path, headers: ["range": "bytes=-3"])
        XCTAssertEqual(suffix.body, original.suffix(3))
        let head = await volume.respond(method: "HEAD", target: path, headers: [:])
        XCTAssertEqual(head.headers["Content-Length"], "10")
        XCTAssertTrue(head.body.isEmpty)
        let invalidRange = await volume.respond(method: "GET", target: path, headers: ["range": "bytes=10-"])
        XCTAssertEqual(invalidRange.status, 416)
        for method in ["PUT", "DELETE", "MOVE", "MKCOL", "LOCK"] {
            let denied = await volume.respond(method: method, target: path, headers: [:])
            XCTAssertEqual(denied.status, 405)
        }
        XCTAssertEqual(try Data(contentsOf: file), original)
        let wrongSession = await volume.respond(method: "GET", target: "/wrong-session/DCIM/100RICOH/SYNTHETIC.DNG", headers: [:])
        XCTAssertEqual(wrongSession.status, 404)
        let traversal = await volume.respond(method: "GET", target: root + "../private", headers: [:])
        XCTAssertEqual(traversal.status, 404)
    }
}

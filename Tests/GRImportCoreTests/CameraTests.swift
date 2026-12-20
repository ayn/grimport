import Foundation
import XCTest
@testable import GRImportCore

final class CameraTests: XCTestCase {
    @MainActor
    func testMockCameraListingAndDownloadPublishesOriginalOnce() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockCamera.self]
        let client = CameraClient(configuration: configuration)
        try await client.ping()
        let photos = try await client.list(.internalMemory)
        XCTAssertEqual(photos.count, 1)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let receipt = try await client.download(photos[0], into: directory)
        XCTAssertEqual(try Data(contentsOf: receipt.file), MockCamera.raw)
        XCTAssertEqual(receipt.bytes, Int64(MockCamera.raw.count))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [photos[0].filename])
        do {
            _ = try await client.download(photos[0], into: directory)
            XCTFail("Existing original must not be overwritten")
        } catch CameraError.existingFile { }
    }

    @MainActor
    func testOriginalWithMismatchedCameraMetadataNeverAppearsInDestination() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockCamera.self]
        let client = CameraClient(configuration: configuration)
        let photo = try Photo(storage: .card, directory: "100RICOH", filename: "R0000002.DNG")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            _ = try await client.download(photo, into: directory)
            XCTFail("A metadata size mismatch must fail validation")
        } catch CameraError.incompleteDownload { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(photo.filename).path))
    }

    @MainActor
    func testLiveVolumeUsesRealCameraClientAndMountedSnapshotSize() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockCamera.self]
        let client = CameraClient(configuration: configuration)
        let volume = try await DAVVolume.live(client: client)
        let path = volume.root + "sd1/DCIM/100RICOH/R0000001.DNG"
        let head = await volume.respond(method: "HEAD", target: path, headers: [:])
        XCTAssertEqual(head.headers["Content-Length"], "12")
        let response = await volume.respond(method: "GET", target: path, headers: ["range": "bytes=2-8"])
        XCTAssertEqual(response.status, 206)
        XCTAssertEqual(response.body, MockCamera.raw.subdata(in: 2..<9))
    }

    @MainActor
    func testLiveVolumeRejectsDifferentCameraAfterMount() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SwitchingCamera.self]
        SwitchingCamera.reset()
        let client = CameraClient(configuration: configuration)
        let volume = try await DAVVolume.live(client: client)
        let path = volume.root + "sd1/DCIM/100RICOH/R0000001.DNG"
        let response = await volume.respond(method: "GET", target: path, headers: [:])
        XCTAssertEqual(response.status, 503)
        XCTAssertTrue(response.body.isEmpty)
        XCTAssertEqual(SwitchingCamera.originalRequests, 0)
    }

    func testListingSeparatesStorageAndRejectsUnsafePaths() throws {
        let listing = Data(#"{"dirs":[{"name":"100RICOH","files":["R0000001.DNG","R0000001.JPG"]}]}"#.utf8)
        let internalFiles = try CameraClient.parseListing(listing, storage: .internalMemory)
        let cardFiles = try CameraClient.parseListing(listing, storage: .card)
        XCTAssertEqual(internalFiles.count, 2)
        XCTAssertNotEqual(internalFiles[0], cardFiles[0])
        XCTAssertThrowsError(try Photo(storage: .card, directory: "../private", filename: "a.DNG"))
        XCTAssertThrowsError(try Photo(storage: .card, directory: "100RICOH", filename: "../a.DNG"))
        XCTAssertThrowsError(try Photo(storage: .card, directory: "100RICOH", filename: "a\\b.DNG"))
    }

    func testFileRequestIncludesStorageAndUsesReadOnlyMethod() throws {
        let photo = try Photo(storage: .internalMemory, directory: "100RICOH", filename: "R0000001.DNG")
        let request = CameraClient.fileRequest(photo, variant: .original)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.absoluteString, "http://192.168.0.1/v1/photos/100RICOH/R0000001.DNG?storage=in")
        let thumbnail = CameraClient.fileRequest(photo, variant: .thumbnail)
        XCTAssertTrue(thumbnail.url!.absoluteString.contains("size=thumb"))
        let cardPhoto = try Photo(storage: .card, directory: "100RICOH", filename: "R0000001.DNG")
        XCTAssertEqual(CameraClient.fileRequest(cardPhoto, variant: .original).url?.query, "storage=sd1")
    }

    func testRangeMustReturnExactRequestedBytes() throws {
        XCTAssertTrue(CameraClient.validRange(status: 206, contentRange: "bytes 0-1023/9000", actualBytes: 1024))
        XCTAssertFalse(CameraClient.validRange(status: 200, contentRange: nil, actualBytes: 1024))
        XCTAssertFalse(CameraClient.validRange(status: 206, contentRange: "bytes 1-1024/9000", actualBytes: 1024))
        XCTAssertFalse(CameraClient.validRange(status: 206, contentRange: "bytes 0-1023/9000", actualBytes: 1000))
    }

    func testOriginalMustHaveExpectedSignatureAndCompleteLength() throws {
        let raw = Data([0x49, 0x49, 0x2a, 0, 8, 0, 0, 0])
        XCTAssertNoThrow(try CameraClient.validateOriginal(prefix: raw, filename: "a.DNG", length: 1000, expectedLength: 1000))
        XCTAssertThrowsError(try CameraClient.validateOriginal(prefix: raw, filename: "a.DNG", length: 999, expectedLength: 1000))
        XCTAssertThrowsError(try CameraClient.validateOriginal(prefix: Data([0xff, 0xd8, 0xff]), filename: "a.DNG", length: 1000, expectedLength: 1000))
    }
}

private class MockCamera: URLProtocol, @unchecked Sendable {
    static let raw = Data([0x49, 0x49, 0x2a, 0, 8, 0, 0, 0, 1, 2, 3, 4])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    func properties() -> Data {
        Data(#"{"errCode":200,"model":"RICOH GR IV","serialNo":"SYNTHETIC-A"}"#.utf8)
    }

    func originalRequested() {}

    override func startLoading() {
        guard request.httpMethod == "GET", request.url?.host == "192.168.0.1",
              let url = request.url else {
            client?.urlProtocol(self, didFailWithError: CameraError.invalidResponse)
            return
        }
        let bytes: Data
        switch url.path {
        case "/v1/ping": bytes = Data("{}".utf8)
        case "/v1/props": bytes = properties()
        case "/v1/photos":
            bytes = Data(#"{"dirs":[{"name":"100RICOH","files":["R0000001.DNG"]}]}"#.utf8)
        case "/v1/photos/100RICOH/R0000001.DNG/info":
            bytes = Data(#"{"errCode":200,"size":12}"#.utf8)
        case "/v1/photos/100RICOH/R0000002.DNG/info":
            bytes = Data(#"{"errCode":200,"size":13}"#.utf8)
        case "/v1/photos/100RICOH/R0000001.DNG", "/v1/photos/100RICOH/R0000002.DNG":
            originalRequested()
            bytes = Self.raw
        default:
            client?.urlProtocol(self, didFailWithError: CameraError.invalidResponse)
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Length": String(bytes.count)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() { }
}

private final class SwitchingCamera: MockCamera, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var propertyCount = 0
    nonisolated(unsafe) private static var requestCount = 0

    static func reset() {
        lock.withLock {
            propertyCount = 0
            requestCount = 0
        }
    }

    static var originalRequests: Int { lock.withLock { requestCount } }

    override func properties() -> Data {
        Self.lock.withLock {
            Self.propertyCount += 1
            return Self.propertyCount <= 2 ? super.properties() :
                Data(#"{"errCode":200,"model":"RICOH GR IV","serialNo":"SYNTHETIC-B"}"#.utf8)
        }
    }

    override func originalRequested() {
        Self.lock.withLock { Self.requestCount += 1 }
    }
}

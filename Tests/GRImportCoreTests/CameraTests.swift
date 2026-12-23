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
    func testDownloadReportsExpectedAndValidatedByteCounts() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockCamera.self]
        let client = CameraClient(configuration: configuration)
        let photo = try Photo(storage: .card, directory: "100RICOH", filename: "R0000001.DNG")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let events = ProgressEvents()
        let receipt = try await client.download(photo, into: directory, onProgress: { bytes, expected in
            events.append(bytes: bytes, expected: expected)
        })
        let values = events.values()
        XCTAssertEqual(values.first?.bytes, 0)
        XCTAssertEqual(values.first?.expected, 12)
        XCTAssertEqual(values.last?.bytes, receipt.bytes)
        XCTAssertEqual(values.last?.expected, 12)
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

    @MainActor
    func testRecentCaptureFilterKeepsPairsAcrossFilenameRollover() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SelectionCamera.self]
        let client = CameraClient(configuration: configuration)
        let selection = try LiveSelection(format: .both, latestCaptures: 1)
        let volume = try await DAVVolume.live(client: client, selection: selection)
        let recent = volume.root + "sd1/DCIM/101RICOH/"
        let old = volume.root + "sd1/DCIM/100RICOH/"
        let raw = await volume.respond(method: "HEAD", target: recent + "R0000001.DNG", headers: [:])
        let jpeg = await volume.respond(method: "HEAD", target: recent + "R0000001.JPG", headers: [:])
        let previous = await volume.respond(method: "HEAD", target: old + "R9999999.DNG", headers: [:])
        XCTAssertEqual(raw.status, 200)
        XCTAssertEqual(jpeg.status, 200)
        XCTAssertEqual(previous.status, 404)
    }

    @MainActor
    func testRawOnlyVolumeDoesNotExposeJPEGs() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SelectionCamera.self]
        let client = CameraClient(configuration: configuration)
        let selection = try LiveSelection(format: .raw)
        let volume = try await DAVVolume.live(client: client, selection: selection)
        let path = volume.root + "sd1/DCIM/101RICOH/"
        let raw = await volume.respond(method: "HEAD", target: path + "R0000001.DNG", headers: [:])
        let jpeg = await volume.respond(method: "HEAD", target: path + "R0000001.JPG", headers: [:])
        XCTAssertEqual(raw.status, 200)
        XCTAssertEqual(jpeg.status, 404)
        XCTAssertThrowsError(try LiveSelection(format: .both, latestCaptures: 0))
    }

    @MainActor
    func testPickerOnlyFetchesThumbnailUntilSelectedOriginalIsStaged() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PickerCamera.self]
        PickerCamera.reset()
        let client = CameraClient(configuration: configuration)
        let session = try await PickerSession.connect(client: client)
        XCTAssertEqual(session.captures.count, 1)
        let capture = try XCTUnwrap(session.captures.first)
        let thumbnail = try await session.thumbnail(captureID: capture.id)
        XCTAssertEqual(thumbnail, PickerCamera.preview)
        XCTAssertEqual(PickerCamera.originalRequests, 0)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let batch = try await session.stage(captureIDs: [capture.id], format: .raw, into: root)
        let files = try FileManager.default.subpathsOfDirectory(atPath: batch.path)
        XCTAssertTrue(files.contains("sd1/DCIM/100RICOH/R0000001.DNG"))
        let original = batch.appendingPathComponent("sd1/DCIM/100RICOH/R0000001.DNG")
        XCTAssertEqual(try Data(contentsOf: original), MockCamera.raw)
        XCTAssertEqual(PickerCamera.originalRequests, 1)
    }

    @MainActor
    func testPickerPreviewReadsOrientationFromSameStorageWithoutOriginalDownload() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OrientationCamera.self]
        OrientationCamera.reset()
        let session = try await PickerSession.connect(client: CameraClient(configuration: configuration))
        let capture = try XCTUnwrap(session.captures.first)
        let result = try await session.previewImage(captureID: capture.id)
        let preview = try XCTUnwrap(result)
        XCTAssertEqual(preview.width, 40)
        XCTAssertEqual(preview.height, 60)
        XCTAssertEqual(OrientationCamera.metadataRequests, 1)
        XCTAssertEqual(OrientationCamera.originalRequests, 0)
    }

    @MainActor
    func testPickerPreviewWithEmbeddedOrientationSkipsMetadataRequest() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [EmbeddedOrientationCamera.self]
        OrientationCamera.reset()
        let session = try await PickerSession.connect(client: CameraClient(configuration: configuration))
        let capture = try XCTUnwrap(session.captures.first)
        let result = try await session.previewImage(captureID: capture.id)
        let preview = try XCTUnwrap(result)
        XCTAssertEqual(preview.width, 40)
        XCTAssertEqual(preview.height, 60)
        XCTAssertEqual(OrientationCamera.metadataRequests, 0)
        XCTAssertEqual(OrientationCamera.originalRequests, 0)
    }

    @MainActor
    func testPickerRejectsUnknownSelectionBeforePublishingBatch() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PickerCamera.self]
        PickerCamera.reset()
        let session = try await PickerSession.connect(client: CameraClient(configuration: configuration))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            _ = try await session.stage(captureIDs: ["not-a-capture"], format: .raw, into: root)
            XCTFail("Unknown selections must be rejected")
        } catch CameraError.invalidResponse {}
        XCTAssertEqual(PickerCamera.originalRequests, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    @MainActor
    func testPickerDoesNotPublishPartiallyDownloadedBatch() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FailingStageCamera.self]
        let session = try await PickerSession.connect(client: CameraClient(configuration: configuration))
        XCTAssertEqual(session.captures.count, 2)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            _ = try await session.stage(captureIDs: Set(session.captures.map(\.id)), format: .raw, into: root)
            XCTFail("Incomplete batch must not be published")
        } catch CameraError.incompleteDownload {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    @MainActor
    func testPickerRetriesTransientNetworkFailureWithoutPublishingPartialOriginal() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RetryStageCamera.self]
        RetryStageCamera.reset()
        let session = try await PickerSession.connect(client: CameraClient(configuration: configuration))
        let capture = try XCTUnwrap(session.captures.first)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let batch = try await session.stage(captureIDs: [capture.id], format: .raw, into: root)
        XCTAssertEqual(RetryStageCamera.originalRequests, 2)
        let original = batch.appendingPathComponent("sd1/DCIM/100RICOH/R0000001.DNG")
        XCTAssertEqual(try Data(contentsOf: original), MockCamera.raw)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 1)
    }

    @MainActor
    func testPickerResumesOnlyRemainingOriginalAfterInterruptedBatch() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResumeStageCamera.self]
        ResumeStageCamera.reset()
        let session = try await PickerSession.connect(client: CameraClient(configuration: configuration))
        let ids = Set(session.captures.map(\.id))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            _ = try await session.stage(captureIDs: ids, format: .raw, into: root, resumeInterrupted: true)
            XCTFail("The second original must fail")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .networkConnectionLost)
        }
        let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(entries.count, 1)
        XCTAssertTrue(entries.allSatisfy { $0.hasPrefix(".") && $0.hasSuffix(".partial") })
        let completedBeforeRetry = ResumeStageCamera.originalRequests
        XCTAssertEqual(completedBeforeRetry, 4)
        ResumeStageCamera.recover()
        let final = try await session.stage(captureIDs: ids, format: .raw, into: root, resumeInterrupted: true)
        XCTAssertEqual(ResumeStageCamera.originalRequests, completedBeforeRetry + 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [final.lastPathComponent])
        for name in ["R0000001.DNG", "R0000002.DNG"] {
            XCTAssertEqual(try Data(contentsOf: final.appendingPathComponent("sd1/DCIM/100RICOH/" + name)), MockCamera.raw)
        }
    }

    @MainActor
    func testPickerChangedSelectionDiscardsOldPartialBatch() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResumeStageCamera.self]
        ResumeStageCamera.reset()
        let session = try await PickerSession.connect(client: CameraClient(configuration: configuration))
        let ids = Set(session.captures.map(\.id))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            _ = try await session.stage(captureIDs: ids, format: .raw, into: root, resumeInterrupted: true)
            XCTFail("The second original must fail")
        } catch is URLError {}
        let first = try XCTUnwrap(session.captures.first)
        ResumeStageCamera.recover()
        let final = try await session.stage(captureIDs: [first.id], format: .raw, into: root, resumeInterrupted: true)
        XCTAssertEqual(ResumeStageCamera.originalRequests, 5)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [final.lastPathComponent])
        let originals = try FileManager.default.subpathsOfDirectory(atPath: final.path).filter { $0.hasSuffix(".DNG") }
        XCTAssertEqual(originals.count, 1)
    }

    @MainActor
    func testPickerDoesNotResumeBatchAgainstDifferentCamera() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResumeStageCamera.self]
        ResumeStageCamera.reset()
        let session = try await PickerSession.connect(client: CameraClient(configuration: configuration))
        let ids = Set(session.captures.map(\.id))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            _ = try await session.stage(captureIDs: ids, format: .raw, into: root, resumeInterrupted: true)
            XCTFail("The second original must fail")
        } catch is URLError {}
        ResumeStageCamera.switchCamera()
        do {
            _ = try await session.stage(captureIDs: ids, format: .raw, into: root, resumeInterrupted: true)
            XCTFail("A different camera must fail identity verification")
        } catch CameraError.cameraChanged {}
        XCTAssertEqual(ResumeStageCamera.originalRequests, 4)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    @MainActor
    func testPickerDiscardRemovesHiddenInterruptedBatch() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResumeStageCamera.self]
        ResumeStageCamera.reset()
        let session = try await PickerSession.connect(client: CameraClient(configuration: configuration))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            _ = try await session.stage(captureIDs: Set(session.captures.map(\.id)), format: .raw, into: root, resumeInterrupted: true)
            XCTFail("The second original must fail")
        } catch is URLError {}
        let pending = await session.hasPendingBatch
        XCTAssertTrue(pending)
        await session.discardPendingBatch()
        let discarded = await session.hasPendingBatch
        XCTAssertFalse(discarded)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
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
        XCTAssertEqual(request.timeoutInterval, 15)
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

    func failOriginalRequest() -> Bool { false }

    func thumbnail(_ url: URL) -> Data? { nil }

    func listing(_ url: URL) -> Data {
        Data(#"{"dirs":[{"name":"100RICOH","files":["R0000001.DNG"]}]}"#.utf8)
    }

    func metadata(_ url: URL) -> Data? { nil }

    override func startLoading() {
        guard request.httpMethod == "GET", request.url?.host == "192.168.0.1",
              let url = request.url else {
            client?.urlProtocol(self, didFailWithError: CameraError.invalidResponse)
            return
        }
        let bytes: Data
        if let thumbnail = thumbnail(url) {
            bytes = thumbnail
        } else if let metadata = metadata(url) {
            bytes = metadata
        } else {
            switch url.path {
            case "/v1/ping": bytes = Data("{}".utf8)
            case "/v1/props": bytes = properties()
            case "/v1/photos":
                bytes = listing(url)
            case "/v1/photos/100RICOH/R0000001.DNG/info":
                bytes = Data(#"{"errCode":200,"size":12}"#.utf8)
            case "/v1/photos/100RICOH/R0000002.DNG/info":
                bytes = Data(#"{"errCode":200,"size":13}"#.utf8)
            case "/v1/photos/100RICOH/R0000001.DNG", "/v1/photos/100RICOH/R0000002.DNG":
                originalRequested()
                if failOriginalRequest() {
                    client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                    return
                }
                bytes = Self.raw
            default:
                client?.urlProtocol(self, didFailWithError: CameraError.invalidResponse)
                return
            }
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

private final class SelectionCamera: MockCamera, @unchecked Sendable {
    override func listing(_ url: URL) -> Data {
        if url.query == "storage=in" { return Data(#"{"dirs":[]}"#.utf8) }
        return Data(#"{"dirs":[{"name":"100RICOH","files":["R9999999.DNG","R9999999.JPG"]},{"name":"101RICOH","files":["R0000001.DNG","R0000001.JPG"]}]}"#.utf8)
    }

    override func metadata(_ url: URL) -> Data? {
        guard url.path.hasSuffix("/info") else { return nil }
        let date = url.path.contains("101RICOH") ? "2030-01-02T00:00:00" : "2030-01-01T00:00:00"
        return Data("{\"errCode\":200,\"size\":12,\"datetime\":\"\(date)\"}".utf8)
    }
}

private final class PickerCamera: MockCamera, @unchecked Sendable {
    static let preview = Data([0xff, 0xd8, 0xff, 0xd9])
    private static let lock = NSLock()
    nonisolated(unsafe) private static var count = 0

    static func reset() { lock.withLock { count = 0 } }
    static var originalRequests: Int { lock.withLock { count } }

    override func listing(_ url: URL) -> Data {
        if url.query == "storage=in" { return Data(#"{"dirs":[]}"#.utf8) }
        return super.listing(url)
    }

    override func thumbnail(_ url: URL) -> Data? {
        guard url.query?.contains("size=thumb") == true else { return nil }
        return Self.preview
    }

    override func originalRequested() { Self.lock.withLock { Self.count += 1 } }
}

private class OrientationCamera: MockCamera, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var metadataCount = 0
    nonisolated(unsafe) private static var originalCount = 0

    static func reset() { lock.withLock { metadataCount = 0; originalCount = 0 } }
    static var metadataRequests: Int { lock.withLock { metadataCount } }
    static var originalRequests: Int { lock.withLock { originalCount } }

    override func listing(_ url: URL) -> Data {
        if url.query == "storage=in" { return Data(#"{"dirs":[]}"#.utf8) }
        return super.listing(url)
    }

    override func thumbnail(_ url: URL) -> Data? {
        guard url.query?.contains("size=thumb") == true else { return nil }
        return try? PreviewImageTests.jpeg(orientation: nil)
    }

    override func metadata(_ url: URL) -> Data? {
        guard url.path.hasSuffix("/info") else { return nil }
        Self.lock.withLock { Self.metadataCount += 1 }
        guard url.query == "storage=sd1" else { return Data(#"{"errCode":400}"#.utf8) }
        return Data(#"{"errCode":200,"size":12,"orientation":6}"#.utf8)
    }

    override func originalRequested() { Self.lock.withLock { Self.originalCount += 1 } }
}

private final class EmbeddedOrientationCamera: OrientationCamera, @unchecked Sendable {
    override func thumbnail(_ url: URL) -> Data? {
        guard url.query?.contains("size=thumb") == true else { return nil }
        return try? PreviewImageTests.jpeg(orientation: 8)
    }
}

private final class FailingStageCamera: MockCamera, @unchecked Sendable {
    override func listing(_ url: URL) -> Data {
        if url.query == "storage=in" { return Data(#"{"dirs":[]}"#.utf8) }
        return Data(#"{"dirs":[{"name":"100RICOH","files":["R0000001.DNG","R0000002.DNG"]}]}"#.utf8)
    }

    override func metadata(_ url: URL) -> Data? {
        guard url.path.hasSuffix("/info") else { return nil }
        let size = url.path.contains("R0000002") ? 12 : 13
        return Data("{\"errCode\":200,\"size\":\(size)}".utf8)
    }
}

final class ProgressEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [(bytes: Int64, expected: Int64?)] = []

    func append(bytes: Int64, expected: Int64?) {
        lock.withLock { events.append((bytes, expected)) }
    }

    func values() -> [(bytes: Int64, expected: Int64?)] {
        lock.withLock { events }
    }
}

private final class RetryStageCamera: MockCamera, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var count = 0

    static func reset() { lock.withLock { count = 0 } }
    static var originalRequests: Int { lock.withLock { count } }

    override func listing(_ url: URL) -> Data {
        if url.query == "storage=in" { return Data(#"{"dirs":[]}"#.utf8) }
        return super.listing(url)
    }

    override func originalRequested() { Self.lock.withLock { Self.count += 1 } }
    override func failOriginalRequest() -> Bool { Self.lock.withLock { Self.count == 1 } }
}


private final class ResumeStageCamera: MockCamera, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var count = 0
    nonisolated(unsafe) private static var interrupted = true
    nonisolated(unsafe) private static var changed = false

    static func reset() { lock.withLock { count = 0; interrupted = true; changed = false } }
    static func recover() { lock.withLock { interrupted = false } }
    static func switchCamera() { lock.withLock { changed = true; interrupted = false } }
    static var originalRequests: Int { lock.withLock { count } }

    override func listing(_ url: URL) -> Data {
        if url.query == "storage=in" { return Data(#"{"dirs":[]}"#.utf8) }
        return Data(#"{"dirs":[{"name":"100RICOH","files":["R0000001.DNG","R0000002.DNG"]}]}"#.utf8)
    }

    override func metadata(_ url: URL) -> Data? {
        url.path.hasSuffix("/info") ? Data(#"{"errCode":200,"size":12}"#.utf8) : nil
    }

    override func properties() -> Data {
        Self.lock.withLock {
            Self.changed ? Data(#"{"errCode":200,"model":"RICOH GR IV","serialNo":"SYNTHETIC-B"}"#.utf8) : super.properties()
        }
    }

    override func originalRequested() { Self.lock.withLock { Self.count += 1 } }
    override func failOriginalRequest() -> Bool { Self.lock.withLock { Self.interrupted && Self.count > 1 } }
}

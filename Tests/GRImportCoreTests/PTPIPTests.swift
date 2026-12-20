import Foundation
import XCTest
@testable import GRImportCore

final class PTPIPTests: XCTestCase {
    func testInitCommandAndOperationPacketWireFormat() throws {
        let guid = UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")!
        let initPacket = PTPIPPacket.initCommand(guid: guid, name: "GRImport")
        XCTAssertEqual(initPacket.type, 1)
        let bytes = initPacket.encoded()
        XCTAssertEqual(Array(bytes.prefix(8)), [46, 0, 0, 0, 1, 0, 0, 0])
        XCTAssertEqual(Array(bytes[8..<24]), [0, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff])
        XCTAssertEqual(try PTPIPPacket.decode(bytes), initPacket)
        let command = PTPIPPacket.operation(code: 0x1008, transaction: 17, parameters: [0x10203040])
        XCTAssertEqual(Array(command.encoded()), [22, 0, 0, 0, 6, 0, 0, 0, 1, 0, 0, 0, 8, 16, 17, 0, 0, 0, 0x40, 0x30, 0x20, 0x10])
    }

    func testMalformedPacketsAndPTPDatasetsAreRejected() throws {
        XCTAssertThrowsError(try PTPIPPacket.decode(Data([7, 0, 0, 0, 1, 0, 0, 0])))
        XCTAssertThrowsError(try PTPIPPacket.decode(Data([20, 0, 0, 0, 1, 0, 0, 0])))
        XCTAssertThrowsError(try PTPIPPacket.decode(Data([0xff, 0xff, 0xff, 0xff, 1, 0, 0, 0])))
        var reader = PTPReader(Data([3, 0x41, 0, 0x42, 0]))
        XCTAssertThrowsError(try reader.string())
        var valid = PTPReader(Data([3, 0x41, 0, 0x42, 0, 0, 0]))
        XCTAssertEqual(try valid.string(), "AB")
        var invalidCount = PTPReader(Data([0xff, 0xff, 0xff, 0xff]))
        XCTAssertThrowsError(try invalidCount.array32())
    }

    func testTransactionResponseChecksIDAndStatus() throws {
        let response = PTPIPPacket(type: 7, payload: Data([1, 0x20, 17, 0, 0, 0]))
        XCTAssertNoThrow(try response.checkResponse(transaction: 17))
        XCTAssertThrowsError(try response.checkResponse(transaction: 18))
        let denied = PTPIPPacket(type: 7, payload: Data([5, 0x20, 17, 0, 0, 0]))
        XCTAssertThrowsError(try denied.checkResponse(transaction: 17))
    }

    func testDataPhaseRequiresMatchingTransactionLengthAndCompletion() throws {
        func packet(_ type: UInt32, tx: UInt32, bytes: Data) -> PTPIPPacket {
            var payload = Data(); payload.appendLE(tx); payload.append(bytes)
            return PTPIPPacket(type: type, payload: payload)
        }
        var length = Data(); length.appendLE(UInt64(4))
        var collector = PTPDataCollector(transaction: 9, limit: 16)
        try collector.accept(packet(9, tx: 9, bytes: length))
        try collector.accept(packet(10, tx: 9, bytes: Data([1, 2])))
        XCTAssertThrowsError(try collector.accept(packet(12, tx: 8, bytes: Data([3, 4]))))
        try collector.accept(packet(12, tx: 9, bytes: Data([3, 4])))
        XCTAssertEqual(try collector.complete(), Data([1, 2, 3, 4]))
        var incomplete = PTPDataCollector(transaction: 9, limit: 16)
        try incomplete.accept(packet(9, tx: 9, bytes: length))
        XCTAssertThrowsError(try incomplete.accept(packet(12, tx: 9, bytes: Data([1]))))
        XCTAssertThrowsError(try incomplete.complete())
    }

    func testStandardPTPObjectInfoUsesCorrectFieldOffsets() throws {
        var data = Data()
        data.appendLE(UInt32(0x00010001)) // Storage ID
        data.appendLE(UInt16(0x3801)) // EXIF JPEG
        data.appendLE(UInt16(0)); data.appendLE(UInt32(12345))
        data.appendLE(UInt16(0x3801)); data.appendLE(UInt32(100))
        for value: UInt32 in [120, 80, 6000, 4000, 24, 0] { data.appendLE(value) }
        data.appendLE(UInt16(0)); data.appendLE(UInt32(0)); data.appendLE(UInt32(7))
        for value in ["SYNTHETIC.JPG", "20300101T000000", "20300101T000001", ""] {
            let units = Array(value.utf16)
            data.append(UInt8(units.count + 1))
            for unit in units { data.appendLE(unit) }
            data.appendLE(UInt16(0))
        }
        let info = try PTPObjectInfo(data: data, handle: 42)
        XCTAssertEqual(info.storage, 0x00010001)
        XCTAssertEqual(info.handle, 42)
        XCTAssertEqual(info.size, 12345)
        XCTAssertEqual(info.filename, "SYNTHETIC.JPG")
        XCTAssertEqual(info.captureDate, "20300101T000000")
        XCTAssertThrowsError(try PTPObjectInfo(data: data.prefix(40), handle: 42))
    }
}

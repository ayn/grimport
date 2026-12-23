import Foundation
import XCTest
@testable import GRImportCore

@MainActor
private final class FakeBLE: RicohBLETransport {
    var connected = false
    var isConnected: Bool { connected }
    var connectionCount = 0
    var power: UInt8 = 1
    var mode: UInt8 = 3
    var network: UInt8 = 0
    var writes: [(RicohCharacteristic, UInt8)] = []
    var activateAfterWake = true

    func connect(to camera: BluetoothCamera) async throws { connected = true; connectionCount += 1 }

    func read(_ characteristic: RicohCharacteristic) async throws -> Data {
        switch characteristic {
        case .model: return Data("RICOH GR IV\0".utf8)
        case .serial: return Data("SYNTHETIC-CAMERA\0".utf8)
        case .power: return Data([power])
        case .mode: return Data([mode])
        case .network: return Data([network])
        case .ssid: return Data("SYNTHETIC-GR\0".utf8)
        case .passphrase: return Data("synthetic-passphrase\0".utf8)
        }
    }

    func write(_ characteristic: RicohCharacteristic, value: UInt8) async throws {
        writes.append((characteristic, value))
        if characteristic == .power && activateAfterWake { power = 1; mode = 0 }
        if characteristic == .network { network = value }
    }

    func disconnect() async { connected = false }
}

@MainActor
private final class FakeWiFi: CameraWiFiTransport {
    var association: WiFiAssociation = .connected("previous-network")
    var joined: [String] = []
    var joinError: Error?
    var transientJoinFailures = 0
    var associationAfterFailure: WiFiAssociation?
    var restored: [WiFiAssociation] = []
    func current() async throws -> WiFiAssociation { association }
    func join(_ credentials: CameraWiFiCredentials, from expected: WiFiAssociation) async throws {
        joined.append(credentials.ssid)
        if transientJoinFailures > 0 {
            transientJoinFailures -= 1
            if let associationAfterFailure { association = associationAfterFailure }
            throw ConnectionError.manualWiFiRequired
        }
        if let joinError { throw joinError }
        association = .connected(credentials.ssid)
    }
    func restore(_ previous: WiFiAssociation, from expected: WiFiAssociation) async throws {
        restored.append(previous)
        association = previous
    }
}

@MainActor
final class ConnectionTests: XCTestCase {
    private var camera: BluetoothCamera { BluetoothCamera(id: UUID(), name: "GR_SYNTHETIC") }
    private var identity: CameraIdentity {
        CameraIdentity(model: "RICOH GR IV", serial: "SYNTHETIC-CAMERA")
    }

    func testExplicitWakeActivatesWLANOnlyAfterCameraIsActiveAndRestoresPreviousNetwork() async throws {
        let ble = FakeBLE()
        ble.power = 1
        ble.mode = 2
        let wifi = FakeWiFi()
        let connection = RicohConnection(ble: ble, wifi: wifi, probe: { self.identity }, pause: {})
        try await connection.connect(to: camera, wake: true)
        XCTAssertEqual(ble.writes.map(\.0), [.power, .network])
        XCTAssertEqual(ble.writes.map(\.1), [1, 1])
        XCTAssertEqual(wifi.joined, ["SYNTHETIC-GR"])
        XCTAssertTrue(ble.connected)
        XCTAssertEqual(connection.state, .connected)
        try await connection.disconnect()
        XCTAssertEqual(wifi.restored, [.connected("previous-network")])
        XCTAssertFalse(ble.connected)
    }

    func testStandbyNeverActivatesWLANWithoutExplicitWake() async throws {
        let ble = FakeBLE()
        ble.mode = 2
        let wifi = FakeWiFi()
        let connection = RicohConnection(ble: ble, wifi: wifi, probe: { self.identity }, pause: {})
        do {
            try await connection.connect(to: camera, wake: false)
            XCTFail("Standby camera must remain asleep")
        } catch ConnectionError.cameraAsleep {}
        XCTAssertTrue(ble.writes.isEmpty)
        XCTAssertTrue(wifi.joined.isEmpty)
        XCTAssertFalse(ble.connected)
    }

    func testWrongCameraAfterAssociationRollsBackAndNeverClaimsConnected() async throws {
        let ble = FakeBLE()
        let wifi = FakeWiFi()
        let connection = RicohConnection(ble: ble, wifi: wifi, probe: {
            CameraIdentity(model: "RICOH GR IV", serial: "OTHER-SYNTHETIC")
        }, pause: {})
        do {
            try await connection.connect(to: camera, wake: true)
            XCTFail("Wrong camera must fail")
        } catch CameraError.cameraChanged {}
        XCTAssertEqual(wifi.restored, [.connected("previous-network")])
        XCTAssertFalse(ble.connected)
        XCTAssertNotEqual(connection.state, .connected)
    }

    func testConnectionDoesNotOverrideNetworkUserSelectedAfterJoining() async throws {
        let ble = FakeBLE()
        let wifi = FakeWiFi()
        let connection = RicohConnection(ble: ble, wifi: wifi, probe: { self.identity }, pause: {})
        try await connection.connect(to: camera, wake: true)
        wifi.association = .connected("another-network")
        try await connection.disconnect()
        XCTAssertTrue(wifi.restored.isEmpty)
        XCTAssertFalse(ble.connected)
    }

    func testManualAssociationHoldsBluetoothAndDoesNotRestoreUserOwnedNetwork() async throws {
        let ble = FakeBLE()
        let wifi = FakeWiFi()
        let connection = RicohConnection(ble: ble, wifi: wifi, probe: { self.identity }, pause: {})
        try await connection.connect(to: camera, wake: true, automaticWiFi: false)
        XCTAssertEqual(connection.state, .waitingForManualWiFi)
        XCTAssertEqual(connection.manualWiFiPassphrase(), "synthetic-passphrase")
        XCTAssertTrue(ble.connected)
        XCTAssertTrue(wifi.joined.isEmpty)
        wifi.association = .connected("SYNTHETIC-GR")
        try await connection.finishManualConnection()
        XCTAssertEqual(connection.state, .connected)
        XCTAssertNil(connection.manualWiFiPassphrase())
        try await connection.disconnect()
        XCTAssertTrue(wifi.restored.isEmpty)
        XCTAssertFalse(ble.connected)
    }

    func testAutomaticAssociationRetriesUntilCameraAccessPointAppears() async throws {
        let ble = FakeBLE()
        let wifi = FakeWiFi()
        wifi.transientJoinFailures = 2
        let connection = RicohConnection(ble: ble, wifi: wifi, probe: { self.identity }, pause: {})
        try await connection.connect(to: camera, wake: true)
        XCTAssertEqual(wifi.joined.count, 3)
        XCTAssertEqual(connection.state, .connected)
        XCTAssertTrue(ble.connected)
        XCTAssertEqual(ble.writes.filter { $0.0 == .network }.count, 1)
        try await connection.disconnect()
        XCTAssertEqual(wifi.restored, [.connected("previous-network")])
    }

    func testAutomaticAssociationStopsRetryingIfUserChangesWiFi() async throws {
        let ble = FakeBLE()
        let wifi = FakeWiFi()
        wifi.transientJoinFailures = 2
        wifi.associationAfterFailure = .connected("another-network")
        let connection = RicohConnection(ble: ble, wifi: wifi, probe: { self.identity }, pause: {})
        try await connection.connect(to: camera, wake: true)
        XCTAssertEqual(wifi.joined.count, 1)
        XCTAssertEqual(connection.state, .waitingForManualWiFi)
        XCTAssertEqual(wifi.association, .connected("another-network"))
        try await connection.disconnect()
        XCTAssertTrue(wifi.restored.isEmpty)
    }

    func testFailedAutomaticAssociationOffersManualFallbackWithoutDroppingCamera() async throws {
        let ble = FakeBLE()
        let wifi = FakeWiFi()
        wifi.joinError = ConnectionError.manualWiFiRequired
        let connection = RicohConnection(ble: ble, wifi: wifi, probe: { self.identity }, pause: {})
        try await connection.connect(to: camera, wake: true)
        XCTAssertEqual(connection.state, .waitingForManualWiFi)
        XCTAssertEqual(wifi.joined.count, 4)
        XCTAssertEqual(connection.manualWiFiPassphrase(), "synthetic-passphrase")
        XCTAssertEqual(ble.network, 1)
        XCTAssertTrue(ble.connected)
        wifi.association = .connected("SYNTHETIC-GR")
        try await connection.finishManualConnection()
        XCTAssertEqual(connection.state, .connected)
        try await connection.disconnect()
        XCTAssertEqual(wifi.restored, [.connected("previous-network")])
        XCTAssertFalse(ble.connected)
    }

    func testCancelledAutomaticAssociationDoesNotOfferManualFallback() async throws {
        let ble = FakeBLE()
        let wifi = FakeWiFi()
        wifi.joinError = CancellationError()
        let connection = RicohConnection(ble: ble, wifi: wifi, probe: { self.identity }, pause: {})
        do {
            try await connection.connect(to: camera, wake: true)
            XCTFail("Cancellation must propagate")
        } catch is CancellationError {}
        XCTAssertNil(connection.manualWiFiPassphrase())
        XCTAssertFalse(ble.connected)
        XCTAssertEqual(ble.network, 0)
    }

    func testDoesNotDisableAlreadyActiveCameraAccessPoint() async throws {
        let ble = FakeBLE()
        ble.network = 1
        let wifi = FakeWiFi()
        wifi.association = .connected("SYNTHETIC-GR")
        let connection = RicohConnection(ble: ble, wifi: wifi, probe: { self.identity }, pause: {})
        try await connection.connect(to: camera, wake: false)
        try await connection.disconnect()
        XCTAssertTrue(ble.writes.isEmpty)
        XCTAssertTrue(wifi.restored.isEmpty)
    }

    func testCancelledConnectionRestoresNetworkAndDisconnectsBluetooth() async throws {
        let ble = FakeBLE()
        let wifi = FakeWiFi()
        let connection = RicohConnection(ble: ble, wifi: wifi, probe: {
            throw CancellationError()
        }, pause: {})
        do {
            try await connection.connect(to: camera, wake: true)
            XCTFail("Cancelled connection must fail")
        } catch is CancellationError {}
        XCTAssertEqual(wifi.restored, [.connected("previous-network")])
        XCTAssertFalse(ble.connected)
    }

    func testActiveSessionReestablishesLostBLEWithoutWakingOrSwitchingWiFi() async throws {
        let ble = FakeBLE()
        let wifi = FakeWiFi()
        let connection = RicohConnection(ble: ble, wifi: wifi, probe: { self.identity }, pause: {})
        try await connection.connect(to: camera, wake: true)
        ble.connected = false
        let writes = ble.writes.count
        try await connection.ensureBluetoothLink()
        XCTAssertEqual(ble.connectionCount, 2)
        XCTAssertTrue(ble.connected)
        XCTAssertEqual(ble.writes.count, writes)
        XCTAssertEqual(wifi.joined.count, 1)
    }

    func testLostBLEWithSleepingCameraDoesNotWakeItAgain() async throws {
        let ble = FakeBLE()
        let wifi = FakeWiFi()
        let connection = RicohConnection(ble: ble, wifi: wifi, probe: { self.identity }, pause: {})
        try await connection.connect(to: camera, wake: true)
        ble.connected = false
        ble.mode = 2
        let writes = ble.writes.count
        do {
            try await connection.ensureBluetoothLink()
            XCTFail("A powered-off camera must not be woken during automatic recovery")
        } catch ConnectionError.cameraAsleep {}
        XCTAssertEqual(ble.writes.count, writes)
        XCTAssertFalse(ble.connected)
    }

    func testUnknownWiFiAssociationDoesNotPerformAutomaticSwitch() async throws {
        let ble = FakeBLE()
        let wifi = FakeWiFi()
        wifi.association = .unknown
        let connection = RicohConnection(ble: ble, wifi: wifi, probe: { self.identity }, pause: {})
        try await connection.connect(to: camera, wake: true)
        XCTAssertEqual(connection.state, .waitingForManualWiFi)
        XCTAssertTrue(wifi.joined.isEmpty)
        XCTAssertTrue(wifi.restored.isEmpty)
        XCTAssertTrue(ble.connected)
        try await connection.disconnect()
        XCTAssertFalse(ble.connected)
    }
}

@MainActor
final class BluetoothProfileTests: XCTestCase {
    func testInitialModelReadAllowsTimeForPairingConfirmation() {
        XCTAssertEqual(MacBluetoothTransport.readTimeout(for: .model), .seconds(60))
        XCTAssertEqual(MacBluetoothTransport.readTimeout(for: .serial), .seconds(8))
        XCTAssertEqual(MacBluetoothTransport.readTimeout(for: .network), .seconds(8))
    }

    func testDiscoverRequiredPrimaryServices() {
        XCTAssertEqual(MacBluetoothTransport.serviceUUIDs.map(\.uuidString), [
            "9A5ED1C5-74CC-4C50-B5B6-66A48E7CCFF1",
            "4B445988-CAA0-4DD3-941D-37B4F52ACA86",
            "F37F568F-9071-445D-A938-5441F2E82399",
        ])
    }
}

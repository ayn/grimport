import Foundation
import Observation

public struct BluetoothCamera: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let name: String

    public init(id: UUID, name: String) {
        self.id = id
        self.name = name
    }
}

public enum RicohCharacteristic: CaseIterable, Sendable {
    case model, serial, power, mode, network, ssid, passphrase
}

public enum WiFiAssociation: Equatable, Sendable {
    case disconnected
    case connected(String)
    case unknown
}

public struct CameraWiFiCredentials: Sendable {
    public let ssid: String
    let passphrase: String
}

public enum ConnectionError: Error, LocalizedError, Equatable {
    case bluetoothUnavailable
    case bluetoothTimeout
    case bluetoothDisconnected
    case unsupportedCamera
    case invalidCharacteristic
    case cameraAsleep
    case cameraBusy
    case wifiActivationFailed
    case manualWiFiRequired
    case wifiRestoreFailed
    case connectionInProgress

    public var errorDescription: String? {
        switch self {
        case .bluetoothUnavailable: "Bluetooth is unavailable or its permission was denied."
        case .bluetoothTimeout: "The camera did not complete its Bluetooth connection in time."
        case .bluetoothDisconnected: "The camera's Bluetooth connection ended."
        case .unsupportedCamera: "The connected camera is not a supported Ricoh GR IV."
        case .invalidCharacteristic: "The camera returned an unexpected Bluetooth value."
        case .cameraAsleep: "The camera is in standby. Wake it to connect."
        case .cameraBusy: "The camera is busy with another operation."
        case .wifiActivationFailed: "The camera did not activate its Wi-Fi."
        case .manualWiFiRequired: "Join the camera's Wi-Fi manually."
        case .wifiRestoreFailed: "Reconnect to your previous Wi-Fi network manually."
        case .connectionInProgress: "A camera connection is already in progress."
        }
    }
}

@MainActor
public protocol RicohBLETransport: AnyObject {
    var isConnected: Bool { get }
    func connect(to camera: BluetoothCamera) async throws
    func read(_ characteristic: RicohCharacteristic) async throws -> Data
    func write(_ characteristic: RicohCharacteristic, value: UInt8) async throws
    func disconnect() async
}

@MainActor
public protocol CameraWiFiTransport: AnyObject {
    func current() async throws -> WiFiAssociation
    func join(_ credentials: CameraWiFiCredentials, from expected: WiFiAssociation) async throws
    func restore(_ previous: WiFiAssociation, from expected: WiFiAssociation) async throws
}

public enum ConnectionState: String, Sendable {
    case idle, connectingBluetooth, reconnectingBluetooth, wakingCamera, activatingWiFi, joiningWiFi, waitingForManualWiFi, verifying, connected, disconnecting, failed
}

/// Owns one explicit user-initiated connection. The BLE transport stays alive
/// until disconnect, including while the HTTP client imports originals.
@MainActor
@Observable
public final class RicohConnection {
    public private(set) var state: ConnectionState = .idle
    public private(set) var networkName: String?
    private let ble: any RicohBLETransport
    private let wifi: any CameraWiFiTransport
    private let client: CameraClient?
    private var statusChannel: CameraStatusChannel?
    private let probe: @MainActor () async throws -> CameraIdentity
    private let pause: @MainActor () async throws -> Void
    private var identity: CameraIdentity?
    private var selectedCamera: BluetoothCamera?
    private var previous: WiFiAssociation?
    private var enabledNetwork = false
    private var manualCredentials: CameraWiFiCredentials?

    public convenience init(ble: any RicohBLETransport, wifi: any CameraWiFiTransport) {
        let client = CameraClient()
        self.init(ble: ble, wifi: wifi, client: client, probe: { try await client.identity() },
                  pause: { try await Task.sleep(for: .seconds(1)) })
    }

    init(ble: any RicohBLETransport, wifi: any CameraWiFiTransport, client: CameraClient? = nil,
         probe: @escaping @MainActor () async throws -> CameraIdentity,
         pause: @escaping @MainActor () async throws -> Void) {
        self.ble = ble
        self.wifi = wifi
        self.client = client
        self.probe = probe
        self.pause = pause
    }

    public func connect(to camera: BluetoothCamera, wake: Bool, automaticWiFi: Bool = true) async throws {
        guard state == .idle || state == .failed else { throw ConnectionError.connectionInProgress }
        state = .connectingBluetooth
        selectedCamera = camera
        do {
            try await ble.connect(to: camera)
            let model = try Self.string(await ble.read(.model))
            guard model == "RICOH GR IV" else { throw ConnectionError.unsupportedCamera }
            let serial = try Self.string(await ble.read(.serial))
            identity = CameraIdentity(model: model, serial: serial)
            try await activateCamera(wake: wake)

            state = .activatingWiFi
            let network = try Self.byte(await ble.read(.network))
            guard network == 0 || network == 1 else { throw ConnectionError.invalidCharacteristic }
            if network == 0 {
                enabledNetwork = true
                try await ble.write(.network, value: 1)
                var active = false
                for _ in 0..<10 {
                    try Task.checkCancellation()
                    if try Self.byte(await ble.read(.network)) == 1 { active = true; break }
                    try await pause()
                }
                guard active else { throw ConnectionError.wifiActivationFailed }
            }

            let credentials = try CameraWiFiCredentials(
                ssid: Self.string(await ble.read(.ssid)),
                passphrase: Self.string(await ble.read(.passphrase))
            )
            guard credentials.ssid.utf8.count <= 32, (8...64).contains(credentials.passphrase.utf8.count) else {
                throw ConnectionError.invalidCharacteristic
            }
            networkName = credentials.ssid
            if !automaticWiFi {
                manualCredentials = credentials
                state = .waitingForManualWiFi
                return
            }
            state = .joiningWiFi
            let association = try await wifi.current()
            if association == .unknown {
                manualCredentials = credentials
                state = .waitingForManualWiFi
                return
            }
            if association != .connected(credentials.ssid) {
                previous = association
                do {
                    try await joinCameraWiFi(credentials, from: association)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    manualCredentials = credentials
                    state = .waitingForManualWiFi
                    return
                }
            }
            try await verify()
        } catch {
            do { try await Task { try await self.cleanup() }.value }
            catch {
                state = .failed
                throw error
            }
            state = .failed
            throw error
        }
    }

    private func joinCameraWiFi(_ credentials: CameraWiFiCredentials, from previous: WiFiAssociation) async throws {
        // The AP can take longer to appear than the first directed scan.
        // Retry only while the Mac remains on the network we started from.
        for attempt in 0..<4 {
            try Task.checkCancellation()
            let current = try await wifi.current()
            if current == .connected(credentials.ssid) { return }
            guard current == previous else { throw ConnectionError.manualWiFiRequired }
            do {
                try await wifi.join(credentials, from: previous)
                if try await wifi.current() == .connected(credentials.ssid) { return }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
            }
            if attempt < 3 { try await pause() }
        }
        throw ConnectionError.manualWiFiRequired
    }

    public func manualWiFiPassphrase() -> String? {
        guard state == .waitingForManualWiFi else { return nil }
        return manualCredentials?.passphrase
    }

    public func finishManualConnection() async throws {
        guard state == .waitingForManualWiFi else { throw ConnectionError.connectionInProgress }
        do { try await verify() }
        catch {
            state = .waitingForManualWiFi
            throw error
        }
    }

    public func openPickerSession() async throws -> PickerSession {
        guard state == .connected, let identity, let client else { throw ConnectionError.bluetoothDisconnected }
        return try await PickerSession.connect(client: client, expectedIdentity: identity, ensureLink: { [weak self] in
            guard let self else { throw ConnectionError.bluetoothDisconnected }
            try await self.ensureBluetoothLink()
        })
    }

    /// Recover an accidentally dropped BLE link during an import. Never wake
    /// a camera a second time, re-enable an AP, or change the Mac's network here.
    func ensureBluetoothLink() async throws {
        guard state == .connected, let camera = selectedCamera, let identity else {
            throw ConnectionError.bluetoothDisconnected
        }
        if ble.isConnected { return }
        state = .reconnectingBluetooth
        do {
            try await ble.connect(to: camera)
            let model = try Self.string(await ble.read(.model))
            let serial = try Self.string(await ble.read(.serial))
            guard CameraIdentity(model: model, serial: serial) == identity else { throw CameraError.cameraChanged }
            try await activateCamera(wake: false)
            guard try Self.byte(await ble.read(.network)) == 1 else { throw ConnectionError.wifiActivationFailed }
            state = .connected
        } catch {
            await ble.disconnect()
            state = .failed
            throw error
        }
    }

    public func disconnect() async throws {
        guard state == .connected || state == .waitingForManualWiFi || state == .failed || state == .idle else {
            throw ConnectionError.connectionInProgress
        }
        state = .disconnecting
        do {
            try await cleanup()
            state = .idle
        } catch {
            state = .failed
            throw error
        }
    }

    private func activateCamera(wake: Bool) async throws {
        let power = try Self.byte(await ble.read(.power))
        let mode = try Self.byte(await ble.read(.mode))
        guard (0...2).contains(power), (0...4).contains(mode) else { throw ConnectionError.invalidCharacteristic }
        if power == 1 && [0, 1, 3].contains(mode) { return }
        guard mode != 4 else { throw ConnectionError.cameraBusy }
        guard wake else { throw ConnectionError.cameraAsleep }
        state = .wakingCamera
        try await ble.write(.power, value: 1)
        for _ in 0..<10 {
            try Task.checkCancellation()
            let awakePower = try Self.byte(await ble.read(.power))
            let awakeMode = try Self.byte(await ble.read(.mode))
            if awakePower == 1 && [0, 1, 3].contains(awakeMode) { return }
            guard (0...2).contains(awakePower), (0...4).contains(awakeMode) else { throw ConnectionError.invalidCharacteristic }
            guard awakeMode != 4 else { throw ConnectionError.cameraBusy }
            try await pause()
        }
        throw ConnectionError.cameraAsleep
    }

    private func verify() async throws {
        state = .verifying
        guard let identity else { throw ConnectionError.invalidCharacteristic }
        for attempt in 0..<3 {
            try Task.checkCancellation()
            do {
                guard try await probe() == identity else { throw CameraError.cameraChanged }
                statusChannel = client?.openStatusChannel()
                manualCredentials = nil
                state = .connected
                return
            } catch is URLError where attempt < 2 {
                try await pause()
            }
        }
    }

    private func cleanup() async throws {
        statusChannel?.stop()
        statusChannel = nil
        var restoreError: Error?
        if let previous, let networkName {
            do {
                let association = try await wifi.current()
                if association == .connected(networkName) {
                    try await wifi.restore(previous, from: association)
                } else if association == .unknown {
                    throw ConnectionError.wifiRestoreFailed
                }
            } catch { restoreError = error }
        }
        // Do not switch off an AP that was already on before this connection.
        if enabledNetwork && restoreError == nil {
            try? await ble.write(.network, value: 0)
        }
        await ble.disconnect()
        self.previous = nil
        self.identity = nil
        self.selectedCamera = nil
        self.networkName = nil
        manualCredentials = nil
        enabledNetwork = false
        if restoreError != nil { throw ConnectionError.wifiRestoreFailed }
    }

    private static func string(_ data: Data) throws -> String {
        guard let value = String(data: data.prefix(while: { $0 != 0 }), encoding: .utf8),
              !value.isEmpty else { throw ConnectionError.invalidCharacteristic }
        return value
    }

    private static func byte(_ data: Data) throws -> UInt8 {
        guard data.count == 1, let byte = data.first else { throw ConnectionError.invalidCharacteristic }
        return byte
    }
}

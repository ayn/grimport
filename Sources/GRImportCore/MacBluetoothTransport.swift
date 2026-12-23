@preconcurrency import CoreBluetooth
import Foundation

private extension RicohCharacteristic {
    var uuid: CBUUID {
        let value: String
        switch self {
        case .model: value = "35FE6272-6AA5-44D9-88E1-F09427F51A71"
        case .serial: value = "0D2FC4D5-5CB3-4CDE-B519-445E599957D8"
        case .power: value = "B58CE84C-0666-4DE9-BEC8-2D27B27B3211"
        case .mode: value = "1452335A-EC7F-4877-B8AB-0F72E18BB295"
        case .network: value = "9111CDD0-9F01-45C4-A2D4-E09E8FB0424D"
        case .ssid: value = "90638E5A-E77D-409D-B550-78F7E1CA5AB4"
        case .passphrase: value = "0F38279C-FE9E-461B-8596-81287E8C9A81"
        }
        return CBUUID(string: value)
    }
}

/// Main-queue CoreBluetooth bridge. The app retains the manager and peripheral
/// throughout the photo transfer instead of opening a new BLE session per operation.
@MainActor
public final class MacBluetoothTransport: NSObject, RicohBLETransport, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    private enum Operation: Equatable {
        case connect
        case read(RicohCharacteristic)
        case write(RicohCharacteristic)
    }

    private struct Pending {
        let token: UUID
        let operation: Operation
        let continuation: CheckedContinuation<Data, Error>
    }

    static let serviceUUIDs = [
        CBUUID(string: "9A5ED1C5-74CC-4C50-B5B6-66A48E7CCFF1"),
        CBUUID(string: "4B445988-CAA0-4DD3-941D-37B4F52ACA86"),
        CBUUID(string: "F37F568F-9071-445D-A938-5441F2E82399"),
    ]
    private var central: CBCentralManager!
    private var discovered: [UUID: (BluetoothCamera, CBPeripheral)] = [:]
    private var peripheral: CBPeripheral?
    private var characteristics: [RicohCharacteristic: CBCharacteristic] = [:]
    private var pending: Pending?
    private var timeoutTask: Task<Void, Never>?
    private var scanning = false
    private var awaitingServices: Set<CBUUID> = []

    public override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    public var diagnosticState: String { "Bluetooth state \(central.state.rawValue), authorization \(CBCentralManager.authorization.rawValue)" }

    public var isConnected: Bool { peripheral?.state == .connected && !characteristics.isEmpty }

    public func discover(duration: Duration = .seconds(5)) async throws -> [BluetoothCamera] {
        try await waitForBluetooth()
        guard !scanning, pending == nil else { throw ConnectionError.connectionInProgress }
        scanning = true
        discovered.removeAll()
        defer {
            central.stopScan()
            scanning = false
        }
        for device in central.retrieveConnectedPeripherals(withServices: Self.serviceUUIDs) {
            if let name = device.name, Self.isRicohName(name) {
                remember(device, name: name)
            }
        }
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        try await Task.sleep(for: duration)
        return discovered.values.map(\.0).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func connect(to camera: BluetoothCamera) async throws {
        try await waitForBluetooth()
        guard !scanning, pending == nil else { throw ConnectionError.connectionInProgress }
        if peripheral?.identifier == camera.id, isConnected { return }
        await disconnect()
        guard peripheral == nil else { throw ConnectionError.bluetoothDisconnected }

        // A remembered CoreBluetooth UUID is more reliable than a device name,
        // which is neither unique nor necessarily stable.
        for attempt in 0..<2 {
            try Task.checkCancellation()
            if attempt > 0 { _ = try await discover(duration: .seconds(4)) }
            let target = discovered[camera.id]?.1 ?? central.retrievePeripherals(withIdentifiers: [camera.id]).first
            guard let target else { throw ConnectionError.bluetoothDisconnected }
            peripheral = target
            target.delegate = self
            do {
                _ = try await perform(.connect, timeout: .seconds(25)) {
                    central.connect(target, options: nil)
                }
                return
            } catch {
                await Task { await self.disconnect() }.value
                try Task.checkCancellation()
                guard peripheral == nil else { throw ConnectionError.bluetoothDisconnected }
                if attempt == 0, [ConnectionError.bluetoothTimeout, .bluetoothDisconnected].contains(error as? ConnectionError ?? .invalidCharacteristic) {
                    continue
                }
                throw error
            }
        }
    }

    static func readTimeout(for characteristic: RicohCharacteristic) -> Duration {
        // The first protected model read can trigger a system pairing prompt.
        // Allow time to confirm on both the Mac and camera.
        characteristic == .model ? .seconds(60) : .seconds(8)
    }

    public func read(_ characteristic: RicohCharacteristic) async throws -> Data {
        guard let peripheral, let value = characteristics[characteristic],
              peripheral.state == .connected, value.properties.contains(.read) else {
            throw ConnectionError.bluetoothDisconnected
        }
        return try await perform(.read(characteristic), timeout: Self.readTimeout(for: characteristic)) {
            peripheral.readValue(for: value)
        }
    }

    public func write(_ characteristic: RicohCharacteristic, value: UInt8) async throws {
        guard let peripheral, let attribute = characteristics[characteristic],
              peripheral.state == .connected, attribute.properties.contains(.write) else {
            throw ConnectionError.bluetoothDisconnected
        }
        _ = try await perform(.write(characteristic), timeout: .seconds(8)) {
            peripheral.writeValue(Data([value]), for: attribute, type: .withResponse)
        }
    }

    public func disconnect() async {
        if let pending { complete(pending.token, result: .failure(ConnectionError.bluetoothDisconnected)) }
        characteristics.removeAll()
        awaitingServices.removeAll()
        guard let target = peripheral else { return }
        if target.state != .disconnected && target.state != .disconnecting { central.cancelPeripheralConnection(target) }
        for _ in 0..<20 where target.state != .disconnected {
            try? await Task.sleep(for: .milliseconds(100))
        }
        if target.state == .disconnected { peripheral = nil }
    }

    private func waitForBluetooth() async throws {
        for _ in 0..<30 {
            try Task.checkCancellation()
            switch central.state {
            case .poweredOn: return
            case .unknown, .resetting: try await Task.sleep(for: .milliseconds(200))
            default: throw ConnectionError.bluetoothUnavailable
            }
        }
        throw ConnectionError.bluetoothUnavailable
    }

    private func perform(_ operation: Operation, timeout: Duration, action: () -> Void) async throws -> Data {
        guard pending == nil else { throw ConnectionError.connectionInProgress }
        let token = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                pending = Pending(token: token, operation: operation, continuation: continuation)
                timeoutTask = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    self?.abort(token, error: ConnectionError.bluetoothTimeout)
                }
                action()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.abort(token, error: CancellationError()) }
        }
    }

    private func abort(_ token: UUID, error: Error) {
        guard pending?.token == token else { return }
        complete(token, result: .failure(error))
        // A late GATT reply must never satisfy a later read of the same UUID.
        characteristics.removeAll()
        if let peripheral { central.cancelPeripheralConnection(peripheral) }
    }

    private func complete(_ token: UUID, result: Result<Data, Error>) {
        guard let pending, pending.token == token else { return }
        self.pending = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        pending.continuation.resume(with: result)
    }

    private func match(_ operation: Operation, result: Result<Data, Error>) {
        guard let pending, pending.operation == operation else { return }
        complete(pending.token, result: result)
    }

    private static func isRicohName(_ name: String) -> Bool {
        let upper = name.uppercased()
        return upper.hasPrefix("GR_") || upper.hasPrefix("RICOH GR")
    }

    private func remember(_ peripheral: CBPeripheral, name: String) {
        discovered[peripheral.identifier] = (BluetoothCamera(id: peripheral.identifier, name: name), peripheral)
    }

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state != .poweredOn, let pending {
            complete(pending.token, result: .failure(ConnectionError.bluetoothUnavailable))
        }
    }

    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                               advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard scanning, advertisementData[CBAdvertisementDataIsConnectable] as? Bool != false,
              let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name,
              Self.isRicohName(name) else { return }
        remember(peripheral, name: name)
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard self.peripheral === peripheral, pending?.operation == .connect else { return }
        peripheral.discoverServices(Self.serviceUUIDs)
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard self.peripheral === peripheral else { return }
        match(.connect, result: .failure(ConnectionError.bluetoothDisconnected))
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard self.peripheral === peripheral else { return }
        characteristics.removeAll()
        if let pending { complete(pending.token, result: .failure(ConnectionError.bluetoothDisconnected)) }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard self.peripheral === peripheral, pending?.operation == .connect else { return }
        guard error == nil, let services = peripheral.services,
              Self.serviceUUIDs.allSatisfy({ uuid in services.contains { $0.uuid == uuid } }) else {
            match(.connect, result: .failure(ConnectionError.unsupportedCamera))
            return
        }
        awaitingServices = Set(Self.serviceUUIDs)
        for service in services where Self.serviceUUIDs.contains(service.uuid) {
            let keys: [RicohCharacteristic]
            switch Self.serviceUUIDs.firstIndex(of: service.uuid) {
            case 0: keys = [.model, .serial]
            case 1: keys = [.power, .mode]
            default: keys = [.network, .ssid, .passphrase]
            }
            peripheral.discoverCharacteristics(keys.map(\.uuid), for: service)
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard self.peripheral === peripheral, pending?.operation == .connect else { return }
        guard error == nil else {
            match(.connect, result: .failure(ConnectionError.invalidCharacteristic))
            return
        }
        for value in service.characteristics ?? [] {
            if let characteristic = RicohCharacteristic.allCases.first(where: { $0.uuid == value.uuid }) {
                characteristics[characteristic] = value
            }
        }
        awaitingServices.remove(service.uuid)
        if awaitingServices.isEmpty {
            if characteristics.count == RicohCharacteristic.allCases.count {
                match(.connect, result: .success(Data()))
            } else {
                match(.connect, result: .failure(ConnectionError.invalidCharacteristic))
            }
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral === peripheral,
              let key = RicohCharacteristic.allCases.first(where: { $0.uuid == characteristic.uuid }) else { return }
        guard error == nil, let data = characteristic.value else {
            match(.read(key), result: .failure(ConnectionError.invalidCharacteristic))
            return
        }
        match(.read(key), result: .success(data))
    }

    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral === peripheral,
              let key = RicohCharacteristic.allCases.first(where: { $0.uuid == characteristic.uuid }) else { return }
        if error == nil { match(.write(key), result: .success(Data())) }
        else { match(.write(key), result: .failure(ConnectionError.invalidCharacteristic)) }
    }
}

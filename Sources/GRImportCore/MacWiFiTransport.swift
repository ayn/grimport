import CoreLocation
import CoreWLAN
import Foundation

/// CoreWLAN calls are blocking, so they run off the UI actor. Only the selected
/// Wi-Fi interface is touched; Ethernet and other networking remain system-owned.
@MainActor
public final class MacWiFiTransport: NSObject, CameraWiFiTransport {
    private let location = CLLocationManager()

    public func requestNetworkAccess() async throws {
        if location.authorizationStatus == .notDetermined {
            location.requestWhenInUseAuthorization()
        }
        for _ in 0..<30 {
            try Task.checkCancellation()
            switch location.authorizationStatus {
            case .authorizedAlways: return
            case .notDetermined: try await Task.sleep(for: .milliseconds(250))
            default: throw ConnectionError.manualWiFiRequired
            }
        }
        throw ConnectionError.manualWiFiRequired
    }

    public func current() async throws -> WiFiAssociation {
        guard location.authorizationStatus == .authorizedAlways else {
            return .unknown
        }
        return await Task.detached {
            guard let interface = CWWiFiClient.shared().interface(), interface.powerOn() else { return .unknown }
            return Self.association(interface)
        }.value
    }

    public func join(_ credentials: CameraWiFiCredentials, from expected: WiFiAssociation) async throws {
        try await Task.detached {
            guard let interface = CWWiFiClient.shared().interface(), interface.powerOn(),
                  Self.association(interface) == expected else { throw ConnectionError.manualWiFiRequired }
            // A directed scan may take several seconds while the camera AP starts.
            let matches = try interface.scanForNetworks(withSSID: Data(credentials.ssid.utf8))
                .filter { $0.ssidData == Data(credentials.ssid.utf8) && ($0.supportsSecurity(.wpa2Personal) ||
                    $0.supportsSecurity(.wpa3Personal) || $0.supportsSecurity(.wpa3Transition)) }
            guard matches.count == 1, let network = matches.first, Self.association(interface) == expected else {
                throw ConnectionError.manualWiFiRequired
            }
            try interface.associate(to: network, password: credentials.passphrase)
        }.value
        try Task.checkCancellation()
    }

    public func restore(_ previous: WiFiAssociation, from expected: WiFiAssociation) async throws {
        try await Task.detached {
            guard let interface = CWWiFiClient.shared().interface(), Self.association(interface) == expected else {
                return
            }
            switch previous {
            case .disconnected:
                interface.disassociate()
            case .connected(let name):
                let matches = try interface.scanForNetworks(withSSID: Data(name.utf8))
                guard Self.association(interface) == expected else { return }
                guard let network = matches.filter({ $0.ssidData == Data(name.utf8) })
                    .max(by: { $0.rssiValue < $1.rssiValue }) else { throw ConnectionError.wifiRestoreFailed }
                // CoreWLAN may reuse credentials for a remembered network. If it
                // requires a password, leave the choice to the user rather than
                // requesting access to unrelated Keychain credentials.
                try interface.associate(to: network, password: nil)
                guard Self.association(interface) == previous else { throw ConnectionError.wifiRestoreFailed }
            case .unknown:
                throw ConnectionError.wifiRestoreFailed
            }
        }.value
    }

    nonisolated private static func association(_ interface: CWInterface) -> WiFiAssociation {
        if let ssid = interface.ssid(), !ssid.isEmpty { return .connected(ssid) }
        if interface.interfaceMode() == .none { return .disconnected }
        return .unknown
    }
}

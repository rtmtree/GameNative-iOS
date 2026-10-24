import Foundation
import Network
import Observation

/// `NetworkMonitor`: whether there is internet, and whether it is Wi-Fi or a
/// cable rather than cellular, for "Install over Wi-Fi/LAN only".
@Observable
final class NetworkMonitor {
    static let shared = NetworkMonitor()

    private(set) var hasInternet = true
    private(set) var hasWifiOrEthernet = true

    private let monitor = NWPathMonitor()

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            let unmetered = online && (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet))
            Task { @MainActor in
                self?.hasInternet = online
                self?.hasWifiOrEthernet = unmetered
            }
        }
        monitor.start(queue: DispatchQueue(label: "NetworkMonitor"))
    }
}

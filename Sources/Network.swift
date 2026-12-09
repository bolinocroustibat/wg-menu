import CoreLocation
import CoreWLAN
import Foundation
import SystemConfiguration

// ---- Current network (for auto-connect rules) --------------------------------
//
// The network is the one carrying the default route (the primary interface,
// which wg-quick does not change): its Wi-Fi name (SSID), or "ethernet" for any
// other interface. Reading the SSID needs the Location permission (macOS 14+);
// without it the Wi-Fi name is unknown and rules are not applied.

enum CurrentNetwork: Equatable {
    case wifi(String)
    case wifiUnknownName                               // Location permission missing
    case ethernet
    case offline

    // Name matched against `only` / `except` lists
    var ruleName: String? {
        switch self {
        case .wifi(let ssid): return ssid
        case .ethernet: return "ethernet"
        default: return nil
        }
    }

    var description: String {
        switch self {
        case .wifi(let ssid): return "Wi-Fi “\(ssid)”"
        case .wifiUnknownName: return "Wi-Fi (name unknown)"
        case .ethernet: return "Ethernet"
        case .offline: return "none"
        }
    }
}

func primaryInterface() -> String? {
    guard let store = SCDynamicStoreCreate(nil, "WGMenu" as CFString, nil, nil) else { return nil }
    for key in ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"] {
        if let dict = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any],
           let name = dict["PrimaryInterface"] as? String { return name }
    }
    return nil
}

func currentNetwork() -> CurrentNetwork {
    guard let iface = primaryInterface() else { return .offline }
    let client = CWWiFiClient.shared()
    guard (client.interfaceNames() ?? []).contains(iface) else { return .ethernet }
    if let ssid = client.interface(withName: iface)?.ssid(), !ssid.isEmpty { return .wifi(ssid) }
    return .wifiUnknownName
}

// Auto-connect rule of a tunnel: up only on the listed networks, or everywhere
// except on them. "ethernet" matches any wired network.
struct AutoRule: Decodable {
    var only: [String]?
    var except: [String]?

    func wantsUp(on network: String) -> Bool {
        if let only = only { return only.contains(network) }
        return !(except ?? []).contains(network)
    }
}

// Asks for the Location permission, needed to read the Wi-Fi name
final class LocationPermission: NSObject, CLLocationManagerDelegate {
    let manager = CLLocationManager()
    var onChange: (() -> Void)?

    override init() {
        super.init()
        manager.delegate = self
    }

    var granted: Bool {
        let s = manager.authorizationStatus
        return s == .authorizedAlways || s == .authorized
    }

    var denied: Bool { [.denied, .restricted].contains(manager.authorizationStatus) }

    func requestIfNeeded() {
        if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
    }

    func locationManagerDidChangeAuthorization(_ m: CLLocationManager) { onChange?() }
}

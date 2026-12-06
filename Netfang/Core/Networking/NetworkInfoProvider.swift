import CoreWLAN
import Foundation
import Network
import SystemConfiguration

/// Details of one local network interface.
struct InterfaceDetails: Identifiable, Hashable, Sendable {
    var name: String
    var displayName: String
    var connectionType: ConnectionType
    var ipv4: [IPv4AddressInfo]
    var ipv6: [IPv6AddressInfo]
    var macAddress: String?
    var mtu: UInt32?
    /// Negotiated link speed in bit/s, `nil` if the driver does not report it.
    var linkSpeedBps: UInt64?
    var isActive: Bool
    var isPrimary: Bool

    var id: String { name }

    var primaryIPv4: String? { ipv4.first?.address }
    var primaryIPv6: String? { ipv6.first { !$0.isLinkLocal }?.address ?? ipv6.first?.address }
    var preferredAddress: String? { primaryIPv4 ?? primaryIPv6 }

    var menuTitle: String {
        if let address = preferredAddress {
            return "\(displayName) (\(name)) – \(address)"
        }
        return "\(displayName) (\(name))"
    }
}

/// Wi-Fi details from CoreWLAN.
struct WiFiDetails: Hashable, Sendable {
    enum SignalQuality: String, Sendable {
        case excellent, good, fair, poor

        var title: String {
            switch self {
            case .excellent: String(localized: "Excellent")
            case .good: String(localized: "Good")
            case .fair: String(localized: "Fair")
            case .poor: String(localized: "Poor")
            }
        }

        /// 0...1 for gauges.
        var level: Double {
            switch self {
            case .excellent: 1
            case .good: 0.75
            case .fair: 0.5
            case .poor: 0.25
            }
        }
    }

    var interfaceName: String
    /// `nil` when macOS withholds the SSID (requires location permission).
    var ssid: String?
    var bssid: String?
    var rssi: Int?
    var noise: Int?
    var channel: Int?
    var band: String?
    var channelWidthMHz: Int?
    var transmitRateMbps: Double?
    var phyMode: String?
    var security: String?
    var transmitPowerMW: Int?
    var countryCode: String?

    var snr: Int? {
        guard let rssi, let noise, noise != 0 else { return nil }
        return rssi - noise
    }

    var signalQuality: SignalQuality? {
        guard let rssi, rssi != 0 else { return nil }
        switch rssi {
        case (-55)...: return .excellent
        case (-65)...: return .good
        case (-75)...: return .fair
        default: return .poor
        }
    }
}

/// Current state of the local network configuration.
struct NetworkSnapshot: Hashable, Sendable {
    var computerName: String
    var localHostName: String?
    var interfaces: [InterfaceDetails]
    var primaryInterfaceName: String?
    var gatewayIPv4: String?
    var gatewayIPv6: String?
    var dnsServers: [String]
    var wifi: WiFiDetails?
    var date: Date

    static let empty = NetworkSnapshot(computerName: "Mac", interfaces: [], dnsServers: [], date: .distantPast)

    var primary: InterfaceDetails? {
        interfaces.first { $0.name == primaryInterfaceName } ?? interfaces.first { $0.isActive && !$0.ipv4.isEmpty }
    }

    var activeInterfaces: [InterfaceDetails] { interfaces.filter(\.isActive) }

    func interface(named name: String?) -> InterfaceDetails? {
        guard let name else { return primary }
        return interfaces.first { $0.name == name }
    }

    func context(forInterface name: String?) -> MeasurementContext {
        let interface = interface(named: name)
        return MeasurementContext(
            sourceHostName: computerName,
            interfaceName: interface?.name ?? "",
            interfaceDisplayName: interface?.displayName ?? "",
            connectionType: interface?.connectionType ?? .unknown
        )
    }
}

protocol NetworkInfoProviding: Sendable {
    func snapshot() async -> NetworkSnapshot
    /// Emits whenever the system's network path changes.
    func changes() -> AsyncStream<Void>
}

/// Collects network information from `getifaddrs`, SystemConfiguration and CoreWLAN.
final class SystemNetworkInfoProvider: NetworkInfoProviding {
    func snapshot() async -> NetworkSnapshot {
        await Task.detached(priority: .utility) {
            Self.collect()
        }.value
    }

    func changes() -> AsyncStream<Void> {
        AsyncStream { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { _ in continuation.yield() }
            monitor.start(queue: DispatchQueue(label: "app.netfang.path-monitor"))
            continuation.onTermination = { _ in monitor.cancel() }
        }
    }

    static func collect() -> NetworkSnapshot {
        let store = SCDynamicStoreCreate(nil, "Netfang" as CFString, nil, nil)
        let globalIPv4 = store.flatMap { SCDynamicStoreCopyValue($0, "State:/Network/Global/IPv4" as CFString) as? [String: Any] }
        let globalIPv6 = store.flatMap { SCDynamicStoreCopyValue($0, "State:/Network/Global/IPv6" as CFString) as? [String: Any] }
        let globalDNS = store.flatMap { SCDynamicStoreCopyValue($0, "State:/Network/Global/DNS" as CFString) as? [String: Any] }
        let primaryName = (globalIPv4?["PrimaryInterface"] as? String) ?? (globalIPv6?["PrimaryInterface"] as? String)

        // Display names and types from the network configuration.
        var scInfo: [String: (name: String, type: String)] = [:]
        if let all = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] {
            for interface in all {
                guard let bsd = SCNetworkInterfaceGetBSDName(interface) as String? else { continue }
                let name = (SCNetworkInterfaceGetLocalizedDisplayName(interface) as String?) ?? bsd
                let type = (SCNetworkInterfaceGetInterfaceType(interface) as String?) ?? ""
                scInfo[bsd] = (name, type)
            }
        }
        let wifiNames = Set(CWWiFiClient.shared().interfaceNames() ?? [])

        let raw = InterfaceEnumerator.enumerate()
        let interfaces: [InterfaceDetails] = raw.compactMap { item in
            let info = scInfo[item.name]
            let type = connectionType(bsdName: item.name, scType: info?.type, isWiFi: wifiNames.contains(item.name), isLoopback: item.isLoopback)
            // Hide purely internal interfaces (awdl, llw, utun, anpi, …) unless they are primary.
            let isKnown = info != nil || item.isLoopback
            guard isKnown || item.name == primaryName else { return nil }
            let hasAddress = !item.ipv4.isEmpty || item.ipv6.contains { !$0.isLinkLocal }
            let speed = item.baudRate.flatMap { $0 > 0 ? $0 : nil }
            return InterfaceDetails(
                name: item.name,
                displayName: info?.name ?? item.name,
                connectionType: type,
                ipv4: item.ipv4,
                ipv6: item.ipv6,
                macAddress: item.macAddress,
                mtu: item.mtu,
                linkSpeedBps: type == .wifi ? nil : speed,
                isActive: item.isUp && item.isRunning && hasAddress,
                isPrimary: item.name == primaryName
            )
        }
        .filter { $0.connectionType != .loopback }
        .sorted { lhs, rhs in
            if lhs.isPrimary != rhs.isPrimary { return lhs.isPrimary }
            if lhs.isActive != rhs.isActive { return lhs.isActive }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        let primaryWiFiName = interfaces.first { $0.connectionType == .wifi && $0.isActive }?.name
        let wifi = primaryWiFiName.flatMap(wifiDetails(interfaceName:))

        return NetworkSnapshot(
            computerName: LocalHost.computerName,
            localHostName: LocalHost.localHostName,
            interfaces: interfaces,
            primaryInterfaceName: primaryName,
            gatewayIPv4: globalIPv4?["Router"] as? String,
            gatewayIPv6: globalIPv6?["Router"] as? String,
            dnsServers: (globalDNS?["ServerAddresses"] as? [String]) ?? [],
            wifi: wifi,
            date: .now
        )
    }

    static func connectionType(bsdName: String, scType: String?, isWiFi: Bool, isLoopback: Bool) -> ConnectionType {
        if isLoopback { return .loopback }
        if isWiFi { return .wifi }
        switch scType {
        case String(kSCNetworkInterfaceTypeIEEE80211): return .wifi
        case String(kSCNetworkInterfaceTypeEthernet): return .ethernet
        case "Bridge": return bsdName.hasPrefix("bridge") ? .thunderbolt : .other
        case String(kSCNetworkInterfaceTypeWWAN): return .cellular
        case .some: return .other
        case nil: return bsdName.hasPrefix("en") ? .ethernet : .unknown
        }
    }

    static func wifiDetails(interfaceName: String) -> WiFiDetails? {
        guard let interface = CWWiFiClient.shared().interface(withName: interfaceName) else { return nil }
        let channel = interface.wlanChannel()
        let rssi = interface.rssiValue()
        let noise = interface.noiseMeasurement()
        let rate = interface.transmitRate()
        let power = interface.transmitPower()
        return WiFiDetails(
            interfaceName: interfaceName,
            ssid: interface.ssid(),
            bssid: interface.bssid(),
            rssi: rssi == 0 ? nil : rssi,
            noise: noise == 0 ? nil : noise,
            channel: channel.map { $0.channelNumber },
            band: channel.flatMap { bandName($0.channelBand) },
            channelWidthMHz: channel.flatMap { widthMHz($0.channelWidth) },
            transmitRateMbps: rate > 0 ? rate : nil,
            phyMode: phyModeName(interface.activePHYMode()),
            security: securityName(interface.security()),
            transmitPowerMW: power > 0 ? power : nil,
            countryCode: interface.countryCode()
        )
    }

    static func bandName(_ band: CWChannelBand) -> String? {
        switch band {
        case .band2GHz: "2,4 GHz"
        case .band5GHz: "5 GHz"
        case .band6GHz: "6 GHz"
        case .bandUnknown: nil
        @unknown default: nil
        }
    }

    static func widthMHz(_ width: CWChannelWidth) -> Int? {
        switch width {
        case .width20MHz: 20
        case .width40MHz: 40
        case .width80MHz: 80
        case .width160MHz: 160
        case .widthUnknown: nil
        @unknown default: nil
        }
    }

    static func phyModeName(_ mode: CWPHYMode) -> String? {
        switch mode {
        case .mode11a: "802.11a"
        case .mode11b: "802.11b"
        case .mode11g: "802.11g"
        case .mode11n: "802.11n (Wi-Fi 4)"
        case .mode11ac: "802.11ac (Wi-Fi 5)"
        case .mode11ax: "802.11ax (Wi-Fi 6/6E)"
        case .mode11be: "802.11be (Wi-Fi 7)"
        case .modeNone: nil
        @unknown default: String(localized: "Newer standard (\(mode.rawValue))")
        }
    }

    static func securityName(_ security: CWSecurity) -> String? {
        switch security {
        case .none: String(localized: "Open")
        case .WEP: "WEP"
        case .wpaPersonal, .wpaPersonalMixed: "WPA Personal"
        case .wpa2Personal: "WPA2 Personal"
        case .personal: "WPA/WPA2 Personal"
        case .wpa3Personal: "WPA3 Personal"
        case .wpa3Transition: "WPA2/WPA3 Personal"
        case .dynamicWEP: "Dynamic WEP"
        case .wpaEnterprise, .wpaEnterpriseMixed: "WPA Enterprise"
        case .wpa2Enterprise: "WPA2 Enterprise"
        case .enterprise: "WPA/WPA2 Enterprise"
        case .wpa3Enterprise: "WPA3 Enterprise"
        case .OWE, .oweTransition: "OWE"
        case .unknown: nil
        @unknown default: nil
        }
    }
}

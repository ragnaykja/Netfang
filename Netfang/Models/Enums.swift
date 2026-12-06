import Foundation

/// Transport protocol used by iperf3.
enum TransportProtocol: String, Codable, CaseIterable, Identifiable, Sendable {
    case tcp
    case udp

    var id: String { rawValue }
    var title: String { rawValue.uppercased() }
}

/// Direction of a throughput test, always seen from this Mac.
enum TransferDirection: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Mac → target (iperf3 normal mode).
    case upload
    /// Target → Mac (iperf3 reverse mode `-R`).
    case download
    /// Both directions at the same time (`--bidir`).
    case bidirectional

    var id: String { rawValue }

    var title: String {
        switch self {
        case .upload: String(localized: "Upload")
        case .download: String(localized: "Download")
        case .bidirectional: String(localized: "Bidirectional")
        }
    }

    var symbolName: String {
        switch self {
        case .upload: "arrow.up"
        case .download: "arrow.down"
        case .bidirectional: "arrow.up.arrow.down"
        }
    }

    var includesUpload: Bool { self != .download }
    var includesDownload: Bool { self != .upload }
}

enum IPVersionPreference: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic
    case ipv4
    case ipv6

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: String(localized: "Automatic")
        case .ipv4: "IPv4"
        case .ipv6: "IPv6"
        }
    }
}

/// Predefined measurement profiles.
enum TestProfile: String, Codable, CaseIterable, Identifiable, Sendable {
    case quick
    case standard
    case extended
    case stability
    case custom

    var id: String { rawValue }

    /// Test duration in seconds, `nil` for the freely configurable profile.
    var duration: Int? {
        switch self {
        case .quick: 10
        case .standard: 30
        case .extended: 60
        case .stability: 300
        case .custom: nil
        }
    }

    var title: String {
        switch self {
        case .quick: String(localized: "Quick test")
        case .standard: String(localized: "Standard test")
        case .extended: String(localized: "Extended test")
        case .stability: String(localized: "Stability test")
        case .custom: String(localized: "Custom")
        }
    }

    var durationLabel: String {
        guard let duration else { return String(localized: "Freely configurable") }
        return Formatters.duration(TimeInterval(duration))
    }
}

/// Physical connection type of a network interface.
enum ConnectionType: String, Codable, CaseIterable, Sendable {
    case ethernet
    case wifi
    case thunderbolt
    case cellular
    case loopback
    case other
    case unknown

    var title: String {
        switch self {
        case .ethernet: String(localized: "Ethernet")
        case .wifi: String(localized: "Wi-Fi")
        case .thunderbolt: String(localized: "Thunderbolt Bridge")
        case .cellular: String(localized: "Cellular")
        case .loopback: String(localized: "Loopback")
        case .other: String(localized: "Other")
        case .unknown: String(localized: "Unknown")
        }
    }

    var symbolName: String {
        switch self {
        case .ethernet: "cable.connector.horizontal"
        case .wifi: "wifi"
        case .thunderbolt: "bolt.horizontal"
        case .cellular: "antenna.radiowaves.left.and.right"
        case .loopback: "arrow.triangle.2.circlepath"
        case .other, .unknown: "network"
        }
    }
}

enum MeasurementKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case iperf
    case sshTransfer
    case httpDownload
    case fileTransfer
    case latency
    case monitoring

    var id: String { rawValue }

    var title: String {
        switch self {
        case .iperf: String(localized: "iPerf3 speed test")
        case .sshTransfer: String(localized: "SSH speed test")
        case .httpDownload: String(localized: "HTTP download test")
        case .fileTransfer: String(localized: "SMB file transfer")
        case .latency: String(localized: "Latency measurement")
        case .monitoring: String(localized: "Long-term monitoring")
        }
    }

    var symbolName: String {
        switch self {
        case .iperf: "speedometer"
        case .sshTransfer: "terminal"
        case .httpDownload: "globe"
        case .fileTransfer: "externaldrive.connected.to.line.below"
        case .latency: "waveform.path.ecg"
        case .monitoring: "chart.xyaxis.line"
        }
    }

    /// Throughput-based kinds can be compared in one chart.
    var hasThroughput: Bool { self != .latency }
}

enum MeasurementStatus: String, Codable, Sendable {
    case completed
    case cancelled
    case failed

    var title: String {
        switch self {
        case .completed: String(localized: "Completed")
        case .cancelled: String(localized: "Cancelled")
        case .failed: String(localized: "Failed")
        }
    }
}

/// Method used to measure round-trip latency.
enum PingMethod: String, Codable, CaseIterable, Identifiable, Sendable {
    /// ICMP echo via an unprivileged datagram socket.
    case icmp
    /// Duration of a TCP handshake (SYN → SYN/ACK or RST).
    case tcp

    var id: String { rawValue }

    var title: String {
        switch self {
        case .icmp: String(localized: "ICMP echo")
        case .tcp: String(localized: "TCP handshake")
        }
    }
}

/// Result of checking whether an iperf3 server answers on a host.
enum IPerfServerStatus: String, Codable, Sendable {
    case unknown
    case ready
    case busy
    case portClosed
    case unreachable
    case notIperf

    var title: String {
        switch self {
        case .unknown: String(localized: "Not checked")
        case .ready: String(localized: "iPerf3 server ready")
        case .busy: String(localized: "iPerf3 server busy")
        case .portClosed: String(localized: "No iPerf3 server")
        case .unreachable: String(localized: "Unreachable")
        case .notIperf: String(localized: "Port used by another service")
        }
    }

    var symbolName: String {
        switch self {
        case .unknown: "questionmark.circle"
        case .ready: "checkmark.circle.fill"
        case .busy: "hourglass.circle.fill"
        case .portClosed: "xmark.circle"
        case .unreachable: "wifi.exclamationmark"
        case .notIperf: "exclamationmark.triangle"
        }
    }
}

/// Kind of a network device; used for icons and defaults.
enum DeviceType: String, Codable, CaseIterable, Identifiable, Sendable {
    case mac
    case laptop
    case windowsPC
    case linuxServer
    case nas
    case raspberryPi
    case router
    case accessPoint
    case switchDevice
    case printer
    case media
    case phone
    case tablet
    case smartHome
    case other

    var id: String { rawValue }

    var title: String {
        switch self {
        case .mac: String(localized: "Mac")
        case .laptop: String(localized: "Laptop")
        case .windowsPC: String(localized: "Windows PC")
        case .linuxServer: String(localized: "Linux server")
        case .nas: String(localized: "NAS")
        case .raspberryPi: String(localized: "Raspberry Pi")
        case .router: String(localized: "Router")
        case .accessPoint: String(localized: "Access point")
        case .switchDevice: String(localized: "Switch")
        case .printer: String(localized: "Printer")
        case .media: String(localized: "Media device")
        case .phone: String(localized: "Phone")
        case .tablet: String(localized: "Tablet")
        case .smartHome: String(localized: "Smart home")
        case .other: String(localized: "Other device")
        }
    }

    var defaultSymbol: String {
        switch self {
        case .mac: "desktopcomputer"
        case .laptop: "laptopcomputer"
        case .windowsPC: "pc"
        case .linuxServer: "server.rack"
        case .nas: "externaldrive.connected.to.line.below"
        case .raspberryPi: "cpu"
        case .router: "wifi.router"
        case .accessPoint: "antenna.radiowaves.left.and.right"
        case .switchDevice: "rectangle.connected.to.line.below"
        case .printer: "printer"
        case .media: "tv"
        case .phone: "iphone"
        case .tablet: "ipad"
        case .smartHome: "homekit"
        case .other: "network"
        }
    }
}

/// How a device became known to Netfang.
enum DiscoverySource: String, Codable, CaseIterable, Sendable {
    case manual
    case bonjour
    case arp
    case subnetScan
    case gateway

    var title: String {
        switch self {
        case .manual: String(localized: "Manual")
        case .bonjour: "Bonjour/mDNS"
        case .arp: String(localized: "ARP table")
        case .subnetScan: String(localized: "Subnet scan")
        case .gateway: String(localized: "Default gateway")
        }
    }
}

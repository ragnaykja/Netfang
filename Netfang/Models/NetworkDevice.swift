import Foundation
import SwiftData

/// A device in the local network – discovered automatically or added manually.
@Model
final class NetworkDevice {
    @Attribute(.unique) var id: UUID
    /// User-visible name (editable).
    var name: String
    /// Hostname from reverse DNS, mDNS or user input.
    var hostname: String?
    /// IP address or hostname used to connect.
    var address: String
    var macAddress: String?
    var vendor: String?
    var deviceTypeRaw: String
    /// User-chosen SF Symbol; `nil` uses the default of the device type.
    var customSymbol: String?
    var userDescription: String
    var iperfPort: Int
    var discoverySourcesRaw: [String]
    var bonjourServices: [String]
    var bonjourModel: String?
    var isManual: Bool
    var isFavorite: Bool
    var createdAt: Date
    var lastSeen: Date?
    var isReachable: Bool?
    var lastReachabilityCheck: Date?
    var lastLatencyMs: Double?
    var iperfStatusRaw: String
    var lastIperfCheck: Date?
    var lastMeasurementAt: Date?
    var lastMeasurementSummary: String?
    /// SSH user name for SSH speed tests (the password lives in the keychain).
    var sshUser: String?
    /// Download link for HTTP speed tests.
    var httpTestURL: String?

    init(
        name: String,
        address: String,
        hostname: String? = nil,
        macAddress: String? = nil,
        vendor: String? = nil,
        deviceType: DeviceType = .other,
        iperfPort: Int = 5201,
        isManual: Bool = true,
        sources: [DiscoverySource] = [.manual]
    ) {
        self.id = UUID()
        self.name = name
        self.address = address
        self.hostname = hostname
        self.macAddress = macAddress
        self.vendor = vendor
        self.deviceTypeRaw = deviceType.rawValue
        self.customSymbol = nil
        self.userDescription = ""
        self.iperfPort = iperfPort
        self.discoverySourcesRaw = sources.map(\.rawValue)
        self.bonjourServices = []
        self.bonjourModel = nil
        self.isManual = isManual
        self.isFavorite = false
        self.createdAt = .now
        self.lastSeen = isManual ? nil : .now
        self.iperfStatusRaw = IPerfServerStatus.unknown.rawValue
    }

    var deviceType: DeviceType {
        get { DeviceType(rawValue: deviceTypeRaw) ?? .other }
        set { deviceTypeRaw = newValue.rawValue }
    }

    var symbolName: String { customSymbol ?? deviceType.defaultSymbol }

    var iperfStatus: IPerfServerStatus {
        get { IPerfServerStatus(rawValue: iperfStatusRaw) ?? .unknown }
        set { iperfStatusRaw = newValue.rawValue }
    }

    var discoverySources: [DiscoverySource] {
        get { discoverySourcesRaw.compactMap(DiscoverySource.init(rawValue:)) }
        set { discoverySourcesRaw = Array(Set(newValue.map(\.rawValue))).sorted() }
    }

    func addSource(_ source: DiscoverySource) {
        if !discoverySourcesRaw.contains(source.rawValue) {
            discoverySourcesRaw.append(source.rawValue)
        }
    }

    /// Measurement methods this device can be used with, based on what is known about it.
    var supportedMethods: [String] {
        var methods: [String] = []
        if iperfStatus == .ready || iperfStatus == .busy || bonjourServices.contains("_iperf3._tcp") {
            methods.append(String(localized: "iPerf3 TCP/UDP"))
        }
        if bonjourServices.contains("_smb._tcp") {
            methods.append(String(localized: "SMB file transfer"))
        }
        if isReachable == true {
            methods.append(String(localized: "Latency"))
        }
        return methods
    }
}

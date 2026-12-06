import Foundation
import Observation
import SwiftData

@MainActor
@Observable
final class DevicesViewModel {
    private(set) var isDiscovering = false
    private(set) var discoveryPhase: String?
    private(set) var discoveryProgress: Double?
    private(set) var lastDiscovery: Date?
    private(set) var lastDiscoveryCount = 0
    private(set) var checkingDeviceIDs: Set<UUID> = []

    @ObservationIgnored private weak var environment: AppEnvironment?
    @ObservationIgnored private var discoveryTask: Task<Void, Never>?

    init(environment: AppEnvironment) {
        self.environment = environment
    }

    // MARK: Discovery

    func discover() {
        guard !isDiscovering, let environment else { return }
        isDiscovering = true
        discoveryPhase = nil
        discoveryProgress = nil
        let options = DiscoveryOptions(
            subnetScan: environment.settings.subnetScanEnabled,
            subnetLimit: environment.settings.subnetScanLimit
        )
        discoveryTask = Task { [weak self] in
            await environment.refreshNetwork()
            let stream = environment.discovery.discover(options: options, network: environment.network)
            for await update in stream {
                guard let self else { return }
                switch update {
                case .phase(let text):
                    self.discoveryPhase = text
                    self.discoveryProgress = nil
                case .progress(let value):
                    self.discoveryProgress = value
                case .hosts(let hosts):
                    self.merge(hosts, final: false)
                case .finished(let hosts):
                    self.merge(hosts, final: true)
                    self.lastDiscoveryCount = hosts.count
                }
            }
            self?.isDiscovering = false
            self?.discoveryPhase = nil
            self?.discoveryProgress = nil
            self?.lastDiscovery = .now
        }
    }

    func cancelDiscovery() {
        discoveryTask?.cancel()
        isDiscovering = false
        discoveryPhase = nil
    }

    /// Merges discovered hosts into the stored devices. User-edited fields (name, icon,
    /// description, type) of existing devices are kept.
    func merge(_ hosts: [DiscoveredHost], final: Bool) {
        guard let environment else { return }
        let store = environment.store
        let devices = store.devices()
        for host in hosts where !host.address.isEmpty {
            let existing = devices.first { device in
                if let mac = host.macAddress, let deviceMAC = device.macAddress, mac == deviceMAC { return true }
                if let ipv4 = host.ipv4, device.address == ipv4 { return true }
                if let name = host.hostname?.lowercased(), device.hostname?.lowercased() == name || device.address.lowercased() == name { return true }
                return false
            }
            let device: NetworkDevice
            if let existing {
                device = existing
            } else {
                device = NetworkDevice(
                    name: host.displayName,
                    address: host.address,
                    hostname: host.hostname,
                    deviceType: host.deviceType,
                    iperfPort: host.iperfPort ?? environment.settings.defaultPort,
                    isManual: false,
                    sources: Array(host.sources)
                )
                store.context.insert(device)
            }
            // Keep the IPv4 address current for automatically found devices (DHCP).
            if !device.isManual, let ipv4 = host.ipv4, device.address != ipv4 {
                device.address = ipv4
            }
            device.hostname = device.hostname ?? host.hostname
            device.macAddress = device.macAddress ?? host.macAddress
            if let vendor = host.vendor { device.vendor = vendor }
            if let model = host.model { device.bonjourModel = model }
            for source in host.sources { device.addSource(source) }
            for service in host.services where !device.bonjourServices.contains(service) {
                device.bonjourServices.append(service)
            }
            if let port = host.iperfPort, existing == nil || device.iperfStatus == .unknown {
                device.iperfPort = port
            }
            if host.services.contains("tcp/5201") || host.services.contains("_iperf3._tcp") {
                if device.iperfStatus == .unknown || device.iperfStatus == .portClosed { device.iperfStatus = .ready }
            }
            if existing == nil || device.deviceType == .other {
                let inferred = host.deviceType
                if inferred != .other { device.deviceType = inferred }
            }
            device.lastSeen = .now
            device.isReachable = true
            if let rtt = host.rttMs { device.lastLatencyMs = rtt }
        }
        if final { store.save() }
    }

    // MARK: Manual devices

    @discardableResult
    func addDevice(name: String, address: String, type: DeviceType, port: Int, description: String, symbol: String?) -> NetworkDevice? {
        guard let environment else { return nil }
        let trimmed = address.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let device = NetworkDevice(name: name.isEmpty ? trimmed : name, address: trimmed, deviceType: type, iperfPort: port)
        device.userDescription = description
        device.customSymbol = symbol
        if !IPv4.isValid(trimmed) && !IPv6.isValid(trimmed) {
            device.hostname = trimmed
        }
        environment.store.context.insert(device)
        environment.store.save()
        check(device)
        return device
    }

    func delete(_ devices: [NetworkDevice]) {
        guard let environment else { return }
        for device in devices {
            environment.store.context.delete(device)
        }
        environment.store.save()
    }

    // MARK: Status checks

    /// Checks reachability (latency) and the iperf3 server of a device.
    func check(_ device: NetworkDevice) {
        guard let environment, !checkingDeviceIDs.contains(device.id) else { return }
        let id = device.id
        let host = device.address
        let port = device.iperfPort
        let method = environment.settings.pingMethod
        checkingDeviceIDs.insert(id)
        Task { [weak self] in
            async let ping = environment.latency.measure(host: host, method: method, port: port, timeout: .seconds(2))
            async let probe = environment.iperfProbe.probe(host: host, port: port, timeout: .seconds(3))
            let (pingResult, status) = await (ping, probe)
            var reachable = pingResult.isSuccess
            var latency = pingResult.rttMs
            if !reachable, method == .icmp {
                // Some devices drop ICMP – a TCP answer also proves reachability.
                let tcp = await TCPConnectProbe.measure(host: host, port: port, timeout: .seconds(2))
                reachable = tcp.isSuccess || status == .ready || status == .busy
                latency = tcp.rttMs
            }
            guard let self, let device = environment.store.device(id: id) else { return }
            device.isReachable = reachable || status == .ready || status == .busy || status == .portClosed
            device.lastLatencyMs = latency
            device.lastReachabilityCheck = .now
            device.iperfStatus = status
            device.lastIperfCheck = .now
            if device.isReachable == true { device.lastSeen = .now }
            environment.store.save()
            self.checkingDeviceIDs.remove(id)
        }
    }

    func checkAll() {
        guard let environment else { return }
        for device in environment.store.devices() {
            check(device)
        }
    }
}

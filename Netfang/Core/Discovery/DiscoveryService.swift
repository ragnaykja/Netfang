import Foundation

/// A host found by automatic discovery.
struct DiscoveredHost: Hashable, Sendable, Identifiable {
    var ipv4: String?
    var ipv6: [String] = []
    var hostname: String?
    var bonjourName: String?
    var macAddress: String?
    var vendor: String?
    var services: Set<String> = []
    var model: String?
    var sources: Set<DiscoverySource> = []
    var rttMs: Double?
    var iperfPort: Int?
    var isGateway = false

    var id: String { ipv4 ?? macAddress ?? hostname ?? ipv6.first ?? UUID().uuidString }
    var address: String { ipv4 ?? ipv6.first ?? hostname ?? "" }

    var displayName: String {
        bonjourName ?? hostname.map(Self.shortHostName) ?? ipv4 ?? address
    }

    var deviceType: DeviceType {
        DeviceClassifier.infer(vendor: vendor, services: services, model: model, hostname: hostname ?? bonjourName, isGateway: isGateway)
    }

    static func shortHostName(_ name: String) -> String {
        var short = name
        for suffix in [".local", ".fritz.box", ".lan", ".home", ".localdomain", ".home.arpa"] where short.lowercased().hasSuffix(suffix) {
            short = String(short.dropLast(suffix.count))
        }
        return short
    }

    mutating func merge(_ other: DiscoveredHost) {
        ipv4 = ipv4 ?? other.ipv4
        for address in other.ipv6 where !ipv6.contains(address) { ipv6.append(address) }
        hostname = hostname ?? other.hostname
        bonjourName = bonjourName ?? other.bonjourName
        macAddress = macAddress ?? other.macAddress
        vendor = vendor ?? other.vendor
        services.formUnion(other.services)
        model = model ?? other.model
        sources.formUnion(other.sources)
        rttMs = other.rttMs ?? rttMs
        iperfPort = iperfPort ?? other.iperfPort
        isGateway = isGateway || other.isGateway
    }
}

struct DiscoveryOptions: Sendable, Hashable {
    var useBonjour = true
    var useARP = true
    /// Actively probe the local subnet (ICMP sweep + ARP). Limited to `subnetLimit` addresses.
    var subnetScan = false
    var subnetLimit = 512
    var probePorts = true
    var bonjourDuration: Duration = .seconds(5)
}

enum DiscoveryUpdate: Sendable {
    case phase(String)
    case progress(Double)
    case hosts([DiscoveredHost])
    case finished([DiscoveredHost])
}

protocol DeviceDiscovering: Sendable {
    func discover(options: DiscoveryOptions, network: NetworkSnapshot) -> AsyncStream<DiscoveryUpdate>
}

/// Combines Bonjour/mDNS, the ARP cache, an optional limited subnet sweep, reverse DNS and a few
/// TCP port checks. Devices without any Bonjour service are found through ARP and the sweep.
final class DiscoveryService: DeviceDiscovering {
    /// Ports checked on discovered hosts: iperf3, SMB, SSH, RDP, HTTP.
    static let probedPorts = [5201, 445, 22, 3389, 80]

    private let latency: LatencyProbing
    private let browser: BonjourBrowser

    init(latency: LatencyProbing, browser: BonjourBrowser = BonjourBrowser()) {
        self.latency = latency
        self.browser = browser
    }

    func discover(options: DiscoveryOptions, network: NetworkSnapshot) -> AsyncStream<DiscoveryUpdate> {
        AsyncStream { continuation in
            let task = Task.detached(priority: .utility) { [latency, browser] in
                let store = HostStore()
                let ownAddresses = Set(network.interfaces.flatMap { $0.ipv4.map(\.address) + $0.ipv6.map(\.address) })

                if let gateway = network.gatewayIPv4 {
                    await store.add(DiscoveredHost(ipv4: gateway, sources: [.gateway], isGateway: true))
                }

                // 1. Bonjour / mDNS
                if options.useBonjour {
                    continuation.yield(.phase(String(localized: "Searching Bonjour services …")))
                    for await service in browser.browse(duration: options.bonjourDuration) {
                        if Task.isCancelled { break }
                        let ipv4 = service.addresses.first(where: IPv4.isValid)
                        guard !(ipv4.map(ownAddresses.contains) ?? false) else { continue }
                        var host = DiscoveredHost(
                            ipv4: ipv4,
                            ipv6: service.addresses.filter { !IPv4.isValid($0) },
                            hostname: service.hostName,
                            bonjourName: service.instance.type == "_device-info._tcp" || service.instance.type == "_workstation._tcp" ? nil : service.instance.name,
                            services: [service.instance.type],
                            model: service.instance.txt["model"],
                            sources: [.bonjour]
                        )
                        if service.instance.type == "_iperf3._tcp" {
                            host.iperfPort = service.port
                        }
                        if service.instance.type == "_workstation._tcp" {
                            // "Name [aa:bb:cc:dd:ee:ff]"
                            let name = service.instance.name
                            if let open = name.lastIndex(of: "["), let close = name.lastIndex(of: "]"), open < close {
                                host.macAddress = MACAddress.normalize(String(name[name.index(after: open)..<close]))
                                host.bonjourName = name[..<open].trimmingCharacters(in: .whitespaces)
                            }
                        }
                        await store.add(host)
                        continuation.yield(.hosts(await store.all()))
                    }
                }

                // 2. Limited subnet sweep – ICMP echo to every address triggers ARP resolution, so
                //    hosts that drop ICMP still appear in the ARP cache afterwards.
                if options.subnetScan, !Task.isCancelled {
                    let targets = network.activeInterfaces
                        .filter { $0.connectionType == .ethernet || $0.connectionType == .wifi || $0.connectionType == .thunderbolt }
                        .flatMap { interface in interface.ipv4.flatMap { IPv4.hosts(around: $0.address, netmask: $0.netmask, limit: options.subnetLimit) } }
                    let unique = Array(Set(targets)).sorted { (IPv4.parse($0) ?? 0) < (IPv4.parse($1) ?? 0) }
                    continuation.yield(.phase(String(localized: "Scanning \(unique.count) addresses in the local subnet …")))
                    var done = 0
                    await withTaskGroup(of: (String, Double?).self) { group in
                        var iterator = unique.makeIterator()
                        let concurrency = 64
                        for _ in 0..<concurrency {
                            guard let next = iterator.next() else { break }
                            group.addTask { (next, await latency.measure(host: next, method: .icmp, port: 0, timeout: .milliseconds(700)).rttMs) }
                        }
                        for await (address, rtt) in group {
                            done += 1
                            if done % 16 == 0 || done == unique.count {
                                continuation.yield(.progress(Double(done) / Double(max(unique.count, 1))))
                            }
                            if let rtt {
                                await store.add(DiscoveredHost(ipv4: address, sources: [.subnetScan], rttMs: rtt))
                            }
                            if Task.isCancelled { group.cancelAll() }
                            if let next = iterator.next(), !Task.isCancelled {
                                group.addTask { (next, await latency.measure(host: next, method: .icmp, port: 0, timeout: .milliseconds(700)).rttMs) }
                            }
                        }
                    }
                    continuation.yield(.hosts(await store.all()))
                }

                // 3. ARP cache
                if options.useARP, !Task.isCancelled {
                    continuation.yield(.phase(String(localized: "Reading ARP table …")))
                    let interfaceNames = Set(network.activeInterfaces.map(\.name))
                    for entry in ARPTable.read() where !ownAddresses.contains(entry.ipAddress) {
                        if let name = entry.interfaceName, !interfaceNames.isEmpty, !interfaceNames.contains(name) { continue }
                        await store.add(DiscoveredHost(ipv4: entry.ipAddress, macAddress: entry.macAddress, sources: [.arp]))
                    }
                    continuation.yield(.hosts(await store.all()))
                }

                // 4. Enrichment: vendor, reverse DNS, open ports.
                if !Task.isCancelled {
                    continuation.yield(.phase(String(localized: "Determining host names and services …")))
                    let hosts = await store.all()
                    await withTaskGroup(of: DiscoveredHost.self) { group in
                        for host in hosts {
                            group.addTask {
                                var enriched = host
                                if let mac = enriched.macAddress {
                                    enriched.vendor = VendorDatabase.shared.vendor(for: mac)
                                }
                                if let ipv4 = enriched.ipv4 {
                                    if enriched.hostname == nil {
                                        enriched.hostname = await ReverseDNS.lookup(ipv4)
                                    }
                                    if options.probePorts {
                                        for port in Self.probedPorts {
                                            let outcome = await TCPConnectProbe.connect(host: ipv4, port: port, timeout: .milliseconds(800))
                                            if outcome.isOpen {
                                                enriched.services.insert("tcp/\(port)")
                                                if port == 5201 { enriched.iperfPort = enriched.iperfPort ?? 5201 }
                                            }
                                            if enriched.rttMs == nil, let rtt = outcome.rttMs {
                                                enriched.rttMs = rtt
                                            }
                                        }
                                    }
                                }
                                return enriched
                            }
                        }
                        for await host in group {
                            await store.replace(host)
                        }
                    }
                }

                let final = await store.all()
                continuation.yield(.finished(final))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Merges hosts from different sources, keyed by IPv4 address (fallback: MAC, host name).
private actor HostStore {
    private var hosts: [String: DiscoveredHost] = [:]

    func add(_ host: DiscoveredHost) {
        if let key = existingKey(for: host) {
            hosts[key]?.merge(host)
        } else {
            hosts[host.id] = host
        }
    }

    func replace(_ host: DiscoveredHost) {
        if let key = existingKey(for: host) {
            hosts[key] = host
        } else {
            hosts[host.id] = host
        }
    }

    func all() -> [DiscoveredHost] {
        hosts.values.sorted { (IPv4.parse($0.ipv4 ?? "") ?? .max) < (IPv4.parse($1.ipv4 ?? "") ?? .max) }
    }

    private func existingKey(for host: DiscoveredHost) -> String? {
        if let ipv4 = host.ipv4, let match = hosts.first(where: { $0.value.ipv4 == ipv4 }) { return match.key }
        if let mac = host.macAddress, let match = hosts.first(where: { $0.value.macAddress == mac }) { return match.key }
        if let name = host.hostname?.lowercased(), let match = hosts.first(where: { $0.value.hostname?.lowercased() == name }) { return match.key }
        return nil
    }
}

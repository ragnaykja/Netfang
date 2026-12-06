import Foundation
import Network
import dnssd

/// A service instance found via Bonjour/mDNS.
struct BonjourServiceInstance: Hashable, Sendable {
    var name: String
    var type: String
    var domain: String
    var txt: [String: String]
}

/// A resolved Bonjour service: host name, port and addresses.
struct ResolvedBonjourService: Hashable, Sendable {
    var instance: BonjourServiceInstance
    var hostName: String?
    var port: Int?
    var addresses: [String]
}

/// Browses Bonjour service types with `NWBrowser` and resolves instances with the
/// DNS-SD API (`DNSServiceResolve`) – no TCP connections to the services are made.
final class BonjourBrowser: @unchecked Sendable {
    static let defaultServiceTypes = [
        "_iperf3._tcp", "_ssh._tcp", "_sftp-ssh._tcp", "_smb._tcp", "_afpovertcp._tcp", "_nfs._tcp",
        "_adisk._tcp", "_device-info._tcp", "_workstation._tcp", "_http._tcp", "_https._tcp", "_rfb._tcp",
        "_airplay._tcp", "_raop._tcp", "_companion-link._tcp", "_ipp._tcp", "_printer._tcp",
        "_googlecast._tcp", "_hap._tcp", "_sonos._tcp", "_qdiscover._tcp",
    ]

    private let queue = DispatchQueue(label: "app.netfang.bonjour")

    /// Browses for `duration` and emits each resolved service once.
    func browse(serviceTypes: [String] = BonjourBrowser.defaultServiceTypes, duration: Duration = .seconds(6)) -> AsyncStream<ResolvedBonjourService> {
        AsyncStream { continuation in
            let collector = BrowseCollector(continuation: continuation, queue: queue)
            for type in serviceTypes {
                let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: type, domain: "local.")
                let parameters = NWParameters()
                parameters.includePeerToPeer = false
                let browser = NWBrowser(for: descriptor, using: parameters)
                browser.browseResultsChangedHandler = { results, _ in
                    for result in results {
                        collector.handle(result)
                    }
                }
                browser.stateUpdateHandler = { state in
                    if case .failed = state { browser.cancel() }
                }
                collector.add(browser)
                browser.start(queue: queue)
            }
            let timeout = Task {
                try? await Task.sleep(for: duration)
                collector.stop()
            }
            continuation.onTermination = { _ in
                timeout.cancel()
                collector.stop()
            }
        }
    }
}

private final class BrowseCollector: @unchecked Sendable {
    private let continuation: AsyncStream<ResolvedBonjourService>.Continuation
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var browsers: [NWBrowser] = []
    private var seen = Set<String>()
    private var resolvers: [UUID: ServiceResolver] = [:]
    private var stopped = false

    init(continuation: AsyncStream<ResolvedBonjourService>.Continuation, queue: DispatchQueue) {
        self.continuation = continuation
        self.queue = queue
    }

    func add(_ browser: NWBrowser) {
        lock.withLock { browsers.append(browser) }
    }

    func handle(_ result: NWBrowser.Result) {
        guard case .service(let name, let type, let domain, _) = result.endpoint else { return }
        var txt: [String: String] = [:]
        if case .bonjour(let record) = result.metadata {
            for (key, entry) in record {
                if case .string(let value) = entry { txt[key] = value }
            }
        }
        let normalizedType = type.hasSuffix(".") ? String(type.dropLast()) : type
        let key = "\(name)|\(normalizedType)|\(domain)"
        let shouldResolve: Bool = lock.withLock {
            guard !stopped, !seen.contains(key) else { return false }
            seen.insert(key)
            return true
        }
        guard shouldResolve else { return }
        let instance = BonjourServiceInstance(name: name, type: normalizedType, domain: domain, txt: txt)
        let resolver = ServiceResolver(instance: instance, queue: queue) { [weak self] resolved in
            self?.continuation.yield(resolved)
        }
        lock.withLock { resolvers[resolver.id] = resolver }
        resolver.start()
    }

    func stop() {
        let (browsers, resolvers): ([NWBrowser], [ServiceResolver]) = lock.withLock {
            guard !stopped else { return ([], []) }
            stopped = true
            defer {
                self.browsers.removeAll()
                self.resolvers.removeAll()
            }
            return (self.browsers, Array(self.resolvers.values))
        }
        browsers.forEach { $0.cancel() }
        resolvers.forEach { $0.cancel() }
        // Give pending address lookups a moment, then finish.
        queue.asyncAfter(deadline: .now() + 0.5) { [continuation] in
            continuation.finish()
        }
    }
}

/// Resolves one service instance with `DNSServiceResolve` and its host name with `getaddrinfo`.
private final class ServiceResolver: @unchecked Sendable {
    let id = UUID()
    private let instance: BonjourServiceInstance
    private let queue: DispatchQueue
    private let completion: @Sendable (ResolvedBonjourService) -> Void
    private var reference: DNSServiceRef?
    private var finished = false
    private let lock = NSLock()

    init(instance: BonjourServiceInstance, queue: DispatchQueue, completion: @escaping @Sendable (ResolvedBonjourService) -> Void) {
        self.instance = instance
        self.queue = queue
        self.completion = completion
    }

    func start() {
        // `_device-info` only carries the model identifier and has no reachable port.
        let context = Unmanaged.passRetained(self).toOpaque()
        var ref: DNSServiceRef?
        let error = DNSServiceResolve(&ref, 0, 0, instance.name, instance.type, instance.domain, { _, _, _, errorCode, _, hostTarget, port, txtLength, txtRecord, context in
            guard let context else { return }
            let resolver = Unmanaged<ServiceResolver>.fromOpaque(context).takeUnretainedValue()
            let host = hostTarget.map { String(cString: $0) }
            let portNumber = Int(UInt16(bigEndian: port))
            var txt: [String: String] = [:]
            if let txtRecord, txtLength > 0 {
                txt = ServiceResolver.parseTXT(UnsafeRawBufferPointer(start: txtRecord, count: Int(txtLength)))
            }
            resolver.resolved(error: errorCode, host: host, port: portNumber, txt: txt)
        }, context)
        guard error == kDNSServiceErr_NoError, let ref else {
            Unmanaged<ServiceResolver>.fromOpaque(context).release()
            return
        }
        lock.withLock { reference = ref }
        DNSServiceSetDispatchQueue(ref, queue)
        queue.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.cancel()
        }
    }

    func cancel() {
        let ref: DNSServiceRef? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            defer { reference = nil }
            return reference
        }
        if let ref {
            DNSServiceRefDeallocate(ref)
            Unmanaged.passUnretained(self).release()
        }
    }

    private func resolved(error: DNSServiceErrorType, host: String?, port: Int, txt: [String: String]) {
        cancel()
        guard error == kDNSServiceErr_NoError else { return }
        var merged = instance
        if !txt.isEmpty { merged.txt.merge(txt) { current, _ in current } }
        let info = merged
        let hostName = host.map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }
        let completion = self.completion
        DispatchQueue.global(qos: .utility).async {
            let addresses = hostName.map(ServiceResolver.addresses(for:)) ?? []
            completion(ResolvedBonjourService(instance: info, hostName: hostName, port: port == 0 ? nil : port, addresses: addresses))
        }
    }

    static func addresses(for host: String) -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else { return [] }
        defer { freeaddrinfo(result) }
        var addresses: [String] = []
        for entry in sequence(first: first, next: { $0.pointee.ai_next }) {
            if let address = entry.pointee.ai_addr, let text = SocketAddress.string(from: address), !addresses.contains(text) {
                addresses.append(text)
            }
        }
        // IPv4 first.
        return addresses.sorted { IPv4.isValid($0) && !IPv4.isValid($1) }
    }

    static func parseTXT(_ buffer: UnsafeRawBufferPointer) -> [String: String] {
        var result: [String: String] = [:]
        var index = 0
        while index < buffer.count {
            let length = Int(buffer[index])
            index += 1
            guard index + length <= buffer.count else { break }
            let entry = String(decoding: buffer[index..<(index + length)], as: UTF8.self)
            if let separator = entry.firstIndex(of: "=") {
                result[String(entry[..<separator])] = String(entry[entry.index(after: separator)...])
            }
            index += length
        }
        return result
    }
}

/// Announces the integrated iperf3 server as `_iperf3._tcp` so other Netfang instances find it.
final class BonjourAdvertiser: @unchecked Sendable {
    private var reference: DNSServiceRef?
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "app.netfang.bonjour-advertiser")

    func advertise(name: String, type: String = "_iperf3._tcp", port: Int) {
        stop()
        var ref: DNSServiceRef?
        let entry = Array("app=Netfang".utf8)
        let txt: [UInt8] = [UInt8(entry.count)] + entry
        let error = txt.withUnsafeBytes { buffer in
            DNSServiceRegister(&ref, 0, 0, name, type, nil, nil, UInt16(port).bigEndian, UInt16(buffer.count), buffer.baseAddress, nil, nil)
        }
        guard error == kDNSServiceErr_NoError, let ref else { return }
        DNSServiceSetDispatchQueue(ref, queue)
        lock.withLock { reference = ref }
    }

    func stop() {
        let ref: DNSServiceRef? = lock.withLock {
            defer { reference = nil }
            return reference
        }
        if let ref { DNSServiceRefDeallocate(ref) }
    }

    deinit { stop() }
}

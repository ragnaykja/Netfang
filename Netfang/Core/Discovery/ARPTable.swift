import Darwin
import Foundation

/// One entry of the kernel's ARP cache.
struct ARPEntry: Hashable, Sendable {
    var ipAddress: String
    var macAddress: String
    var interfaceName: String?
}

/// Reads the IPv4 ARP cache via `sysctl(NET_RT_FLAGS, RTF_LLINFO)` – the same source `arp -a`
/// uses. No administrator rights are required.
enum ARPTable {
    static func read() -> [ARPEntry] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_FLAGS, RTF_LLINFO]
        var length = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &length, nil, 0) == 0, length > 0 else { return [] }
        var buffer = [UInt8](repeating: 0, count: length)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &length, nil, 0) == 0 else { return [] }
        return parse(Array(buffer[0..<length]))
    }

    /// Parses a routing-message buffer. Separated for testing.
    static func parse(_ buffer: [UInt8]) -> [ARPEntry] {
        var entries: [ARPEntry] = []
        let headerSize = MemoryLayout<rt_msghdr>.size
        buffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset + headerSize <= raw.count {
                let header = base.loadUnaligned(fromByteOffset: offset, as: rt_msghdr.self)
                let messageLength = Int(header.rtm_msglen)
                guard messageLength > 0, offset + messageLength <= raw.count else { break }

                var addressOffset = offset + headerSize
                // First sockaddr: destination (sockaddr_in / sockaddr_inarp).
                let inetLength = Int(base.load(fromByteOffset: addressOffset, as: UInt8.self))
                let inetFamily = Int32(base.load(fromByteOffset: addressOffset + 1, as: UInt8.self))
                var ip: String?
                if inetFamily == AF_INET {
                    let sin = base.loadUnaligned(fromByteOffset: addressOffset, as: sockaddr_in.self)
                    ip = IPv4.format(UInt32(bigEndian: sin.sin_addr.s_addr))
                }
                addressOffset += roundUp(inetLength)

                // Second sockaddr: link-layer address (sockaddr_dl).
                if let ip, addressOffset + 8 <= offset + messageLength {
                    let family = Int32(base.load(fromByteOffset: addressOffset + 1, as: UInt8.self))
                    if family == AF_LINK {
                        let nameLength = Int(base.load(fromByteOffset: addressOffset + 5, as: UInt8.self))
                        let addressLength = Int(base.load(fromByteOffset: addressOffset + 6, as: UInt8.self))
                        let dataStart = addressOffset + 8 + nameLength
                        if addressLength == 6, dataStart + 6 <= offset + messageLength {
                            let mac = (0..<6).map { base.load(fromByteOffset: dataStart + $0, as: UInt8.self) }
                            let isBroadcast = mac.allSatisfy { $0 == 0xFF }
                            let isMulticast = mac[0] & 0x01 != 0
                            if !isBroadcast && !isMulticast && !mac.allSatisfy({ $0 == 0 }) {
                                var interface: String?
                                var nameBuffer = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                                if if_indextoname(UInt32(header.rtm_index), &nameBuffer) != nil {
                                    interface = String(cBuffer: nameBuffer)
                                }
                                entries.append(ARPEntry(ipAddress: ip, macAddress: MACAddress.format(mac), interfaceName: interface))
                            }
                        }
                    }
                }
                offset += messageLength
            }
        }
        return entries
    }

    /// `ROUNDUP` from `<net/route.h>`: sockaddrs are padded to 4-byte boundaries.
    static func roundUp(_ length: Int) -> Int {
        length > 0 ? 1 + ((length - 1) | (MemoryLayout<UInt32>.size - 1)) : MemoryLayout<UInt32>.size
    }
}

/// Reverse DNS lookups (`getnameinfo` with `NI_NAMEREQD`), which also covers mDNS for `.local`.
enum ReverseDNS {
    static func lookup(_ address: String, timeout: Duration = .seconds(2)) async -> String? {
        await withTaskGroup(of: String?.self) { group in
            group.addTask {
                await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .utility).async {
                        continuation.resume(returning: blockingLookup(address))
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    static func blockingLookup(_ address: String) -> String? {
        guard let resolved = try? ResolvedAddress.resolve(address) else { return nil }
        var storage = resolved.storage
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let status = withUnsafePointer(to: &storage) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getnameinfo(sa, resolved.length, &host, socklen_t(host.count), nil, 0, NI_NAMEREQD)
            }
        }
        guard status == 0 else { return nil }
        var name = String(cBuffer: host)
        if name.hasSuffix(".") { name.removeLast() }
        return name == address ? nil : name
    }
}

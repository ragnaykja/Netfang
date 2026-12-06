import Darwin
import Foundation

/// IPv4 address with netmask.
struct IPv4AddressInfo: Hashable, Sendable, Codable {
    var address: String
    var netmask: String

    var prefixLength: Int {
        guard let mask = IPv4.parse(netmask) else { return 0 }
        return mask.nonzeroBitCount
    }
}

/// IPv6 address with prefix length and scope (interface name for link-local addresses).
struct IPv6AddressInfo: Hashable, Sendable, Codable {
    var address: String
    var prefixLength: Int
    var isLinkLocal: Bool
}

/// Raw information about a network interface obtained from `getifaddrs`.
struct RawInterface: Hashable, Sendable {
    var name: String
    var isUp: Bool
    var isRunning: Bool
    var isLoopback: Bool
    var isPointToPoint: Bool
    var ipv4: [IPv4AddressInfo] = []
    var ipv6: [IPv6AddressInfo] = []
    var macAddress: String?
    var mtu: UInt32?
    /// Link speed reported by the driver (`if_data.ifi_baudrate`) in bit/s; 0 if unknown.
    var baudRate: UInt64?
}

/// Enumerates interfaces with `getifaddrs(3)`.
enum InterfaceEnumerator {
    static func enumerate() -> [RawInterface] {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return [] }
        defer { freeifaddrs(pointer) }

        var interfaces: [String: RawInterface] = [:]
        var order: [String] = []

        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = entry.pointee
            let name = String(cString: ifa.ifa_name)
            let flags = Int32(ifa.ifa_flags)
            if interfaces[name] == nil {
                order.append(name)
                interfaces[name] = RawInterface(
                    name: name,
                    isUp: flags & IFF_UP != 0,
                    isRunning: flags & IFF_RUNNING != 0,
                    isLoopback: flags & IFF_LOOPBACK != 0,
                    isPointToPoint: flags & IFF_POINTOPOINT != 0
                )
            }
            guard let address = ifa.ifa_addr else { continue }

            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                if let ip = SocketAddress.string(from: address),
                   let maskPointer = ifa.ifa_netmask,
                   let mask = SocketAddress.string(from: maskPointer) {
                    interfaces[name]?.ipv4.append(IPv4AddressInfo(address: ip, netmask: mask))
                }
            case AF_INET6:
                if let ip = SocketAddress.string(from: address) {
                    var prefix = 64
                    if let maskPointer = ifa.ifa_netmask {
                        prefix = SocketAddress.ipv6PrefixLength(maskPointer)
                    }
                    let isLinkLocal = ip.lowercased().hasPrefix("fe80")
                    interfaces[name]?.ipv6.append(IPv6AddressInfo(address: ip, prefixLength: prefix, isLinkLocal: isLinkLocal))
                }
            case AF_LINK:
                address.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { dl in
                    interfaces[name]?.macAddress = SocketAddress.linkLayerAddress(dl)
                }
                if let data = ifa.ifa_data {
                    let ifData = data.assumingMemoryBound(to: if_data.self).pointee
                    interfaces[name]?.mtu = ifData.ifi_mtu
                    interfaces[name]?.baudRate = UInt64(ifData.ifi_baudrate)
                }
            default:
                break
            }
        }
        return order.compactMap { interfaces[$0] }
    }
}

/// Helpers for `sockaddr` conversions.
enum SocketAddress {
    /// Numeric host string (`getnameinfo` with `NI_NUMERICHOST`), including IPv6 scope.
    static func string(from address: UnsafePointer<sockaddr>) -> String? {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let length = socklen_t(address.pointee.sa_len)
        guard getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else {
            return nil
        }
        return String(cBuffer: host)
    }

    static func string(from address: UnsafeMutablePointer<sockaddr>) -> String? {
        string(from: UnsafePointer(address))
    }

    static func ipv6PrefixLength(_ mask: UnsafeMutablePointer<sockaddr>) -> Int {
        mask.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
            var bits = 0
            withUnsafeBytes(of: pointer.pointee.sin6_addr) { bytes in
                for byte in bytes { bits += byte.nonzeroBitCount }
            }
            return bits
        }
    }

    /// MAC address from a link-level socket address, formatted as `aa:bb:cc:dd:ee:ff`.
    static func linkLayerAddress(_ dl: UnsafePointer<sockaddr_dl>) -> String? {
        let length = Int(dl.pointee.sdl_alen)
        guard length == 6 else { return nil }
        let nameLength = Int(dl.pointee.sdl_nlen)
        // sdl_data is declared with 12 bytes but holds name + address; read through the pointer.
        let dataOffset = MemoryLayout<sockaddr_dl>.offset(of: \sockaddr_dl.sdl_data) ?? 8
        let base = UnsafeRawPointer(dl).advanced(by: dataOffset + nameLength)
        let mac = (0..<length).map { base.load(fromByteOffset: $0, as: UInt8.self) }
        if mac.allSatisfy({ $0 == 0 }) { return nil }
        return MACAddress.format(mac)
    }
}

enum MACAddress {
    static func format(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    /// Normalises user input or system output to `aa:bb:cc:dd:ee:ff`.
    static func normalize(_ text: String) -> String? {
        let hex = text.lowercased().split(whereSeparator: { ":-. ".contains($0) })
        var bytes: [UInt8] = []
        if hex.count == 6 {
            for part in hex {
                guard let value = UInt8(part, radix: 16) else { return nil }
                bytes.append(value)
            }
        } else {
            let compact = text.lowercased().filter(\.isHexDigit)
            guard compact.count == 12 else { return nil }
            var index = compact.startIndex
            for _ in 0..<6 {
                let next = compact.index(index, offsetBy: 2)
                guard let value = UInt8(compact[index..<next], radix: 16) else { return nil }
                bytes.append(value)
                index = next
            }
        }
        return format(bytes)
    }

    /// Locally administered addresses (e.g. private Wi-Fi addresses of iPhones) have bit 1 of the
    /// first octet set; their vendor cannot be determined.
    static func isLocallyAdministered(_ mac: String) -> Bool {
        guard let first = mac.split(separator: ":").first, let value = UInt8(first, radix: 16) else { return false }
        return value & 0x02 != 0
    }
}

extension String {
    /// Creates a string from a NUL-terminated C character buffer.
    init(cBuffer buffer: [CChar]) {
        self = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

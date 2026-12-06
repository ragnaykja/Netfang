import Darwin
import Foundation
import SystemConfiguration

/// IPv4 helpers working on host-order `UInt32` values.
enum IPv4 {
    static func parse(_ text: String) -> UInt32? {
        var address = in_addr()
        guard inet_pton(AF_INET, text, &address) == 1 else { return nil }
        return UInt32(bigEndian: address.s_addr)
    }

    static func format(_ value: UInt32) -> String {
        "\(value >> 24 & 0xFF).\(value >> 16 & 0xFF).\(value >> 8 & 0xFF).\(value & 0xFF)"
    }

    static func isValid(_ text: String) -> Bool { parse(text) != nil }

    /// True for RFC 1918 private, link-local (169.254/16) and CGNAT (100.64/10) addresses.
    static func isLocalNetwork(_ text: String) -> Bool {
        guard let value = parse(text) else { return false }
        return value & 0xFF00_0000 == 0x0A00_0000
            || value & 0xFFF0_0000 == 0xAC10_0000
            || value & 0xFFFF_0000 == 0xC0A8_0000
            || value & 0xFFFF_0000 == 0xA9FE_0000
            || value & 0xFFC0_0000 == 0x6440_0000
    }

    /// Host addresses of the subnet of `address`/`netmask`, excluding network, broadcast and
    /// the address itself. Large subnets are limited to the `limit` addresses closest to `address`.
    static func hosts(around address: String, netmask: String, limit: Int = 1024) -> [String] {
        guard let ip = parse(address), let mask = parse(netmask), mask != 0 else { return [] }
        let network = ip & mask
        let broadcast = network | ~mask
        guard broadcast > network + 1 else { return [] }
        let first = network + 1
        let last = broadcast - 1
        let total = Int(last - first + 1)

        var range: ClosedRange<UInt32>
        if total <= limit {
            range = first...last
        } else {
            // Take a window of `limit` addresses centred on our own address, so that the most
            // likely neighbours are scanned.
            let half = UInt32(limit / 2)
            var lower = ip > first + half ? ip - half : first
            var upper = lower + UInt32(limit) - 1
            if upper > last {
                upper = last
                lower = upper - UInt32(limit) + 1
            }
            range = lower...upper
        }
        return range.filter { $0 != ip }.map(format)
    }
}

/// IPv6 helpers.
enum IPv6 {
    static func isValid(_ text: String) -> Bool {
        let core = text.split(separator: "%", maxSplits: 1).first.map(String.init) ?? text
        var address = in6_addr()
        return inet_pton(AF_INET6, core, &address) == 1
    }
}

/// Information about the local machine.
enum LocalHost {
    /// The user-visible computer name (e.g. "MacBook Pro").
    static var computerName: String {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"
    }

    /// Local Bonjour host name, e.g. "MacBook-Pro.local".
    static var localHostName: String? {
        (SCDynamicStoreCopyLocalHostName(nil) as String?).map { "\($0).local" }
    }
}

import Darwin
import Foundation

enum PingError: LocalizedError, Equatable {
    case resolutionFailed(String)
    case socketFailed(Int32)
    case sendFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .resolutionFailed(let host):
            String(localized: "The address \(host) could not be resolved.")
        case .socketFailed(let code):
            String(localized: "ICMP socket could not be opened (\(String(cString: strerror(code)))).")
        case .sendFailed(let code):
            String(localized: "Sending failed (\(String(cString: strerror(code)))).")
        }
    }
}

/// A resolved socket address.
struct ResolvedAddress: @unchecked Sendable {
    var storage: sockaddr_storage
    var length: socklen_t
    var family: Int32
    var numericHost: String

    /// Resolves a host name or literal address. Blocking – call from a background queue.
    static func resolve(_ host: String, preferIPv4: Bool = true) throws -> ResolvedAddress {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, nil, &hints, &result)
        guard status == 0, let first = result else { throw PingError.resolutionFailed(host) }
        defer { freeaddrinfo(result) }

        let entries = sequence(first: first, next: { $0.pointee.ai_next })
        let chosen = entries.first { $0.pointee.ai_family == (preferIPv4 ? AF_INET : AF_INET6) }
            ?? entries.first { $0.pointee.ai_family == AF_INET || $0.pointee.ai_family == AF_INET6 }
        guard let chosen, let address = chosen.pointee.ai_addr else { throw PingError.resolutionFailed(host) }

        var storage = sockaddr_storage()
        let length = chosen.pointee.ai_addrlen
        withUnsafeMutableBytes(of: &storage) { buffer in
            buffer.copyMemory(from: UnsafeRawBufferPointer(start: address, count: Int(length)))
        }
        let numeric = SocketAddress.string(from: address) ?? host
        return ResolvedAddress(storage: storage, length: length, family: chosen.pointee.ai_family, numericHost: numeric)
    }
}

/// ICMP echo packets (RFC 792 / RFC 4443).
enum ICMPPacket {
    static let echoRequestV4: UInt8 = 8
    static let echoReplyV4: UInt8 = 0
    static let echoRequestV6: UInt8 = 128
    static let echoReplyV6: UInt8 = 129
    static let headerLength = 8
    static let magic: [UInt8] = Array("NETFANG!".utf8)

    /// Builds an echo request with a 56-byte payload.
    static func echoRequest(identifier: UInt16, sequence: UInt16, ipv6: Bool) -> [UInt8] {
        var packet = [UInt8](repeating: 0, count: headerLength + 56)
        packet[0] = ipv6 ? echoRequestV6 : echoRequestV4
        packet[1] = 0
        packet[4] = UInt8(identifier >> 8)
        packet[5] = UInt8(identifier & 0xFF)
        packet[6] = UInt8(sequence >> 8)
        packet[7] = UInt8(sequence & 0xFF)
        for (index, byte) in magic.enumerated() {
            packet[headerLength + index] = byte
        }
        for index in (headerLength + magic.count)..<packet.count {
            packet[index] = UInt8(truncatingIfNeeded: index)
        }
        if !ipv6 {
            // The kernel computes the ICMPv6 checksum; for ICMPv4 we must do it ourselves.
            let sum = checksum(packet)
            packet[2] = UInt8(sum >> 8)
            packet[3] = UInt8(sum & 0xFF)
        }
        return packet
    }

    /// Internet checksum (RFC 1071).
    static func checksum(_ bytes: [UInt8]) -> UInt16 {
        var sum: UInt32 = 0
        var index = 0
        while index + 1 < bytes.count {
            sum += UInt32(bytes[index]) << 8 | UInt32(bytes[index + 1])
            index += 2
        }
        if index < bytes.count {
            sum += UInt32(bytes[index]) << 8
        }
        while sum >> 16 != 0 {
            sum = (sum & 0xFFFF) + (sum >> 16)
        }
        return ~UInt16(sum & 0xFFFF)
    }

    /// Checks whether a received datagram is the reply to our request.
    /// On macOS, ICMPv4 datagram sockets deliver the IP header as well; it is skipped here.
    static func isReply(_ data: [UInt8], identifier: UInt16, sequence: UInt16, ipv6: Bool) -> Bool {
        var offset = 0
        if !ipv6, let first = data.first, first >> 4 == 4 {
            offset = Int(first & 0x0F) * 4
        }
        guard data.count >= offset + headerLength else { return false }
        let type = data[offset]
        guard type == (ipv6 ? echoReplyV6 : echoReplyV4) else { return false }
        let id = UInt16(data[offset + 4]) << 8 | UInt16(data[offset + 5])
        let seq = UInt16(data[offset + 6]) << 8 | UInt16(data[offset + 7])
        guard seq == sequence else { return false }
        // Some kernels rewrite the identifier of datagram ICMP sockets; then rely on the payload.
        if id == identifier { return true }
        let payloadStart = offset + headerLength
        guard data.count >= payloadStart + magic.count else { return false }
        return Array(data[payloadStart..<(payloadStart + magic.count)]) == magic
    }
}

/// An unprivileged ICMP echo session (SOCK_DGRAM/IPPROTO_ICMP) – no administrator rights needed.
/// All socket operations run on a private serial queue.
final class ICMPSession: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.netfang.icmp", qos: .userInitiated)
    private let address: ResolvedAddress
    private let socketDescriptor: Int32
    private let identifier = UInt16.random(in: 1...UInt16.max)
    private var sequence: UInt16 = 0
    private var isClosed = false

    var targetAddress: String { address.numericHost }

    init(address: ResolvedAddress) throws {
        self.address = address
        let ipv6 = address.family == AF_INET6
        let descriptor = socket(address.family, SOCK_DGRAM, ipv6 ? IPPROTO_ICMPV6 : IPPROTO_ICMP)
        guard descriptor >= 0 else { throw PingError.socketFailed(errno) }
        socketDescriptor = descriptor
    }

    deinit {
        if !isClosed { Darwin.close(socketDescriptor) }
    }

    func close() {
        queue.sync {
            guard !isClosed else { return }
            isClosed = true
            Darwin.close(socketDescriptor)
        }
    }

    /// Sends one echo request and waits for the reply. Returns the round-trip time in ms or `nil`
    /// on timeout.
    func ping(timeout: TimeInterval) async throws -> Double? {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try self.pingBlocking(timeout: timeout))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func pingBlocking(timeout: TimeInterval) throws -> Double? {
        guard !isClosed else { return nil }
        sequence &+= 1
        let seq = sequence
        let ipv6 = address.family == AF_INET6
        let packet = ICMPPacket.echoRequest(identifier: identifier, sequence: seq, ipv6: ipv6)

        var target = address.storage
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let sent = packet.withUnsafeBytes { bytes in
            withUnsafePointer(to: &target) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(socketDescriptor, bytes.baseAddress, bytes.count, 0, sa, address.length)
                }
            }
        }
        if sent < 0 {
            let code = errno
            // Unreachable networks / hosts count as a lost probe, not as a hard failure.
            if [EHOSTUNREACH, ENETUNREACH, EHOSTDOWN, ENETDOWN].contains(code) { return nil }
            throw PingError.sendFailed(code)
        }

        let deadline = start + UInt64(timeout * 1e9)
        var buffer = [UInt8](repeating: 0, count: 2048)
        while true {
            let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            guard now < deadline else { return nil }
            var descriptor = pollfd(fd: socketDescriptor, events: Int16(POLLIN), revents: 0)
            let remainingMs = Int32(max(1, (deadline - now) / 1_000_000))
            let ready = poll(&descriptor, 1, remainingMs)
            if ready <= 0 { continue }
            let received = buffer.withUnsafeMutableBytes { bytes in
                recv(socketDescriptor, bytes.baseAddress, bytes.count, 0)
            }
            guard received > 0 else { continue }
            let end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            if ICMPPacket.isReply(Array(buffer[0..<received]), identifier: identifier, sequence: seq, ipv6: ipv6) {
                return Double(end - start) / 1e6
            }
        }
    }
}

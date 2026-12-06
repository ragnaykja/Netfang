import Foundation

/// Builds iperf3 command line arguments.
enum IPerfArguments {
    /// Arguments for a client test with live, line-delimited JSON output.
    static func client(_ configuration: SpeedTestConfiguration) -> [String] {
        var arguments = [
            "-c", configuration.host.trimmingCharacters(in: .whitespaces),
            "-p", String(configuration.port),
            "-t", String(configuration.duration),
            "-i", format(configuration.reportInterval),
            "-P", String(configuration.parallelStreams),
            "--json-stream",
            "--forceflush",
            "--connect-timeout", String(configuration.connectTimeoutMs),
        ]

        switch configuration.direction {
        case .upload: break
        case .download: arguments.append("-R")
        case .bidirectional: arguments.append("--bidir")
        }

        switch configuration.transport {
        case .udp:
            arguments += ["-u", "-b", "\(format(configuration.udpBandwidthMbps))M"]
        case .tcp:
            if configuration.tcpBandwidthLimitMbps > 0 {
                arguments += ["-b", "\(format(configuration.tcpBandwidthLimitMbps))M"]
            }
        }

        if configuration.omitSeconds > 0 {
            arguments += ["-O", String(configuration.omitSeconds)]
        }
        if let bindAddress = configuration.bindAddress, !bindAddress.isEmpty {
            arguments += ["-B", bindAddress]
        }
        switch configuration.ipVersion {
        case .automatic: break
        case .ipv4: arguments.append("-4")
        case .ipv6: arguments.append("-6")
        }
        return arguments
    }

    /// Arguments for the integrated server.
    static func server(port: Int, bindAddress: String?) -> [String] {
        var arguments = ["-s", "-p", String(port), "-i", "1", "--json-stream", "--forceflush"]
        if let bindAddress, !bindAddress.isEmpty {
            arguments += ["-B", bindAddress]
        }
        return arguments
    }

    /// Locale-independent number formatting without superfluous decimals ("1", "0.5", "2.5").
    static func format(_ value: Double) -> String {
        if value == value.rounded() {
            return String(Int64(value))
        }
        var text = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    /// Command shown to users to run the same test in a terminal.
    static func commandLine(_ configuration: SpeedTestConfiguration) -> String {
        (["iperf3"] + client(configuration).filter { $0 != "--json-stream" && $0 != "--forceflush" })
            .joined(separator: " ")
    }
}

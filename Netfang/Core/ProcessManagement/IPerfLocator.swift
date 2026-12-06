import Foundation

/// A usable iperf3 executable.
struct IPerfExecutable: Sendable, Hashable {
    enum Source: String, Sendable {
        /// Shipped inside Netfang.app (Contents/Helpers/iperf3).
        case bundled
        /// Path chosen by the user in the settings.
        case custom
        /// Found in a well-known system location (e.g. Homebrew).
        case system

        var title: String {
            switch self {
            case .bundled: String(localized: "Bundled with Netfang")
            case .custom: String(localized: "Custom path")
            case .system: String(localized: "System installation")
            }
        }
    }

    var url: URL
    var source: Source
    var version: IPerfVersion?

    var supportsJSONStream: Bool { version?.supportsJSONStream ?? false }
}

/// Parsed iperf3 version, e.g. 3.21.
struct IPerfVersion: Sendable, Hashable, Comparable, CustomStringConvertible {
    var major: Int
    var minor: Int
    var patch: Int

    /// `--json-stream` was introduced in iperf 3.17.
    static let jsonStreamMinimum = IPerfVersion(major: 3, minor: 17, patch: 0)

    var supportsJSONStream: Bool { self >= Self.jsonStreamMinimum }

    var description: String { patch > 0 ? "\(major).\(minor).\(patch)" : "\(major).\(minor)" }

    static func < (lhs: IPerfVersion, rhs: IPerfVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    /// Parses output such as `iperf 3.21 (cJSON 1.7.15)` or `iperf 3.17.1`.
    static func parse(_ output: String) -> IPerfVersion? {
        guard let line = output.split(separator: "\n").first(where: { $0.hasPrefix("iperf") }) else { return nil }
        let tokens = line.split(separator: " ")
        guard tokens.count >= 2 else { return nil }
        let numbers = tokens[1].split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        guard numbers.count >= 2 else { return nil }
        return IPerfVersion(major: numbers[0], minor: numbers[1], patch: numbers.count > 2 ? numbers[2] : 0)
    }
}

enum IPerfLocatorError: LocalizedError {
    case notFound
    case tooOld(IPerfVersion)

    var errorDescription: String? {
        switch self {
        case .notFound:
            String(localized: "iperf3 could not be found. Netfang normally ships its own copy; alternatively install iperf3 (e.g. with Homebrew) or set a path in the settings.")
        case .tooOld(let version):
            String(localized: "The iperf3 version \(version.description) is too old. Netfang requires iperf3 3.17 or newer for live measurement data.")
        }
    }
}

/// Finds the iperf3 executable to use.
enum IPerfLocator {
    static let systemCandidates = [
        "/opt/homebrew/bin/iperf3",
        "/usr/local/bin/iperf3",
        "/opt/local/bin/iperf3",
        "/usr/bin/iperf3",
    ]

    static var bundledURL: URL {
        Bundle.main.bundleURL.appending(path: "Contents/Helpers/iperf3")
    }

    /// Returns all candidates in order of preference.
    static func candidates(customPath: String?) -> [(URL, IPerfExecutable.Source)] {
        var result: [(URL, IPerfExecutable.Source)] = []
        if let customPath, !customPath.isEmpty {
            result.append((URL(filePath: (customPath as NSString).expandingTildeInPath), .custom))
        }
        result.append((bundledURL, .bundled))
        result += systemCandidates.map { (URL(filePath: $0), .system) }
        return result
    }

    /// Locates iperf3 and determines its version. Runs `iperf3 --version`, so call it off the main actor.
    static func locate(customPath: String?) async throws -> IPerfExecutable {
        for (url, source) in candidates(customPath: customPath)
        where FileManager.default.isExecutableFile(atPath: url.path) {
            let version = await version(of: url)
            let executable = IPerfExecutable(url: url, source: source, version: version)
            if let version, !version.supportsJSONStream {
                // Keep searching for a newer copy, but remember why this one was skipped.
                if source == .custom { throw IPerfLocatorError.tooOld(version) }
                continue
            }
            return executable
        }
        throw IPerfLocatorError.notFound
    }

    static func version(of url: URL) async -> IPerfVersion? {
        let process = ManagedProcess(executableURL: url, arguments: ["--version"])
        guard let stream = try? process.start() else { return nil }
        var text = ""
        for await output in stream {
            if case .stdout(let line) = output { text += line + "\n" }
        }
        return IPerfVersion.parse(text)
    }
}

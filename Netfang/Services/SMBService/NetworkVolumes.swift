import Darwin
import Foundation

/// A volume mounted in macOS.
struct MountedVolume: Identifiable, Hashable, Sendable {
    var url: URL
    var name: String
    /// File system type, e.g. `smbfs`, `afpfs`, `nfs`, `apfs`.
    var fileSystem: String
    /// Mount source, e.g. `//user@nas.local/share`.
    var source: String
    var isNetwork: Bool
    var availableBytes: Int64?
    var totalBytes: Int64?

    var id: URL { url }

    var protocolName: String {
        switch fileSystem {
        case "smbfs": "SMB"
        case "afpfs": "AFP"
        case "nfs": "NFS"
        case "webdav": "WebDAV"
        default: fileSystem.uppercased()
        }
    }

    /// Server host name extracted from the mount source.
    var serverHost: String? {
        var text = source
        if text.hasPrefix("//") { text.removeFirst(2) }
        if let at = text.firstIndex(of: "@") { text = String(text[text.index(after: at)...]) }
        if let slash = text.firstIndex(of: "/") { text = String(text[..<slash]) }
        if let colon = text.firstIndex(of: ":"), fileSystem == "nfs" { text = String(text[..<colon]) }
        return text.isEmpty ? nil : text
    }
}

enum NetworkVolumes {
    /// Lists mounted volumes; network volumes first.
    static func mounted(includeLocal: Bool = false) -> [MountedVolume] {
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeIsLocalKey, .volumeAvailableCapacityKey, .volumeTotalCapacityKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        var volumes: [MountedVolume] = []
        for url in urls {
            let values = try? url.resourceValues(forKeys: Set(keys))
            var info = statfs()
            guard statfs(url.path, &info) == 0 else { continue }
            let fileSystem = withUnsafeBytes(of: info.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let source = withUnsafeBytes(of: info.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let isNetwork = !(values?.volumeIsLocal ?? true) || ["smbfs", "afpfs", "nfs", "webdav"].contains(fileSystem)
            guard includeLocal || isNetwork else { continue }
            volumes.append(MountedVolume(
                url: url,
                name: values?.volumeName ?? url.lastPathComponent,
                fileSystem: fileSystem,
                source: source,
                isNetwork: isNetwork,
                availableBytes: values?.volumeAvailableCapacity.map(Int64.init),
                totalBytes: values?.volumeTotalCapacity.map(Int64.init)
            ))
        }
        return volumes.sorted { lhs, rhs in
            if lhs.isNetwork != rhs.isNetwork { return lhs.isNetwork }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    /// Returns the volume containing `url`.
    static func volume(containing url: URL) -> MountedVolume? {
        mounted(includeLocal: true)
            .filter { url.path.hasPrefix($0.url.path) }
            .max { $0.url.path.count < $1.url.path.count }
    }
}

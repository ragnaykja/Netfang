import Foundation

/// Maps MAC address prefixes (OUI) to manufacturers.
///
/// Netfang ships a curated table of manufacturers that are common in home and small-office
/// networks. For complete coverage the official IEEE registry (`oui.csv`, available at
/// standards-oui.ieee.org) can be imported in the settings; it is stored locally.
final class VendorDatabase: @unchecked Sendable {
    static let shared = VendorDatabase()

    private let lock = NSLock()
    private var imported: [String: String] = [:]

    init() {
        loadImported()
    }

    var importedCount: Int { lock.withLock { imported.count } }

    /// Returns the manufacturer for a MAC address.
    func vendor(for mac: String) -> String? {
        guard let normalized = MACAddress.normalize(mac) else { return nil }
        if MACAddress.isLocallyAdministered(normalized) {
            return String(localized: "Private address (randomized)")
        }
        let prefix = String(normalized.prefix(8)).uppercased()
        if let vendor = lock.withLock({ imported[prefix] }) { return vendor }
        return Self.curated[prefix]
    }

    // MARK: IEEE import

    static var importURL: URL {
        URL.applicationSupportDirectory.appending(path: "Netfang/oui.json")
    }

    /// Imports the IEEE MA-L registry in CSV format
    /// (`Registry,Assignment,Organization Name,Organization Address`).
    @discardableResult
    func importIEEECSV(from url: URL) throws -> Int {
        let text = try String(contentsOf: url, encoding: .utf8)
        let table = Self.parseIEEECSV(text)
        guard !table.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try FileManager.default.createDirectory(at: Self.importURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(table).write(to: Self.importURL, options: .atomic)
        lock.withLock { imported = table }
        return table.count
    }

    func removeImported() {
        try? FileManager.default.removeItem(at: Self.importURL)
        lock.withLock { imported = [:] }
    }

    static func parseIEEECSV(_ text: String) -> [String: String] {
        var table: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline).dropFirst() {
            let fields = csvFields(String(line))
            guard fields.count >= 3 else { continue }
            let assignment = fields[1].uppercased().filter(\.isHexDigit)
            guard assignment.count == 6 else { continue }
            let chars = Array(assignment)
            let key = "\(chars[0])\(chars[1]):\(chars[2])\(chars[3]):\(chars[4])\(chars[5])"
            table[key] = fields[2].trimmingCharacters(in: .whitespaces)
        }
        return table
    }

    private static func csvFields(_ line: String) -> [String] {
        var fields: [String] = []
        var current = ""
        var inQuotes = false
        for character in line {
            if character == "\"" {
                inQuotes.toggle()
            } else if character == "," && !inQuotes {
                fields.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        fields.append(current)
        return fields
    }

    private func loadImported() {
        guard let data = try? Data(contentsOf: Self.importURL),
              let table = try? JSONDecoder().decode([String: String].self, from: data) else { return }
        imported = table
    }

    // MARK: Curated table

    static let curated: [String: String] = {
        var table: [String: String] = [:]
        func add(_ vendor: String, _ prefixes: [String]) {
            for prefix in prefixes { table[prefix] = vendor }
        }
        add("Apple", [
            "00:03:93", "00:0A:95", "00:17:F2", "00:1F:F3", "00:25:00", "14:98:77", "28:CF:E9",
            "38:F9:D3", "3C:07:54", "3C:22:FB", "40:6C:8F", "60:FB:42", "70:56:81", "78:4F:43",
            "88:66:5A", "8C:85:90", "98:01:A7", "A4:83:E7", "A8:5C:2C", "AC:BC:32", "BC:D0:74",
            "C8:2A:14", "D0:81:7A", "F0:18:98", "F4:5C:89",
        ])
        add("Raspberry Pi", ["B8:27:EB", "DC:A6:32", "E4:5F:01", "D8:3A:DD", "2C:CF:67", "28:CD:C1"])
        add("Synology", ["00:11:32", "90:09:D0"])
        add("QNAP", ["00:08:9B", "24:5E:BE"])
        add("AVM (FRITZ!)", [
            "00:04:0E", "00:1C:4A", "00:24:FE", "08:96:D7", "24:65:11", "2C:91:AB", "34:31:C4",
            "38:10:D5", "3C:A6:2F", "44:4E:6D", "5C:49:79", "7C:FF:4D", "98:9B:CB", "BC:05:43",
            "C0:25:06", "C8:0E:14", "DC:39:6F", "E0:28:6D",
        ])
        add("Ubiquiti", [
            "18:E8:29", "24:5A:4C", "24:A4:3C", "44:D9:E7", "68:72:51", "68:D7:9A", "70:A7:41",
            "74:83:C2", "78:8A:20", "80:2A:A8", "AC:8B:A9", "B4:FB:E4", "D8:B3:70", "DC:9F:DB",
            "E0:63:DA", "F0:9F:C2", "FC:EC:DA",
        ])
        add("MikroTik", ["2C:C8:1B", "48:8F:5A", "4C:5E:0C", "64:D1:54", "6C:3B:6B", "74:4D:28", "B8:69:F4", "CC:2D:E0", "D4:CA:6D", "DC:2C:6E", "E4:8D:8C"])
        add("TP-Link", ["14:CC:20", "18:A6:F7", "30:B5:C2", "50:C7:BF", "54:AF:97", "60:E3:27", "64:70:02", "84:16:F9", "98:DA:C4", "A4:2B:B0", "AC:84:C6", "B0:4E:26", "C0:4A:00", "E8:48:B8", "EC:08:6B", "F4:F2:6D"])
        add("Netgear", ["00:14:6C", "00:1B:2F", "00:22:3F", "20:4E:7F", "28:C6:8E", "30:46:9A", "44:94:FC", "9C:3D:CF", "A0:40:A0", "C0:3F:0E", "E0:46:9A"])
        add("ASUS", ["00:1A:92", "04:92:26", "04:D4:C4", "08:60:6E", "10:BF:48", "1C:87:2C", "2C:56:DC", "50:46:5D", "60:45:CB", "74:D0:2B", "AC:22:0B", "BC:EE:7B", "F0:79:59", "F4:6D:04"])
        add("Intel", ["00:15:17", "00:1B:21", "3C:FD:FE", "40:A6:B7", "68:05:CA", "90:E2:BA", "A0:36:9F", "B4:96:91"])
        add("Realtek", ["00:E0:4C"])
        add("Supermicro", ["00:25:90", "0C:C4:7A", "AC:1F:6B", "3C:EC:EF"])
        add("Mellanox / NVIDIA", ["00:02:C9"])
        add("NVIDIA", ["00:04:4B"])
        add("Broadcom", ["00:10:18"])
        add("Aquantia / Marvell", ["00:17:B6"])
        add("Dell", ["00:14:22", "00:1E:4F", "14:18:77", "18:03:73", "34:17:EB", "54:BF:64", "B8:AC:6F", "D4:BE:D9", "F8:B1:56"])
        add("Lenovo", ["28:D2:44", "54:EE:75"])
        add("Microsoft", ["00:15:5D", "00:50:F2", "28:18:78", "60:45:BD", "7C:1E:52"])
        add("VMware", ["00:05:69", "00:0C:29", "00:50:56"])
        add("Parallels", ["00:1C:42"])
        add("Western Digital", ["00:14:EE", "00:90:A9"])
        add("Cisco", ["00:00:0C"])
        add("Zyxel", ["00:A0:C5"])
        add("Google", ["1C:F2:9A", "3C:5A:B4", "48:D6:D5", "54:60:09", "D8:6C:63", "F4:F5:D8", "F8:8F:CA"])
        add("Amazon", ["0C:47:C9", "40:B4:CD", "44:65:0D", "68:54:FD", "74:C2:46", "84:D6:D0", "F0:27:2D", "FC:65:DE"])
        add("Sonos", ["00:0E:58", "48:A6:B8", "54:2A:1B", "5C:AA:FD", "78:28:CA", "94:9F:3E", "B8:E9:37"])
        add("Signify (Philips Hue)", ["00:17:88", "EC:B5:FA"])
        add("Espressif (IoT)", ["18:FE:34", "24:0A:C4", "24:6F:28", "30:AE:A4", "3C:71:BF", "5C:CF:7F", "60:01:94", "80:7D:3A", "84:CC:A8", "A4:CF:12", "B4:E6:2D", "CC:50:E3", "DC:4F:22", "EC:FA:BC"])
        add("Brother", ["00:80:77"])
        return table
    }()
}

/// Infers a device type from what is known about a host.
enum DeviceClassifier {
    static func infer(vendor: String?, services: Set<String>, model: String?, hostname: String?, isGateway: Bool) -> DeviceType {
        if isGateway { return .router }
        let vendorText = (vendor ?? "").lowercased()
        let modelText = (model ?? "").lowercased()
        let host = (hostname ?? "").lowercased()

        if vendorText.contains("raspberry") || host.contains("raspberry") || host.hasPrefix("pi.") || host.hasPrefix("rpi") {
            return .raspberryPi
        }
        if vendorText.contains("synology") || vendorText.contains("qnap") || vendorText.contains("western digital")
            || host.contains("nas") || host.contains("diskstation") || host.contains("truenas")
            || services.contains("_adisk._tcp") && !modelText.contains("mac") {
            return .nas
        }
        if modelText.hasPrefix("macbook") { return .laptop }
        if modelText.hasPrefix("imac") || modelText.hasPrefix("macmini") || modelText.hasPrefix("macpro")
            || modelText.hasPrefix("mac1") || modelText.hasPrefix("macstudio") {
            return .mac
        }
        if modelText.hasPrefix("iphone") { return .phone }
        if modelText.hasPrefix("ipad") { return .tablet }
        if modelText.hasPrefix("appletv") || modelText.hasPrefix("audioaccessory") { return .media }
        if services.contains("_ipp._tcp") || services.contains("_printer._tcp") || vendorText.contains("brother") {
            return .printer
        }
        if services.contains("_googlecast._tcp") || services.contains("_airplay._tcp") || services.contains("_raop._tcp")
            || services.contains("_sonos._tcp") || vendorText.contains("sonos") {
            return .media
        }
        if services.contains("_hap._tcp") || vendorText.contains("espressif") || vendorText.contains("philips hue") || vendorText.contains("signify") {
            return .smartHome
        }
        if vendorText.contains("ubiquiti") || vendorText.contains("mikrotik") {
            return .accessPoint
        }
        if vendorText.contains("avm") { return .router }
        if host.contains("desktop-") || host.contains("laptop-") || services.contains("tcp/3389") {
            return .windowsPC
        }
        if services.contains("_ssh._tcp") || services.contains("tcp/22") {
            return .linuxServer
        }
        if vendorText.contains("apple") { return .mac }
        return .other
    }
}

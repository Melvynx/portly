import Foundation

public enum LocalHostname {
    public static func normalize(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Accept exactly one DNS label. Never interpret a URL, path or wildcard.
    public static func isValid(_ name: String) -> Bool {
        guard name.hasSuffix(".local") else { return false }
        let label = name.dropLast(6)
        return (1...63).contains(label.utf8.count)
            && label.first != "-" && label.last != "-"
            && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
    }

    public static func reservedNames(in hosts: String) -> Set<String> {
        var names = Set<String>()
        for line in hosts.split(whereSeparator: \.isNewline) {
            let fields = line.prefix { $0 != "#" }.split(whereSeparator: \.isWhitespace)
            for alias in fields.dropFirst() {
                names.insert(alias.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")))
            }
        }
        return names
    }
}

extension PortlyConfig {
    /// Shared by the editor, control API and hot reload. Stopped servers keep their names.
    public func hostnameError(
        _ hostname: String?, port: Int?, excluding id: String? = nil, reserved: Set<String>
    ) -> String? {
        guard let hostname else { return nil }
        let name = LocalHostname.normalize(hostname)
        guard LocalHostname.isValid(name) else {
            return "Enter a single name like studio.local using letters, digits and internal hyphens."
        }
        guard let port, (1...65_535).contains(port), port != 80, port != apiPort else {
            return "A local URL needs a valid HTTP server port other than 80 or \(apiPort)."
        }
        if reserved.contains(name) {
            return "\(name) is already reserved on this Mac."
        }
        for project in projects {
            if let other = project.servers.first(where: { $0.id != id && $0.hostname == name }) {
                return "\(name) is already configured for \(project.name)/\(other.name)."
            }
        }
        return nil
    }
}

extension ServerConfig {
    public var url: String? {
        guard let port else { return nil }
        if let hostname, LocalHostname.isValid(hostname) { return "http://\(hostname)" }
        return "http://localhost:\(port)"
    }
}

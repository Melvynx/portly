import Foundation

/// TCP ports Portly accepts from forms, the API and the CLI. Anything outside
/// this range would trap on `UInt16` conversions or build an invalid range.
public enum PortValidation {
    public static let range = 1...65_535

    public static func isValid(_ port: Int) -> Bool {
        range.contains(port)
    }

    public static let rangeMessage = "Port must be between 1 and 65535"

    /// Message for an optional port, `nil` when the value is absent or valid.
    public static func error(for port: Int?) -> String? {
        guard let port, !isValid(port) else { return nil }
        return "\(rangeMessage) (got \(port))"
    }

    public enum Parsed: Equatable {
        case empty
        case valid(Int)
        case invalid

        /// The port when valid; nil for empty or invalid text.
        public var port: Int? {
            if case .valid(let port) = self { return port }
            return nil
        }
    }

    /// Parses a port typed by a person: empty text means "no port".
    public static func parse(_ text: String) -> Parsed {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .empty }
        guard let port = Int(trimmed), isValid(port) else { return .invalid }
        return .valid(port)
    }
}

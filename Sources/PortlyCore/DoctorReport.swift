import Foundation

// MARK: - `portly doctor` wire format (GET /doctor)

public enum DoctorSeverity: String, Codable, Hashable, CaseIterable {
    case error
    case warning
    case info

    var rank: Int {
        switch self {
        case .error: return 0
        case .warning: return 1
        case .info: return 2
        }
    }
}

/// One configuration problem. Doctor only reports: `fix` is a suggested
/// command for the user or agent to run, never something Portly runs itself.
public struct DoctorIssue: Codable, Hashable {
    public var severity: DoctorSeverity
    /// Stable machine-readable check name, e.g. `missingDirectory`.
    public var kind: String
    /// `project/server`, a project name, or a resource such as `logs`.
    public var target: String
    public var message: String
    public var fix: String

    public init(severity: DoctorSeverity, kind: String, target: String, message: String, fix: String) {
        self.severity = severity
        self.kind = kind
        self.target = target
        self.message = message
        self.fix = fix
    }
}

public struct DoctorSummary: Codable, Hashable {
    public var errors: Int
    public var warnings: Int
    public var infos: Int

    public init(errors: Int = 0, warnings: Int = 0, infos: Int = 0) {
        self.errors = errors
        self.warnings = warnings
        self.infos = infos
    }
}

public struct DoctorReport: Codable, Hashable {
    public var issues: [DoctorIssue]
    public var summary: DoctorSummary

    /// Orders issues by severity (stable within a severity) and counts them.
    public init(issues: [DoctorIssue]) {
        let ordered = issues.enumerated().sorted { lhs, rhs in
            if lhs.element.severity.rank != rhs.element.severity.rank {
                return lhs.element.severity.rank < rhs.element.severity.rank
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
        self.issues = ordered
        self.summary = DoctorSummary(
            errors: ordered.filter { $0.severity == .error }.count,
            warnings: ordered.filter { $0.severity == .warning }.count,
            infos: ordered.filter { $0.severity == .info }.count
        )
    }

    /// `portly doctor` exits 1 when at least one error is present.
    public var exitCode: Int32 { summary.errors > 0 ? 1 : 0 }

    /// Human output: grouped by severity, one line per issue plus its fix,
    /// then a one-line summary.
    public func render() -> String {
        var lines: [String] = []
        let groups: [(DoctorSeverity, String)] = [(.error, "Errors"), (.warning, "Warnings"), (.info, "Info")]
        for (severity, title) in groups {
            let group = issues.filter { $0.severity == severity }
            guard !group.isEmpty else { continue }
            if !lines.isEmpty { lines.append("") }
            lines.append("\(title) (\(group.count))")
            for issue in group {
                let glyph = severity == .error ? "✕" : severity == .warning ? "!" : "i"
                lines.append("  \(glyph) \(issue.target): \(issue.message) [\(issue.kind)]")
                if !issue.fix.isEmpty { lines.append("      fix: \(issue.fix)") }
            }
        }
        if !lines.isEmpty { lines.append("") }
        let plural = { (n: Int, word: String) in "\(n) \(word)\(n == 1 ? "" : "s")" }
        if issues.isEmpty {
            lines.append("No issues found.")
        } else {
            lines.append("\(plural(summary.errors, "error")), \(plural(summary.warnings, "warning")), \(plural(summary.infos, "info"))")
        }
        return lines.joined(separator: "\n")
    }
}

/// Quotes a value for a copy-pasteable shell command only when it needs it.
public func doctorShellQuote(_ value: String) -> String {
    let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./:@%+=,")
    if !value.isEmpty, value.unicodeScalars.allSatisfy({ safe.contains($0) }) { return value }
    return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

import ArgumentParser
import Foundation
import PortlyCore

struct DoctorCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "doctor",
        abstract: "Check the configuration for problems (read-only).",
        discussion: """
        Reports missing folders, duplicate project paths, persistent servers in temporary folders, \
        port conflicts, ports held by other processes, commands missing from the launch PATH, \
        unused servers and stale temporary logs. Each issue includes a suggested fix command; \
        doctor never changes anything. Exits 1 when an error is found, 0 otherwise.
        """
    )

    @OptionGroup var options: GlobalOptions

    func run() throws {
        let report: DoctorReport
        do {
            report = try client(options).get("doctor", as: DoctorReport.self)
        } catch {
            fail(error.localizedDescription)
        }
        emit(report, json: options.json) { $0.render() }
        if report.exitCode != 0 { throw ExitCode(report.exitCode) }
    }
}

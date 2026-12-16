import ArgumentParser
import Darwin
import Foundation
import PortlyCore

// MARK: - ensure / start --wait

struct Ensure: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "ensure",
        abstract: "Make sure the dev server for a folder is running and healthy.",
        discussion: """
        Finds the project containing --path (default: the current folder), picks the \
        server (the one given, the only one, or a unique web/dev), reuses it when it \
        is already healthy, otherwise starts it and waits. Prints the URL.

        Exit codes: 0 ready, 1 failed (state, diagnosis and the last 40 log lines on \
        stderr), 124 not ready before --timeout.
        """
    )

    @Argument(help: "Server name in the project. Optional when the project has one server or a unique web/dev.")
    var server: String?

    @Option(name: .long, help: "Folder inside the project. Defaults to the current folder.")
    var path: String?

    @Option(name: .long, help: "Seconds to wait for a healthy server.")
    var timeout = PortlyAPI.defaultReadinessTimeoutSeconds

    @OptionGroup var options: GlobalOptions

    func run() throws {
        let folder = path ?? FileManager.default.currentDirectoryPath
        let body = PortlyAPI.EnsureRequest(path: folder, server: server, timeout: timeout)
        do {
            let response = try client(options).longPoll(
                "POST", "ensure", body: body, as: PortlyAPI.ReadinessResponse.self, seconds: timeout
            )
            finishReadiness(response, json: options.json, timeout: timeout)
        } catch {
            fail(error.localizedDescription)
        }
    }
}

/// `portly start <server> --wait`: start, then long-poll `/wait`.
func startAndWait(server: String, timeout: Int, options: GlobalOptions) -> Never {
    let portly = client(options)
    do {
        _ = try portly.post("start", PortlyAPI.TargetRequest(server: server), as: PortlyAPI.ActionResponse.self)
        let escaped = server.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? server
        let response = try portly.longPoll(
            "GET", "wait?server=\(escaped)&timeout=\(timeout)",
            body: Optional<PortlyAPI.Empty>.none, as: PortlyAPI.ReadinessResponse.self, seconds: timeout
        )
        finishReadiness(response, json: options.json, timeout: timeout)
    } catch {
        fail(error.localizedDescription)
    }
}

/// Prints the readiness result and exits 0 ready, 1 failed, 124 timeout.
func finishReadiness(_ response: PortlyAPI.ReadinessResponse, json: Bool, timeout: Int) -> Never {
    if json {
        emit(response, json: true) { _ in "" }
    } else if response.ready {
        print(response.url ?? "\(response.server) ready")
    }
    let code = response.exitCode
    if code != 0, !json {
        var lines: [String] = []
        if code == 124 {
            lines.append("Error: \(response.server) not ready after \(timeout)s (state: \(response.state.rawValue))")
        } else {
            lines.append("Error: \(response.server) failed (state: \(response.state.rawValue))")
        }
        if let diagnosis = response.diagnosis { lines.append("Diagnosis: \(diagnosis)") }
        if !response.logTail.isEmpty {
            lines.append("--- last \(response.logTail.count) log lines ---")
            lines.append(contentsOf: response.logTail)
        }
        FileHandle.standardError.write(Data((lines.joined(separator: "\n") + "\n").utf8))
    }
    Darwin.exit(code)
}

extension PortlyClient {
    /// A request allowed to stay open for the server-side wait plus a margin.
    func longPoll<Body: Codable, Response: Codable>(
        _ method: String,
        _ path: String,
        body: Body?,
        as: Response.Type,
        seconds: Int
    ) throws -> Response {
        if !isReachable() {
            guard launchAppIfNeeded() else { throw PortlyClientError.appNotRunning }
        }
        guard let url = URL(string: baseURL.absoluteString + "/" + path) else {
            throw PortlyClientError.transport("bad path '\(path)'")
        }
        let limit = TimeInterval(max(0, seconds) + 15)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = limit
        if let body {
            request.httpBody = try PortlyAPI.encoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = limit
        configuration.timeoutIntervalForResource = limit
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        var result: Data?
        var transportError: Error?
        let sem = DispatchSemaphore(value: 0)
        session.dataTask(with: request) { data, _, error in
            result = data
            transportError = error
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + limit + 5)

        if let transportError { throw PortlyClientError.transport(transportError.localizedDescription) }
        guard let result else { throw PortlyClientError.transport("no response") }
        guard let envelope = try? PortlyAPI.decoder().decode(PortlyAPI.Envelope<Response>.self, from: result) else {
            throw PortlyClientError.badResponse
        }
        guard envelope.ok, let data = envelope.data else {
            throw PortlyClientError.api(envelope.error ?? "unknown error")
        }
        return data
    }
}

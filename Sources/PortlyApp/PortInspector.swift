import Darwin
import Foundation
import PortlyCore

/// Finds who is listening on a port. Portly never kills anything on its own:
/// this only reports, and the kill is an explicit user or agent action.
enum PortInspector {
    struct StopOutcome: Equatable {
        let description: String
        let processID: Int32?
        let dockerContainer: DockerPublishedContainer?
    }

    enum StopError: LocalizedError {
        case portFree
        case listenerChanged
        case processRefused(Int32)
        case docker(String)
        case dockerBackend(port: Int, command: String)

        var errorDescription: String? {
            switch self {
            case .portFree: return "The port is already free."
            case .listenerChanged: return "The listener changed before Portly could stop it. Refresh and try again."
            case .processRefused(let pid): return "Process \(pid) refused the stop request."
            case .docker(let message): return message
            case .dockerBackend(let port, let command):
                return "Refusing to signal the Docker backend (\(command)) on port \(port): it serves every container. "
                    + "Portly could not identify the container publishing this port; stop it with "
                    + "`docker ps --filter publish=\(port)` and `docker stop <container>`."
            }
        }
    }

    /// Processes that forward ports for a whole container runtime. Signalling
    /// one would stop every container (and Docker Desktop itself), never just
    /// the listener on one port. `lsof` truncates names to 15 characters, so
    /// match on stable prefixes (`com.docker.backe`).
    static func isDockerBackendCommand(_ command: String) -> Bool {
        let lower = command.lowercased()
        let markers = ["com.docker", "dockerd", "docker desktop", "vpnkit", "orbstack", "limactl"]
        return markers.contains { lower.contains($0) }
    }

    struct Listener: Identifiable, Hashable {
        let port: Int
        let pid: Int32
        let command: String
        let user: String
        let workingDirectory: String?

        var id: String { "\(pid):\(port)" }
    }

    /// Every process currently accepting TCP connections, deduplicated across
    /// IPv4 and IPv6 sockets. Working directories let the UI turn generic
    /// process names such as `node` into useful application groups.
    static func listeners() -> [Listener] {
        let output = run("/usr/sbin/lsof", ["-nP", "-iTCP", "-sTCP:LISTEN", "-FpcLn"])
        guard !output.isEmpty else { return [] }

        var records: [(port: Int, pid: Int32, command: String, user: String)] = []
        var pid: Int32?
        var command = ""
        var user = ""
        var ports = Set<Int>()

        func appendCurrentProcess() {
            guard let pid else { return }
            for port in ports {
                records.append((port, pid, command.isEmpty ? "unknown" : command, user))
            }
        }

        for line in output.split(separator: "\n") {
            guard let tag = line.first else { continue }
            let value = String(line.dropFirst())
            switch tag {
            case "p":
                appendCurrentProcess()
                pid = Int32(value)
                command = ""
                user = ""
                ports.removeAll(keepingCapacity: true)
            case "c": command = value
            case "L": user = value
            case "n":
                if let port = portNumber(from: value) { ports.insert(port) }
            default: break
            }
        }
        appendCurrentProcess()

        let directories = workingDirectories(for: Set(records.map(\.pid)))
        return records
            .map {
                Listener(
                    port: $0.port,
                    pid: $0.pid,
                    command: $0.command,
                    user: $0.user,
                    workingDirectory: directories[$0.pid]
                )
            }
            .sorted { lhs, rhs in
                if lhs.port == rhs.port { return lhs.pid < rhs.pid }
                return lhs.port < rhs.port
            }
    }

    /// A fresh kernel snapshot can rule out a listener without spawning lsof.
    /// Never use it to identify or stop a process. Unknown layouts, races and
    /// unavailable sysctls fall back to the existing owner lookup.
    static func listeningPorts() -> Set<Int>? {
        let name = "net.inet.tcp.pcblist64"
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var data = Data(count: size)
        let result = data.withUnsafeMutableBytes {
            sysctlbyname(name, $0.baseAddress, &size, nil, 0)
        }
        guard result == 0, size <= data.count else { return nil }
        data.count = size
        return parseListeningPorts(data)
    }

    static func parseListeningPorts(_ data: Data) -> Set<Int>? {
        data.withUnsafeBytes { bytes in
            let header = MemoryLayout<xinpgen>.stride
            let stride = MemoryLayout<xtcpcb64>.stride
            let end = bytes.count - header
            guard end >= header, (end - header).isMultiple(of: stride) else { return nil }
            let first = bytes.loadUnaligned(as: xinpgen.self)
            let last = bytes.loadUnaligned(fromByteOffset: end, as: xinpgen.self)
            guard first.xig_len == header, last.xig_len == header,
                  first.xig_gen == last.xig_gen else { return nil }
            var ports = Set<Int>()
            for offset in Swift.stride(from: header, to: end, by: stride) {
                let tcp = bytes.loadUnaligned(fromByteOffset: offset, as: xtcpcb64.self)
                guard tcp.xt_len == stride else { return nil }
                if tcp.t_state == TSI_S_LISTEN {
                    ports.insert(Int(UInt16(bigEndian: tcp.xt_inpcb.inp_lport)))
                }
            }
            return ports
        }
    }

    /// One lookup per suggestion pass, even across a range of occupied ports.
    static func unavailablePorts() -> Set<Int> {
        listeningPorts() ?? Set(listenerPortsByPID().values.joined())
    }

    static func occupant(of port: Int) -> (pid: Int32, command: String, user: String)? {
        if let ports = listeningPorts(), !ports.contains(port) { return nil }
        let output = run("/usr/sbin/lsof", ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-FpcLn"])
        guard !output.isEmpty else { return nil }

        var pid: Int32?
        var command = ""
        var user = ""
        for line in output.split(separator: "\n") {
            guard let tag = line.first else { continue }
            let value = String(line.dropFirst())
            switch tag {
            case "p":
                // A second process block means we already have the first listener.
                if pid != nil { return finish(pid, command, user) }
                pid = Int32(value)
            case "c": command = value
            case "L": user = value
            default: break
            }
        }
        return finish(pid, command, user)
    }

    private static func finish(_ pid: Int32?, _ command: String, _ user: String) -> (Int32, String, String)? {
        guard let pid else { return nil }
        return (pid, command.isEmpty ? "unknown" : command, user)
    }

    /// True when something is accepting TCP connections on the port.
    static func isListening(port: Int) -> Bool {
        occupant(of: port) != nil
    }

    /// Lightweight listener map used by the resource sampler to tell whether a
    /// heavy process (or one of its descendants) is an actual server that can
    /// be moved under Portly.
    static func listenerPortsByPID() -> [Int32: Set<Int>] {
        let output = run("/usr/sbin/lsof", ["-nP", "-iTCP", "-sTCP:LISTEN", "-Fpn"])
        guard !output.isEmpty else { return [:] }

        var result: [Int32: Set<Int>] = [:]
        var pid: Int32?
        for line in output.split(separator: "\n") {
            guard let tag = line.first else { continue }
            let value = String(line.dropFirst())
            switch tag {
            case "p": pid = Int32(value)
            case "n":
                if let pid, let port = portNumber(from: value) {
                    result[pid, default: []].insert(port)
                }
            default: break
            }
        }
        return result
    }

    @discardableResult
    static func kill(pid: Int32, force: Bool = false) -> Bool {
        Darwin.kill(pid, force ? SIGKILL : SIGTERM) == 0
    }

    /// Stops the real owner of a host port. Docker Desktop exposes every
    /// published container through one global backend process, so killing the
    /// listener PID would restart or destabilize Docker itself. In that case we
    /// stop only the container publishing this exact port.
    static func stopOccupant(
        of port: Int,
        expectedPID: Int32? = nil
    ) -> Result<StopOutcome, StopError> {
        guard let occupant = occupant(of: port) else { return .failure(.portFree) }
        if let expectedPID, occupant.pid != expectedPID { return .failure(.listenerChanged) }

        if let container = DockerPortInspector.container(publishing: port) {
            switch DockerPortInspector.stop(container) {
            case .success:
                return .success(
                    StopOutcome(
                        description: "Docker container \(container.displayName)",
                        processID: nil,
                        dockerContainer: container
                    )
                )
            case .failure(let error):
                return .failure(.docker(error.localizedDescription))
            }
        }

        // The container lookup failed (Docker CLI missing, daemon busy, or the
        // port forwarded by the VM itself). SIGTERM on the backend would take
        // down every container and Docker Desktop with them, so refuse.
        if isDockerBackendCommand(occupant.command) {
            return .failure(.dockerBackend(port: port, command: occupant.command))
        }

        guard kill(pid: occupant.pid) else { return .failure(.processRefused(occupant.pid)) }
        return .success(
            StopOutcome(
                description: "\(occupant.command) (pid \(occupant.pid))",
                processID: occupant.pid,
                dockerContainer: nil
            )
        )
    }

    private static func portNumber(from endpoint: String) -> Int? {
        let localEndpoint = endpoint.split(separator: "->", maxSplits: 1).first.map(String.init) ?? endpoint
        guard let separator = localEndpoint.lastIndex(of: ":") else { return nil }
        let value = localEndpoint[localEndpoint.index(after: separator)...]
        guard let port = Int(value), (1...65_535).contains(port) else { return nil }
        return port
    }

    static func workingDirectories(for pids: Set<Int32>) -> [Int32: String] {
        guard !pids.isEmpty else { return [:] }
        let list = pids.sorted().map(String.init).joined(separator: ",")
        let output = run("/usr/sbin/lsof", ["-a", "-d", "cwd", "-p", list, "-Fpn"])

        var result: [Int32: String] = [:]
        var pid: Int32?
        for line in output.split(separator: "\n") {
            guard let tag = line.first else { continue }
            let value = String(line.dropFirst())
            switch tag {
            case "p": pid = Int32(value)
            case "n":
                if let pid { result[pid] = value }
            default: break
            }
        }
        return result
    }

    private static func run(_ path: String, _ args: [String]) -> String {
        guard FileManager.default.isExecutableFile(atPath: path) else { return "" }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

import Foundation
import PortlyCore
import SystemConfiguration

/// Main-queue owner of the app-private HTTP worker and its Bonjour registrations.
/// An unavailable URL must never stop the underlying server or trigger a restart.
final class LocalURLs {
    typealias Routes = [String: Int]
    private var desired: Routes = [:]
    private var published: Routes = [:]
    private var records: [String: BonjourName] = [:]
    private var process: Process?
    private var input: FileHandle?
    private var ready = false
    private var workerError: String?
    private var retry: DispatchWorkItem?
    private let executable: URL
    var onChange: (() -> Void)?
    var pid: Int32? { process?.processIdentifier }

    init(executable: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/portly-proxy")) {
        self.executable = executable
    }

    static func reservedNames() -> Set<String> {
        let hosts = (try? String(contentsOfFile: "/etc/hosts", encoding: .utf8)) ?? ""
        var names = LocalHostname.reservedNames(in: hosts)
        if let computer = SCDynamicStoreCopyLocalHostName(nil) as String? {
            names.insert(computer.lowercased() + ".local")
        }
        return names
    }

    func error(for name: String) -> String? {
        // The port conflict also applies to names added during the retry delay.
        workerError ?? records[name]?.error
    }

    func apply(_ routes: Routes) {
        // A subsequent health check can repair registrations after mDNSResponder restarts.
        let retryDNS = records.values.contains { $0.shouldRetry }
        guard routes != desired || retryDNS else { return }
        desired = routes
        records = records.filter { routes[$0.key] != nil && !$0.value.shouldRetry }
        if routes.isEmpty {
            stop()
        } else if process == nil && retry == nil {
            start()
        } else if ready {
            publish()
            onChange?()
        }
    }

    func stop() {
        retry?.cancel()
        retry = nil
        desired = [:]
        workerError = nil
        disconnect()
    }

    private func disconnect() {
        records.removeAll()
        ready = false
        published = [:]
        // Close stdin to stop the worker, including any upgraded connections.
        process = nil
        try? input?.close()
        input = nil
    }

    private func start() {
        let worker = Process()
        let commands = Pipe()
        let output = Pipe()
        worker.executableURL = executable
        worker.standardInput = commands
        worker.standardOutput = output
        // A worker may exit between checking its state and writing new routes.
        let writer = commands.fileHandleForWriting
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        // PTY children must never inherit the writer and hold port 80 open on quit.
        _ = fcntl(writer.fileDescriptor, F_SETFD, FD_CLOEXEC)
        worker.terminationHandler = { [weak self] finished in
            DispatchQueue.main.async {
                guard let self, self.process === finished else { return }
                self.failed(finished.terminationStatus == 2
                    ? "Port 80 is in use. Check portly port 80. Retrying automatically."
                    : "Local HTTP proxy stopped (exit \(finished.terminationStatus)). Retrying automatically.")
            }
        }
        do {
            try worker.run()
            process = worker
            input = writer
        } catch {
            failed("Could not start the bundled local HTTP proxy. \(error.localizedDescription)")
            return
        }

        // The worker reports readiness only after binding both loopback families.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let message = try? output.fileHandleForReading.read(upToCount: 1), !message.isEmpty else { return }
            DispatchQueue.main.async {
                guard let self, self.process === worker else { return }
                self.ready = true
                self.workerError = nil
                self.publish()
                self.onChange?()
            }
        }
    }

    private func failed(_ reason: String) {
        disconnect()
        workerError = reason
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.desired.isEmpty else { return }
            self.retry = nil
            self.start()
        }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
        onChange?()
    }

    private func publish() {
        for name in desired.keys where records[name] == nil {
            records[name] = BonjourName(name) { [weak self] record in
                guard let self, self.records[name] === record else { return }
                self.sendRoutes()
                self.onChange?()
            }
        }
        sendRoutes()
    }

    private func sendRoutes() {
        let active = desired.filter { records[$0.key]?.ready == true }
        guard let input, active != published else { return }
        do {
            var data = try JSONEncoder().encode(active)
            data.append(0x0a)
            try input.write(contentsOf: data)
            published = active
        } catch {
            failed("Local HTTP proxy disconnected. Retrying automatically.")
        }
    }
}

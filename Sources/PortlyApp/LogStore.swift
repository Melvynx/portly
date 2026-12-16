import Foundation
import PortlyCore

/// Plain-text log tail for a server: an in-memory ring buffer for the API and a
/// rotating file on disk. The terminal keeps its own styled scrollback, so this
/// side deliberately strips ANSI so `portly logs` output is readable by an agent.
final class LogStore {
    private let serverID: String
    private var maxLines: Int
    private var maxBytes: Int
    private let queue: DispatchQueue
    /// Called on the log queue with every sanitized line, for startup
    /// diagnosis. Set once, right after init.
    var onLine: ((String) -> Void)?

    private var entries: [LogEntry] = []
    /// Sequence number of the newest entry. Never reset by `clear()`, so a
    /// follower's cursor stays valid.
    private var lastSeq = 0
    /// Kept as scalars, not Characters: Swift folds "\r\n" into a single
    /// grapheme cluster, so a Character-level search for "\n" never matches a
    /// PTY line ending.
    private var partial: [Unicode.Scalar] = []
    private var handle: FileHandle?
    private var bytesWritten: Int = 0

    init(serverID: String, maxLines: Int, maxMB: Int) {
        self.serverID = serverID
        self.maxLines = max(100, maxLines)
        self.maxBytes = max(1, maxMB) * 1_000_000
        self.queue = DispatchQueue(label: "dev.portly.log.\(serverID)")
        openFile()
        // First job on the serial queue, so history lands before new output.
        queue.async { self.loadHistory() }
    }

    // MARK: - Ingest

    func append(bytes: ArraySlice<UInt8>) {
        let chunk = String(decoding: bytes, as: UTF8.self)
        queue.async { self.ingest(chunk) }
    }

    /// Portly's own notes in the stream (start, restart, exit), so the log tail
    /// explains what happened without needing the UI.
    func note(_ message: String) {
        queue.async { self.ingest("[portly] \(message)\n") }
    }

    private func ingest(_ chunk: String) {
        partial.append(contentsOf: chunk.unicodeScalars)
        var cut = 0
        for (index, scalar) in partial.enumerated() where scalar == "\n" {
            // A PTY ends lines with CRLF; that trailing CR is a line ending, not
            // a carriage return that should wipe the line.
            var end = index
            if end > cut, partial[end - 1] == "\r" { end -= 1 }
            emitScalars(partial[cut..<end])
            cut = index + 1
        }
        if cut > 0 { partial.removeFirst(cut) }
        // A progress bar that only ever emits carriage returns would grow forever.
        if partial.count > 8000 {
            emitScalars(partial[...])
            partial.removeAll()
        }
    }

    private func emitScalars(_ scalars: ArraySlice<Unicode.Scalar>) {
        emit(LogStore.sanitize(String(String.UnicodeScalarView(scalars))))
    }

    private func emit(_ line: String) {
        lastSeq += 1
        let entry = LogEntry(seq: lastSeq, time: Date(), text: line)
        entries.append(entry)
        trimToLimit()
        writeToFile(entry)
        onLine?(line)
    }

    private func trimToLimit() {
        if entries.count > maxLines { entries.removeFirst(entries.count - maxLines) }
    }

    // MARK: - Read

    func tail(_ count: Int) -> [String] {
        queue.sync {
            let n = min(max(1, count), entries.count)
            return entries.suffix(n).map(\.text)
        }
    }

    /// Filtered entries plus the cursor to pass as `after` next time.
    func query(_ query: LogQuery) -> (entries: [LogEntry], nextSeq: Int) {
        queue.sync { LogFilter.apply(entries, query: query) }
    }

    func clear() {
        queue.async {
            self.entries.removeAll()
            self.partial.removeAll()
        }
    }

    func updateLimits(maxLines: Int, maxMB: Int) {
        queue.async {
            self.maxLines = max(100, maxLines)
            self.maxBytes = max(1, maxMB) * 1_000_000
            self.trimToLimit()
            if self.bytesWritten > self.maxBytes { self.rotate() }
        }
    }

    // MARK: - File

    private func openFile() {
        PortlyPaths.ensureDirectories()
        let url = PortlyPaths.logFile(forServer: serverID)
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: url)
        bytesWritten = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) .flatMap { $0 } ?? 0
        _ = try? handle?.seekToEnd()
    }

    private func writeToFile(_ entry: LogEntry) {
        guard let handle else { return }
        guard let data = LogFilter.fileLine(entry.text, at: entry.time).data(using: .utf8) else { return }
        try? handle.write(contentsOf: data)
        bytesWritten += data.count
        if bytesWritten > maxBytes { rotate() }
    }

    private func rotate() {
        try? handle?.close()
        handle = nil
        let url = PortlyPaths.logFile(forServer: serverID)
        let previous = url.deletingPathExtension().appendingPathExtension("1.log")
        try? FileManager.default.removeItem(at: previous)
        try? FileManager.default.moveItem(at: url, to: previous)
        bytesWritten = 0
        openFile()
    }

    /// Closes the log and deletes it with its rotated copy. Used when a
    /// temporary job is pruned, so finished jobs do not pile up on disk.
    func removeFiles() {
        queue.async {
            try? self.handle?.close()
            self.handle = nil
            self.bytesWritten = 0
            let url = PortlyPaths.logFile(forServer: self.serverID)
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: url.deletingPathExtension().appendingPathExtension("1.log"))
        }
    }

    /// The job id for a temporary job log (`tmp_ab12cd34.log` or its rotated
    /// `tmp_ab12cd34.1.log`), or nil for any other file.
    static func temporaryServerID(fromLogFileName name: String) -> String? {
        guard name.hasPrefix("tmp_"), name.hasSuffix(".log") else { return nil }
        var id = String(name.dropLast(".log".count))
        if id.hasSuffix(".1") { id = String(id.dropLast(2)) }
        return id
    }

    /// Deletes temporary job logs older than `maxAge` whose job is not live.
    /// Temporary jobs never survive a relaunch, so without this sweep their
    /// logs would stay on disk forever.
    @discardableResult
    static func sweepTemporaryLogs(
        in directory: URL = PortlyPaths.logsDirectory,
        olderThan maxAge: TimeInterval,
        excluding liveIDs: Set<String> = [],
        now: Date = Date()
    ) -> Int {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey]
        ) else { return 0 }
        var removed = 0
        for url in urls {
            guard let id = temporaryServerID(fromLogFileName: url.lastPathComponent),
                  !liveIDs.contains(id),
                  let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate,
                  now.timeIntervalSince(modified) >= maxAge else { continue }
            if (try? fm.removeItem(at: url)) != nil { removed += 1 }
        }
        return removed
    }

    // MARK: - Helpers

    /// Reloads the newest lines of the log files, so `portly logs` keeps its
    /// history across an app relaunch. Runs on `queue`.
    private func loadHistory() {
        let url = PortlyPaths.logFile(forServer: serverID)
        var loaded = LogStore.readTail(of: url, maxLines: maxLines)
        if loaded.count < maxLines {
            let previous = url.deletingPathExtension().appendingPathExtension("1.log")
            loaded = LogStore.readTail(of: previous, maxLines: maxLines - loaded.count) + loaded
        }
        guard !loaded.isEmpty else { return }
        // Output that raced in before the reload keeps its order after history.
        let live = entries
        entries = []
        lastSeq = 0
        for item in loaded + live.map({ ($0.time, $0.text) }) {
            lastSeq += 1
            entries.append(LogEntry(seq: lastSeq, time: item.0, text: item.1))
        }
        trimToLimit()
    }

    /// Up to `maxLines` trailing lines of a log file with their timestamps.
    static func readTail(of url: URL, maxLines: Int) -> [(Date, String)] {
        guard maxLines > 0,
              let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
        let modified = attributes?[.modificationDate] as? Date ?? Date()
        // Generous per-line budget, capped so a huge log never stalls a launch.
        let budget = UInt64(min(maxLines * 512, 16_000_000))
        let offset = size > budget ? size - budget : 0
        guard (try? handle.seek(toOffset: offset)) != nil,
              let data = try? handle.readToEnd(), !data.isEmpty else { return [] }
        var lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        if offset > 0, !lines.isEmpty { lines.removeFirst() }
        if lines.last == "" { lines.removeLast() }
        return lines.suffix(maxLines).map { LogFilter.parseFileLine($0, fallback: modified) }
    }

    /// Drops ANSI/VT escape sequences and resolves carriage returns so a
    /// progress bar collapses to its final state instead of a wall of garbage.
    static func sanitize(_ input: String) -> String {
        var out = String.UnicodeScalarView()
        let iterator = Array(input.unicodeScalars)
        var i = 0
        while i < iterator.count {
            let scalar = iterator[i]
            if scalar == "\u{1B}" {
                i += 1
                guard i < iterator.count else { break }
                let next = iterator[i]
                if next == "[" {
                    i += 1
                    // CSI: parameters then a final byte in @-~
                    while i < iterator.count, !("\u{40}"..."\u{7E}").contains(iterator[i]) { i += 1 }
                    i += 1
                } else if next == "]" {
                    // OSC: terminated by BEL or ESC \
                    i += 1
                    while i < iterator.count {
                        if iterator[i] == "\u{07}" { i += 1; break }
                        if iterator[i] == "\u{1B}", i + 1 < iterator.count, iterator[i + 1] == "\\" { i += 2; break }
                        i += 1
                    }
                } else {
                    i += 1
                }
                continue
            }
            if scalar == "\r" {
                out = String.UnicodeScalarView()
                i += 1
                continue
            }
            if scalar == "\u{07}" || scalar == "\u{08}" {
                i += 1
                continue
            }
            out.append(scalar)
            i += 1
        }
        return String(String.UnicodeScalarView(out))
    }
}

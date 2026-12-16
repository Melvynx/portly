import Foundation
import PortlyCore

/// Plain-text log tail for a server: an in-memory ring buffer for the API and a
/// rotating file on disk. The terminal keeps its own styled scrollback, so this
/// side deliberately strips ANSI so `portly logs` output is readable by an agent.
final class LogStore {
    private let fileURL: URL
    private var maxLines: Int
    private var maxBytes: Int
    private let queue: DispatchQueue
    /// Called on the log queue with every sanitized line, for startup
    /// diagnosis. Set once, right after init.
    var onLine: ((String) -> Void)?

    /// Ring buffer: once full, `oldest` is the slot of the oldest entry and
    /// a new entry overwrites it, so appending stays O(1).
    private var entries: [LogEntry] = []
    private var oldest = 0
    /// Sequence number of the newest entry. Never reset by `clear()`, so a
    /// follower's cursor stays valid.
    private var lastSeq = 0
    // Split on LF bytes: Swift treats CRLF as a single Character.
    private var partial: [UInt8] = []
    private var handle: FileHandle?
    private var bytesWritten: Int = 0

    init(serverID: String, maxLines: Int, maxMB: Int, fileURL: URL? = nil) {
        self.fileURL = fileURL ?? PortlyPaths.logFile(forServer: serverID)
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
        let previousCount = partial.count
        partial.append(contentsOf: chunk.utf8)
        var cut = 0
        var batch = Data()
        // One clock read and one ISO stamp per PTY read, shared by its lines.
        let now = Date()
        let stamp = LogFilter.fileStamp(now) + " "
        for index in previousCount..<partial.count where partial[index] == 10 {
            var end = index
            if end > cut, partial[end - 1] == 13 { end -= 1 }
            emit(partial[cut..<end], at: now, stamp: stamp, batch: &batch)
            cut = index + 1
        }
        if cut > 0 { partial.removeFirst(cut) }
        // Preserve the scalar limit for progress bars and non-ASCII lines.
        if partial.count > 8000, String(decoding: partial, as: UTF8.self).unicodeScalars.count > 8000 {
            emit(partial[...], at: now, stamp: stamp, batch: &batch)
            partial.removeAll()
        }
        flush(&batch)
    }

    private func emit(_ bytes: ArraySlice<UInt8>, at time: Date, stamp: String, batch: inout Data) {
        let raw = String(decoding: bytes, as: UTF8.self)
        let line = bytes.contains { $0 < 32 } ? LogStore.sanitize(raw) : raw
        lastSeq += 1
        let entry = LogEntry(seq: lastSeq, time: time, text: line)
        if entries.count < maxLines {
            entries.append(entry)
        } else {
            entries[oldest] = entry
            oldest = (oldest + 1) % maxLines
        }
        onLine?(line)

        guard handle != nil else { return }
        batch.append(contentsOf: stamp.utf8)
        batch.append(contentsOf: line.utf8)
        batch.append(10)
        // Rotate after exactly the line that crossed the limit, even if a
        // single PTY read spans several files.
        if bytesWritten + batch.count > maxBytes {
            flush(&batch)
            rotate()
        }
    }

    // MARK: - Read

    func tail(_ count: Int) -> [String] {
        queue.sync { orderedTail(count) }.map(\.text)
    }

    /// Filtered entries plus the cursor to pass as `after` next time. Only
    /// the snapshot is taken on the log queue; filtering runs on the caller,
    /// so a grep over a full buffer never delays ingestion.
    func query(_ query: LogQuery) -> (entries: [LogEntry], nextSeq: Int) {
        let snapshot = queue.sync { () -> [LogEntry] in
            // Sequence numbers are contiguous in the buffer, so a follower
            // only copies what it has not read, plus the entry at its cursor
            // that keeps `nextSeq` right when nothing is new. `since` filters
            // by time, so it keeps the whole buffer.
            let firstSeq = lastSeq - entries.count + 1
            if query.since == nil, let after = query.after, after >= firstSeq, after <= lastSeq {
                return orderedTail(lastSeq - after + 1)
            }
            return orderedTail(entries.count)
        }
        return LogFilter.apply(snapshot, query: query)
    }

    /// The newest `count` entries (at least one), oldest first. Runs on `queue`.
    private func orderedTail(_ count: Int) -> [LogEntry] {
        guard !entries.isEmpty else { return [] }
        let n = min(max(1, count), entries.count)
        let start = (oldest + entries.count - n) % entries.count
        let end = min(start + n, entries.count)
        var result = Array(entries[start..<end])
        result.append(contentsOf: entries.prefix(n - result.count))
        return result
    }

    func clear() {
        queue.async {
            self.entries.removeAll()
            self.oldest = 0
            self.partial.removeAll()
        }
    }

    func updateLimits(maxLines: Int, maxMB: Int) {
        queue.async {
            let limit = max(100, maxLines)
            if limit != self.maxLines {
                self.entries = self.orderedTail(limit)
                self.oldest = 0
                self.maxLines = limit
            }
            self.maxBytes = max(1, maxMB) * 1_000_000
            if self.bytesWritten > self.maxBytes { self.rotate() }
        }
    }

    // MARK: - File

    private func openFile() {
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let url = fileURL
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: url)
        bytesWritten = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) .flatMap { $0 } ?? 0
        _ = try? handle?.seekToEnd()
    }

    private func flush(_ batch: inout Data) {
        guard !batch.isEmpty else { return }
        try? handle?.write(contentsOf: batch)
        bytesWritten += batch.count
        batch.removeAll(keepingCapacity: true)
    }

    private func rotate() {
        try? handle?.close()
        handle = nil
        let url = fileURL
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
            let url = self.fileURL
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
        let url = fileURL
        var loaded = LogStore.readTail(of: url, maxLines: maxLines)
        if loaded.count < maxLines {
            let previous = url.deletingPathExtension().appendingPathExtension("1.log")
            loaded = LogStore.readTail(of: previous, maxLines: maxLines - loaded.count) + loaded
        }
        guard !loaded.isEmpty else { return }
        // Output that raced in before the reload keeps its order after history.
        let live = orderedTail(entries.count)
        let all = loaded + live.map { ($0.time, $0.text) }
        let merged = all.suffix(maxLines)
        lastSeq = all.count - merged.count
        entries = []
        entries.reserveCapacity(merged.count)
        for item in merged {
            lastSeq += 1
            entries.append(LogEntry(seq: lastSeq, time: item.0, text: item.1))
        }
        oldest = 0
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

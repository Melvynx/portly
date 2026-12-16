import Foundation

/// Reads and writes `~/.config/portly/config.json`, and watches it so a
/// hand-edit (or an agent writing the file directly) is picked up live.
public final class ConfigStore {
    public private(set) var config: PortlyConfig
    /// Called on the main queue after an external edit was loaded.
    public var onExternalChange: ((PortlyConfig) -> Void)?

    private let url: URL
    private var watcher: DispatchSourceFileSystemObject?
    private var watchedFD: Int32 = -1
    private let debounce = DispatchQueue(label: "dev.portly.config.watch")
    private var pendingReload: DispatchWorkItem?
    /// Set while we are writing, so our own save does not bounce back as an external change.
    private var selfWriteUntil: Date = .distantPast
    /// Set when config.json exists but could not be read or decoded. While set,
    /// every save throws so the unreadable file is never replaced by an empty config.
    public private(set) var loadError: ConfigStoreError?
    /// The last failed save, kept until `clearSaveError()` so callers can report it.
    public private(set) var lastSaveError: Error?

    public init(url: URL = PortlyPaths.configFile) {
        self.url = url
        PortlyPaths.ensureDirectories()
        self.config = PortlyConfig()
        switch ConfigStore.load(from: url) {
        case .loaded(let loaded):
            config = loaded
        case .missing:
            do {
                try ConfigStore.write(config, to: url)
            } catch {
                NSLog("Portly: could not create %@: %@", url.path, error.localizedDescription)
            }
        case .unreadable(let reason):
            let backup = ConfigStore.preserveUnreadable(at: url)
            loadError = .unreadable(path: url.path, backup: backup?.path, reason: reason)
            NSLog("Portly: %@", loadError?.localizedDescription ?? reason)
        }
    }

    // MARK: - IO

    enum LoadResult {
        case loaded(PortlyConfig)
        case missing
        case unreadable(String)
    }

    static func load(from url: URL) -> LoadResult {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        do {
            return .loaded(try decode(Data(contentsOf: url)))
        } catch let DecodingError.dataCorrupted(context) {
            return .unreadable(context.underlyingError?.localizedDescription ?? context.debugDescription)
        } catch let DecodingError.typeMismatch(_, context), let DecodingError.valueNotFound(_, context),
                let DecodingError.keyNotFound(_, context) {
            let path = context.codingPath.map(\.stringValue).joined(separator: ".")
            return .unreadable(path.isEmpty ? context.debugDescription : "\(path): \(context.debugDescription)")
        } catch {
            return .unreadable(error.localizedDescription)
        }
    }

    public static func read(from url: URL) -> PortlyConfig? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decode(data)
    }

    private static func decode(_ data: Data) throws -> PortlyConfig {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(PortlyConfig.self, from: data)
    }

    public static func backupURL(for url: URL) -> URL {
        url.appendingPathExtension("bak")
    }

    /// Copies an unreadable config to `config.json.corrupt-<timestamp>`, never deleting it.
    @discardableResult
    static func preserveUnreadable(at url: URL) -> URL? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let base = url.path + ".corrupt-" + formatter.string(from: Date())
        var target = URL(fileURLWithPath: base)
        var suffix = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = URL(fileURLWithPath: "\(base)-\(suffix)")
            suffix += 1
        }
        do {
            try FileManager.default.copyItem(at: url, to: target)
            return target
        } catch {
            NSLog("Portly: could not back up %@: %@", url.path, error.localizedDescription)
            return nil
        }
    }

    /// Writes atomically (temp file + rename). The file being replaced is kept
    /// first: as `config.json.bak` when it is a valid config, or as
    /// `config.json.corrupt-<timestamp>` when it is not. If that copy fails,
    /// nothing is overwritten.
    public static func write(_ config: PortlyConfig, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(config)
        PortlyPaths.ensureDirectories()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: url.path) {
            let previous = try Data(contentsOf: url)
            if previous != data {
                if (try? decode(previous)) != nil {
                    try previous.write(to: backupURL(for: url), options: .atomic)
                } else if preserveUnreadable(at: url) == nil {
                    throw ConfigStoreError.backupFailed(path: url.path)
                }
            }
        }
        try data.write(to: url, options: .atomic)
    }

    public func save() throws {
        do {
            if let loadError { throw loadError }
            selfWriteUntil = Date().addingTimeInterval(1.0)
            try ConfigStore.write(config, to: url)
        } catch {
            lastSaveError = error
            NSLog("Portly: config not saved: %@", error.localizedDescription)
            throw error
        }
        // Atomic writes replace the inode, so the old watch is now dangling.
        restartWatchIfNeeded()
    }

    /// Applies `block` and saves. If the save fails the in-memory config is
    /// rolled back to what is on disk, the error is kept in `lastSaveError`,
    /// and `false` is returned.
    @discardableResult
    public func mutate(_ block: (inout PortlyConfig) -> Void) -> Bool {
        let previous = config
        block(&config)
        do {
            try save()
            return true
        } catch {
            config = previous
            return false
        }
    }

    public func clearSaveError() {
        lastSaveError = nil
    }

    public func reloadFromDisk() {
        if let fresh = ConfigStore.read(from: url) {
            config = fresh
            loadError = nil
        }
    }

    // MARK: - Watching

    public func startWatching() {
        stopWatching()
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        watchedFD = fd
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .extend],
            queue: debounce
        )
        source.setEventHandler { [weak self] in
            self?.scheduleReload()
        }
        source.setCancelHandler { [fd] in close(fd) }
        watcher = source
        source.resume()
    }

    public func stopWatching() {
        watcher?.cancel()
        watcher = nil
        watchedFD = -1
    }

    private func restartWatchIfNeeded() {
        guard watcher != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.startWatching()
        }
    }

    private func scheduleReload() {
        pendingReload?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // Re-arm on the new inode after an atomic replace.
            DispatchQueue.main.async { self.startWatching() }
            guard Date() > self.selfWriteUntil else { return }
            guard let fresh = ConfigStore.read(from: self.url) else { return }
            DispatchQueue.main.async {
                self.config = fresh
                self.loadError = nil
                self.onExternalChange?(fresh)
            }
        }
        pendingReload = work
        debounce.asyncAfter(deadline: .now() + 0.35, execute: work)
    }
}

public enum ConfigStoreError: LocalizedError, Equatable {
    /// config.json exists but could not be read or decoded.
    case unreadable(path: String, backup: String?, reason: String)
    /// The file about to be replaced could not be backed up first.
    case backupFailed(path: String)

    public var errorDescription: String? {
        switch self {
        case .unreadable(let path, let backup, let reason):
            let copy = backup.map { " A copy was saved to \($0)." } ?? ""
            return "Could not read \(path) (\(reason)), so Portly will not overwrite it.\(copy)"
                + " Fix or restore the file (config.json.bak holds the last good version); Portly reloads it automatically."
        case .backupFailed(let path):
            return "Could not back up \(path) before saving, so it was left untouched."
        }
    }
}

import Foundation

/// Persists the user's most recently selected ZMODEM download (and upload) directory
/// and resolves collision-free destination file URLs.
final class ZModemPreferences {
    static let lastDownloadDirectoryKey = "quickterm.zmodem.lastDownloadDirectory"
    static let lastUploadDirectoryKey = "quickterm.zmodem.lastUploadDirectory"

    static let shared = ZModemPreferences()

    /// File-backed override for a second / Debug instance launched with `--state-file`, keeping
    /// ZMODEM directory memory persisted across Debug relaunches without touching the production
    /// app's `UserDefaults.standard` domain.
    nonisolated(unsafe) static var overrideFileURL: URL?

    private struct StoredPaths: Codable {
        var lastDownloadDirectory: String?
        var lastUploadDirectory: String?
    }

    private let lock = NSLock()
    private let defaults: UserDefaults?
    private let fileManager: FileManager
    private let fallbackDownloadsURL: URL
    private let fileURL: URL?

    /// - Parameters:
    ///   - defaults: Backing `UserDefaults`. Pass `nil` to avoid writing to disk (automatically
    ///     used for `shared` when running inside XCTest so tests never pollute real user defaults).
    ///   - fileManager: File manager used for directory existence and collision checks.
    ///   - fallbackDownloadsURL: Fallback directory when no remembered directory exists or is missing.
    ///   - fileURL: Optional JSON file backing store (takes precedence over `UserDefaults`).
    init(
        defaults: UserDefaults? = AppDelegate.isRunningTests ? nil : .standard,
        fileManager: FileManager = .default,
        fallbackDownloadsURL: URL? = nil,
        fileURL: URL? = nil
    ) {
        self.defaults = defaults
        self.fileManager = fileManager
        self.fallbackDownloadsURL = fallbackDownloadsURL
            ?? fileManager.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser
        self.fileURL = fileURL
    }

    private var activeFileURL: URL? {
        fileURL ?? (self === Self.shared ? Self.overrideFileURL : nil)
    }

    private func loadStoredPath(key: String, field: KeyPath<StoredPaths, String?>) -> String? {
        if let url = activeFileURL {
            lock.lock()
            defer { lock.unlock() }
            guard let data = try? Data(contentsOf: url),
                  let stored = try? JSONDecoder().decode(StoredPaths.self, from: data) else {
                return nil
            }
            return stored[keyPath: field]
        }
        return defaults?.string(forKey: key)
    }

    private func saveStoredPath(_ path: String, key: String, field: WritableKeyPath<StoredPaths, String?>) {
        if let url = activeFileURL {
            lock.lock()
            defer { lock.unlock() }
            var stored = (try? Data(contentsOf: url))
                .flatMap { try? JSONDecoder().decode(StoredPaths.self, from: $0) }
                ?? StoredPaths()
            stored[keyPath: field] = path
            try? fileManager.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if let encoded = try? JSONEncoder().encode(stored) {
                try? encoded.write(to: url, options: .atomic)
            }
            return
        }
        defaults?.set(path, forKey: key)
    }

    /// Resolve the initial directory for the download folder picker:
    /// 1. Last selected download directory if it still exists and is a directory;
    /// 2. Otherwise ~/Downloads (or home directory if ~/Downloads is absent).
    func resolvedDownloadDirectory() -> URL {
        if let stored = loadStoredPath(key: Self.lastDownloadDirectoryKey, field: \.lastDownloadDirectory),
           !stored.isEmpty {
            let expanded = (stored as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
                return URL(fileURLWithPath: expanded, isDirectory: true)
            }
        }
        var isDir: ObjCBool = false
        if fileManager.fileExists(atPath: fallbackDownloadsURL.path, isDirectory: &isDir), isDir.boolValue {
            return fallbackDownloadsURL
        }
        return fileManager.homeDirectoryForCurrentUser
    }

    func rememberDownloadDirectory(_ url: URL) {
        saveStoredPath(
            url.standardizedFileURL.path,
            key: Self.lastDownloadDirectoryKey,
            field: \.lastDownloadDirectory
        )
    }

    /// Resolve the last directory used when picking files to upload, if still present.
    func resolvedUploadDirectory() -> URL? {
        guard let stored = loadStoredPath(key: Self.lastUploadDirectoryKey, field: \.lastUploadDirectory),
              !stored.isEmpty else { return nil }
        let expanded = (stored as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        return URL(fileURLWithPath: expanded, isDirectory: true)
    }

    func rememberUploadDirectory(_ url: URL) {
        saveStoredPath(
            url.standardizedFileURL.path,
            key: Self.lastUploadDirectoryKey,
            field: \.lastUploadDirectory
        )
    }

    /// Return a collision-free destination URL inside `directory` for `filename` using
    /// Finder-style auto-renaming (`name (1).ext`, preserving compound `.tar.*` extensions).
    func uniqueDestinationURL(in directory: URL, filename: String) -> URL {
        let safe = ZModemFileMetadata.sanitizedFilename(from: filename)
        let first = directory.appendingPathComponent(safe)
        if !fileManager.fileExists(atPath: first.path) {
            return first
        }

        let (stem, ext) = Self.splitFilename(safe)
        var counter = 1
        while counter < 10_000 {
            let candidateName = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            let candidate = directory.appendingPathComponent(candidateName)
            if !fileManager.fileExists(atPath: candidate.path) {
                return candidate
            }
            counter += 1
        }
        let fallbackName = ext.isEmpty
            ? "\(stem) (\(UUID().uuidString.prefix(8)))"
            : "\(stem) (\(UUID().uuidString.prefix(8))).\(ext)"
        return directory.appendingPathComponent(fallbackName)
    }

    private static let compoundArchiveSuffixes = [
        ".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst", ".tar.lz", ".tar.lz4",
    ]

    static func splitFilename(_ filename: String) -> (stem: String, ext: String) {
        let lower = filename.lowercased()
        for suffix in compoundArchiveSuffixes where lower.hasSuffix(suffix) && filename.count > suffix.count {
            let cut = filename.index(filename.endIndex, offsetBy: -suffix.count)
            let stem = String(filename[..<cut])
            let ext = String(filename[filename.index(after: cut)...])
            return (stem, ext)
        }
        // Keep leading dotfiles like `.env` intact with no extension.
        if filename.hasPrefix("."), filename.dropFirst().contains(".") == false {
            return (filename, "")
        }
        let ns = filename as NSString
        let ext = ns.pathExtension
        if ext.isEmpty {
            return (filename, "")
        }
        return (ns.deletingPathExtension, ext)
    }
}

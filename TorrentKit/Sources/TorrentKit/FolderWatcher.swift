import Foundation

public struct WatchSettings: Codable, Sendable, Equatable {
    public var isEnabled = false
    public var folder: URL?
    /// Discards the .torrent file only, never the downloaded data.
    public var deleteAfterAdding = false
    public init() {}
}

/// Finds new .torrent files in a folder. Call `scan` every couple of seconds.
///
/// Polling is deliberate: it also works on network volumes, and comparing two
/// scans is how a file that is still being written is told from a finished one.
public actor FolderWatcher {
    public struct Result: Sendable, Equatable {
        public var added = 0
        /// Set while the folder can't be read, for example when a drive is unplugged.
        public var folderError: String?
        /// Files that were given up on. Each is reported once.
        public var problems: [String] = []
    }

    /// Changes when a file is rewritten, so a corrected file is tried again.
    private struct Fingerprint: Codable, Equatable {
        var size: Int
        var modified: Date
    }

    /// libtorrent refuses anything larger, so don't read it into memory.
    private static let maxSize = 10_000_000

    private let stateFile: URL
    private let discard: @Sendable (URL) throws -> Void
    private var handled: [String: Fingerprint]
    private var lastSeen: [String: Fingerprint] = [:]
    private var isScanning = false

    /// - Parameters:
    ///   - stateFile: remembers handled files, so a relaunch doesn't bring back
    ///     torrents the user has since removed.
    ///   - discard: gets rid of a .torrent file once it has been added.
    public init(stateFile: URL, discard: @escaping @Sendable (URL) throws -> Void) {
        self.stateFile = stateFile
        self.discard = discard
        handled = (try? Data(contentsOf: stateFile))
            .flatMap { try? JSONDecoder().decode([String: Fingerprint].self, from: $0) } ?? [:]
    }

    public func scan(_ folder: URL, deleteAfterAdding: Bool,
                     add: @Sendable (Data) async throws -> Void) async -> Result {
        var result = Result()
        // `add` suspends, so a second caller could otherwise add a file twice.
        guard !isScanning else { return result }
        isScanning = true
        defer { isScanning = false }

        let found: [String: Fingerprint]
        do { found = try torrentFiles(in: folder) } catch {
            result.folderError = error.localizedDescription
            return result
        }

        let before = handled
        // Forget files that are gone. Other folders' entries stay, in case the
        // user switches back.
        handled = handled.filter { path, _ in
            URL(fileURLWithPath: path).deletingLastPathComponent().path != folder.path || found[path] != nil
        }

        for (path, fingerprint) in found.sorted(by: { $0.key < $1.key })
        where handled[path] != fingerprint && lastSeen[path] == fingerprint {
            let url = URL(fileURLWithPath: path)
            do {
                guard fingerprint.size <= Self.maxSize else {
                    throw TorrentError(message: "The file is too large to be a torrent.")
                }
                try await add(Data(contentsOf: url))
                result.added += 1
            } catch let error as TorrentError where error.kind == .notRunning {
                continue // starting up or quitting; try again on a later scan
            } catch let error as TorrentError where error.kind == .duplicate {
                // Already in the list, so the file has served its purpose.
            } catch {
                handled[path] = fingerprint
                result.problems.append("\(url.lastPathComponent): \(error.localizedDescription)")
                continue
            }
            handled[path] = fingerprint
            if deleteAfterAdding {
                do { try discard(url) } catch {
                    result.problems.append(
                        "Added \(url.lastPathComponent) but couldn't delete it: \(error.localizedDescription)")
                }
            }
        }
        lastSeen = found
        if handled != before { save() }
        return result
    }

    private func torrentFiles(in folder: URL) throws -> [String: Fingerprint] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let urls = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)
        var files: [String: Fingerprint] = [:]
        for url in urls where url.pathExtension.lowercased() == "torrent" {
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true,
                  let size = values.fileSize, size > 0,
                  let modified = values.contentModificationDate else { continue }
            files[folder.appendingPathComponent(url.lastPathComponent).path] = Fingerprint(size: size, modified: modified)
        }
        return files
    }

    private func save() {
        if let data = try? JSONEncoder().encode(handled) { try? data.write(to: stateFile, options: .atomic) }
    }
}

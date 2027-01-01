import Foundation

/// The files a torrent keeps on disk, for moving them to the Trash.
struct DownloadedFiles: Sendable, Equatable {
    var folder: URL
    /// Relative to `folder`.
    var paths: [String]

    /// What to move to the Trash: the torrent's own folder in one piece, or just
    /// its files if something else is in there too.
    func items() -> [URL] {
        let known = Set(paths)
        var seen: Set<String> = []
        return paths.flatMap { path -> [URL] in
            let top = String(path.prefix { $0 != "/" })
            guard top != path else { return existing([path]) }
            guard seen.insert(top).inserted else { return [] }
            if holdsOnly(known, in: top) { return existing([top]) }
            return existing(paths.filter { $0.hasPrefix(top + "/") })
        }
    }

    private func existing(_ paths: [String]) -> [URL] {
        paths.map(folder.appendingPathComponent).filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func holdsOnly(_ known: Set<String>, in top: String) -> Bool {
        let root = folder.appendingPathComponent(top)
        guard let contents = FileManager.default.enumerator(atPath: root.path) else { return false }
        for case let path as String in contents {
            // Finder leaves these behind in folders it has shown.
            if (path as NSString).lastPathComponent == ".DS_Store" { continue }
            var isFolder: ObjCBool = false
            _ = FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path, isDirectory: &isFolder)
            if !isFolder.boolValue, !known.contains("\(top)/\(path)") { return false }
        }
        return true
    }
}

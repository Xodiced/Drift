import Foundation

/// On-disk state: one `<uuid>.fastresume` per torrent, plus the DHT routing table,
/// the queue order, and which torrents may seed past the ratio limit.
/// A resume file is self-contained (metadata, save path, paused state, stats),
/// so the directory is the library and there is no index to fall out of sync.
struct ResumeStore: Sendable {
    let directory: URL

    private var torrents: URL { directory.appendingPathComponent("Torrents", isDirectory: true) }
    private var session: URL { directory.appendingPathComponent("session.state") }

    private var queue: URL { directory.appendingPathComponent("queue.json") }
    private var unlimited: URL { directory.appendingPathComponent("unlimited.json") }

    init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: torrents, withIntermediateDirectories: true)
    }

    private func url(_ id: UUID) -> URL {
        torrents.appendingPathComponent("\(id.uuidString).fastresume")
    }

    /// Every saved torrent, in queue order. Resume files don't record the order,
    /// but libtorrent queues torrents in the order they are added.
    func loadAll() -> [(id: UUID, data: Data)] {
        let files = (try? FileManager.default.contentsOfDirectory(at: torrents, includingPropertiesForKeys: nil)) ?? []
        let order = (try? JSONDecoder().decode([UUID].self, from: Data(contentsOf: queue))) ?? []
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let saved: [(id: UUID, data: Data)] = files.compactMap { file in
            guard file.pathExtension == "fastresume",
                  let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  let data = try? Data(contentsOf: file) else { return nil }
            return (id, data)
        }
        return saved.sorted { (rank[$0.id] ?? .max, $0.id.uuidString) < (rank[$1.id] ?? .max, $1.id.uuidString) }
    }

    func save(_ data: Data, for id: UUID) throws { try data.write(to: url(id), options: .atomic) }
    func delete(_ id: UUID) { try? FileManager.default.removeItem(at: url(id)) }

    func saveQueue(_ order: [UUID]) { try? JSONEncoder().encode(order).write(to: queue, options: .atomic) }

    func loadUnlimited() -> Set<UUID> {
        (try? JSONDecoder().decode(Set<UUID>.self, from: Data(contentsOf: unlimited))) ?? []
    }
    func saveUnlimited(_ ids: Set<UUID>) { try? JSONEncoder().encode(ids).write(to: unlimited, options: .atomic) }

    func loadSession() -> Data? { try? Data(contentsOf: session) }
    func saveSession(_ data: Data) throws { try data.write(to: session, options: .atomic) }
}

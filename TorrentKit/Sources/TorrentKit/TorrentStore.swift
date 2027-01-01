import Foundation
import Observation

/// Main-actor view of the engine for SwiftUI.
@MainActor @Observable
public final class TorrentStore {
    public private(set) var torrents: [Torrent] = []
    public private(set) var listenPort: Int?
    /// Shown to the user, then cleared by setting it back to nil.
    public var alert: String?

    @ObservationIgnored public var onNotice: ((TorrentNotice) -> Void)?
    /// Notices held until the torrent's details (its name above all) are current.
    @ObservationIgnored private var held: [(id: UUID, kind: TorrentNotice.Kind)] = []
    @ObservationIgnored private let engine: TorrentEngine
    @ObservationIgnored private var removed: Set<UUID> = []

    public init(engine: TorrentEngine) { self.engine = engine }

    public var downloadRate: Int { torrents.reduce(0) { $0 + $1.downloadRate } }
    public var uploadRate: Int { torrents.reduce(0) { $0 + $1.uploadRate } }
    public subscript(id: UUID) -> Torrent? { torrents.first { $0.id == id } }

    /// Runs until the engine shuts down.
    public func run() async {
        do { try await engine.start() } catch {
            alert = "The torrent engine couldn't start: \(error.localizedDescription)"
            return
        }
        for await event in engine.events { handle(event) }
    }

    public func shutdown() async { await engine.shutdown() }

    public func add(_ source: TorrentSource, options: AddOptions) async throws {
        try await engine.add(source, options: options)
    }
    public func contents(of source: TorrentSource) async throws -> TorrentContents {
        try await engine.contents(of: source)
    }
    public func remove(_ ids: some Sequence<UUID>, trashFiles: Bool) {
        perform(ids) { await $0.remove($1, trashFiles: trashFiles) }
    }
    public func move(_ ids: some Sequence<UUID>, to folder: URL) {
        perform(ids) { await $0.move($1, to: folder) }
    }
    public func pause(_ ids: some Sequence<UUID>) { perform(ids) { await $0.pause($1) } }
    public func resume(_ ids: some Sequence<UUID>) { perform(ids) { await $0.resume($1) } }
    public func recheck(_ ids: some Sequence<UUID>) { perform(ids) { await $0.recheck($1) } }
    public func reannounce(_ ids: some Sequence<UUID>) { perform(ids) { await $0.reannounce($1) } }
    public func setSequential(_ on: Bool, for ids: some Sequence<UUID>) {
        perform(ids) { await $0.setSequential(on, for: $1) }
    }

    /// Unfinished torrents, next to download first.
    public var queue: [UUID] {
        torrents.filter { $0.queuePosition != nil }.sorted { $0.queueOrder < $1.queueOrder }.map(\.id)
    }
    public func setQueue(_ order: [UUID]) {
        guard order != queue else { return }
        Task { [engine] in await engine.setQueueOrder(order) }
    }
    public func setPriority(_ priority: TorrentFile.Priority, file: Int, of id: UUID) {
        perform([id]) { await $0.setPriority(priority, file: file, of: $1) }
    }
    public func apply(_ settings: EngineSettings) {
        Task { [engine] in await engine.apply(settings) }
    }
    public func details(for id: UUID) async -> TorrentDetails { await engine.details(for: id) }
    public func magnetLink(for id: UUID) async -> String? { await engine.magnetLink(for: id) }

    private func perform(_ ids: some Sequence<UUID>,
                         _ action: @escaping @Sendable (TorrentEngine, UUID) async -> Void) {
        let ids = Array(ids)
        Task { [engine] in for id in ids { await action(engine, id) } }
    }

    private func handle(_ event: TorrentEvent) {
        switch event {
        case .updated(let changed):
            // Work on a copy so observers are notified once per batch.
            var all = torrents
            for torrent in changed where !removed.contains(torrent.id) {
                if let index = all.firstIndex(where: { $0.id == torrent.id }) {
                    all[index] = torrent
                } else {
                    all.append(torrent)
                }
            }
            if all != torrents { torrents = all }
            releaseNotices(for: Set(changed.map(\.id)))
        case .added(let id):
            held.append((id, .added))
        case .removed(let id):
            removed.insert(id)
            torrents.removeAll { $0.id == id }
            held.removeAll { $0.id == id }
        case .finished(let id):
            held.append((id, .finished))
            // The final update may already have arrived, with no more to come.
            if self[id]?.isComplete == true { releaseNotices(for: [id]) }
        case .failed(let id, let message):
            alert = "\(self[id]?.name ?? "A torrent"): \(message)"
            if let torrent = self[id] { onNotice?(TorrentNotice(kind: .failed, torrent: torrent, message: message)) }
        case .listening(let port):
            listenPort = port
        case .warning(let message):
            alert = message
        }
    }

    private func releaseNotices(for ids: Set<UUID>) {
        let ready = held.filter { ids.contains($0.id) }
        held.removeAll { ids.contains($0.id) }
        for notice in ready {
            if let torrent = self[notice.id] { onNotice?(TorrentNotice(kind: notice.kind, torrent: torrent)) }
        }
    }
}

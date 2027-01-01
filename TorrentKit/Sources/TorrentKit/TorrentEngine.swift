import CTorrentBridge
import Dispatch
import Foundation

/// Owns the libtorrent session.
///
/// Runs on its own serial queue instead of the shared concurrency pool, because
/// many libtorrent calls block until its network thread answers.
public actor TorrentEngine {
    private let executor = QueueExecutor(label: "TorrentEngine")
    public nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

    /// Single consumer. Finishes when the engine shuts down.
    public nonisolated let events: AsyncStream<TorrentEvent>
    private let continuation: AsyncStream<TorrentEvent>.Continuation

    private let store: ResumeStore
    private var settings: EngineSettings
    private var session: Session?
    private var ticker: Task<Void, Never>?
    /// Torrents that exist only to fetch a magnet link's file list. Never shown or saved.
    private var previews: Set<UUID> = []
    private var fetchedPreviews: Set<UUID> = []
    /// As libtorrent last reported them.
    private var torrents: [UUID: Torrent] = [:]
    private var savedQueue: [UUID] = []
    /// Torrents the user resumed past the seeding limit.
    private var unlimited: Set<UUID> = []
    /// Where torrents are being moved to.
    private var moving: [UUID: URL] = [:]
    /// Torrents to remove, and their files to trash, once they have been moved.
    private var trashAfterMove: Set<UUID> = []
    /// Files of removed torrents, waiting for libtorrent to close them.
    private var closing: [UUID: DownloadedFiles] = [:]
    private let trash: @Sendable (URL) throws -> Void

    public static var libtorrentVersion: String { String(cString: tb_libtorrent_version()) }

    /// - Parameters:
    ///   - directory: where resume data and session state are kept.
    ///   - trash: moves a file or folder to the Trash.
    public init(directory: URL, settings: EngineSettings = .init(),
                trash: @escaping @Sendable (URL) throws -> Void) throws {
        self.store = try ResumeStore(directory: directory)
        self.trash = trash
        self.settings = settings
        (events, continuation) = AsyncStream.makeStream()
    }

    // MARK: Lifecycle

    /// Opens the session and reloads every saved torrent.
    public func start() throws {
        guard session == nil else { return }
        let session = try Session(settings: settings, state: store.loadSession()) { [weak self] in
            Task { await self?.drain() }
        }
        self.session = session
        if settings.isPaused { tb_session_pause(session.raw) }

        unlimited = store.loadUnlimited()
        for saved in store.loadAll() {
            do {
                try session.add(saved.id, TB_SOURCE_RESUME, saved.data)
            } catch {
                // Leave the file alone so the torrent can still be recovered.
                continuation.yield(.warning("Couldn't restore a torrent: \(error.localizedDescription)"))
            }
        }

        ticker = Task { [weak self] in
            var ticks = 0
            while !Task.isCancelled {
                await self?.tick(ticks)
                ticks += 1
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Saves everything and closes the session. Await this before the process exits.
    /// Files being moved are finished first, however long that takes: stopping
    /// halfway would leave the torrent pointing at the wrong folder.
    public func shutdown(timeout: Duration = .seconds(10)) async {
        ticker?.cancel()
        ticker = nil
        guard let session else { return }
        // Pausing the session leaves each torrent's own paused flag untouched.
        tb_session_pause(session.raw)
        for id in previews { tb_torrent_remove(session.raw, id.c) }
        while !moving.isEmpty {
            drain()
            try? await Task.sleep(for: .milliseconds(20))
        }
        tb_session_post_updates(session.raw)
        tb_session_save_all(session.raw)

        let deadline = ContinuousClock.now + timeout
        while tb_session_pending_saves(session.raw) > 0 || !closing.isEmpty, ContinuousClock.now < deadline {
            drain()
            try? await Task.sleep(for: .milliseconds(20))
        }
        drain()
        saveSessionState()
        saveQueue()
        self.session = nil
        session.close()
        for files in closing.values { moveToTrash(files) }
        closing = [:]
        continuation.finish()
    }

    public func apply(_ settings: EngineSettings) {
        let limitChanged = settings.seedRatioLimit != self.settings.seedRatioLimit
        let pauseChanged = settings.isPaused != self.settings.isPaused
        self.settings = settings
        guard let session else { return }
        withCSettings(settings) { tb_session_apply(session.raw, $0) }
        if pauseChanged {
            if settings.isPaused { tb_session_pause(session.raw) } else { tb_session_resume(session.raw) }
            // libtorrent doesn't count this as a change to the torrents.
            continuation.yield(.updated(torrents.values.map(shown)))
        }
        if limitChanged {
            // A new limit applies to everything, whatever was resumed under the old one.
            setUnlimited([])
            stopSeeding(Array(torrents.values))
        }
    }

    // MARK: Torrents

    /// A web address is downloaded first; cancel the task to give up.
    @discardableResult
    public func add(_ source: TorrentSource, options: AddOptions) async throws -> UUID {
        var source = source
        if case .web(let url) = source {
            source = .file(try await TorrentFileDownload.data(from: url))
            try Task.checkCancellation()
        }
        let session = try running()
        let id = UUID()
        switch source {
        case .file(let data): try session.add(id, TB_SOURCE_TORRENT, data, options)
        case .magnet(let uri): try session.add(id, TB_SOURCE_MAGNET, Data(uri.utf8), options)
        case .resolved(let data): try session.add(id, TB_SOURCE_SNAPSHOT, data, options)
        case .web: preconditionFailure("Downloaded above")
        }
        // Save now, so a crash in the next minute doesn't lose the torrent.
        tb_torrent_save(session.raw, id.c)
        tb_session_post_updates(session.raw)
        continuation.yield(.added(id))
        return id
    }

    /// Reads a .torrent file without adding it.
    public static func inspect(_ data: Data) throws -> TorrentContents {
        try inspect(data, TB_SOURCE_TORRENT, as: .file(data))
    }

    /// The files in a torrent that isn't added yet, whatever it comes from.
    public func contents(of source: TorrentSource) async throws -> TorrentContents {
        switch source {
        case .file(let data): try Self.inspect(data)
        case .resolved(let data): try Self.inspect(data, TB_SOURCE_SNAPSHOT, as: source)
        case .magnet(let uri): try await resolve(magnet: uri)
        case .web(let url): try Self.inspect(try await TorrentFileDownload.data(from: url))
        }
    }

    /// Fetches a magnet link's file list from its peers without downloading any
    /// files. Waits as long as that takes; cancel the task to give up.
    public func resolve(magnet: String) async throws -> TorrentContents {
        let id = UUID()
        let paused = TorrentError(message: "Transfers are paused by the schedule, so the file list can't be fetched now.")
        if settings.isPaused { throw paused }
        try running().add(id, TB_SOURCE_MAGNET, Data(magnet.utf8),
                          AddOptions(folder: FileManager.default.temporaryDirectory), metadataOnly: true)
        previews.insert(id)
        defer {
            previews.remove(id)
            fetchedPreviews.remove(id)
            if let session { tb_torrent_remove(session.raw, id.c) }
        }
        while !fetchedPreviews.contains(id) {
            try await Task.sleep(for: .milliseconds(100))
            _ = try running()
            if settings.isPaused { throw paused }
        }
        let raw = try running().raw
        let snapshot = collect { tb_torrent_snapshot(raw, id.c, $0, $1) }
        return try Self.inspect(snapshot, TB_SOURCE_SNAPSHOT, as: .resolved(snapshot))
    }

    /// - Parameter trashFiles: also moves the downloaded files to the Trash.
    public func remove(_ id: UUID, trashFiles: Bool) {
        guard let session else { return }
        if trashFiles, moving[id] != nil {
            // Until the move ends, the files are in two places.
            trashAfterMove.insert(id)
            return
        }
        let files = trashFiles ? torrents[id].map {
            DownloadedFiles(folder: $0.savePath, paths: details(for: id).files.map(\.path))
        } : nil
        guard tb_torrent_remove(session.raw, id.c) else { return }
        // A magnet link without metadata has no files, and nothing to wait for.
        if let files, !files.paths.isEmpty { closing[id] = files }
        store.delete(id)
        torrents[id] = nil
        moving[id] = nil
        trashAfterMove.remove(id)
        setUnlimited(unlimited.subtracting([id]))
        continuation.yield(.removed(id))
    }

    /// Moves the downloaded files to another folder, where the torrent carries on.
    /// Never replaces a file that is already there.
    public func move(_ id: UUID, to folder: URL) {
        guard let session, let torrent = torrents[id], moving[id] == nil,
              folder.resolvingSymlinksInPath().path != torrent.savePath.resolvingSymlinksInPath().path,
              tb_torrent_move(session.raw, id.c, folder.path) else { return }
        moving[id] = folder
        continuation.yield(.updated([shown(torrent)]))
    }

    public func pause(_ id: UUID) { change(id) { tb_torrent_pause($0, $1) } }
    /// Resuming a torrent that reached the seeding limit lets it seed past it.
    public func resume(_ id: UUID) {
        if let torrent = torrents[id], reachedSeedingLimit(torrent) { setUnlimited(unlimited.union([id])) }
        change(id) { tb_torrent_resume($0, $1) }
    }
    public func recheck(_ id: UUID) { change(id) { tb_torrent_recheck($0, $1) } }
    public func reannounce(_ id: UUID) { change(id) { tb_torrent_reannounce($0, $1) } }
    public func setSequential(_ on: Bool, for id: UUID) {
        change(id) { tb_torrent_set_sequential($0, $1, on) }
    }
    /// Reorders the queue. Torrents left out keep their order after these.
    public func setQueueOrder(_ ids: [UUID]) {
        guard let session else { return }
        // Front to back, so each move leaves the ones already placed alone.
        for (position, id) in ids.enumerated() {
            tb_torrent_set_queue_position(session.raw, id.c, Int32(position))
        }
        tb_session_post_updates(session.raw)
    }
    public func setPriority(_ priority: TorrentFile.Priority, file: Int, of id: UUID) {
        change(id) { tb_torrent_set_file_priority($0, $1, Int32(file), Int32(priority.rawValue)) }
    }

    public func details(for id: UUID) -> TorrentDetails {
        var details = TorrentDetails()
        guard let session else { return details }
        withUnsafeMutablePointer(to: &details) { pointer in
            tb_torrent_files(session.raw, id.c, { context, file in
                let file = file!.pointee
                context!.assumingMemoryBound(to: TorrentDetails.self).pointee.files.append(TorrentFile(
                    id: Int(file.index), path: String(cString: file.path), size: file.size,
                    bytesDone: file.done, priority: .init(level: file.priority)))
            }, pointer)
            tb_torrent_peers(session.raw, id.c, { context, peer in
                let peer = peer!.pointee
                context!.assumingMemoryBound(to: TorrentDetails.self).pointee.peers.append(Peer(
                    address: String(cString: peer.address), client: String(cString: peer.client),
                    progress: peer.progress, downloadRate: Int(peer.download_rate),
                    uploadRate: Int(peer.upload_rate), isEncrypted: peer.encrypted, isSeed: peer.seed))
            }, pointer)
            tb_torrent_trackers(session.raw, id.c, { context, tracker in
                let tracker = tracker!.pointee
                let status: Tracker.Status = tracker.updating ? .updating
                    : tracker.working ? .working : tracker.fails > 0 ? .failing : .idle
                context!.assumingMemoryBound(to: TorrentDetails.self).pointee.trackers.append(Tracker(
                    url: String(cString: tracker.url), tier: Int(tracker.tier), status: status,
                    message: String(cString: tracker.message)))
            }, pointer)
        }
        return details
    }

    public func magnetLink(for id: UUID) -> String? {
        guard let session else { return nil }
        let data = collect { tb_torrent_magnet(session.raw, id.c, $0, $1) }
        return data.isEmpty ? nil : String(decoding: data, as: UTF8.self)
    }

    /// Rate limits in force, in bytes per second.
    func appliedLimits() -> (download: Int, upload: Int)? {
        guard let session else { return nil }
        var download: Int32 = -1, upload: Int32 = -1
        tb_session_limits(session.raw, &download, &upload)
        return (Int(download), Int(upload))
    }

    // MARK: Internals

    private func running() throws -> Session {
        guard let session else { throw TorrentError(message: "The torrent engine isn't running.", kind: .notRunning) }
        return session
    }

    private static func inspect(_ data: Data, _ kind: tb_source, as source: TorrentSource) throws -> TorrentContents {
        var contents = TorrentContents(name: "", files: [], source: source)
        var error = tb_error()
        let ok = withUnsafeMutablePointer(to: &contents) { pointer in
            data.withUnsafeBytes { bytes in
                tb_inspect(kind, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, { context, name, count in
                    context!.assumingMemoryBound(to: TorrentContents.self).pointee.name =
                        String(decoding: UnsafeBufferPointer(start: name, count: count), as: UTF8.self)
                }, { context, file in
                    let file = file!.pointee
                    context!.assumingMemoryBound(to: TorrentContents.self).pointee.files.append(
                        .init(id: Int(file.index), path: String(cString: file.path), size: file.size))
                }, pointer, &error)
            }
        }
        if !ok { throw TorrentError(error) }
        return contents
    }

    private func saveQueue() {
        let order = torrents.values.filter { $0.queuePosition != nil }
            .sorted { $0.queueOrder < $1.queueOrder }.map(\.id)
        guard order != savedQueue else { return }
        savedQueue = order
        store.saveQueue(order)
    }

    private func reachedSeedingLimit(_ torrent: Torrent) -> Bool {
        guard let limit = settings.seedRatioLimit else { return false }
        return torrent.isComplete && torrent.ratio >= limit
    }

    private func stopSeeding(_ torrents: [Torrent]) {
        for torrent in torrents where !unlimited.contains(torrent.id) && reachedSeedingLimit(torrent) {
            switch torrent.state {
            case .seeding, .finished, .queued: change(torrent.id) { tb_torrent_pause($0, $1) }
            default: break
            }
        }
    }

    private func setUnlimited(_ ids: Set<UUID>) {
        guard ids != unlimited else { return }
        unlimited = ids
        store.saveUnlimited(ids)
    }

    /// The torrent as the user should see it. libtorrent doesn't report moves, or
    /// the whole session being paused, as a state.
    private func shown(_ torrent: Torrent) -> Torrent {
        var torrent = torrent
        if moving[torrent.id] != nil {
            torrent.state = .moving
        } else if settings.isPaused, torrent.isActive {
            torrent.state = .queued
        }
        if settings.isPaused {
            torrent.downloadRate = 0
            torrent.uploadRate = 0
        }
        return torrent
    }

    private func finishMove(_ id: UUID, error: String? = nil) {
        guard let folder = moving.removeValue(forKey: id), var torrent = torrents[id] else { return }
        if let error {
            continuation.yield(.warning("Couldn't move “\(torrent.name)”: \(error)"))
        } else {
            // The next status may be a while away if the torrent is paused.
            torrent.savePath = folder
            torrents[id] = torrent
            if let session { tb_torrent_save(session.raw, id.c) }
        }
        continuation.yield(.updated([shown(torrent)]))
        if trashAfterMove.remove(id) != nil { remove(id, trashFiles: true) }
    }

    private func moveToTrash(_ files: DownloadedFiles) {
        for item in files.items() {
            do { try trash(item) } catch {
                continuation.yield(.warning(
                    "Couldn't move “\(item.lastPathComponent)” to the Trash: \(error.localizedDescription)"))
            }
        }
    }

    private func change(_ id: UUID, _ body: (OpaquePointer, tb_id) -> Void) {
        guard let session else { return }
        body(session.raw, id.c)
        tb_session_post_updates(session.raw)
    }

    private func tick(_ count: Int) {
        guard let session else { return }
        tb_session_post_updates(session.raw)
        if count % 5 == 0 { saveQueue() }
        if count > 0, count % 60 == 0 {
            tb_session_save_all(session.raw)
            saveSessionState()
        }
    }

    private func saveSessionState() {
        guard let session else { return }
        let data = collect { tb_session_save_state(session.raw, $0, $1) }
        if !data.isEmpty { try? store.saveSession(data) }
    }

    private func collect(_ body: (tb_data_fn, UnsafeMutableRawPointer) -> Void) -> Data {
        var data = Data()
        withUnsafeMutablePointer(to: &data) { pointer in
            body({ context, bytes, count in
                guard let bytes else { return }
                context!.assumingMemoryBound(to: Data.self).pointee = Data(bytes: bytes, count: count)
            }, pointer)
        }
        return data
    }

    /// Events copied out of a drain, before the C pointers they came from expire.
    private struct Batch {
        var torrents: [Torrent] = []
        var saves: [(UUID, Data)] = []
        var metadata: [UUID] = []
        var removed: [UUID] = []
        var moves: [(id: UUID, error: String?)] = []
        var events: [TorrentEvent] = []
    }

    private func drain() {
        guard let session else { return }
        var batch = Batch()
        withUnsafeMutablePointer(to: &batch) { pointer in
            tb_session_drain(session.raw, { context, event in
                let event = event!.pointee
                let batch = context!.assumingMemoryBound(to: Batch.self)
                let id = UUID(event.id)
                let message = event.message.map { String(cString: $0) } ?? ""
                switch event.type {
                case TB_EVENT_STATUS:
                    batch.pointee.torrents.append(Torrent(event.status.pointee))
                case TB_EVENT_RESUME_DATA:
                    batch.pointee.saves.append((id, Data(bytes: event.data, count: event.data_len)))
                case TB_EVENT_METADATA:
                    batch.pointee.metadata.append(id)
                case TB_EVENT_FINISHED:
                    batch.pointee.events.append(.finished(id))
                case TB_EVENT_ERROR:
                    batch.pointee.events.append(.failed(id, message))
                case TB_EVENT_LISTENING:
                    batch.pointee.events.append(.listening(port: Int(event.port)))
                case TB_EVENT_REMOVED:
                    batch.pointee.removed.append(id)
                case TB_EVENT_MOVED:
                    batch.pointee.moves.append((id, nil))
                case TB_EVENT_MOVE_FAILED:
                    batch.pointee.moves.append((id, message))
                case TB_EVENT_LISTEN_FAILED:
                    batch.pointee.events.append(.warning(message))
                default: break
                }
            }, pointer)
        }

        if !previews.isEmpty {
            fetchedPreviews.formUnion(batch.metadata.filter(previews.contains))
            batch.torrents.removeAll { previews.contains($0.id) }
            batch.saves.removeAll { previews.contains($0.0) }
            batch.metadata.removeAll(where: previews.contains)
            batch.events.removeAll {
                switch $0 {
                case .finished(let id), .failed(let id, _): previews.contains(id)
                default: false
                }
            }
        }
        for torrent in batch.torrents { torrents[torrent.id] = torrent }

        for (id, data) in batch.saves {
            do { try store.save(data, for: id) } catch {
                batch.events.append(.warning("Couldn't save torrent state: \(error.localizedDescription)"))
            }
        }
        // Save as soon as a magnet link resolves, so it never has to resolve twice.
        for id in batch.metadata { tb_torrent_save(session.raw, id.c) }

        if !batch.torrents.isEmpty { continuation.yield(.updated(batch.torrents.map(shown))) }
        for event in batch.events { continuation.yield(event) }
        for move in batch.moves { finishMove(move.id, error: move.error) }
        for id in batch.removed {
            if let files = closing.removeValue(forKey: id) { moveToTrash(files) }
        }
        stopSeeding(batch.torrents)
    }
}

private final class QueueExecutor: SerialExecutor {
    private let queue: DispatchQueue
    init(label: String) { queue = DispatchQueue(label: label, qos: .userInitiated) }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedSerialExecutor()) }
    }
}

/// Owns the raw session pointer and the notify closure libtorrent calls into.
/// Only ever touched from the engine's queue.
private final class Session: @unchecked Sendable {
    private final class Notifier: Sendable {
        let fire: @Sendable () -> Void
        init(_ fire: @escaping @Sendable () -> Void) { self.fire = fire }
    }

    let raw: OpaquePointer
    private let notifier: Unmanaged<Notifier>
    private var isClosed = false

    init(settings: EngineSettings, state: Data?, notify: @escaping @Sendable () -> Void) throws {
        let notifier = Unmanaged.passRetained(Notifier(notify))
        var error = tb_error()
        let state = state ?? Data()
        let raw = withCSettings(settings) { settings in
            state.withUnsafeBytes { bytes in
                tb_session_create(settings, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, { context in
                    Unmanaged<Notifier>.fromOpaque(context!).takeUnretainedValue().fire()
                }, notifier.toOpaque(), &error)
            }
        }
        guard let raw else {
            notifier.release()
            throw TorrentError(error)
        }
        self.raw = raw
        self.notifier = notifier
    }

    func add(_ id: UUID, _ source: tb_source, _ data: Data, _ options: AddOptions? = nil,
             metadataOnly: Bool = false) throws {
        var error = tb_error()
        let skipped = (options?.skippedFiles ?? []).map { Int32(clamping: $0) }
        let added = data.withUnsafeBytes { bytes in
            skipped.withUnsafeBufferPointer { skipped in
                (options?.folder.path ?? "").withCString { path in
                    var options = tb_add_options(
                        save_path: path, paused: options?.paused ?? false, sequential: options?.sequential ?? false,
                        metadata_only: metadataOnly, skipped_files: skipped.baseAddress, skipped_count: skipped.count)
                    return tb_torrent_add(raw, id.c, source, bytes.bindMemory(to: UInt8.self).baseAddress,
                                          bytes.count, &options, &error)
                }
            }
        }
        if !added { throw TorrentError(error) }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        tb_session_destroy(raw)
        // Safe only now: destroy guarantees no further notify calls.
        notifier.release()
    }

    deinit { close() }
}

private func withCSettings<R>(_ settings: EngineSettings, _ body: (UnsafePointer<tb_settings>) -> R) -> R {
    let encryption: tb_encryption = switch settings.encryption {
    case .prefer: TB_ENCRYPTION_PREFER
    case .require: TB_ENCRYPTION_REQUIRE
    case .disable: TB_ENCRYPTION_DISABLE
    }
    return settings.resolvedInterfaces.withCString { interfaces in
        var c = tb_settings(
            listen_interfaces: interfaces,
            download_limit: Int32(clamping: settings.downloadLimit),
            upload_limit: Int32(clamping: settings.uploadLimit),
            active_downloads: Int32(clamping: settings.maxActiveDownloads),
            active_seeds: Int32(clamping: settings.maxActiveSeeds),
            connections_limit: Int32(clamping: settings.maxConnections),
            enable_dht: settings.enableDHT,
            enable_lsd: settings.enableLocalDiscovery,
            enable_port_mapping: settings.enablePortMapping,
            encryption: encryption)
        return body(&c)
    }
}

private extension UUID {
    var c: tb_id { tb_id(bytes: uuid) }
    init(_ id: tb_id) { self.init(uuid: id.bytes) }
}

private extension TorrentError {
    init(_ error: tb_error) {
        let message = withUnsafeBytes(of: error.message) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        self.init(message: message, kind: error.duplicate ? .duplicate : .failed)
    }
}

private extension Torrent {
    init(_ s: tb_status) {
        let state: State = if let error = s.error {
            .failed(String(cString: error))
        } else if s.paused {
            s.auto_managed ? .queued : .paused
        } else {
            switch s.state {
            case TB_STATE_METADATA: .fetchingMetadata
            case TB_STATE_DOWNLOADING: .downloading
            case TB_STATE_FINISHED: .finished
            case TB_STATE_SEEDING: .seeding
            default: .checking
            }
        }
        self.init(
            id: UUID(s.id),
            // A magnet link without a name has none until its metadata arrives.
            name: s.name.pointee == 0 ? "Magnet link" : String(cString: s.name),
            savePath: URL(fileURLWithPath: String(cString: s.save_path), isDirectory: true),
            state: state,
            isSequential: s.sequential,
            hasMetadata: s.has_metadata,
            progress: s.progress,
            size: s.size_wanted,
            bytesDone: s.size_done,
            uploaded: s.uploaded,
            downloaded: s.downloaded,
            downloadRate: Int(s.download_rate),
            uploadRate: Int(s.upload_rate),
            seeds: Int(s.seeds),
            peers: Int(s.peers),
            queuePosition: s.queue_position >= 0 ? Int(s.queue_position) : nil,
            addedAt: Date(timeIntervalSince1970: TimeInterval(s.added_time)),
            completedAt: s.completed_time > 0 ? Date(timeIntervalSince1970: TimeInterval(s.completed_time)) : nil)
    }
}

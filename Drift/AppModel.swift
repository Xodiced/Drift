import AppKit
import Observation
import TorrentKit
import UniformTypeIdentifiers

/// A torrent waiting for the user to confirm it in the Add sheet.
struct PendingTorrent: Identifiable {
    let id = UUID()
    /// nil means the sheet asks for a link, starting with `title`.
    var source: TorrentSource?
    var title: String
}

struct SeedingSettings: Codable, Equatable {
    var stops = false
    var ratio = 2.0
    var limit: Double? { stops ? ratio : nil }
}

@MainActor @Observable
final class AppModel {
    let store: TorrentStore
    /// Shown one at a time; the first is the one on screen.
    var pending: [PendingTorrent] = []

    /// Everything except the limits, which `speed` and `seeding` decide.
    var settings: EngineSettings {
        didSet {
            guard settings != oldValue else { return }
            save(settings, "engineSettings")
            store.apply(effectiveSettings)
        }
    }

    var speed: SpeedSettings {
        didSet {
            guard speed != oldValue else { return }
            save(speed, "speedSettings")
            if speed.download != oldValue.download || speed.upload != oldValue.upload
                || speed.isPaused != oldValue.isPaused {
                store.apply(effectiveSettings)
            }
        }
    }

    var seeding: SeedingSettings {
        didSet {
            guard seeding != oldValue else { return }
            save(seeding, "seedingSettings")
            if seeding.limit != oldValue.limit { store.apply(effectiveSettings) }
        }
    }

    var disk: DiskSettings {
        didSet {
            guard disk != oldValue else { return }
            save(disk, "diskSettings")
            checkDiskSpace()
        }
    }

    /// Why smart speed can't work right now, if it can't.
    private(set) var smartSpeedError: String?

    /// Volumes running out of room, for the status bar.
    private(set) var diskWarnings: [DiskWarning] = []

    /// Whether new torrents download their pieces in order.
    var sequentialByDefault: Bool {
        didSet { UserDefaults.standard.set(sequentialByDefault, forKey: "sequentialByDefault") }
    }

    var downloadFolder: URL {
        didSet { UserDefaults.standard.set(downloadFolder.path, forKey: "downloadFolder") }
    }

    var watch: WatchSettings {
        didSet {
            guard watch != oldValue else { return }
            save(watch, "watchSettings")
            restartWatching()
        }
    }

    /// Why the watched folder can't be read right now, if it can't.
    private(set) var watchError: String?

    var notifications: NotificationSettings {
        didSet { save(notifications, "notificationSettings") }
    }

    @ObservationIgnored let notifier = Notifier()
    @ObservationIgnored private let network = NetworkMonitor()
    @ObservationIgnored private let watcher: FolderWatcher
    @ObservationIgnored private var watchTask: Task<Void, Never>?
    @ObservationIgnored private var lastDiskNotice: [String: Date] = [:]
    @ObservationIgnored private var activity: NSObjectProtocol?

    init() {
        let defaults = UserDefaults.standard
        func load<T: Decodable>(_ key: String, _ fallback: T) -> T {
            defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) } ?? fallback
        }
        let settings = load("engineSettings", EngineSettings())
        var speed = load("speedSettings", Self.importLimits(from: settings))
        speed.followSchedule(at: Date())
        let seeding = load("seedingSettings", SeedingSettings())
        self.settings = settings
        self.speed = speed
        self.seeding = seeding
        watch = load("watchSettings", WatchSettings())
        notifications = load("notificationSettings", NotificationSettings())
        disk = load("diskSettings", DiskSettings())
        sequentialByDefault = defaults.bool(forKey: "sequentialByDefault")
        downloadFolder = defaults.string(forKey: "downloadFolder")
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? URL.downloadsDirectory

        let support = URL.applicationSupportDirectory.appending(path: "Drift", directoryHint: .isDirectory)
        // The Trash rather than a real delete, so a mistake can be undone.
        let trash: @Sendable (URL) throws -> Void = {
            try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
        }
        watcher = FolderWatcher(stateFile: support.appending(path: "watched.json", directoryHint: .notDirectory),
                                discard: trash)
        do {
            store = TorrentStore(engine: try TorrentEngine(
                directory: support, settings: Self.combine(settings, speed, seeding), trash: trash))
        } catch {
            // Only reachable when Application Support can't be written to.
            fatalError("Can't create \(support.path): \(error)")
        }
    }

    private var effectiveSettings: EngineSettings { Self.combine(settings, speed, seeding) }

    private static func combine(_ settings: EngineSettings, _ speed: SpeedSettings,
                                _ seeding: SeedingSettings) -> EngineSettings {
        var settings = settings
        settings.downloadLimit = speed.download
        settings.uploadLimit = speed.upload
        settings.isPaused = speed.isPaused
        settings.seedRatioLimit = seeding.limit
        return settings
    }

    /// Carries over limits set before they had settings of their own.
    private static func importLimits(from settings: EngineSettings) -> SpeedSettings {
        var speed = SpeedSettings()
        if settings.downloadLimit > 0 {
            speed.limitsDownload = true
            speed.downloadLimit = settings.downloadLimit / 1000
        }
        if settings.uploadLimit > 0 {
            speed.limitsUpload = true
            speed.uploadLimit = settings.uploadLimit / 1000
        }
        return speed
    }

    private func save(_ value: some Encodable, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { UserDefaults.standard.set(data, forKey: key) }
    }

    func launch() {
        notifier.start()
        store.onNotice = { [weak self] notice in
            guard let self, self.notifications.includes(notice.kind) else { return }
            self.notifier.post(notice, sound: self.notifications.playSound)
        }
        Task { await store.run() }
        restartWatching()
        Task {
            while !Task.isCancelled {
                updateSleepPrevention()
                checkDiskSpace()
                followSchedule()
                await followNetwork()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    // MARK: Adding

    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [UTType(filenameExtension: "torrent")].compactMap { $0 }
        if panel.runModal() == .OK { open(panel.urls) }
    }

    func addLink() {
        // Offer whatever is on the clipboard if it is already a link. Most copied
        // web addresses have nothing to do with torrents, so those must look like one.
        let copied = NSPasteboard.general.string(forType: .string) ?? ""
        let isOffered = switch TorrentSource(text: copied) {
        case nil: false
        case .web(let url): url.pathExtension.lowercased() == "torrent"
        default: true
        }
        let title = isOffered ? copied.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        pending.append(PendingTorrent(source: nil, title: title))
    }

    /// Files and links from Finder, a browser, or drag and drop. These
    /// always go through the Add sheet, so a web page can't start a download itself.
    func open(_ urls: [URL]) {
        for url in urls {
            if url.isFileURL {
                do {
                    let data = try Data(contentsOf: url)
                    pending.append(PendingTorrent(source: .file(data), title: url.lastPathComponent))
                } catch { store.alert = error.localizedDescription }
            } else if let source = TorrentSource(text: url.absoluteString) {
                if case .web = source {
                    // Shown as typed, so the address can be checked before anything is fetched.
                    pending.append(PendingTorrent(source: nil, title: url.absoluteString))
                    continue
                }
                let name = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first { $0.name == "dn" }?.value
                pending.append(PendingTorrent(source: source, title: name ?? "Magnet link"))
            }
        }
    }

    // MARK: Watched folder

    private func restartWatching() {
        watchTask?.cancel()
        watchTask = nil
        watchError = nil
        guard watch.isEnabled, let folder = watch.folder else { return }
        let delete = watch.deleteAfterAdding

        watchTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let store = self.store
                let options = AddOptions(folder: self.downloadFolder, sequential: self.sequentialByDefault)
                let result = await self.watcher.scan(folder, deleteAfterAdding: delete) { data in
                    try await store.add(.file(data), options: options)
                }
                if !result.problems.isEmpty { store.alert = result.problems.joined(separator: "\n") }
                if Task.isCancelled { return }
                if self.watchError != result.folderError { self.watchError = result.folderError }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    // MARK: Speed schedule

    func followSchedule() {
        // On a copy, so nothing is written or redrawn unless it changed.
        var updated = speed
        updated.followSchedule(at: Date())
        if updated != speed { speed = updated }
    }

    /// Notices whether other apps are using the network, for smart speed.
    private func followNetwork() async {
        // Measuring has a small cost, so only do it when there is something to slow down.
        let isNeeded = speed.smartSpeed && !speed.slowMode && store.downloadRate + store.uploadRate > 0
        var busy = false, problem: String?
        if isNeeded {
            do { busy = try await network.othersAreBusy() } catch { problem = error.localizedDescription }
        }
        if speed.othersAreBusy != busy { speed.othersAreBusy = busy }
        if smartSpeedError != problem { smartSpeedError = problem }
    }

    /// Resumes every torrent, and ends a pause the schedule started.
    func resumeAll() {
        speed.isPaused = false
        store.resume(store.torrents.map(\.id))
    }

    // MARK: Disk space

    private func checkDiskSpace() {
        let warnings = disk.isEnabled
            ? DiskWarning.check(store.torrents, minimumFree: Int64(disk.minimumGigabytes) * 1_000_000_000,
                                volume: Volume.containing)
            : []
        if warnings != diskWarnings { diskWarnings = warnings }

        // At most hourly per volume, since free space can hover around the limit.
        for warning in warnings where (lastDiskNotice[warning.id] ?? .distantPast).timeIntervalSinceNow < -3600 {
            lastDiskNotice[warning.id] = Date()
            notifier.post(title: "Low Disk Space", body: warning.message, sound: notifications.playSound)
        }
    }

    // MARK: System

    /// Without this, App Nap throttles transfers and the Mac sleeps mid-download.
    private func updateSleepPrevention() {
        let downloading = store.torrents.contains {
            $0.state == .downloading || $0.state == .fetchingMetadata
        }
        if downloading, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Downloading torrents")
        } else if !downloading, let current = activity {
            ProcessInfo.processInfo.endActivity(current)
            activity = nil
        }
    }
}

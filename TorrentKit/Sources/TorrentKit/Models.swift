import Foundation

public struct Torrent: Identifiable, Sendable, Equatable {
    public enum State: Sendable, Equatable {
        case queued, checking, fetchingMetadata, downloading, finished, seeding, paused, moving
        case failed(String)
    }

    public let id: UUID
    public var name: String
    public var savePath: URL
    public var state: State
    public var isSequential: Bool
    public var hasMetadata: Bool
    /// 0...1. While checking, this is the progress of the check.
    public var progress: Double
    /// Bytes selected for download.
    public var size: Int64
    public var bytesDone: Int64
    public var uploaded: Int64
    public var downloaded: Int64
    public var downloadRate: Int
    public var uploadRate: Int
    public var seeds: Int
    /// Connected peers, seeds included.
    public var peers: Int
    public var queuePosition: Int?
    /// Sorts torrents by queue position, with completed ones (which have none) last.
    public var queueOrder: Int { queuePosition ?? .max }
    public var addedAt: Date
    public var completedAt: Date?

    public var isComplete: Bool { size > 0 && bytesDone >= size }

    /// False once the user pauses it or it fails. Queued torrents count as active.
    public var isActive: Bool {
        switch state {
        case .paused, .failed: false
        default: true
        }
    }

    public var ratio: Double {
        // Seeding files you already had means nothing was downloaded, so
        // measure against the content size instead of dividing by zero.
        let base = downloaded > 0 ? downloaded : bytesDone
        return base > 0 ? Double(uploaded) / Double(base) : 0
    }

    public var eta: TimeInterval? {
        guard state == .downloading, downloadRate > 0, size > bytesDone else { return nil }
        return Double(size - bytesDone) / Double(downloadRate)
    }

    /// What Finder should reveal: the torrent's top-level file or folder.
    public var contentURL: URL { savePath.appendingPathComponent(name) }
}

public struct TorrentFile: Identifiable, Sendable, Equatable {
    public enum Priority: Int, Sendable, CaseIterable {
        case skip = 0, low = 1, normal = 4, high = 7

        init(level: Int32) {
            self = switch level {
            case ...0: .skip
            case 1...3: .low
            case 4: .normal
            default: .high
            }
        }
    }

    public let id: Int
    public var path: String
    public var size: Int64
    public var bytesDone: Int64
    public var priority: Priority
    public var progress: Double { size > 0 ? Double(bytesDone) / Double(size) : 1 }
}

public struct Peer: Identifiable, Sendable, Equatable {
    public var id: String { address }
    public var address: String
    public var client: String
    public var progress: Double
    public var downloadRate: Int
    public var uploadRate: Int
    public var isEncrypted: Bool
    public var isSeed: Bool
}

public struct Tracker: Identifiable, Sendable, Equatable {
    public enum Status: Sendable { case working, updating, failing, idle }
    public var id: String { url }
    public var url: String
    public var tier: Int
    public var status: Status
    public var message: String
}

public struct TorrentDetails: Sendable, Equatable {
    public var files: [TorrentFile] = []
    public var peers: [Peer] = []
    public var trackers: [Tracker] = []
    public init() {}
}

public enum TorrentSource: Sendable, Equatable {
    case file(Data)
    case magnet(String)
    /// The http(s) address of a .torrent file.
    case web(URL)
    /// A magnet link whose metadata has been fetched. See `TorrentEngine.resolve`.
    case resolved(Data)

    /// Accepts a magnet link, a web address, or a bare info-hash (40 hex, 32 base32, or 64 hex for v2).
    public init?(text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("magnet:?") {
            self = .magnet(text)
            return
        }
        if text.lowercased().hasPrefix("http://") || text.lowercased().hasPrefix("https://") {
            guard !text.contains(where: \.isWhitespace), let url = URL(string: text),
                  url.host?.isEmpty == false else { return nil }
            self = .web(url)
            return
        }
        let isHex = text.allSatisfy(\.isHexDigit)
        let isBase32 = text.uppercased().allSatisfy { "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".contains($0) }
        switch text.count {
        case 40 where isHex, 32 where isBase32: self = .magnet("magnet:?xt=urn:btih:\(text)")
        case 64 where isHex: self = .magnet("magnet:?xt=urn:btmh:1220\(text)")
        default: return nil
        }
    }
}

/// What a torrent holds, for choosing files before it is added.
public struct TorrentContents: Sendable, Equatable {
    public struct File: Identifiable, Sendable, Equatable {
        public let id: Int
        public var path: String
        public var size: Int64
    }

    public var name: String
    public var files: [File]
    /// Add this to start the download.
    public var source: TorrentSource

    public func size(skipping skipped: Set<Int> = []) -> Int64 {
        files.reduce(0) { skipped.contains($1.id) ? $0 : $0 + $1.size }
    }
}

public struct AddOptions: Sendable, Equatable {
    public var folder: URL
    public var paused = false
    public var sequential = false
    /// IDs of files not to download.
    public var skippedFiles: Set<Int> = []

    public init(folder: URL, paused: Bool = false, sequential: Bool = false, skippedFiles: Set<Int> = []) {
        self.folder = folder
        self.paused = paused
        self.sequential = sequential
        self.skippedFiles = skippedFiles
    }
}

public struct EngineSettings: Codable, Sendable, Equatable {
    public enum Encryption: String, Codable, Sendable, CaseIterable { case prefer, require, disable }

    public var listenPort = 6881
    /// Bytes per second; 0 is unlimited.
    public var downloadLimit = 0
    public var uploadLimit = 0
    public var maxActiveDownloads = 5
    public var maxActiveSeeds = 5
    public var maxConnections = 200
    public var enableDHT = true
    public var enableLocalDiscovery = true
    public var enablePortMapping = true
    public var encryption = Encryption.prefer
    /// Completed torrents are paused at this ratio. nil seeds without limit.
    public var seedRatioLimit: Double?
    /// Overrides `listenPort`, in libtorrent's `address:port` syntax.
    public var listenInterfaces: String?
    /// Holds every transfer without touching the torrents' own paused state.
    /// Not saved: `SpeedSettings` decides.
    public var isPaused = false

    private enum CodingKeys: String, CodingKey {
        case listenPort, downloadLimit, uploadLimit, maxActiveDownloads, maxActiveSeeds, maxConnections
        case enableDHT, enableLocalDiscovery, enablePortMapping, encryption, seedRatioLimit, listenInterfaces
    }

    public init() {}

    var resolvedInterfaces: String {
        listenInterfaces ?? "0.0.0.0:\(listenPort),[::]:\(listenPort)"
    }
}

public enum TorrentEvent: Sendable {
    /// Only torrents that changed since the last update.
    case updated([Torrent])
    /// A new torrent. Not sent for those restored at launch.
    case added(UUID)
    case removed(UUID)
    case finished(UUID)
    case failed(UUID, String)
    case listening(port: Int)
    /// Problems not tied to a single torrent.
    case warning(String)
}

public struct TorrentError: LocalizedError, Sendable, Equatable {
    public enum Kind: Sendable { case failed, duplicate, notRunning }
    public var message: String
    public var kind = Kind.failed
    public var errorDescription: String? { message }
}

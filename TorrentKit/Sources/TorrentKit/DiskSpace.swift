import Foundation

public struct Volume: Sendable, Hashable {
    /// Identifies the volume, for example its mount point.
    public var id: String
    public var name: String
    public var free: Int64
    public init(id: String, name: String, free: Int64) {
        self.id = id
        self.name = name
        self.free = free
    }
}

public struct DiskWarning: Sendable, Equatable, Identifiable {
    public var id: String { volume.id }
    public var volume: Volume
    /// Bytes the active downloads on this volume still have to write.
    public var needed: Int64
    public var isTooSmall: Bool { needed > volume.free }

    /// Volumes that can't hold their active downloads, or are below `minimumFree`.
    /// Volumes with nothing left to download are ignored: Drift isn't filling them.
    public static func check(_ torrents: [Torrent], minimumFree: Int64,
                             volume: (URL) -> Volume?) -> [DiskWarning] {
        var volumes: [URL: Volume] = [:]
        var needed: [String: DiskWarning] = [:]
        for torrent in torrents where torrent.isActive && torrent.size > torrent.bytesDone {
            guard let disk = volumes[torrent.savePath] ?? volume(torrent.savePath) else { continue }
            volumes[torrent.savePath] = disk
            needed[disk.id, default: DiskWarning(volume: disk, needed: 0)].needed += torrent.size - torrent.bytesDone
        }
        return needed.values
            .filter { $0.isTooSmall || $0.volume.free < minimumFree }
            .sorted { $0.volume.name < $1.volume.name }
    }
}

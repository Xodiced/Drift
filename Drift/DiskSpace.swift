import Foundation
import TorrentKit

struct DiskSettings: Codable, Equatable {
    var isEnabled = true
    var minimumGigabytes = 5
}

extension Volume {
    /// The volume a folder is on, or will be on once it is created.
    static func containing(_ url: URL) -> Volume? {
        var folder = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: folder.path) {
            // An unplugged drive. Its files must not count against the startup disk.
            if folder.deletingLastPathComponent().path == "/Volumes" { return nil }
            if folder.path == "/" { return nil }
            folder.deleteLastPathComponent()
        }
        let keys: Set<URLResourceKey> = [
            .volumeURLKey, .volumeLocalizedNameKey,
            .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey,
        ]
        guard let values = try? folder.resourceValues(forKeys: keys) else { return nil }
        // The first figure includes space macOS can reclaim, but is 0 on
        // volumes that don't support it, such as many external drives.
        let reclaimable = values.volumeAvailableCapacityForImportantUsage ?? 0
        guard let free = reclaimable > 0 ? reclaimable : values.volumeAvailableCapacity.map(Int64.init) else { return nil }
        return Volume(id: values.volume?.path ?? "/", name: values.volumeLocalizedName ?? "Disk", free: free)
    }
}

extension DiskWarning {
    var message: String {
        isTooSmall
            ? "\(volume.name) has \(volume.free.asBytes) free, but your downloads still need \(needed.asBytes)."
            : "\(volume.name) has only \(volume.free.asBytes) free."
    }
}

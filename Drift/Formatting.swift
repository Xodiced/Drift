import SwiftUI
import TorrentKit

extension Int64 {
    var asBytes: String { formatted(.byteCount(style: .file, spellsOutZero: false)) }
}

extension Int {
    var asRate: String { Int64(self).asBytes + "/s" }
}

extension TimeInterval {
    var asETA: String {
        guard self < 60 * 60 * 24 * 30 else { return "over a month left" }
        return Duration.seconds(self).formatted(
            .units(allowed: [.days, .hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2)) + " left"
    }
}

extension Torrent.State {
    var label: String {
        switch self {
        case .queued: "Queued"
        case .checking: "Checking"
        case .fetchingMetadata: "Fetching metadata"
        case .downloading: "Downloading"
        case .finished: "Finished"
        case .seeding: "Seeding"
        case .paused: "Paused"
        case .moving: "Moving"
        case .failed: "Failed"
        }
    }

    var tint: Color {
        switch self {
        case .downloading, .fetchingMetadata: .accentColor
        case .seeding, .finished: .green
        case .failed: .red
        case .queued, .checking, .paused, .moving: .gray
        }
    }
}

extension TorrentFile.Priority {
    var label: String {
        switch self {
        case .skip: "Skip"
        case .low: "Low"
        case .normal: "Normal"
        case .high: "High"
        }
    }
}

extension Tracker.Status {
    var label: String {
        switch self {
        case .working: "Working"
        case .updating: "Updating"
        case .failing: "Not responding"
        case .idle: "Not contacted yet"
        }
    }
}

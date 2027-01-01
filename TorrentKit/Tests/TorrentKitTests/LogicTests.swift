import Foundation
import XCTest
@testable import TorrentKit

final class LogicTests: XCTestCase {
    // MARK: Queue

    func testDropping() {
        let q = (0..<5).map { _ in UUID() }
        func drop(_ moved: [Int], _ offset: Int, rows: [Int] = [0, 1, 2, 3, 4]) -> [Int] {
            QueueOrder.dropping(moved.map { q[$0] }, at: offset, in: rows.map { q[$0] }, queue: q)
                .map { q.firstIndex(of: $0)! }
        }
        XCTAssertEqual(drop([3], 0), [3, 0, 1, 2, 4])
        XCTAssertEqual(drop([0], 5), [1, 2, 3, 4, 0])
        XCTAssertEqual(drop([0], 3), [1, 2, 0, 3, 4])
        XCTAssertEqual(drop([4, 1], 1), [0, 1, 4, 2, 3], "several keep their relative order")
        XCTAssertEqual(drop([1], 1), [0, 1, 2, 3, 4])
        XCTAssertEqual(drop([1], 2), [0, 1, 2, 3, 4])
        XCTAssertEqual(drop([4], 1, rows: [1, 3, 4]), [0, 1, 2, 4, 3], "filtered list")
        XCTAssertEqual(drop([1], 3, rows: [1, 3, 4]), [0, 2, 3, 4, 1])
        XCTAssertEqual(drop([0], 1, rows: [0]), [0, 1, 2, 3, 4])
        XCTAssertEqual(QueueOrder.movingToTop([q[2], q[4]], queue: q), [q[2], q[4], q[0], q[1], q[3]])
        XCTAssertEqual(QueueOrder.movingToBottom([q[0]], queue: q), [q[1], q[2], q[3], q[4], q[0]])
    }

    // MARK: Speed

    func testLimits() {
        var speed = SpeedSettings()
        XCTAssertEqual([speed.download, speed.upload], [0, 0])
        speed.limitsDownload = true
        speed.downloadLimit = 100
        XCTAssertEqual([speed.download, speed.upload], [100_000, 0])
        speed.slowMode = true
        XCTAssertEqual([speed.download, speed.upload], [100_000, 50_000], "slow mode is never faster")
        speed.downloadLimit = 9000
        XCTAssertEqual(speed.download, 250_000)
        speed.slowUploadLimit = 0
        XCTAssertEqual(speed.upload, 1000, "0 must not turn into unlimited")
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }
    /// December 2026: the 25th is a Friday.
    private func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    func testSchedule() {
        var speed = SpeedSettings()
        speed.usesSchedule = true
        speed.scheduleDays = .weekdays
        XCTAssertFalse(speed.isScheduled(at: at(25, 8, 59), calendar: calendar))
        XCTAssertTrue(speed.isScheduled(at: at(25, 9), calendar: calendar))
        XCTAssertFalse(speed.isScheduled(at: at(25, 17), calendar: calendar))
        XCTAssertFalse(speed.isScheduled(at: at(26, 12), calendar: calendar))
        // 10 pm to 6 am: Friday's period runs into Saturday, but none starts then.
        speed.scheduleStart = 22 * 60
        speed.scheduleEnd = 6 * 60
        XCTAssertTrue(speed.isScheduled(at: at(25, 23), calendar: calendar))
        XCTAssertTrue(speed.isScheduled(at: at(26, 5), calendar: calendar))
        XCTAssertFalse(speed.isScheduled(at: at(26, 23), calendar: calendar))
        XCTAssertFalse(speed.isScheduled(at: at(28, 5), calendar: calendar))
    }

    func testManualChangeStandsUntilNextBoundary() throws {
        var speed = SpeedSettings()
        speed.usesSchedule = true
        speed.followSchedule(at: at(25, 10), calendar: calendar)
        XCTAssertTrue(speed.slowMode)
        speed.slowMode = false
        speed.followSchedule(at: at(25, 11), calendar: calendar)
        XCTAssertFalse(speed.slowMode)
        // Also across a relaunch.
        speed = try JSONDecoder().decode(SpeedSettings.self, from: JSONEncoder().encode(speed))
        speed.followSchedule(at: at(25, 12), calendar: calendar)
        XCTAssertFalse(speed.slowMode)
        speed.followSchedule(at: at(25, 18), calendar: calendar)
        speed.followSchedule(at: at(26, 9), calendar: calendar)
        XCTAssertTrue(speed.slowMode)
        speed.usesSchedule = false
        speed.followSchedule(at: at(26, 10), calendar: calendar)
        XCTAssertFalse(speed.slowMode, "turning the schedule off ends what it started")
        speed.slowMode = true
        speed.followSchedule(at: at(26, 11), calendar: calendar)
        XCTAssertTrue(speed.slowMode, "without a schedule only the user decides")
    }

    func testScheduledActions() {
        var speed = SpeedSettings()
        speed.usesSchedule = true
        speed.scheduleAction = .pause
        speed.followSchedule(at: at(25, 10), calendar: calendar)
        XCTAssertTrue(speed.isPaused)
        XCTAssertFalse(speed.slowMode)
        speed.isPaused = false
        speed.followSchedule(at: at(25, 11), calendar: calendar)
        XCTAssertFalse(speed.isPaused, "resumed by hand")
        speed.followSchedule(at: at(25, 18), calendar: calendar)
        speed.followSchedule(at: at(26, 10), calendar: calendar)
        XCTAssertTrue(speed.isPaused)
        // Changing what it does ends the old action and starts the new one.
        speed.scheduleAction = .smartSpeed
        speed.followSchedule(at: at(26, 11), calendar: calendar)
        XCTAssertFalse(speed.isPaused)
        XCTAssertTrue(speed.smartSpeed)
        speed.followSchedule(at: at(26, 18), calendar: calendar)
        XCTAssertFalse(speed.smartSpeed)
        speed.scheduleAction = .pause
        speed.followSchedule(at: at(27, 10), calendar: calendar)
        XCTAssertTrue(speed.isPaused)
        speed.usesSchedule = false
        speed.followSchedule(at: at(27, 11), calendar: calendar)
        XCTAssertFalse(speed.isPaused)
    }

    func testSpeedSettingsFromBeforeSmartSpeedStillLoad() throws {
        // As saved by the version before, in the middle of a scheduled period.
        let saved = """
            {"limitsDownload":true,"downloadLimit":700,"limitsUpload":false,"uploadLimit":500,"slowMode":true,
            "slowDownloadLimit":90,"slowUploadLimit":40,"usesSchedule":true,"scheduleStart":540,"scheduleEnd":1020,
            "scheduleDays":"weekdays","lastScheduled":true}
            """
        var speed = try JSONDecoder().decode(SpeedSettings.self, from: Data(saved.utf8))
        XCTAssertEqual([speed.downloadLimit, speed.slowDownloadLimit, speed.slowUploadLimit], [700, 90, 40])
        XCTAssertEqual(speed.scheduleAction, .slowMode)
        XCTAssertFalse(speed.smartSpeed)
        speed.slowMode = false
        speed.followSchedule(at: at(25, 12), calendar: calendar)
        XCTAssertFalse(speed.slowMode, "a change by hand still stands")
        speed.scheduleAction = .smartSpeed
        speed.othersAreBusy = true
        let copy = try JSONDecoder().decode(SpeedSettings.self, from: JSONEncoder().encode(speed))
        XCTAssertFalse(copy.othersAreBusy)
        speed.othersAreBusy = false
        XCTAssertEqual(copy, speed, "everything else is saved")
    }

    // MARK: Smart speed

    func testSmartSpeedLimits() {
        var speed = SpeedSettings()
        speed.othersAreBusy = true
        XCTAssertEqual(speed.download, 0, "off")
        speed.smartSpeed = true
        XCTAssertEqual([speed.download, speed.upload], [250_000, 50_000])
        speed.limitsDownload = true
        speed.downloadLimit = 100
        XCTAssertEqual(speed.download, 100_000)
        speed.othersAreBusy = false
        XCTAssertEqual([speed.download, speed.upload], [100_000, 0])
    }

    /// Feeds one reading every 5 seconds: for each process, KB/s received and sent.
    private func busy(hasVPN: Bool = false, _ readings: [[Int32: (Int64, Int64)]]) -> [Bool] {
        var traffic = OtherTraffic(), totals: [Int32: OtherTraffic.Usage] = [:]
        return readings.enumerated().map { index, rates in
            for (process, rate) in rates {
                totals[process, default: .init()].received += rate.0 * 5000
                totals[process, default: .init()].sent += rate.1 * 5000
            }
            return traffic.isBusy(totals, at: Date(timeIntervalSince1970: Double(index) * 5), own: 1, hasVPN: hasVPN)
        }
    }

    func testNoticesOtherApps() {
        XCTAssertEqual(busy([[1: (0, 0), 2: (900, 9)], [1: (50_000, 900), 2: (10, 5)]]), [false, false],
                       "neither old totals, Drift itself nor a trickle count")
        XCTAssertEqual(busy([[2: (0, 0)], [2: (400, 5)]] + Array(repeating: [2: (1, 1)], count: 7)),
                       [false, true, true, true, true, true, true, false, false], "stays slow for 30 seconds")
    }

    func testVPNIsNotAnotherApp() {
        let start: [Int32: (Int64, Int64)] = [1: (0, 0), 2: (0, 0), 3: (0, 0)]
        XCTAssertEqual(busy(hasVPN: true, [start, [1: (5000, 200), 3: (5200, 210)]]), [false, false])
        XCTAssertEqual(busy(hasVPN: true, [start, [1: (5000, 200), 2: (400, 9), 3: (5700, 220)]]), [false, true])
        XCTAssertEqual(busy(hasVPN: true, [start, [1: (5000, 200), 2: (400, 9)]]), [false, true], "Drift outside the VPN")
        XCTAssertEqual(busy([start, [1: (5000, 200), 3: (5200, 210)]]), [false, true], "no VPN")
    }

    func testParsesNettop() {
        XCTAssertEqual(OtherTraffic.parse(",bytes_in,bytes_out,\nlaunchd.1,0,12,\ncom.apple.WebKi.567,2048,1024,\nbad\n"),
                       [1: .init(received: 0, sent: 12), 567: .init(received: 2048, sent: 1024)])
        XCTAssertEqual(OtherTraffic.parse("time,,bytes_in,bytes_out,\n10:00,a.5,1,2,\n"), [:])
        XCTAssertNil(OtherTraffic.parse(""))
        XCTAssertNil(OtherTraffic.parse("nettop: illegal option"))
    }

    func testRunsTheCommand() async throws {
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("nettop-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: script) }
        func write(_ text: String) throws {
            try Data("#!/bin/sh\n\(text)\n".utf8).write(to: script)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        }
        let monitor = NetworkMonitor(command: script)
        try write("echo ',bytes_in,bytes_out,'; echo 'Safari.99999,0,0,'")
        let first = try await monitor.othersAreBusy()
        XCTAssertFalse(first)
        try write("echo ',bytes_in,bytes_out,'; echo 'Safari.99999,900000000,0,'")
        let second = try await monitor.othersAreBusy()
        XCTAssertTrue(second)
        try write("exit 1")
        do {
            _ = try await monitor.othersAreBusy()
            XCTFail("should have failed")
        } catch {}
    }

    // MARK: Disk space

    private func torrent(_ folder: String, size: Int64, done: Int64 = 0, _ state: Torrent.State = .downloading) -> Torrent {
        Torrent(id: UUID(), name: "t", savePath: URL(fileURLWithPath: folder), state: state, isSequential: false,
                hasMetadata: true, progress: 0, size: size, bytesDone: done, uploaded: 0, downloaded: 0,
                downloadRate: 0, uploadRate: 0, seeds: 0, peers: 0, addedAt: Date())
    }

    func testDiskWarnings() {
        let volume: (URL) -> Volume? = {
            $0.path.hasPrefix("/gone") ? nil
                : $0.path.hasPrefix("/ext") ? Volume(id: "/ext", name: "External", free: 100) : Volume(id: "/", name: "Mac", free: 1000)
        }
        func check(_ torrents: Torrent..., minimum: Int64 = 50) -> [DiskWarning] {
            DiskWarning.check(torrents, minimumFree: minimum, volume: volume)
        }
        XCTAssertEqual(check(torrent("/a", size: 900)), [])
        let shared = check(torrent("/a", size: 900), torrent("/b", size: 900, done: 700))
        XCTAssertEqual(shared.map(\.needed), [1100], "downloads on one disk add up")
        XCTAssertEqual(shared.first?.isTooSmall, true)
        XCTAssertEqual(check(torrent("/a", size: 900), torrent("/b", size: 900, .paused)), [])
        XCTAssertEqual(check(torrent("/ext/x", size: 10), minimum: 200).map(\.isTooSmall), [false])
        XCTAssertEqual(check(torrent("/ext/x", size: 10, done: 10), minimum: 200), [], "nothing left to write")
        XCTAssertEqual(check(torrent("/gone", size: 10)), [])
    }

    // MARK: Settings

    func testSettingsFromBeforeTheSeedingLimitStillLoad() throws {
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(EngineSettings())) as? [String: Any])
        saved["seedRatioLimit"] = nil
        saved["listenPort"] = 7000
        let settings = try JSONDecoder().decode(EngineSettings.self, from: JSONSerialization.data(withJSONObject: saved))
        XCTAssertEqual(settings.listenPort, 7000)
        XCTAssertNil(settings.seedRatioLimit)
    }

    // MARK: Trash

    func testWhatGoesToTheTrash() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("TorrentKit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        func write(_ path: String) throws {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
        }
        func items(_ paths: [String]) -> [String] {
            DownloadedFiles(folder: folder, paths: paths).items().map { String($0.path.dropFirst(folder.path.count + 1)) }
        }
        try write("single.iso")
        try write("Show/1.mkv")
        try write("Show/Subs/1.srt")
        try write("Show/.DS_Store")
        XCTAssertEqual(items(["single.iso"]), ["single.iso"])
        XCTAssertEqual(items(["missing.iso"]), [])
        XCTAssertEqual(items(["Gone/1.mkv"]), [])
        XCTAssertEqual(items(["Show/1.mkv", "Show/Subs/1.srt", "Show/skipped.mkv"]), ["Show"])
        try write("Show/Subs/mine.srt")
        XCTAssertEqual(items(["Show/1.mkv", "Show/Subs/1.srt", "Show/skipped.mkv"]), ["Show/1.mkv", "Show/Subs/1.srt"])
    }
}

import Foundation
import XCTest
@testable import TorrentKit

/// Three pseudo-random files and a matching .torrent (v1, 64 KiB pieces, no trackers).
enum Fixture {
    static let infoHash = "a25f55cdb3211ef0746b1deb04e38e9579ca9868"
    static let torrent = Data(base64Encoded: "ZDQ6aW5mb2Q1OmZpbGVzbGQ2Omxlbmd0aGk3MDAwMDBlNDpwYXRobDU6YS5iaW5lZWQ2Omxlbmd0aGkzMDAwMDFlNDpwYXRobDU6Yi5iaW5lZWQ2Omxlbmd0aGk3NzdlNDpwYXRobDU6Yy50eHRlZWU0Om5hbWU3OkZpeHR1cmUxMjpwaWVjZSBsZW5ndGhpNjU1MzZlNjpwaWVjZXMzMjA6cBdNM/C36c1AAtIHwM2WkcifK30C+cZYZonZTnV7zwEy8IHa165ra4GhN5cyDUap9FbI9gqKKQq7meCVB6w2EFH3BwH/5/N5OsmUXzjWYksDMkZvbyrnRS3BH8KEv6BanbYmWxr23LOrZyQ6QWFTQcH2lM0oHv80SveQyyqTwihxlWy+kncS1G3wtRd+ogCuSNlRziNOqKVlmjI+gXx+l82rHzxeEevO4SoWEwuimSrQUMP9AUwxr8dSjtBJD1D1AdGhqetQjHB4rZQteqIR9ygXhV6dvyNqtH8XsTHgz6hYAIT5Q56N1JuFoyrCKVZtuiZaP/ZmEkfe8ZuCrzZXq/chBWBiwg7Bh7wjkrNs2YKaOacEGX/TpSOofCGURIjNizw4kT4IubryS2OJ9+N20n+XfSFdqnw9iZVb5w9vCL9lZQ==")!

    static let files: [(name: String, data: Data)] = {
        var x: UInt64 = 12345
        func generate(_ count: Int) -> Data {
            Data((0..<count).map { _ in
                x = (x &* 1103515245 &+ 12345) & 0x7fff_ffff
                return UInt8(truncatingIfNeeded: x >> 16)
            })
        }
        return [("a.bin", generate(700_000)), ("b.bin", generate(300_001)), ("c.txt", generate(777))]
    }()

    static func write(to directory: URL) throws {
        let root = directory.appendingPathComponent("Fixture")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for file in files { try file.data.write(to: root.appendingPathComponent(file.name)) }
    }
}

/// Folds an engine's event stream into something a test can wait on.
actor Recorder {
    private(set) var torrents: [UUID: Torrent] = [:]
    private(set) var port: Int?
    private(set) var finished: [UUID] = []
    private(set) var problems: [String] = []

    init(_ engine: TorrentEngine) {
        let events = engine.events
        Task { for await event in events { await self.record(event) } }
    }

    private func record(_ event: TorrentEvent) {
        switch event {
        case .updated(let changed): for torrent in changed { torrents[torrent.id] = torrent }
        case .added: break
        case .removed(let id): torrents[id] = nil
        case .finished(let id): finished.append(id)
        case .failed(_, let message), .warning(let message): problems.append(message)
        case .listening(let port): self.port = port
        }
    }

    func wait(_ what: String, seconds: Double = 20, for condition: @Sendable (isolated Recorder) -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(self) {
            if Date() > deadline {
                throw TorrentError(message: "Timed out: \(what). \(torrents.values) \(problems)")
            }
            try await Task.sleep(for: .milliseconds(30))
        }
    }
}

final class EngineTests: XCTestCase, @unchecked Sendable {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("TorrentKit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    /// Loopback only: tests never touch the real network.
    private var offline: EngineSettings {
        var settings = EngineSettings()
        settings.listenInterfaces = "127.0.0.1:0"
        settings.enableDHT = false
        settings.enableLocalDiscovery = false
        settings.enablePortMapping = false
        return settings
    }

    private func makeEngine(_ name: String, seedRatioLimit: Double? = nil) throws -> TorrentEngine {
        var settings = offline
        settings.seedRatioLimit = seedRatioLimit
        let trash = try dir("trash")
        return try TorrentEngine(directory: root.appendingPathComponent(name), settings: settings) {
            try FileManager.default.moveItem(at: $0, to: trash.appendingPathComponent($0.lastPathComponent))
        }
    }

    private func contents(_ name: String) -> [String] {
        ((try? FileManager.default.subpathsOfDirectory(atPath: root.appendingPathComponent(name).path)) ?? []).sorted()
    }

    /// An engine already seeding the fixture from "data".
    private func seeding(_ engine: TorrentEngine) async throws -> (Recorder, UUID) {
        let data = try dir("data")
        try Fixture.write(to: data)
        let log = Recorder(engine)
        try await engine.start()
        let id = try await engine.add(.file(Fixture.torrent), options: AddOptions(folder: data))
        try await log.wait("seeding") { $0.torrents[id]?.state == .seeding }
        return (log, id)
    }

    private func dir(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func startSeeder() async throws -> (TorrentEngine, magnet: String) {
        let data = try dir("seed-data")
        try Fixture.write(to: data)
        let seeder = try makeEngine("seeder")
        let log = Recorder(seeder)
        try await seeder.start()
        let id = try await seeder.add(.file(Fixture.torrent), options: AddOptions(folder: data))
        try await log.wait("seeder ready") { $0.torrents[id]?.state == .seeding && $0.port != nil }
        let port = await log.port!
        // Existing files were only checked, so nothing "finished downloading".
        let finished = await log.finished
        XCTAssertEqual(finished, [])
        return (seeder, "magnet:?xt=urn:btih:\(Fixture.infoHash)&x.pe=127.0.0.1:\(port)")
    }

    func testDownloadsFromMagnetThenSurvivesRestart() async throws {
        let (seeder, magnet) = try await startSeeder()
        let downloads = try dir("downloads")

        let first = try makeEngine("leecher")
        let log = Recorder(first)
        try await first.start()
        let id = try await first.add(.magnet(magnet), options: AddOptions(folder: downloads))
        try await log.wait("download") { $0.finished == [id] && $0.torrents[id]?.isComplete == true }
        // libtorrent folds transfer totals in once a second.
        try await log.wait("stats") { $0.torrents[id]?.downloaded ?? 0 >= 1_000_778 }

        for file in Fixture.files {
            let saved = try Data(contentsOf: downloads.appendingPathComponent("Fixture/\(file.name)"))
            XCTAssertEqual(saved, file.data, file.name)
        }
        let details = await first.details(for: id)
        XCTAssertEqual(details.files.map(\.path), ["Fixture/a.bin", "Fixture/b.bin", "Fixture/c.txt"])
        XCTAssertEqual(details.files.map(\.progress), [1, 1, 1])
        let link = await first.magnetLink(for: id)
        XCTAssertTrue(link?.contains(Fixture.infoHash) == true, link ?? "nil")
        await first.shutdown()
        await seeder.shutdown()

        // Same directory, new session: known by the same id, and not paused.
        let second = try makeEngine("leecher")
        let log2 = Recorder(second)
        try await second.start()
        try await log2.wait("restore") { $0.torrents[id]?.state == .seeding }
        let restored = await log2.torrents[id]!
        XCTAssertEqual(restored.name, "Fixture")
        XCTAssertEqual(restored.savePath.path, downloads.path)
        XCTAssertGreaterThanOrEqual(restored.downloaded, 1_000_778)
        let finishedAgain = await log2.finished
        XCTAssertEqual(finishedAgain, [], "finished must not fire again after a relaunch")
        await second.shutdown()
    }

    func testPauseIsRememberedAndResumeWorks() async throws {
        let first = try makeEngine("engine")
        let log = Recorder(first)
        try await first.start()
        let id = try await first.add(.file(Fixture.torrent), options: AddOptions(folder: dir("downloads")))
        try await log.wait("downloading") { $0.torrents[id]?.state == .downloading }
        await first.pause(id)
        try await log.wait("paused") { $0.torrents[id]?.state == .paused }
        await first.shutdown()

        let second = try makeEngine("engine")
        let log2 = Recorder(second)
        try await second.start()
        try await log2.wait("still paused") { $0.torrents[id]?.state == .paused }
        await second.resume(id)
        try await log2.wait("resumed") { $0.torrents[id]?.state == .downloading }
        await second.shutdown()
    }

    func testSkippingAFileShrinksTheSelection() async throws {
        let engine = try makeEngine("engine")
        let log = Recorder(engine)
        try await engine.start()
        let id = try await engine.add(.file(Fixture.torrent), options: AddOptions(folder: dir("downloads"), paused: true))
        try await log.wait("added") { $0.torrents[id]?.state == .paused }
        await engine.setPriority(.skip, file: 0, of: id)
        try await log.wait("smaller") { $0.torrents[id]?.size ?? .max < 1_000_778 }
        let priorities = await engine.details(for: id).files.map(\.priority)
        XCTAssertEqual(priorities, [.skip, .normal, .normal])
        await engine.shutdown()
    }

    // MARK: Trash

    private let fixtureFiles = ["Fixture", "Fixture/a.bin", "Fixture/b.bin", "Fixture/c.txt"]

    func testRemoveMovesDataToTrashAndStaysGone() async throws {
        let engine = try makeEngine("engine")
        let (log, id) = try await seeding(engine)
        await engine.remove(id, trashFiles: true)
        try await log.wait("trashed") { _ in self.contents("trash") == self.fixtureFiles }
        XCTAssertEqual(contents("data"), [])
        await engine.shutdown()
        XCTAssertEqual(contents("engine/Torrents"), [])
    }

    func testRemoveCanKeepFiles() async throws {
        let engine = try makeEngine("engine")
        let (_, id) = try await seeding(engine)
        await engine.remove(id, trashFiles: false)
        await engine.shutdown()
        XCTAssertEqual(contents("data"), fixtureFiles)
        XCTAssertEqual(contents("trash"), [])
    }

    func testTrashLeavesOtherFilesAlone() async throws {
        let engine = try makeEngine("engine")
        let (_, id) = try await seeding(engine)
        try Data("mine".utf8).write(to: root.appendingPathComponent("data/Fixture/notes.txt"))
        await engine.remove(id, trashFiles: true)
        // Quitting straight away must not leave the files behind.
        await engine.shutdown()
        XCTAssertEqual(contents("data"), ["Fixture", "Fixture/notes.txt"])
        XCTAssertEqual(contents("trash"), ["a.bin", "b.bin", "c.txt"])
    }

    func testFailedTrashKeepsFilesAndSaysSo() async throws {
        let engine = try makeEngine("engine")
        let (log, id) = try await seeding(engine)
        _ = try dir("trash/Fixture") // makes the stand-in Trash refuse
        await engine.remove(id, trashFiles: true)
        try await log.wait("warning") { $0.problems.contains { $0.contains("to the Trash") } }
        XCTAssertEqual(contents("data"), fixtureFiles)
        await engine.shutdown()
    }

    // MARK: Moving

    func testMoveKeepsSeedingAndSurvivesRestart() async throws {
        let first = try makeEngine("engine")
        let (log, id) = try await seeding(first)
        let folder = try dir("moved")
        await first.move(id, to: folder)
        try await log.wait("moved") { $0.torrents[id]?.savePath.path == folder.path && $0.torrents[id]?.state == .seeding }
        XCTAssertEqual(contents("moved"), fixtureFiles)
        XCTAssertEqual(contents("data"), [])
        await first.move(id, to: folder) // already there
        // Quitting right after asking must finish the move first.
        let last = try dir("last")
        await first.move(id, to: last)
        await first.shutdown()
        let problems = await log.problems
        XCTAssertEqual(problems, [])
        XCTAssertEqual(contents("last"), fixtureFiles)

        let second = try makeEngine("engine")
        let log2 = Recorder(second)
        try await second.start()
        try await log2.wait("restored") { $0.torrents[id]?.state == .seeding }
        let path = await log2.torrents[id]?.savePath.path
        XCTAssertEqual(path, last.path)
        await second.shutdown()
    }

    func testMoveNeverReplacesFiles() async throws {
        let engine = try makeEngine("engine")
        let (log, id) = try await seeding(engine)
        let folder = try dir("taken")
        _ = try dir("taken/Fixture")
        let existing = folder.appendingPathComponent("Fixture/b.bin")
        try Data("mine".utf8).write(to: existing)
        await engine.move(id, to: folder)
        try await log.wait("refused") { $0.problems.contains { $0.contains("same name") } }
        XCTAssertEqual(try Data(contentsOf: existing), Data("mine".utf8))
        XCTAssertEqual(contents("data"), fixtureFiles)
        try await log.wait("still seeding") { $0.torrents[id]?.state == .seeding }
        let path = await log.torrents[id]?.savePath.lastPathComponent
        XCTAssertEqual(path, "data")
        await engine.shutdown()
    }

    func testMovePausedDownloadAndMagnet() async throws {
        let engine = try makeEngine("engine")
        let log = Recorder(engine)
        try await engine.start()
        let folder = try dir("moved")
        let paused = try await engine.add(.file(Fixture.torrent), options: AddOptions(folder: dir("data"), paused: true))
        let magnet = try await engine.add(.magnet("magnet:?xt=urn:btih:" + String(repeating: "1", count: 40)),
                                          options: AddOptions(folder: dir("data")))
        for id in [paused, magnet] {
            try await log.wait("added") { $0.torrents[id] != nil }
            await engine.move(id, to: folder)
            try await log.wait("moved") { $0.torrents[id]?.savePath.path == folder.path }
        }
        let state = await log.torrents[paused]?.state
        XCTAssertEqual(state, .paused)
        await engine.shutdown()
    }

    func testTrashDuringMove() async throws {
        let engine = try makeEngine("engine")
        let (log, id) = try await seeding(engine)
        await engine.move(id, to: try dir("moved"))
        await engine.remove(id, trashFiles: true)
        try await log.wait("trashed") { _ in self.contents("trash") == self.fixtureFiles }
        XCTAssertEqual(contents("moved") + contents("data"), [])
        await engine.shutdown()
        XCTAssertEqual(contents("engine/Torrents"), [])
    }

    // MARK: Pausing everything

    func testPausingEverythingHoldsTransfersAndLeavesTorrentsAlone() async throws {
        let (seeder, magnet) = try await startSeeder()
        var settings = offline
        settings.isPaused = true
        let engine = try TorrentEngine(directory: root.appendingPathComponent("leecher"), settings: settings) { _ in }
        let log = Recorder(engine)
        try await engine.start()
        let id = try await engine.add(.magnet(magnet), options: AddOptions(folder: dir("downloads")))
        try await log.wait("held") { $0.torrents[id]?.state == .queued }
        try await Task.sleep(for: .seconds(2))
        let held = await log.torrents[id]
        XCTAssertEqual(held?.hasMetadata, false)
        XCTAssertEqual(held?.peers, 0)
        do {
            _ = try await engine.resolve(magnet: "magnet:?xt=urn:btih:" + String(repeating: "1", count: 40))
            XCTFail("would wait for ever")
        } catch {}

        settings.isPaused = false
        await engine.apply(settings)
        try await log.wait("download") { $0.torrents[id]?.state == .seeding }

        // One the user paused stays paused through it.
        await engine.pause(id)
        try await log.wait("paused") { $0.torrents[id]?.state == .paused }
        settings.isPaused = true
        await engine.apply(settings)
        settings.isPaused = false
        await engine.apply(settings)
        try await Task.sleep(for: .milliseconds(1500))
        let state = await log.torrents[id]?.state
        XCTAssertEqual(state, .paused)
        await engine.shutdown()
        await seeder.shutdown()
    }

    // MARK: Seeding limit

    func testSeedingStopsAtRatio() async throws {
        let seeder = try makeEngine("engine", seedRatioLimit: 0.9)
        let (log, id) = try await seeding(seeder)
        try await log.wait("listening") { $0.port != nil }
        let port = await log.port!
        let leecher = try makeEngine("leecher")
        let log2 = Recorder(leecher)
        try await leecher.start()
        let copy = try await leecher.add(.magnet("magnet:?xt=urn:btih:\(Fixture.infoHash)&x.pe=127.0.0.1:\(port)"),
                                         options: AddOptions(folder: dir("downloads")))
        try await log2.wait("download") { $0.torrents[copy]?.isComplete == true }
        try await log.wait("stopped") { $0.torrents[id]?.state == .paused }
        let ratio = await log.torrents[id]!.ratio
        XCTAssertGreaterThanOrEqual(ratio, 0.9)
        let other = await log2.torrents[copy]?.state
        XCTAssertEqual(other, .seeding, "no limit there")
        await leecher.shutdown()
        await seeder.shutdown()
    }

    func testResumingSeedsPastTheLimitUntilItChanges() async throws {
        let first = try makeEngine("engine")
        let (log, id) = try await seeding(first)
        var settings = EngineSettings()
        settings.listenInterfaces = "127.0.0.1:0"
        settings.enableDHT = false
        settings.enableLocalDiscovery = false
        settings.enablePortMapping = false
        settings.seedRatioLimit = 0
        await first.apply(settings)
        try await log.wait("stopped") { $0.torrents[id]?.state == .paused }
        await first.resume(id)
        try await log.wait("resumed") { $0.torrents[id]?.state == .seeding }
        try await Task.sleep(for: .seconds(2))
        var state = await log.torrents[id]?.state
        XCTAssertEqual(state, .seeding)
        await first.shutdown()

        let second = try makeEngine("engine", seedRatioLimit: 0)
        let log2 = Recorder(second)
        try await second.start()
        try await log2.wait("restored") { $0.torrents[id]?.state == .seeding }
        try await Task.sleep(for: .seconds(2))
        state = await log2.torrents[id]?.state
        XCTAssertEqual(state, .seeding, "remembered across a relaunch")
        settings.downloadLimit = 1000
        await second.apply(settings)
        try await Task.sleep(for: .milliseconds(500))
        state = await log2.torrents[id]?.state
        XCTAssertEqual(state, .seeding, "other settings don't matter")
        settings.seedRatioLimit = nil
        await second.apply(settings)
        settings.seedRatioLimit = 0
        await second.apply(settings)
        try await log2.wait("new limit") { $0.torrents[id]?.state == .paused }
        await second.shutdown()
    }

    func testUnfinishedDownloadIgnoresSeedingLimit() async throws {
        let engine = try makeEngine("engine", seedRatioLimit: 0)
        let log = Recorder(engine)
        try await engine.start()
        let id = try await engine.add(.file(Fixture.torrent), options: AddOptions(folder: dir("downloads")))
        try await log.wait("downloading") { $0.torrents[id]?.state == .downloading }
        try await Task.sleep(for: .milliseconds(1500))
        let state = await log.torrents[id]?.state
        XCTAssertEqual(state, .downloading)
        await engine.shutdown()
    }

    func testBadInputIsReportedNotFatal() async throws {
        let engine = try makeEngine("engine")
        try await engine.start()
        let folder = try dir("downloads")
        for bad in [TorrentSource.file(Data("nope".utf8)), .file(Data()), .magnet("magnet:?xt=urn:btih:zz")] {
            do {
                try await engine.add(bad, options: AddOptions(folder: folder))
                XCTFail("accepted \(bad)")
            } catch let error as TorrentError { XCTAssertFalse(error.message.isEmpty) }
        }
        try await engine.add(.file(Fixture.torrent), options: AddOptions(folder: folder))
        do {
            try await engine.add(.file(Fixture.torrent), options: AddOptions(folder: folder))
            XCTFail("accepted a duplicate")
        } catch let error as TorrentError { XCTAssertEqual(error.kind, .duplicate) }
        await engine.shutdown()
    }

    @MainActor func testStoreMirrorsEngine() async throws {
        let engine = try makeEngine("engine")
        let store = TorrentStore(engine: engine)
        let running = Task { await store.run() }
        func wait(_ what: String, _ condition: () -> Bool) async throws {
            for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(25)) }
            XCTAssertTrue(condition(), what)
        }
        try await wait("listening") { store.listenPort != nil }
        try await store.add(.file(Fixture.torrent), options: AddOptions(folder: dir("downloads")))
        try await wait("appears") { store.torrents.first?.name == "Fixture" }
        store.remove(store.torrents.map(\.id), trashFiles: false)
        try await wait("disappears") { store.torrents.isEmpty }
        await store.shutdown()
        await running.value // the event stream ends, so run() returns
        XCTAssertNil(store.alert)
    }

    @MainActor func testNoticesForNewTorrentsOnly() async throws {
        let (seeder, magnet) = try await startSeeder()
        let downloads = try dir("downloads")
        for launch in 1...2 {
            let store = TorrentStore(engine: try makeEngine("leecher"))
            var notices: [TorrentNotice] = []
            store.onNotice = { notices.append($0) }
            let running = Task { await store.run() }
            for _ in 0..<200 where store.listenPort == nil { try await Task.sleep(for: .milliseconds(25)) }
            if launch == 1 {
                try await store.add(.magnet(magnet), options: AddOptions(folder: downloads))
                for _ in 0..<400 where notices.count < 2 { try await Task.sleep(for: .milliseconds(25)) }
                XCTAssertEqual(notices.map(\.kind), [.added, .finished])
                XCTAssertEqual(notices.last?.torrent.name, "Fixture")
                XCTAssertFalse(notices.first?.torrent.name.isEmpty ?? true)
            } else {
                for _ in 0..<200 where store.torrents.first?.state != .seeding { try await Task.sleep(for: .milliseconds(25)) }
                XCTAssertEqual(store.torrents.first?.state, .seeding)
                XCTAssertEqual(notices, [], "a relaunch must stay quiet")
            }
            await store.shutdown()
            await running.value
        }
        await seeder.shutdown()
    }

    @MainActor func testNoticeWording() async throws {
        let store = TorrentStore(engine: try makeEngine("engine"))
        var notices: [TorrentNotice] = []
        store.onNotice = { notices.append($0) }
        let running = Task { await store.run() }
        for _ in 0..<200 where store.listenPort == nil { try await Task.sleep(for: .milliseconds(25)) }
        try await store.add(.file(Fixture.torrent), options: AddOptions(folder: dir("downloads")))
        for _ in 0..<200 where notices.isEmpty { try await Task.sleep(for: .milliseconds(25)) }
        await store.shutdown()
        await running.value

        let one = try XCTUnwrap(notices.first)
        XCTAssertNil(TorrentNotice.text(for: []))
        XCTAssertTrue(TorrentNotice.text(for: [one])! == ("Torrent Added", "Fixture"))
        XCTAssertTrue(TorrentNotice.text(for: Array(repeating: one, count: 5))!
            == ("5 Torrents Added", "Fixture\nFixture\nFixture\nand 2 more"))
        var failed = one
        failed.kind = .failed
        failed.message = "Disk full"
        XCTAssertTrue(TorrentNotice.text(for: [failed])! == ("Torrent Failed", "Fixture\nDisk full"))
    }

    func testQueueOrderCanChangeAndSurvivesRestart() async throws {
        let first = try makeEngine("engine")
        let log = Recorder(first)
        try await first.start()
        let folder = try dir("downloads")
        var ids: [UUID] = []
        for n in 1...4 {
            ids.append(try await first.add(.magnet("magnet:?xt=urn:btih:" + String(repeating: "\(n)", count: 40)),
                                           options: AddOptions(folder: folder)))
        }
        let wanted = [ids[2], ids[0], ids[3], ids[1]]
        await first.setQueueOrder(wanted)
        try await log.wait("reordered") { log in
            log.torrents.values.sorted { $0.queueOrder < $1.queueOrder }.map(\.id) == wanted
        }
        await first.shutdown()

        let second = try makeEngine("engine")
        let log2 = Recorder(second)
        try await second.start()
        try await log2.wait("restored in order") { log in
            log.torrents.values.sorted { $0.queueOrder < $1.queueOrder }.map(\.id) == wanted
        }
        await second.shutdown()
    }

    func testChoosingFilesFromTorrentFile() async throws {
        let contents = try TorrentEngine.inspect(Fixture.torrent)
        XCTAssertEqual(contents.name, "Fixture")
        XCTAssertEqual(contents.files.map(\.path), ["Fixture/a.bin", "Fixture/b.bin", "Fixture/c.txt"])
        XCTAssertEqual(contents.size(), 1_000_778)
        XCTAssertEqual(contents.size(skipping: [0]), 300_778)
        XCTAssertThrowsError(try TorrentEngine.inspect(Data("nope".utf8)))

        let engine = try makeEngine("engine")
        try await engine.start()
        let id = try await engine.add(contents.source, options: AddOptions(
            folder: dir("downloads"), sequential: true, skippedFiles: [0, 2, 99, -1]))
        let priorities = await engine.details(for: id).files.map(\.priority)
        XCTAssertEqual(priorities, [.skip, .normal, .skip])
        await engine.shutdown()
    }

    /// The whole path: fetch a magnet's file list, choose, download just that.
    func testChoosingFilesFromMagnet() async throws {
        let (seeder, magnet) = try await startSeeder()
        let engine = try makeEngine("leecher")
        let log = Recorder(engine)
        try await engine.start()
        let contents = try await engine.resolve(magnet: magnet)
        XCTAssertEqual(contents.name, "Fixture")
        XCTAssertEqual(contents.files.count, 3)
        var known = await log.torrents
        XCTAssertTrue(known.isEmpty, "a preview must never show up in the list")

        let downloads = try dir("downloads")
        let id = try await engine.add(contents.source, options: AddOptions(
            folder: downloads, sequential: true, skippedFiles: [0]))
        try await log.wait("partial download") { $0.finished == [id] && $0.torrents[id]?.isComplete == true }
        known = await log.torrents
        XCTAssertEqual(known.count, 1)
        XCTAssertEqual(known[id]?.isSequential, true)
        XCTAssertEqual(known[id]?.savePath.path, downloads.path)
        let saved = try Data(contentsOf: downloads.appendingPathComponent("Fixture/b.bin"))
        XCTAssertEqual(saved, Fixture.files[1].data)
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloads.appendingPathComponent("Fixture/a.bin").path))
        await engine.shutdown()
        await seeder.shutdown()
        let files = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("leecher/Torrents").path)
        XCTAssertEqual(files, ["\(id.uuidString).fastresume"])
    }

    func testCancelledPreviewLeavesNothingBehind() async throws {
        let engine = try makeEngine("engine")
        try await engine.start()
        let magnet = "magnet:?xt=urn:btih:\(Fixture.infoHash)"
        let preview = Task { try await engine.resolve(magnet: magnet) }
        try await Task.sleep(for: .milliseconds(300))
        preview.cancel()
        do { _ = try await preview.value; XCTFail("resolved without peers") } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        // The same link can then be added normally rather than being a duplicate.
        try await engine.add(.magnet(magnet), options: AddOptions(folder: dir("downloads")))
        await engine.shutdown()
    }

    func testLimitsReachLibtorrent() async throws {
        let engine = try makeEngine("engine")
        try await engine.start()
        var settings = EngineSettings()
        settings.listenInterfaces = "127.0.0.1:0"
        settings.enableDHT = false
        settings.enableLocalDiscovery = false
        settings.enablePortMapping = false
        settings.downloadLimit = 250_000
        settings.uploadLimit = 50_000
        await engine.apply(settings)
        let limits = await engine.appliedLimits()
        XCTAssertEqual(limits?.download, 250_000)
        XCTAssertEqual(limits?.upload, 50_000)
        await engine.shutdown()
    }

    func testParsesTextSources() {
        XCTAssertEqual(TorrentSource(text: " \(Fixture.infoHash)\n"), .magnet("magnet:?xt=urn:btih:\(Fixture.infoHash)"))
        XCTAssertNotNil(TorrentSource(text: "MAGNET:?xt=urn:btih:\(Fixture.infoHash)"))
        XCTAssertNil(TorrentSource(text: "https://example.com"))
        XCTAssertNil(TorrentSource(text: ""))
    }
}

import Foundation
import XCTest
@testable import TorrentKit

final class FolderWatcherTests: XCTestCase {
    private actor Inbox {
        var received: [Data] = []
        var error: TorrentError?
        func fail(with error: TorrentError?) { self.error = error }
        func add(_ data: Data) throws {
            if let error { throw error }
            received.append(data)
        }
    }

    private var root: URL!
    private var folder: URL!
    private var stateFile: URL { root.appendingPathComponent("watched.json") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("Watch-\(UUID().uuidString)")
        folder = root.appendingPathComponent("in")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func makeWatcher() -> FolderWatcher {
        FolderWatcher(stateFile: stateFile) { try FileManager.default.removeItem(at: $0) }
    }
    private func write(_ name: String, _ text: String) throws {
        try Data(text.utf8).write(to: folder.appendingPathComponent(name))
    }
    private func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path)
    }
    /// Two passes: a file must look the same twice before it is used.
    @discardableResult
    private func settle(_ watcher: FolderWatcher, _ inbox: Inbox, delete: Bool = false) async -> FolderWatcher.Result {
        _ = await watcher.scan(folder, deleteAfterAdding: delete) { try await inbox.add($0) }
        return await watcher.scan(folder, deleteAfterAdding: delete) { try await inbox.add($0) }
    }

    func testAddsOnceEvenAcrossRelaunch() async throws {
        let inbox = Inbox()
        try write("one.torrent", "1")
        try write("TWO.TORRENT", "2")
        try write("notes.txt", "x")
        try write(".hidden.torrent", "x")
        let first = makeWatcher()
        let result = await settle(first, inbox)
        XCTAssertEqual(result.added, 2)
        await settle(first, inbox)
        await settle(makeWatcher(), inbox)
        let count = await inbox.received.count
        XCTAssertEqual(count, 2)
        XCTAssertTrue(exists("one.torrent"), "kept unless deletion is on")
    }

    func testWaitsForFileToFinishWriting() async throws {
        let inbox = Inbox(), watcher = makeWatcher()
        for text in ["a", "ab", "abc"] {
            try write("slow.torrent", text)
            _ = await watcher.scan(folder, deleteAfterAdding: true) { try await inbox.add($0) }
        }
        var received = await inbox.received
        XCTAssertEqual(received, [])
        _ = await watcher.scan(folder, deleteAfterAdding: true) { try await inbox.add($0) }
        received = await inbox.received
        XCTAssertEqual(received, [Data("abc".utf8)])
        XCTAssertFalse(exists("slow.torrent"))
    }

    func testBadFileIsReportedOnceAndNeverDeleted() async throws {
        let inbox = Inbox(), watcher = makeWatcher()
        await inbox.fail(with: TorrentError(message: "bad"))
        try write("bad.torrent", "x")
        let first = await settle(watcher, inbox, delete: true)
        XCTAssertEqual(first.problems, ["bad.torrent: bad"])
        let second = await settle(watcher, inbox, delete: true)
        XCTAssertEqual(second.problems, [])
        XCTAssertTrue(exists("bad.torrent"))
        // Replaced with a good copy: tried again.
        await inbox.fail(with: nil)
        try write("bad.torrent", "good now")
        let third = await settle(watcher, inbox, delete: true)
        XCTAssertEqual(third.added, 1)
        XCTAssertFalse(exists("bad.torrent"))
    }

    func testEngineNotRunningIsRetried() async throws {
        let inbox = Inbox(), watcher = makeWatcher()
        await inbox.fail(with: TorrentError(message: "off", kind: .notRunning))
        try write("a.torrent", "x")
        let early = await settle(watcher, inbox, delete: true)
        XCTAssertEqual(early, FolderWatcher.Result())
        XCTAssertTrue(exists("a.torrent"))
        await inbox.fail(with: nil)
        let later = await settle(watcher, inbox, delete: true)
        XCTAssertFalse(exists("a.torrent"))
        XCTAssertEqual(later.problems, [])
    }

    func testMissingFolderIsReported() async {
        let result = await makeWatcher().scan(root.appendingPathComponent("gone"), deleteAfterAdding: false) { _ in }
        XCTAssertNotNil(result.folderError)
    }

    func testWithRealEngineIncludingDuplicate() async throws {
        var settings = EngineSettings()
        settings.listenInterfaces = "127.0.0.1:0"
        settings.enableDHT = false
        settings.enableLocalDiscovery = false
        settings.enablePortMapping = false
        let engine = try TorrentEngine(directory: root.appendingPathComponent("engine"), settings: settings) { _ in }
        let downloads = root.appendingPathComponent("downloads")
        let watcher = makeWatcher()
        let add: @Sendable (Data) async throws -> Void = { try await engine.add(.file($0), options: AddOptions(folder: downloads)) }

        try Fixture.torrent.write(to: folder.appendingPathComponent("a.torrent"))
        try Fixture.torrent.write(to: folder.appendingPathComponent("b.torrent"))
        for _ in 0..<2 { _ = await watcher.scan(folder, deleteAfterAdding: true, add: add) }
        XCTAssertTrue(exists("a.torrent"), "the engine hasn't started, so nothing may be deleted")

        try await engine.start()
        let result = await watcher.scan(folder, deleteAfterAdding: true, add: add)
        XCTAssertEqual(result, FolderWatcher.Result(added: 1))
        XCTAssertFalse(exists("a.torrent"))
        XCTAssertFalse(exists("b.torrent"), "a duplicate is already in the list")
        await engine.shutdown()
        let saved = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("engine/Torrents").path)
        XCTAssertEqual(saved.count, 1)
    }
}

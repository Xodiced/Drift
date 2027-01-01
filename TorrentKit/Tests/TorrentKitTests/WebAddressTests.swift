import Foundation
import XCTest
@testable import TorrentKit

/// Answers every connection on a loopback port with the same bytes.
private final class TinyServer: Sendable {
    private let listener: Int32
    let port: UInt16

    /// - Parameter reply: nil leaves the request unanswered.
    init(reply: Data?) throws {
        #if canImport(Darwin)
        let stream = SOCK_STREAM
        #else
        let stream = Int32(SOCK_STREAM.rawValue)
        #endif
        let listener = socket(AF_INET, stream, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ready = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, length) == 0 && listen(listener, 8) == 0 && getsockname(listener, $0, &length) == 0
            }
        }
        guard ready else { throw TorrentError(message: "Couldn't start the test server") }
        self.listener = listener
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread {
            while true {
                let client = accept(listener, nil, nil)
                guard client >= 0 else { return }
                #if canImport(Darwin)
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                let flags: Int32 = 0
                #else
                let flags = Int32(MSG_NOSIGNAL)
                #endif
                var request = [UInt8](repeating: 0, count: 4096)
                _ = recv(client, &request, request.count, 0)
                guard let reply else { continue }
                reply.withUnsafeBytes { bytes in
                    var sent = 0
                    while sent < bytes.count {
                        let count = send(client, bytes.baseAddress! + sent, bytes.count - sent, flags)
                        if count <= 0 { break }
                        sent += count
                    }
                }
                close(client)
            }
        }
    }

    convenience init(_ status: String = "200 OK", headers: [String] = [], body: Data = Data()) throws {
        let head = ["HTTP/1.1 \(status)", "Connection: close"] + headers
        try self.init(reply: Data((head.joined(separator: "\r\n") + "\r\n\r\n").utf8) + body)
    }

    var url: URL { URL(string: "http://127.0.0.1:\(port)/a.torrent")! }
    func stop() {
        shutdown(listener, Int32(SHUT_RDWR))
        close(listener)
    }
}

final class WebAddressTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("Web-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func makeEngine() throws -> TorrentEngine {
        var settings = EngineSettings()
        settings.listenInterfaces = "127.0.0.1:0"
        settings.enableDHT = false
        settings.enableLocalDiscovery = false
        settings.enablePortMapping = false
        return try TorrentEngine(directory: root.appendingPathComponent("engine"), settings: settings) { _ in }
    }

    private func message(from server: TinyServer) async -> String? {
        defer { server.stop() }
        do {
            _ = try await TorrentFileDownload.data(from: server.url)
            return nil
        } catch { return (error as? TorrentError)?.message ?? "unexpected: \(error)" }
    }

    func testRecognizesAddresses() {
        XCTAssertEqual(TorrentSource(text: " https://example.com/a.torrent?x=1&y=2\n"),
                       .web(URL(string: "https://example.com/a.torrent?x=1&y=2")!))
        XCTAssertNotNil(TorrentSource(text: "HTTP://example.com/download/42"))
        for bad in ["https://", "http:///a.torrent", "ftp://example.com/a.torrent", "file:///a.torrent",
                    "https://example.com/a https://example.com/b", "example.com"] {
            XCTAssertNil(TorrentSource(text: bad), bad)
        }
    }

    func testListsFilesThenAdds() async throws {
        let server = try TinyServer(headers: ["Content-Length: \(Fixture.torrent.count)"], body: Fixture.torrent)
        defer { server.stop() }
        let moved = try TinyServer("302 Found", headers: ["Location: \(server.url)", "Content-Length: 0"])
        defer { moved.stop() }
        let engine = try makeEngine()
        let log = Recorder(engine)
        try await engine.start()

        let contents = try await engine.contents(of: .web(moved.url))
        XCTAssertEqual(contents.files.map(\.size), Fixture.files.map { Int64($0.data.count) })
        XCTAssertEqual(contents.source, .file(Fixture.torrent), "adding it must not download it again")

        let id = try await engine.add(.web(server.url), options: AddOptions(folder: root, paused: true))
        try await log.wait("added") { $0.torrents[id]?.name == "Fixture" }
        do {
            try await engine.add(.web(server.url), options: AddOptions(folder: root))
            XCTFail("added twice")
        } catch let error as TorrentError { XCTAssertEqual(error.kind, .duplicate) }
        await engine.shutdown()
    }

    func testExplainsWhatWentWrong() async throws {
        let page = await message(from: try TinyServer(body: Data("<!DOCTYPE html>".utf8)))
        XCTAssertEqual(page?.contains("isn't a .torrent file"), true, page ?? "no error")
        let empty = await message(from: try TinyServer(headers: ["Content-Length: 0"]))
        XCTAssertEqual(empty, page)
        let huge = await message(from: try TinyServer(headers: ["Content-Length: 5000000000"], body: Data("d".utf8)))
        XCTAssertEqual(huge, page)
        // Without a length, only counting what arrives can stop it.
        let endless = await message(from: try TinyServer(
            body: Data(repeating: UInt8(ascii: "d"), count: TorrentFileDownload.maximumSize + 1_000_000)))
        XCTAssertEqual(endless, page)
        let missing = await message(from: try TinyServer("404 Not Found", headers: ["Content-Length: 0"]))
        XCTAssertEqual(missing, "There is no file at that address.")
        let refused = await message(from: try TinyServer("403 Forbidden", headers: ["Content-Length: 0"]))
        XCTAssertEqual(refused?.contains("sign in"), true, refused ?? "no error")
    }

    func testCancelling() async throws {
        let server = try TinyServer(reply: nil)
        defer { server.stop() }
        let engine = try makeEngine()
        let log = Recorder(engine)
        try await engine.start()
        let url = server.url, folder = root!
        let adding = Task { try await engine.add(.web(url), options: AddOptions(folder: folder)) }
        try await Task.sleep(for: .milliseconds(300))
        let start = ContinuousClock.now
        adding.cancel()
        let result = await adding.result
        XCTAssertThrowsError(try result.get())
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
        let count = await log.torrents.count
        XCTAssertEqual(count, 0)
        await engine.shutdown()
    }
}

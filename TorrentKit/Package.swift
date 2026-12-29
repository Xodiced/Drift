// swift-tools-version:6.0
import Foundation
import PackageDescription

// MARK: Finding libtorrent
//
// Works with MacPorts, Homebrew, or a copy of your own via LIBTORRENT_PREFIX.
// Xcode caches this result: after installing or upgrading libtorrent, use
// File > Packages > Reset Package Caches.

struct Libtorrent {
    var defines: [CXXSetting]
    var includes: [String]
    var libraryPath: String

    static func locate() -> Libtorrent {
        let override = Context.environment["LIBTORRENT_PREFIX"]
        let prefixes = override.map { [$0] } ?? ["/opt/homebrew", "/opt/local", "/usr/local"]
        for prefix in prefixes {
            let path = "\(prefix)/lib/pkgconfig/libtorrent-rasterbar.pc"
            if let config = try? String(contentsOfFile: path, encoding: .utf8) {
                return Libtorrent(prefix: prefix, pkgConfig: config)
            }
        }
        fatalError("""
            libtorrent-rasterbar wasn't found in \(prefixes.joined(separator: ", ")). \
            Install it with `sudo port install libtorrent-rasterbar` or `brew install libtorrent-rasterbar`.
            """)
    }

    init(prefix: String, pkgConfig: String) {
        // Use exactly the defines libtorrent was compiled with. Package managers
        // choose different options (MacPorts turns logging off), and a mismatch
        // changes class layouts, which crashes at runtime instead of failing here.
        let cflags = pkgConfig.split(separator: "\n").first { $0.hasPrefix("Cflags:") } ?? ""
        defines = cflags.split(separator: " ").filter { $0.hasPrefix("-D") }.map { flag in
            let parts = flag.dropFirst(2).split(separator: "=", maxSplits: 1).map(String.init)
            return .define(parts[0], to: parts.count > 1 ? parts[1] : nil)
        }

        // Some headers live outside <prefix>/include: MacPorts' versioned Boost
        // and OpenSSL, and Homebrew's OpenSSL.
        let boostRoot = "\(prefix)/libexec/boost"
        let newestBoost = ((try? FileManager.default.contentsOfDirectory(atPath: boostRoot)) ?? [])
            .filter { $0.first?.isNumber == true }
            .max { $0.compare($1, options: .numeric) == .orderedAscending }
        includes = [
            newestBoost.map { "\(boostRoot)/\($0)/include" },
            "\(prefix)/libexec/openssl3/include",
            "\(prefix)/opt/openssl@4/include",
            "\(prefix)/include",
        ].compactMap { $0 }.filter { FileManager.default.fileExists(atPath: $0) }
        libraryPath = "\(prefix)/lib"
    }
}

let libtorrent = Libtorrent.locate()

let package = Package(
    name: "TorrentKit",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "TorrentKit", targets: ["TorrentKit"]),
    ],
    targets: [
        // C++ target exposing a plain C API. The only code that sees libtorrent.
        .target(
            name: "CTorrentBridge",
            cxxSettings: libtorrent.defines + [
                .unsafeFlags(libtorrent.includes.flatMap { ["-isystem", $0] }),
            ],
            linkerSettings: [
                .unsafeFlags(["-L\(libtorrent.libraryPath)"]),
                .linkedLibrary("torrent-rasterbar"),
            ]
        ),
        .target(name: "TorrentKit", dependencies: ["CTorrentBridge"]),
        .testTarget(name: "TorrentKitTests", dependencies: ["TorrentKit"]),
    ],
    cxxLanguageStandard: .cxx17
)

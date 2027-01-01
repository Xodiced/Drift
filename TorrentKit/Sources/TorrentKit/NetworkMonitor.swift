import Dispatch
import Foundation

/// Tells whether other apps are using the network, for smart speed.
///
/// Asks macOS's own `nettop`, because there is no public API for the traffic of
/// each process, and the total alone can't be told apart from Drift's.
public actor NetworkMonitor {
    private let command: URL
    private var traffic = OtherTraffic()

    public init(command: URL = URL(fileURLWithPath: "/usr/bin/nettop")) { self.command = command }

    /// Call every few seconds. The first call has nothing to compare with, so it says no.
    public func othersAreBusy() async throws -> Bool {
        let output = try await run()
        guard let usage = OtherTraffic.parse(output) else {
            throw TorrentError(message: "macOS didn't report which apps are using the network.")
        }
        return traffic.isBusy(usage, at: Date(), own: ProcessInfo.processInfo.processIdentifier,
                              hasVPN: Self.hasVPN())
    }

    /// Process isn't marked as safe to share on macOS. Waiting for one on a thread
    /// and terminating it from another is fine.
    private struct Running: @unchecked Sendable {
        let process = Process()
        let output = Pipe()
    }

    private func run() async throws -> String {
        let running = Running()
        let process = running.process
        process.executableURL = command
        // One sample: totals per process, as exact numbers, leaving out loopback.
        process.arguments = ["-P", "-x", "-n", "-t", "external", "-J", "bytes_in,bytes_out", "-L", "1"]
        process.standardOutput = running.output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let timeout = Task {
            try await Task.sleep(for: .seconds(4))
            running.process.terminate()
        }
        defer { timeout.cancel() }
        // Reading blocks until the process is done, so keep it off the shared threads.
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let data = (try? running.output.fileHandleForReading.readToEnd()) ?? Data()
                running.process.waitUntilExit()
                continuation.resume(returning: String(decoding: data, as: UTF8.self))
            }
        }
    }

    /// A tunnel with an IPv4 address. macOS keeps a few without one for itself.
    private static func hasVPN() -> Bool {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return false }
        defer { freeifaddrs(first) }
        var next = first
        while let item = next?.pointee {
            next = item.ifa_next
            guard let address = item.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let name = String(cString: item.ifa_name)
            if ["utun", "ipsec", "ppp"].contains(where: name.hasPrefix) { return true }
        }
        return false
    }
}

/// Works out from two readings whether processes other than Drift are busy.
struct OtherTraffic {
    struct Usage: Equatable {
        var received: Int64 = 0
        var sent: Int64 = 0

        /// As much as `other`, or nearly.
        func covers(_ other: Usage) -> Bool {
            Double(received) >= Double(other.received) * 0.9 && Double(sent) >= Double(other.sent) * 0.9
        }
    }

    /// Bytes per second, both ways together. Above chat and mail checks, below any video.
    static let threshold = 50_000.0
    /// How long to stay slow after the last activity. Video arrives in bursts, and
    /// people pause between pages.
    static let hold: TimeInterval = 30

    private var last: (date: Date, usage: [Int32: Usage])?
    private var lastBusy: Date?

    mutating func isBusy(_ usage: [Int32: Usage], at date: Date, own: Int32, hasVPN: Bool) -> Bool {
        defer { last = (date, usage) }
        if let last, date > last.date {
            var change: [Int32: Usage] = [:]
            for (process, now) in usage {
                guard let before = last.usage[process] else { continue }
                // Totals can drop when connections close.
                change[process] = Usage(received: max(now.received - before.received, 0),
                                        sent: max(now.sent - before.sent, 0))
            }
            let mine = change.removeValue(forKey: own) ?? Usage()
            if hasVPN { Self.removeTunnel(from: &change, mine: mine) }
            let bytes = change.values.reduce(0) { $0 + $1.received + $1.sent }
            if Double(bytes) / date.timeIntervalSince(last.date) >= Self.threshold { lastBusy = date }
        }
        guard let lastBusy else { return false }
        return abs(date.timeIntervalSince(lastBusy)) < Self.hold
    }

    /// A VPN app sends on everyone's traffic, Drift's included, so counting it
    /// would make Drift slow down for itself.
    private static func removeTunnel(from change: inout [Int32: Usage], mine: Usage) {
        guard let tunnel = change.max(by: { $0.value.received + $0.value.sent < $1.value.received + $1.value.sent })
        else { return }
        let rest = change.reduce(into: mine) { sum, item in
            guard item.key != tunnel.key else { return }
            sum.received += item.value.received
            sum.sent += item.value.sent
        }
        if tunnel.value.covers(rest) { change[tunnel.key] = nil }
    }

    /// Reads nettop's CSV: a header, then a line for each process such as `Mail.123,4096,512,`.
    static func parse(_ csv: String) -> [Int32: Usage]? {
        var lines = csv.split(whereSeparator: \.isNewline)
            .map { $0.split(separator: ",", omittingEmptySubsequences: false) }[...]
        guard let header = lines.popFirst(), let received = header.firstIndex(of: "bytes_in"),
              let sent = header.firstIndex(of: "bytes_out") else { return nil }
        var usage: [Int32: Usage] = [:]
        for line in lines where line.count > max(received, sent) {
            // Process names can contain dots, and commas too, but those lines fail here.
            guard let id = line[0].split(separator: ".").last.flatMap({ Int32($0) }),
                  let received = Int64(line[received]), let sent = Int64(line[sent]) else { continue }
            usage[id] = Usage(received: received, sent: sent)
        }
        return usage
    }
}

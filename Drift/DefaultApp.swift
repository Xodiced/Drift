import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// What Drift can be the Mac's default app for.
enum LinkKind: CaseIterable, Identifiable {
    case magnet, torrentFile

    var id: Self { self }

    var label: String {
        switch self {
        case .magnet: "Magnet links"
        case .torrentFile: ".torrent files"
        }
    }

    private static var torrentType: UTType {
        // Whatever macOS currently calls .torrent files; another client may have named it.
        UTType(filenameExtension: "torrent") ?? UTType(importedAs: "org.bittorrent.torrent")
    }

    @MainActor var defaultApp: URL? {
        switch self {
        case .magnet: URL(string: "magnet:?xt=urn:btih:0").flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) }
        case .torrentFile: NSWorkspace.shared.urlForApplication(toOpen: Self.torrentType)
        }
    }

    @MainActor func makeDriftDefault() async throws {
        let drift = Bundle.main.bundleURL
        switch self {
        case .magnet: try await NSWorkspace.shared.setDefaultApplication(at: drift, toOpenURLsWithScheme: "magnet")
        case .torrentFile: try await NSWorkspace.shared.setDefaultApplication(at: drift, toOpen: Self.torrentType)
        }
    }
}

struct DefaultAppRow: View {
    let kind: LinkKind
    @State private var current: URL?
    @State private var error: String?

    private var isDrift: Bool {
        // By identifier, since a build from Xcode and an installed copy are both Drift.
        current.flatMap { Bundle(url: $0)?.bundleIdentifier } == Bundle.main.bundleIdentifier
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent(kind.label) {
                if isDrift {
                    Label("Open in Drift", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    HStack {
                        Text(current.map { "Open in \($0.deletingPathExtension().lastPathComponent)" } ?? "No app set")
                            .foregroundStyle(.secondary)
                        Button("Use Drift", action: makeDefault)
                    }
                }
            }
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
    }

    private func refresh() {
        current = kind.defaultApp
        if isDrift { error = nil }
    }

    private func makeDefault() {
        Task {
            error = nil
            do { try await kind.makeDriftDefault() } catch {
                self.error = switch kind {
                case .magnet: "macOS didn't allow the change: \(error.localizedDescription)"
                case .torrentFile: "macOS didn't allow the change. In Finder, select a .torrent file, press ⌘I, choose Drift under “Open with”, then click Change All."
                }
            }
            refresh()
        }
    }
}

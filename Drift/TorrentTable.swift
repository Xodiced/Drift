import AppKit
import SwiftUI
import TorrentKit
import UniformTypeIdentifiers

struct TorrentTable: View {
    @Environment(TorrentStore.self) private var store
    let torrents: [Torrent]
    @Binding var selection: Set<UUID>
    @Binding var removing: Set<UUID>

    @State private var order = [
        KeyPathComparator(\Torrent.queueOrder),
        KeyPathComparator(\Torrent.addedAt, order: .reverse),
    ]

    /// Dragging only makes sense while the list shows the queue front to back.
    private var showsQueue: Bool {
        order.first?.keyPath == \Torrent.queueOrder && order.first?.order == .forward
    }

    var body: some View {
        let rows = torrents.sorted(using: order)
        Table(of: Torrent.self, selection: $selection, sortOrder: $order) {
            TableColumn("#", value: \.queueOrder) { torrent in
                Text(torrent.queuePosition.map { String($0 + 1) } ?? "—")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .help("Place in the queue. Sort by this column to reorder by dragging.")
            }
            .width(min: 24, ideal: 32, max: 50)

            TableColumn("Name", value: \.name) { torrent in
                Text(torrent.name).lineLimit(1).truncationMode(.middle).help(torrent.name)
            }
            .width(min: 180, ideal: 300)

            TableColumn("Progress", value: \.progress) { torrent in
                ProgressCell(torrent: torrent)
            }
            .width(min: 120, ideal: 170)

            TableColumn("Size", value: \.size) { torrent in
                Text(torrent.hasMetadata ? torrent.size.asBytes : "—").monospacedDigit()
            }
            .width(ideal: 75)

            TableColumn("Down", value: \.downloadRate) { torrent in
                Text(torrent.downloadRate > 0 ? torrent.downloadRate.asRate : "—").monospacedDigit()
            }
            .width(ideal: 80)

            TableColumn("Up", value: \.uploadRate) { torrent in
                Text(torrent.uploadRate > 0 ? torrent.uploadRate.asRate : "—").monospacedDigit()
            }
            .width(ideal: 80)

            TableColumn("Peers", value: \.peers) { torrent in
                Text("\(torrent.seeds) / \(torrent.peers)").monospacedDigit()
                    .help("Seeds / all connected peers")
            }
            .width(ideal: 60)

            TableColumn("Ratio", value: \.ratio) { torrent in
                Text(torrent.ratio, format: .number.precision(.fractionLength(2))).monospacedDigit()
            }
            .width(ideal: 50)
        } rows: {
            ForEach(rows) { torrent in
                TableRow(torrent)
                    .itemProvider(canDrag(torrent) ? { DraggedTorrent(id: torrent.id).itemProvider } : nil)
            }
            .dropDestination(for: DraggedTorrent.self) { offset, dropped in
                guard showsQueue else { return }
                store.setQueue(QueueOrder.dropping(
                    dropped.map(\.id), at: offset, in: rows.map(\.id), queue: store.queue))
            }
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            if !ids.isEmpty { menu(for: ids) }
        } primaryAction: { ids in
            reveal(ids)
        }
        .onDeleteCommand { removing = selection }
    }

    @ViewBuilder private func menu(for ids: Set<UUID>) -> some View {
        Button("Resume") { store.resume(ids) }
        Button("Pause") { store.pause(ids) }
        Divider()
        Button("Move to Top of Queue") { store.setQueue(QueueOrder.movingToTop(ids, queue: store.queue)) }
            .disabled(unfinished(ids).isEmpty)
        Button("Move to Bottom of Queue") { store.setQueue(QueueOrder.movingToBottom(ids, queue: store.queue)) }
            .disabled(unfinished(ids).isEmpty)
        Toggle("Download in Order", isOn: Binding {
            let torrents = unfinished(ids)
            return !torrents.isEmpty && torrents.allSatisfy(\.isSequential)
        } set: {
            store.setSequential($0, for: ids)
        })
        .disabled(unfinished(ids).isEmpty)
        Divider()
        Button("Show in Finder") { reveal(ids) }
        Button("Move To…") { move(ids) }
            .disabled(ids.contains { store[$0]?.state == .moving })
        if ids.count == 1, let id = ids.first {
            Button("Copy Magnet Link") {
                Task {
                    guard let link = await store.magnetLink(for: id) else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(link, forType: .string)
                }
            }
        }
        Divider()
        Button("Update Trackers") { store.reannounce(ids) }
        Button("Verify Files") { store.recheck(ids) }
        Divider()
        Button("Remove…", role: .destructive) { removing = ids }
    }

    private func canDrag(_ torrent: Torrent) -> Bool { showsQueue && torrent.queuePosition != nil }

    private func unfinished(_ ids: Set<UUID>) -> [Torrent] {
        ids.compactMap { store[$0] }.filter { $0.queuePosition != nil }
    }

    private func move(_ ids: Set<UUID>) {
        guard let current = ids.compactMap({ store[$0] }).first?.savePath,
              let folder = chooseFolder(startingAt: current, prompt: "Move") else { return }
        store.move(ids, to: folder)
    }

    private func reveal(_ ids: Set<UUID>) {
        let urls = ids.compactMap { store[$0] }.map { torrent in
            // Nothing exists on disk until the first piece arrives.
            FileManager.default.fileExists(atPath: torrent.contentURL.path) ? torrent.contentURL : torrent.savePath
        }
        if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    }
}

/// What a row carries while it is dragged within the list.
struct DraggedTorrent: Codable, Transferable {
    var id: UUID

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .draggedTorrent)
    }

    var itemProvider: NSItemProvider {
        let provider = NSItemProvider()
        provider.register(self)
        return provider
    }
}

extension UTType {
    /// Declared in Info.plist.
    static let draggedTorrent = UTType(exportedAs: "com.example.drift.dragged-torrent")
}

struct ProgressCell: View {
    let torrent: Torrent

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ProgressView(value: min(max(torrent.progress, 0), 1)).tint(torrent.state.tint)
            Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(1).monospacedDigit()
        }
        .help(caption)
    }

    private var caption: String {
        if case .failed(let message) = torrent.state { return message }
        var parts = [torrent.state.label]
        if !torrent.isComplete, torrent.hasMetadata {
            parts.append(torrent.progress.formatted(.percent.precision(.fractionLength(1))))
        }
        if let eta = torrent.eta { parts.append(eta.asETA) }
        return parts.joined(separator: " · ")
    }
}

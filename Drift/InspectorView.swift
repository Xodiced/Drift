import SwiftUI
import TorrentKit

struct InspectorView: View {
    enum Tab: String, CaseIterable { case info = "Info", files = "Files", peers = "Peers", trackers = "Trackers" }

    @Environment(TorrentStore.self) private var store
    let torrentID: UUID?
    @State private var tab = Tab.info
    @State private var details = TorrentDetails()

    var body: some View {
        if let id = torrentID, let torrent = store[id] {
            VStack(spacing: 0) {
                Picker("Section", selection: $tab) {
                    ForEach(Tab.allCases, id: \.self) { Text($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(10)
                Divider()
                switch tab {
                case .info: info(torrent)
                case .files: files(torrent)
                case .peers: peers
                case .trackers: trackers
                }
            }
            // Polls only while visible, and restarts when the selection changes.
            .task(id: id) {
                details = TorrentDetails()
                while !Task.isCancelled {
                    let latest = await store.details(for: id)
                    if Task.isCancelled { return }
                    if latest != details { details = latest }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        } else {
            ContentUnavailableView("No Selection", systemImage: "info.circle",
                                   description: Text("Select one torrent to see its details."))
        }
    }

    private func info(_ torrent: Torrent) -> some View {
        Form {
            LabeledContent("Name", value: torrent.name)
            LabeledContent("Status", value: torrent.state.label)
            LabeledContent("Size", value: torrent.size.asBytes)
            LabeledContent("Downloaded", value: torrent.downloaded.asBytes)
            LabeledContent("Uploaded", value: torrent.uploaded.asBytes)
            Toggle("Download in order", isOn: Binding { torrent.isSequential } set: {
                store.setSequential($0, for: [torrent.id])
            })
            .disabled(torrent.isComplete)
            LabeledContent("Added", value: torrent.addedAt.formatted())
            if let date = torrent.completedAt { LabeledContent("Completed", value: date.formatted()) }
            LabeledContent("Location", value: torrent.savePath.path)
        }
        .formStyle(.grouped)
        .textSelection(.enabled)
    }

    private func files(_ torrent: Torrent) -> some View {
        List(details.files) { file in
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text((file.path as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Text("\(file.size.asBytes) · \(file.progress.formatted(.percent.precision(.fractionLength(0))))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .help(file.path)
                Spacer()
                Picker("Priority", selection: Binding { file.priority } set: { priority in
                    store.setPriority(priority, file: file.id, of: torrent.id)
                }) {
                    ForEach(TorrentFile.Priority.allCases, id: \.self) { Text($0.label) }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
    }

    private var peers: some View {
        List(details.peers) { peer in
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(peer.address).monospacedDigit()
                    if peer.isEncrypted { Image(systemName: "lock.fill").font(.caption).help("Encrypted") }
                    Spacer()
                    Text(peer.progress, format: .percent.precision(.fractionLength(0)))
                }
                HStack {
                    Text(peer.client.isEmpty ? "Unknown client" : peer.client).lineLimit(1)
                    Spacer()
                    Text("↓ \(peer.downloadRate.asRate)  ↑ \(peer.uploadRate.asRate)")
                }
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }
    }

    private var trackers: some View {
        List(details.trackers) { tracker in
            VStack(alignment: .leading, spacing: 2) {
                Text(tracker.url).lineLimit(1).truncationMode(.middle).help(tracker.url)
                Text(tracker.message.isEmpty ? tracker.status.label : "\(tracker.status.label): \(tracker.message)")
                    .font(.caption)
                    .foregroundStyle(tracker.status == .failing ? Color.red : Color.secondary)
            }
        }
    }
}

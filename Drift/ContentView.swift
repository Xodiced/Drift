import AppKit
import SwiftUI
import TorrentKit

enum Filter: String, CaseIterable, Identifiable {
    case all = "All", downloading = "Downloading", seeding = "Seeding", completed = "Completed"
    case paused = "Paused", failed = "Failed"

    var id: Self { self }

    var icon: String {
        switch self {
        case .all: "tray.full"
        case .downloading: "arrow.down.circle"
        case .seeding: "arrow.up.circle"
        case .completed: "checkmark.circle"
        case .paused: "pause.circle"
        case .failed: "exclamationmark.triangle"
        }
    }

    func includes(_ torrent: Torrent) -> Bool {
        switch self {
        case .all: true
        case .downloading: torrent.isActive && !torrent.isComplete
        case .seeding: torrent.state == .seeding
        case .completed: torrent.isComplete
        case .paused: torrent.state == .paused
        case .failed: if case .failed = torrent.state { true } else { false }
        }
    }
}

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(TorrentStore.self) private var store

    @State private var filter: Filter? = .all
    @State private var search = ""
    @State private var selection: Set<UUID> = []
    @State private var showInspector = false
    @State private var removing: Set<UUID> = []

    private var visible: [Torrent] {
        store.torrents.filter { torrent in
            (filter ?? .all).includes(torrent)
                && (search.isEmpty || torrent.name.localizedCaseInsensitiveContains(search))
        }
    }

    var body: some View {
        NavigationSplitView {
            List(Filter.allCases, selection: $filter) { filter in
                Label(filter.rawValue, systemImage: filter.icon)
                    .badge(store.torrents.count(where: filter.includes))
            }
            .navigationSplitViewColumnWidth(min: 160, ideal: 180)
        } detail: {
            TorrentTable(torrents: visible, selection: $selection, removing: $removing)
                .overlay { emptyState }
                .safeAreaBar(edge: .bottom, spacing: 0) { StatusBar() }
        }
        .navigationTitle(filter?.rawValue ?? "Drift")
        .searchable(text: $search, prompt: "Filter by name")
        .toolbar { toolbar }
        .inspector(isPresented: $showInspector) {
            InspectorView(torrentID: selection.count == 1 ? selection.first : nil)
                .inspectorColumnWidth(min: 280, ideal: 340, max: 520)
        }
        .onOpenURL { model.open([$0]) }
        .dropDestination(for: URL.self) { urls, _ in
            model.open(urls)
            return true
        }
        .sheet(item: currentPending) { AddTorrentSheet(pending: $0) }
        .modifier(RemoveConfirmation(ids: $removing))
        .alert("Something went wrong", isPresented: hasAlert) {
            Button("OK") {}
        } message: {
            Text(store.alert ?? "")
        }
    }

    @ViewBuilder private var emptyState: some View {
        if store.torrents.isEmpty {
            ContentUnavailableView("No Torrents", systemImage: "arrow.down.circle",
                                   description: Text("Drop a .torrent file here, or press ⌘U to add a magnet link or web address."))
        } else if visible.isEmpty {
            ContentUnavailableView("No Matches", systemImage: "magnifyingglass")
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            Button("Add Link", systemImage: "link") { model.addLink() }
            Button("Open Torrent", systemImage: "plus") { model.chooseFiles() }
        }
        // Spacers decide which buttons share a piece of glass.
        ToolbarSpacer(.fixed)
        ToolbarItemGroup {
            Button("Resume", systemImage: "play.fill") { store.resume(selection) }
                .disabled(selection.isEmpty)
            Button("Pause", systemImage: "pause.fill") { store.pause(selection) }
                .disabled(selection.isEmpty)
            Button("Remove", systemImage: "trash") { removing = selection }
                .disabled(selection.isEmpty)
        }
        ToolbarSpacer(.fixed)
        ToolbarItem {
            Toggle("Slow Mode", systemImage: "tortoise", isOn: Bindable(model).speed.slowMode)
                .help(model.speed.slowMode ? "Slow mode is on" : "Limit speeds for now")
        }
        ToolbarSpacer(.fixed)
        ToolbarItem {
            Button("Inspector", systemImage: "sidebar.trailing") { showInspector.toggle() }
        }
    }

    private var currentPending: Binding<PendingTorrent?> {
        Binding { model.pending.first } set: { value in
            if value == nil, !model.pending.isEmpty { model.pending.removeFirst() }
        }
    }

    private var hasAlert: Binding<Bool> {
        Binding { store.alert != nil } set: { if !$0 { store.alert = nil } }
    }
}

struct RemoveConfirmation: ViewModifier {
    @Environment(TorrentStore.self) private var store
    @Binding var ids: Set<UUID>

    private var title: String {
        ids.count == 1 ? "Remove “\(ids.first.flatMap { store[$0]?.name } ?? "torrent")”?"
            : "Remove \(ids.count) torrents?"
    }

    func body(content: Content) -> some View {
        content.confirmationDialog(title, isPresented: Binding { !ids.isEmpty } set: { if !$0 { ids = [] } }) {
            // Capture first: dismissing the dialog clears `ids`.
            let targets = ids
            Button("Remove, Keep Files") { store.remove(targets, trashFiles: false) }
            Button("Move Files to Trash", role: .destructive) { store.remove(targets, trashFiles: true) }
        }
    }
}

struct StatusBar: View {
    @Environment(AppModel.self) private var model
    @Environment(TorrentStore.self) private var store

    var body: some View {
        HStack(spacing: 16) {
            Text("\(store.torrents.count) torrents")
            ForEach(model.diskWarnings) { warning in
                Label(warning.message, systemImage: "externaldrive.badge.exclamationmark")
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .help(warning.message)
            }
            Spacer()
            if model.speed.isPaused {
                Label("Paused by the schedule", systemImage: "pause.circle.fill")
                Button("Resume Now") { model.speed.isPaused = false }
                    .buttonStyle(.link)
            } else if model.speed.slowMode {
                Label("Slow mode", systemImage: "tortoise.fill")
            } else if model.speed.isYielding {
                Label("Slowed for other apps", systemImage: "tortoise")
                    .help("Smart speed is on, and another app is using the network.")
            }
            if let port = store.listenPort { Text("Port \(String(port))") }
            Label(store.downloadRate.asRate, systemImage: "arrow.down")
            Label(store.uploadRate.asRate, systemImage: "arrow.up")
        }
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

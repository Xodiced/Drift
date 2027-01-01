import AppKit
import SwiftUI
import TorrentKit

struct AddTorrentSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(TorrentStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let pending: PendingTorrent
    @State private var link: String
    @State private var folder: URL?
    @State private var startNow = true
    @State private var sequential = false
    @State private var contents: TorrentContents?
    @State private var skipped: Set<Int> = []
    @State private var fetch: Task<Void, Never>?
    /// Set while adding, which for a web address takes as long as the download.
    @State private var adding: Task<Void, Never>?
    @State private var volume: Volume?
    @State private var error: String?

    init(pending: PendingTorrent) {
        self.pending = pending
        _link = State(initialValue: pending.source == nil ? pending.title : "")
    }

    private var isAdding: Bool { adding != nil }
    private var source: TorrentSource? { pending.source ?? TorrentSource(text: link) }
    private var destination: URL { folder ?? model.downloadFolder }
    private var selectedSize: Int64 { contents?.size(skipping: skipped) ?? 0 }

    private var canAdd: Bool {
        guard source != nil, !isAdding else { return false }
        if let contents { return skipped.count < contents.files.count }
        // A .torrent file that couldn't be read has no contents.
        if case .file = source { return false }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                if pending.source == nil {
                    TextField("Link", text: $link, prompt: Text("Magnet link or web address of a .torrent file"),
                              axis: .vertical)
                        .lineLimit(1...4)
                        .disabled(isAdding)
                } else {
                    LabeledContent("Torrent", value: contents?.name ?? pending.title)
                }
                LabeledContent("Save to") {
                    HStack {
                        Text(destination.path).lineLimit(1).truncationMode(.middle)
                        Button("Change…") { folder = chooseFolder(startingAt: destination) ?? folder }
                    }
                }
                Toggle("Start right away", isOn: $startNow)
                Toggle("Download in order", isOn: $sequential)
                filesSection
                if let error { Text(error).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.glass)
                Button("Add", action: add)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.glassProminent)
                    .disabled(!canAdd)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 540)
        .onAppear {
            sequential = model.sequentialByDefault
            volume = Volume.containing(destination)
            if case .file(let data) = pending.source {
                do { contents = try TorrentEngine.inspect(data) } catch { self.error = error.localizedDescription }
            }
        }
        .onChange(of: destination) { volume = Volume.containing(destination) }
        .onChange(of: link) { forgetFiles() }
        .onDisappear {
            fetch?.cancel()
            adding?.cancel()
        }
    }

    // MARK: Files

    @ViewBuilder private var filesSection: some View {
        if let contents {
            Section {
                List(contents.files) { file in
                    Toggle(isOn: isSelected(file.id)) {
                        HStack {
                            Text(displayPath(file.path)).lineLimit(1).truncationMode(.middle).help(file.path)
                            Spacer()
                            Text(file.size.asBytes).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                    .toggleStyle(.checkbox)
                }
                .frame(height: min(CGFloat(contents.files.count) * 28 + 16, 240))
            } header: {
                HStack {
                    Text("Files")
                    Spacer()
                    Button("All") { skipped = [] }
                    Button("None") { skipped = Set(contents.files.map(\.id)) }
                }
                .controlSize(.small)
            } footer: {
                sizeSummary
            }
        } else if let source, let progress = progressText(for: source) {
            // Asks first: fetching the list connects to strangers, which opening a
            // link from a web page shouldn't do by itself.
            HStack {
                if isAdding {
                    ProgressView().controlSize(.small)
                    Text("Adding…")
                } else if fetch == nil {
                    Text("Choose files before downloading")
                    Spacer()
                    Button("Get File List") { fetchFiles(source) }
                } else {
                    ProgressView().controlSize(.small)
                    Text(progress)
                    Spacer()
                    Button("Stop") { forgetFiles() }
                }
            }
        }
    }

    /// nil if the file list doesn't need fetching.
    private func progressText(for source: TorrentSource) -> String? {
        switch source {
        case .magnet: "Getting the file list from peers…"
        case .web: "Downloading the .torrent file…"
        case .file, .resolved: nil
        }
    }

    private var sizeSummary: some View {
        let isTooBig = volume.map { selectedSize > $0.free } ?? false
        return HStack(spacing: 4) {
            if isTooBig { Image(systemName: "exclamationmark.triangle.fill") }
            Text("\(selectedSize.asBytes) selected")
            if let volume { Text("· \(volume.free.asBytes) free on \(volume.name)") }
        }
        .font(.callout)
        .foregroundStyle(isTooBig ? Color.orange : Color.secondary)
    }

    private func isSelected(_ id: Int) -> Binding<Bool> {
        Binding { !skipped.contains(id) } set: { on in
            if on { skipped.remove(id) } else { skipped.insert(id) }
        }
    }

    /// Paths all start with the torrent's own folder, which says nothing here.
    private func displayPath(_ path: String) -> String {
        guard let name = contents?.name, path.hasPrefix(name + "/") else { return path }
        return String(path.dropFirst(name.count + 1))
    }

    private func fetchFiles(_ source: TorrentSource) {
        error = nil
        fetch = Task {
            do {
                let found = try await store.contents(of: source)
                if Task.isCancelled { return }
                contents = found
            } catch {
                if Task.isCancelled { return }
                self.error = error.localizedDescription
            }
            fetch = nil
        }
    }

    private func forgetFiles() {
        fetch?.cancel()
        fetch = nil
        contents = nil
        skipped = []
        error = nil
    }

    // MARK: Adding

    private func add() {
        guard let source = contents?.source ?? source else { return }
        let options = AddOptions(folder: destination, paused: !startNow, sequential: sequential, skippedFiles: skipped)
        error = nil
        adding = Task {
            // Let an unfinished fetch end first, or this would count as a duplicate.
            fetch?.cancel()
            await fetch?.value
            fetch = nil
            if Task.isCancelled { return }
            do {
                try await store.add(source, options: options)
                dismiss()
            } catch {
                if Task.isCancelled { return }
                self.error = error.localizedDescription
            }
            adding = nil
        }
    }
}

@MainActor func chooseFolder(startingAt url: URL, prompt: String = "Choose") -> URL? {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.directoryURL = url
    panel.prompt = prompt
    return panel.runModal() == .OK ? panel.url : nil
}

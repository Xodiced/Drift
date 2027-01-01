import AppKit
import SwiftUI
import TorrentKit

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") { GeneralSettings() }
            Tab("Speed", systemImage: "gauge.with.dots.needle.67percent") { SpeedSettingsView() }
            Tab("Notifications", systemImage: "bell") { NotificationSettingsView() }
            Tab("Network", systemImage: "network") { NetworkSettings() }
        }
        .frame(width: 520)
    }
}

/// The shared look of every tab: as tall as its content.
private struct SettingsForm<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        Form { content }
            .formStyle(.grouped)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: General

private struct GeneralSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        SettingsForm {
            Section("Downloads") {
                LabeledContent("Save to") {
                    HStack {
                        Text(model.downloadFolder.path).lineLimit(1).truncationMode(.middle)
                        Button("Change…") {
                            if let url = chooseFolder(startingAt: model.downloadFolder) { model.downloadFolder = url }
                        }
                    }
                }
                Toggle(isOn: $model.sequentialByDefault) {
                    Text("Download new torrents in order")
                    Text("Lets you open files sooner, but can be slower.")
                }
                Toggle("Warn when disk space is low", isOn: $model.disk.isEnabled)
                if model.disk.isEnabled {
                    Stepper("Warn below \(model.disk.minimumGigabytes) GB",
                            value: $model.disk.minimumGigabytes, in: 1...500)
                }
            }
            Section {
                Stepper("Active downloads: \(model.settings.maxActiveDownloads)",
                        value: $model.settings.maxActiveDownloads, in: 1...50)
                Stepper("Active seeds: \(model.settings.maxActiveSeeds)",
                        value: $model.settings.maxActiveSeeds, in: 0...100)
            } header: {
                Text("Queue")
            } footer: {
                Text("Drag torrents in the list to choose what downloads next.")
            }
            Section {
                Toggle("Stop seeding at a set ratio", isOn: $model.seeding.stops)
                // Shown even while off, so the ratio can be set before it takes effect.
                LabeledContent("Ratio") {
                    TextField("Ratio", value: seedRatio, format: .number.precision(.fractionLength(0...2)))
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 60)
                }
            } header: {
                Text("Seeding")
            } footer: {
                Text("At 2, a torrent is paused once it has uploaded twice what it downloaded. Resume it to keep seeding.")
            }
            Section {
                ForEach(LinkKind.allCases) { DefaultAppRow(kind: $0) }
            } header: {
                Text("Open with Drift")
            } footer: {
                Text("Applies when you click a link in Safari or Mail, or double-click a file.")
            }
            Section("Automatic adding") {
                Toggle("Add .torrent files from a folder", isOn: watchEnabled)
                if model.watch.isEnabled {
                    LabeledContent("Folder") {
                        HStack {
                            Text(model.watch.folder?.path ?? "None").lineLimit(1).truncationMode(.middle)
                            Button("Change…") { pickWatchFolder() }
                        }
                    }
                    if let error = model.watchError {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    }
                    Toggle(isOn: $model.watch.deleteAfterAdding) {
                        Text("Delete .torrent files after adding")
                        Text("Moves them to the Trash. Downloaded files aren't affected.")
                    }
                }
            }
        }
    }

    private var seedRatio: Binding<Double> {
        Binding { model.seeding.ratio } set: { model.seeding.ratio = min(max($0, 0), 1000) }
    }

    /// Turning it on without a folder asks for one, and stays off if that is cancelled.
    private var watchEnabled: Binding<Bool> {
        Binding { model.watch.isEnabled } set: { on in
            if on, model.watch.folder == nil {
                pickWatchFolder()
                guard model.watch.folder != nil else { return }
            }
            model.watch.isEnabled = on
        }
    }

    private func pickWatchFolder() {
        if let url = chooseFolder(startingAt: model.watch.folder ?? model.downloadFolder) {
            model.watch.folder = url
        }
    }
}

// MARK: Speed

private struct SpeedSettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        SettingsForm {
            Section("Overall limits") {
                Toggle("Limit download speed", isOn: $model.speed.limitsDownload)
                if model.speed.limitsDownload { RateField("Download", value: $model.speed.downloadLimit) }
                Toggle("Limit upload speed", isOn: $model.speed.limitsUpload)
                if model.speed.limitsUpload { RateField("Upload", value: $model.speed.uploadLimit) }
            }
            Section {
                Toggle("Slow mode", isOn: $model.speed.slowMode)
                RateField("Download", value: $model.speed.slowDownloadLimit)
                RateField("Upload", value: $model.speed.slowUploadLimit)
            } header: {
                Text("Slow mode")
            } footer: {
                Text("Also in the toolbar, as the tortoise.")
            }
            Section {
                Toggle(isOn: $model.speed.smartSpeed) {
                    Text("Smart speed")
                    Text("Uses the slow mode speeds while other apps are using the network, and full speed when they stop.")
                }
                if let error = model.smartSpeedError {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                }
            }
            Section {
                Toggle("Use a schedule", isOn: $model.speed.usesSchedule)
                if model.speed.usesSchedule {
                    Picker("At these times", selection: $model.speed.scheduleAction) {
                        Text("Turn on slow mode").tag(SpeedSettings.Action.slowMode)
                        Text("Turn on smart speed").tag(SpeedSettings.Action.smartSpeed)
                        Text("Pause all transfers").tag(SpeedSettings.Action.pause)
                    }
                    DatePicker("From", selection: time($model.speed.scheduleStart), displayedComponents: .hourAndMinute)
                    DatePicker("To", selection: time($model.speed.scheduleEnd), displayedComponents: .hourAndMinute)
                    Picker("Days", selection: $model.speed.scheduleDays) {
                        Text("Every day").tag(SpeedSettings.Days.everyDay)
                        Text("Weekdays").tag(SpeedSettings.Days.weekdays)
                        Text("Weekends").tag(SpeedSettings.Days.weekends)
                    }
                }
            } header: {
                Text("Schedule")
            } footer: {
                if model.speed.usesSchedule { Text("Drift has to be open, and the Mac awake.") }
            }
        }
        // Otherwise a change takes a few seconds to apply.
        .onChange(of: model.speed) { model.followSchedule() }
    }

    /// Minutes after midnight, as the date a DatePicker wants.
    private func time(_ minutes: Binding<Int>) -> Binding<Date> {
        Binding {
            Calendar.current.date(bySettingHour: minutes.wrappedValue / 60, minute: minutes.wrappedValue % 60,
                                  second: 0, of: Date()) ?? Date()
        } set: { date in
            let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
            minutes.wrappedValue = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        }
    }
}

private struct RateField: View {
    let title: String
    @Binding var value: Int

    init(_ title: String, value: Binding<Int>) {
        self.title = title
        _value = value
    }

    var body: some View {
        LabeledContent(title) {
            HStack {
                TextField(title, value: Binding { value } set: { value = min(max($0, 1), 2_000_000) },
                          format: .number)
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 90)
                Text("KB/s").foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: Notifications

private struct NotificationSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var isAllowed = true

    var body: some View {
        @Bindable var model = model
        SettingsForm {
            Section("Notify me") {
                Toggle("When a torrent is added", isOn: $model.notifications.added)
                Toggle("When a download finishes", isOn: $model.notifications.finished)
                Toggle("When a torrent fails", isOn: $model.notifications.failed)
                Toggle("When disk space is low", isOn: $model.disk.isEnabled)
            }
            Section {
                Toggle("Play a sound", isOn: $model.notifications.playSound)
                if !isAllowed {
                    LabeledContent("macOS is blocking notifications from Drift.") {
                        Button("Open System Settings…", action: openNotificationSettings)
                    }
                }
            }
        }
        // Checked again on return from System Settings.
        .task { isAllowed = await model.notifier.isAllowed() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { isAllowed = await model.notifier.isAllowed() }
        }
    }

    private func openNotificationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: Network

private struct NetworkSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        SettingsForm {
            Section("Connections") {
                TextField("Port", value: port, format: .number.grouping(.never))
                Toggle("Open the port on the router automatically", isOn: $model.settings.enablePortMapping)
                Stepper("Maximum connections: \(model.settings.maxConnections)",
                        value: $model.settings.maxConnections, in: 20...2000, step: 20)
                Picker("Encryption", selection: $model.settings.encryption) {
                    Text("Prefer").tag(EngineSettings.Encryption.prefer)
                    Text("Require").tag(EngineSettings.Encryption.require)
                    Text("Off").tag(EngineSettings.Encryption.disable)
                }
            }
            Section {
                Toggle("DHT", isOn: $model.settings.enableDHT)
                Toggle("Find peers on the local network", isOn: $model.settings.enableLocalDiscovery)
            } header: {
                Text("Finding peers")
            } footer: {
                Text("libtorrent \(TorrentEngine.libtorrentVersion)")
            }
        }
    }

    private var port: Binding<Int> {
        Binding { model.settings.listenPort } set: { model.settings.listenPort = min(max($0, 1024), 65535) }
    }
}

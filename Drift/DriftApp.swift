import AppKit
import SwiftUI
import TorrentKit

@main
struct DriftApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        // A single window: magnet links should land in it, not open another.
        Window("Drift", id: "main") {
            ContentView()
                .environment(delegate.model)
                .environment(delegate.model.store)
        }
        .defaultSize(width: 1000, height: 600)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Torrent…") { delegate.model.chooseFiles() }
                    .keyboardShortcut("o")
                Button("Add Magnet Link…") { delegate.model.addMagnet() }
                    .keyboardShortcut("u")
            }
            CommandMenu("Transfers") {
                Toggle("Slow Mode", isOn: Bindable(delegate.model).speed.slowMode)
                    .keyboardShortcut("l", modifiers: [.command, .option])
                Toggle("Smart Speed", isOn: Bindable(delegate.model).speed.smartSpeed)
                Divider()
                Button("Resume All") { delegate.model.resumeAll() }
                Button("Pause All") { delegate.model.store.pause(delegate.model.store.torrents.map(\.id)) }
            }
        }

        Settings {
            SettingsView().environment(delegate.model)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var isShuttingDown = false

    func applicationDidFinishLaunching(_ notification: Notification) { model.launch() }

    // Downloads continue with the window closed; the Dock icon brings it back.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Hold the process open until resume data is on disk. Quitting without it
        // would force a full recheck of every torrent at the next launch.
        guard !isShuttingDown else { return .terminateLater }
        isShuttingDown = true
        Task {
            await model.store.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

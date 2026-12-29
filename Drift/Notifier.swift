import AppKit
import TorrentKit
import UserNotifications

struct NotificationSettings: Codable, Equatable {
    var added = true
    var finished = true
    var failed = true
    var playSound = true

    func includes(_ kind: TorrentNotice.Kind) -> Bool {
        switch kind {
        case .added: added
        case .finished: finished
        case .failed: failed
        }
    }
}

/// Posts to Notification Center, merging notices that arrive close together.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    private nonisolated static let revealAction = "reveal"

    private var waiting: [TorrentNotice.Kind: [TorrentNotice]] = [:]

    /// Call before launch completes, or clicks that opened the app are lost.
    func start() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let reveal = UNNotificationAction(identifier: Self.revealAction, title: "Show in Finder")
        center.setNotificationCategories([
            UNNotificationCategory(identifier: TorrentNotice.Kind.finished.rawValue,
                                   actions: [reveal], intentIdentifiers: []),
        ])
        // macOS prompts the first time only.
        Task { _ = try? await center.requestAuthorization(options: [.alert, .sound]) }
    }

    func isAllowed() async -> Bool {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        return status == .authorized || status == .provisional
    }

    func post(_ notice: TorrentNotice, sound: Bool) {
        let kind = notice.kind
        waiting[kind, default: []].append(notice)
        guard waiting[kind]?.count == 1 else { return } // already scheduled
        Task {
            try? await Task.sleep(for: .seconds(1))
            await deliver(waiting.removeValue(forKey: kind) ?? [], sound: sound)
        }
    }

    func post(title: String, body: String, sound: Bool) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if sound { content.sound = .default }
        Task { try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)) }
    }

    private func deliver(_ notices: [TorrentNotice], sound: Bool) async {
        guard let kind = notices.first?.kind, let text = TorrentNotice.text(for: notices) else { return }
        let content = UNMutableNotificationContent()
        content.title = text.title
        content.body = text.body
        content.categoryIdentifier = kind.rawValue
        content.threadIdentifier = kind.rawValue
        content.userInfo = ["paths": notices.map(\.torrent.contentURL.path)]
        if sound { content.sound = .default }
        try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    // MARK: UNUserNotificationCenterDelegate

    /// Without this, macOS hides notifications while Drift is the front app.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // Failures already show an alert in the window.
        let isFailure = notification.request.content.categoryIdentifier == TorrentNotice.Kind.failed.rawValue
        completionHandler(isFailure ? [.list] : [.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if response.actionIdentifier == Self.revealAction {
            let paths = response.notification.request.content.userInfo["paths"] as? [String] ?? []
            let urls = paths.map { URL(fileURLWithPath: $0) }
            Task { @MainActor in NSWorkspace.shared.activateFileViewerSelecting(urls) }
        }
        completionHandler()
    }
}

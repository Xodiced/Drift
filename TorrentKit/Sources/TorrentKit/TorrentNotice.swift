/// Something worth telling the user about while they're in another app.
public struct TorrentNotice: Sendable, Equatable {
    public enum Kind: String, Sendable, CaseIterable { case added, finished, failed }

    public var kind: Kind
    public var torrent: Torrent
    /// The error, for `.failed`.
    public var message: String?

    /// Wording for one or more notices of the same kind. A batch becomes a single
    /// notification, so adding a folder of torrents doesn't flood the screen.
    public static func text(for notices: [TorrentNotice]) -> (title: String, body: String)? {
        guard let first = notices.first else { return nil }
        if notices.count == 1 {
            let title = switch first.kind {
            case .added: "Torrent Added"
            case .finished: "Download Finished"
            case .failed: "Torrent Failed"
            }
            return (title, [first.torrent.name, first.message].compactMap { $0 }.joined(separator: "\n"))
        }
        let title = switch first.kind {
        case .added: "\(notices.count) Torrents Added"
        case .finished: "\(notices.count) Downloads Finished"
        case .failed: "\(notices.count) Torrents Failed"
        }
        var body = notices.prefix(3).map(\.torrent.name).joined(separator: "\n")
        if notices.count > 3 { body += "\nand \(notices.count - 3) more" }
        return (title, body)
    }
}

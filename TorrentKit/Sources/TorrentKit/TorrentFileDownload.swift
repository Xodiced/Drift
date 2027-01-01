import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Downloads a .torrent file from a web address.
///
/// Stops as soon as the reply can't be one, so a link to a web page or a large
/// file by mistake isn't downloaded whole.
final class TorrentFileDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// Far above any real .torrent file.
    static let maximumSize = 20_000_000

    // Only touched from the session's own serial queue.
    private var data = Data()
    private var problem: TorrentError?
    private let continuation: CheckedContinuation<Data, any Error>

    private init(_ continuation: CheckedContinuation<Data, any Error>) { self.continuation = continuation }

    static func data(from url: URL) async throws -> Data {
        // Ephemeral: no cookies or cache kept on disk.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 120
        let running = Running()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let session = URLSession(configuration: configuration, delegate: TorrentFileDownload(continuation),
                                         delegateQueue: nil)
                let task = session.dataTask(with: url)
                task.resume()
                // The session keeps its delegate alive until this, which waits for the task.
                session.finishTasksAndInvalidate()
                running.set(task)
            }
        } onCancel: {
            running.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        if let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) {
            let message = switch status {
            case 401, 403: "The website didn't allow the download. It may need you to sign in, so download the file in your browser instead."
            case 404, 410: "There is no file at that address."
            default: "The website answered with an error (\(status))."
            }
            problem = TorrentError(message: message)
        } else if response.expectedContentLength > Int64(Self.maximumSize) {
            problem = Self.notATorrent
        }
        completionHandler(problem == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard problem == nil else { return }
        data.append(chunk)
        // Every .torrent file is a bencoded dictionary, which starts with a "d".
        if data.first != UInt8(ascii: "d") || data.count > Self.maximumSize {
            problem = Self.notATorrent
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let problem {
            continuation.resume(throwing: problem)
        } else if let error {
            continuation.resume(throwing: error)
        } else if data.isEmpty {
            continuation.resume(throwing: Self.notATorrent)
        } else {
            continuation.resume(returning: data)
        }
    }

    private static let notATorrent = TorrentError(
        message: "That address isn't a .torrent file. Copy the address of the download link, not of the page it's on.")

    /// Lets cancellation reach the download even if it comes before the start.
    private final class Running: @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionTask?
        private var isCancelled = false

        func set(_ task: URLSessionTask) {
            let cancelNow = lock.withLock {
                self.task = task
                return isCancelled
            }
            if cancelNow { task.cancel() }
        }
        func cancel() {
            let task = lock.withLock {
                isCancelled = true
                return self.task
            }
            task?.cancel()
        }
    }
}

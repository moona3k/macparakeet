import Foundation

/// Download a model archive with progress. `URLSession`'s async convenience
/// does not forward download progress on macOS, so this delegate-backed
/// transfer owns one task and reports written bytes as a fraction.
final class ModelDownloadTransfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let expectedBytes: Int
    private let progressScale: Double
    private let progress: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var task: URLSessionDownloadTask?
    private var cancelled = false
    private var continuation: CheckedContinuation<(URL, URLResponse), Error>?
    // Both delegate callbacks run on URLSession's serial delegate queue.
    private var result: Result<(URL, URLResponse), Error>?

    init(
        expectedBytes: Int,
        progressScale: Double = 1,
        progress: @escaping @Sendable (Double) -> Void
    ) {
        self.expectedBytes = expectedBytes
        self.progressScale = progressScale
        self.progress = progress
    }

    func download(from url: URL) async throws -> (URL, URLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    guard !cancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    self.continuation = continuation
                    let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
                    let task = session.downloadTask(with: url)
                    self.task = task
                    task.resume()
                }
            }
        } onCancel: {
            self.lock.withLock {
                self.cancelled = true
                self.task?.cancel()
            }
        }
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        // A pinned size supplies a length even when a redirect does not.
        progress(min(1, max(0, Double(totalBytesWritten) / Double(expectedBytes))) * progressScale)
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        result = Result {
            guard let response = downloadTask.response else { throw URLError(.badServerResponse) }
            let retained = FileManager.default.temporaryDirectory
                .appendingPathComponent("ModelDownload-\(UUID().uuidString)")
            try FileManager.default.moveItem(at: location, to: retained)
            return (retained, response)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            if case .success(let (url, _)) = result { try? FileManager.default.removeItem(at: url) }
            result = .failure(error)
        }
        let completion = lock.withLock {
            defer { continuation = nil; self.task = nil }
            return continuation
        }
        completion?.resume(with: result ?? .failure(URLError(.badServerResponse)))
        session.finishTasksAndInvalidate()
    }
}

import Foundation

/// Coalesces concurrent install attempts for one model cache into a single
/// operation, fans progress out to every waiter, and cancels the shared work
/// only when the last waiter leaves.
actor ModelInstallation {
    private struct Waiter {
        let continuation: CheckedContinuation<Void, Error>
        let progress: @Sendable (Double) -> Void
    }

    private struct Installation {
        let id: UUID
        let task: Task<Void, Error>
        var waiters: [UUID: Waiter]
        var progress: Double = 0
    }

    private var installation: Installation?
    private let operation: @Sendable (@escaping @Sendable (Double) -> Void) async throws -> Void

    init(operation: @escaping @Sendable (@escaping @Sendable (Double) -> Void) async throws -> Void) {
        self.operation = operation
    }

    func install(progress: @escaping @Sendable (Double) -> Void) async throws {
        // A cancelled last waiter may still be unwinding network/compilation work.
        // Finish cleanup before another caller can start writing the same directory.
        while let current = installation, current.task.isCancelled {
            try Task.checkCancellation()
            let result = await current.task.result
            finish(id: current.id, result: result)
        }
        try Task.checkCancellation()
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let waiter = Waiter(continuation: continuation, progress: progress)
                if installation != nil {
                    installation?.waiters[waiterID] = waiter
                    progress(installation?.progress ?? 0)
                    return
                }
                let id = UUID()
                let task = Task {
                    try await operation { fraction in
                        Task { await self.reportProgress(fraction, id: id) }
                    }
                }
                installation = Installation(id: id, task: task, waiters: [waiterID: waiter])
                progress(0)
                Task {
                    let result = await task.result
                    finish(id: id, result: result)
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
        try Task.checkCancellation()
    }

    private func reportProgress(_ fraction: Double, id: UUID) {
        guard var current = installation, current.id == id else { return }
        current.progress = min(1, max(current.progress, fraction))
        installation = current
        for waiter in current.waiters.values { waiter.progress(current.progress) }
    }

    private func cancelWaiter(id: UUID) {
        guard let waiter = installation?.waiters.removeValue(forKey: id) else { return }
        waiter.continuation.resume(throwing: CancellationError())
        if let current = installation, current.waiters.isEmpty { current.task.cancel() }
    }

    private func finish(id: UUID, result: Result<Void, Error>) {
        guard let current = installation, current.id == id else { return }
        installation = nil
        for waiter in current.waiters.values { waiter.continuation.resume(with: result) }
    }
}

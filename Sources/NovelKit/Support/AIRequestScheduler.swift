import Foundation

/// One shared network budget across manual cleanup, previews and background
/// cleaning. Waiting tasks are cancellable; manual work jumps ahead of queued
/// background requests, but never interrupts a request already on the wire.
public actor AIRequestScheduler {
    public enum Priority: Int, Sendable { case foreground, background }
    public static let shared = AIRequestScheduler(limit: 3)
    private let limit: Int
    private var active = 0
    private struct Waiter {
        let id: UUID
        let priority: Priority
        let continuation: CheckedContinuation<Void, Error>
    }
    private var waiting: [Waiter] = []
    var queuedRequestCount: Int { waiting.count }
    public init(limit: Int) { self.limit = max(1, limit) }

    public func run<T: Sendable>(priority: Priority = .foreground,
                                operation: @Sendable () async throws -> T) async throws -> T {
        try await acquire(priority: priority)
        do {
            try Task.checkCancellation()
            let value = try await operation()
            release()
            return value
        } catch {
            release()
            throw error
        }
    }

    private func acquire(priority: Priority) async throws {
        try Task.checkCancellation()
        if active < limit { active += 1; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                waiting.append(Waiter(id: id, priority: priority, continuation: continuation))
            }
        } onCancel: { Task { await self.cancel(id) } }
    }
    private func cancel(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(throwing: CancellationError())
    }
    private func release() {
        guard !waiting.isEmpty else { active -= 1; return }
        let index = waiting.firstIndex(where: { $0.priority == .foreground }) ?? 0
        waiting.remove(at: index).continuation.resume()
    }
}

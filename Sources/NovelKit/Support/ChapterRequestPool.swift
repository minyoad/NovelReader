import Foundation

/// Concurrent readers of the same uncached chapter share one network request.
/// Cancelling one waiter does not cancel a download still needed by others.
public actor ChapterRequestPool {
    private struct Entry { let id: UUID; let task: Task<ChapterContent, Error> }
    private var entries: [String: Entry] = [:]
    public init() {}
    public func value(key: String, load: @escaping @Sendable () async throws -> ChapterContent) async throws -> ChapterContent {
        let entry: Entry
        if let current = entries[key] { entry = current }
        else {
            entry = Entry(id: UUID(), task: Task { try await load() })
            entries[key] = entry
        }
        do {
            let value = try await entry.task.value
            if entries[key]?.id == entry.id { entries[key] = nil }
            try Task.checkCancellation()
            return value
        } catch {
            if entries[key]?.id == entry.id { entries[key] = nil }
            throw error
        }
    }
}

import Foundation

/// Persistent deletion events, not absence from a shelf snapshot. Re-added IDs
/// are explicit exceptions so ISO8601 truncation of Book.addedAt cannot delete
/// a book removed and re-added within the same second.
public struct BookDeletion: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID { bookID }
    public let bookID: UUID
    public let sourceID: UUID
    public let detailURL: String
    public let sourceURL: String
    private let timestamp: Double
    public var deletedAt: Date { Date(timeIntervalSince1970: timestamp) }
    public var readdedIDs: [UUID]
    public init(book: Book, sources: [BookSource], deletedAt: Date = Date()) {
        bookID = book.id; sourceID = book.sourceID
        detailURL = Self.normalized(book.detailURL)
        sourceURL = Self.normalized(sources.first(where: { $0.id == book.sourceID })?.baseURL ?? "")
        timestamp = deletedAt.timeIntervalSince1970
        readdedIDs = []
    }
    private static func normalized(_ value: String) -> String {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        if var url = URLComponents(string: text), url.host != nil {
            url.scheme = url.scheme?.lowercased()
            url.host = url.host?.lowercased()
            if (url.scheme == "https" && url.port == 443) || (url.scheme == "http" && url.port == 80) { url.port = nil }
            return url.string ?? text
        }
        return text
    }
    public func matches(_ book: Book, sources: [BookSource]) -> Bool {
        if book.id == bookID { return true }
        guard !detailURL.isEmpty, Self.normalized(book.detailURL) == detailURL else { return false }
        if book.sourceID == sourceID { return true }
        return !sourceURL.isEmpty && sources.contains { $0.id == book.sourceID && Self.normalized($0.baseURL) == sourceURL }
    }
    public func removes(_ book: Book, sources: [BookSource]) -> Bool {
        matches(book, sources: sources) && !readdedIDs.contains(book.id) && book.addedAt <= deletedAt
    }
    public static func merge(_ lhs: [Self], _ rhs: [Self]) -> [Self] {
        var events: [UUID: Self] = [:]
        for event in lhs + rhs {
            guard var existing = events[event.id] else { events[event.id] = event; continue }
            if existing.deletedAt == event.deletedAt {
                existing.readdedIDs = Array(Set(existing.readdedIDs + event.readdedIDs)).sorted { $0.uuidString < $1.uuidString }
                events[event.id] = existing
            } else if event.deletedAt > existing.deletedAt { events[event.id] = event }
        }
        return events.values.sorted { $0.bookID.uuidString < $1.bookID.uuidString }
    }
    public static func keeping(_ books: [Book], deletions: [Self], sources: [BookSource]) -> [Book] {
        books.filter { book in !deletions.contains(where: { $0.removes(book, sources: sources) }) }
    }
}

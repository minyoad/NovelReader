import Foundation
import Testing
@testable import NovelKit

private actor DeletionTransport: SyncTransport {
    var bytes: Data?
    var writes = 0
    init(_ payload: SyncPayload?) throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        bytes = try payload.map { try encoder.encode($0) }
    }
    func read() async throws -> Data? { bytes }
    func write(_ data: Data) async throws { writes += 1; bytes = data }
}

struct SyncDeletionServiceTests {
    @Test func twoDevicesDoNotResurrectAnExplicitSyncRemoval() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let a = LibraryStore(directory: directory.appendingPathComponent("A"))
        let b = LibraryStore(directory: directory.appendingPathComponent("B"))
        let source = BuiltinContent.sampleSource
        let book = Book(sourceID: source.id, sourceName: source.name, detailURL: "https://example.org/book/1", name: "测试", addedAt: Date(timeIntervalSince1970: 1000))
        let deletion = BookDeletion(book: book, sources: [source], deletedAt: Date(timeIntervalSince1970: 2000))
        await a.saveSources([source]); await b.saveSources([source])
        await a.saveBookDeletions([deletion]); await b.saveBooks([book])
        let transport = try DeletionTransport(SyncPayload(deviceID: "B", books: [book], sources: [source]))
        _ = try await SyncService(transport: transport, store: a, deviceID: "A").run()
        _ = try await SyncService(transport: transport, store: b, deviceID: "B").run()
        #expect(await b.loadBooks().isEmpty)
        #expect(await b.loadBookDeletions() == [deletion])
        _ = try await SyncService(transport: transport, store: a, deviceID: "A").run()
        #expect(await a.loadBooks().isEmpty)
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let data = try #require(await transport.bytes)
        #expect(try decoder.decode(SyncPayload.self, from: data).version == 2)
    }

    @Test func corruptLocalShelfNeverUploadsAnEmptyReplacement() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let store = LibraryStore(directory: path)
        try Data("not valid JSON".utf8).write(to: path.appendingPathComponent("books.json"))
        let transport = try DeletionTransport(nil)
        await #expect(throws: StorageFailure.self) { _ = try await SyncService(transport: transport, store: store, deviceID: "A").run() }
        #expect(await transport.writes == 0)
    }
}

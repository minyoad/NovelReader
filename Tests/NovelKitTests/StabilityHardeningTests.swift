import Foundation
import Testing
@testable import NovelKit

struct StabilityHardeningTests {
    private func folder() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    private func book(_ name: String = "测试") -> Book {
        Book(sourceID: BuiltinContent.sampleSource.id, sourceName: "测试源", detailURL: "https://example.org/book/1",
             name: name, addedAt: Date(timeIntervalSince1970: 1000))
    }

    @Test func customAuthenticationStopsButTransportCanRecover() {
        #expect(SpeechRetryRules.isPermanent(OpenAISpeechError.http(401, "invalid key")))
        #expect(SpeechRetryRules.isPermanent(OpenAISpeechError.http(404, "missing model")))
        #expect(!SpeechRetryRules.shouldRetry(ProviderSpeechError.http(503), failures: 8))
        #expect(SpeechRetryRules.shouldRetry(URLError(.notConnectedToInternet), failures: 100))
        #expect(SpeechRetryRules.retryDelay(for: OpenAISpeechError.http(429, ""), afterFailure: 1) == 15000)
        #expect(SpeechRetryRules.retryDelay(for: ProviderSpeechError.http(429), afterFailure: 20) == 120000)
    }

    @Test func corruptPrimaryRecoversBackupWithoutDestroyingEvidence() async throws {
        let path = folder(); defer { try? FileManager.default.removeItem(at: path) }
        let store = LibraryStore(directory: path)
        let first = book("第一份"), second = book("第二份")
        #expect(await store.saveBooks([first]))
        #expect(await store.saveBooks([second]))
        let primary = path.appendingPathComponent("books.json")
        try Data("{broken".utf8).write(to: primary)
        #expect(try await store.loadBooksChecked().first?.name == first.name)
        #expect(try String(contentsOf: primary, encoding: .utf8) == "{broken")
        #expect(await store.saveBooks([second]))
        #expect(try await store.loadBooksChecked().first?.name == second.name)
        #expect(try FileManager.default.contentsOfDirectory(atPath: path.path).contains { $0.contains("corrupt-") })
    }

    @Test func corruptDataWithoutBackupRefusesEmptyOverwrite() async throws {
        let path = folder(); defer { try? FileManager.default.removeItem(at: path) }
        let store = LibraryStore(directory: path)
        let primary = path.appendingPathComponent("books.json")
        let bytes = Data(#"{"wrong":"shape"}"#.utf8)
        try bytes.write(to: primary)
        await #expect(throws: StorageFailure.self) { _ = try await store.loadBooksChecked() }
        #expect(!(await store.saveBooks([])))
        #expect(try Data(contentsOf: primary) == bytes)
    }

    @Test func failedWriteIsObservable() async throws {
        let path = folder(); defer { try? FileManager.default.removeItem(at: path) }
        try Data("file not directory".utf8).write(to: path)
        let store = LibraryStore(directory: path)
        let events = await store.failureEvents()
        var iterator = events.makeAsyncIterator()
        #expect(!(await store.saveBooks([book()])))
        let failure = await iterator.next()
        #expect(failure?.path == "books.json" || failure?.path == "book-deletions.json")
    }

    @Test func staleContentCannotUndoCleanupOrCacheInvalidation() async {
        let path = folder(); defer { try? FileManager.default.removeItem(at: path) }
        let store = LibraryStore(directory: path), id = UUID()
        let raw = ChapterContent(chapterURL: "chapter", text: "正文广告")
        let revision = await store.contentRevision(bookID: id, chapterURL: "chapter")
        #expect(await store.saveContent(raw, bookID: id, ifRevision: revision))
        let cleanRevision = await store.contentRevision(bookID: id, chapterURL: "chapter")
        var cleaned = raw; cleaned.text = "正文"; cleaned.cleaned = true
        #expect(await store.saveContent(cleaned, bookID: id, ifRevision: cleanRevision))
        #expect(!(await store.saveContent(raw, bookID: id, ifRevision: revision)))
        #expect(await store.loadContent(bookID: id, chapterURL: "chapter")?.text == "正文")
        let beforeClear = await store.contentRevision(bookID: id, chapterURL: "chapter")
        await store.clearChapterCache(bookID: id)
        #expect(!(await store.saveContent(raw, bookID: id, ifRevision: beforeClear)))
        #expect(await store.loadContent(bookID: id, chapterURL: "chapter") == nil)
    }

    @Test func deletionPropagatesAcrossIDsAndNewReadingDoesNotResurrect() {
        let source = BuiltinContent.sampleSource
        let original = book()
        let event = BookDeletion(book: original, sources: [source], deletedAt: Date(timeIntervalSince1970: 2000))
        var remoteBook = original; remoteBook.id = UUID()
        remoteBook.progress.updatedAt = Date(timeIntervalSince1970: 3000)
        let merged = SyncMerge.merge(local: SyncPayload(deviceID: "A", books: [], sources: [source], deletedBooks: [event]),
                                     remote: SyncPayload(deviceID: "B", books: [remoteBook], sources: [source]))
        #expect(merged.books.isEmpty)
        #expect(merged.deletedBooks == [event])
        #expect(SyncPayload.currentVersion == 2)
        #expect(SyncPayload(version: 1, deviceID: "old", books: [], sources: []).isSupported)
        #expect(!SyncPayload(version: 3, deviceID: "future", books: [], sources: []).isSupported)
    }

    @Test func explicitReadditionSurvivesSameSecondSerialization() async {
        let path = folder(); defer { try? FileManager.default.removeItem(at: path) }
        let store = LibraryStore(directory: path)
        let original = book()
        var event = BookDeletion(book: original, sources: [], deletedAt: Date(timeIntervalSince1970: 1000.7))
        var readded = original; readded.id = UUID()
        event.readdedIDs = [readded.id]
        await store.saveBookDeletions([event])
        await store.saveBooks([readded])
        #expect(await store.loadBooks().map(\.id) == [readded.id])
        // An old snapshot cannot drop the deletion log or restore the old book.
        await store.saveBookDeletions([])
        await store.saveBooks([original, readded])
        #expect(await store.loadBooks().map(\.id) == [readded.id])
    }

    @Test func oldBookSnapshotsCannotOverwriteNewerMutations() async {
        let path = folder(); defer { try? FileManager.default.removeItem(at: path) }
        let store = LibraryStore(directory: path)
        let latest = book("最新")
        await store.saveBooks([latest], revision: 200)
        await store.saveBooks([book("旧快照")], revision: 100)
        #expect(await store.loadBooks().first?.name == "最新")
    }

    @Test func uploadCompletionPreservesProgressAndAdditionsMadeWhileUploading() async throws {
        let path = folder(); defer { try? FileManager.default.removeItem(at: path) }
        let store = LibraryStore(directory: path)
        let original = book()
        var current = original
        current.progress = ReadingProgress(chapterIndex: 9, updatedAt: Date(timeIntervalSince1970: 4000))
        var added = book("上传时新增"); added.detailURL = "https://example.org/book/2"
        await store.saveBooks([current, added])
        var remote = original
        remote.progress = ReadingProgress(chapterIndex: 7, updatedAt: Date(timeIntervalSince1970: 3000))
        let proposal = SyncMerge.Outcome(books: [remote], sources: [], localChanged: true)
        let committed = try await store.commitSync(proposal)
        #expect(committed.advances.isEmpty)
        #expect(await store.loadBooks().count == 2)
        #expect(await store.loadBooks().first(where: { $0.id == original.id })?.progress.chapterIndex == 9)
    }

    @Test func purificationUsesInputAndRuleIdentityWithoutChangingOriginal() async {
        let processor = TextPurificationProcessor()
        var config = TextPurificationSettings(); config.enabled = true
        var rule = TextPurificationRule(); rule.pattern = "广告"
        config.rules = [rule]
        #expect(await processor.process("正文广告", settings: config).text == "正文")
        #expect(await processor.process("下一章广告", settings: config).text == "下一章")
        config.enabled = false
        #expect(await processor.process("正文广告", settings: config).text == "正文广告")
    }

    actor Counter {
        var count = 0; var active = 0; var maximum = 0
        func begin() { count += 1; active += 1; maximum = max(maximum, active) }
        func end() { active -= 1 }
    }
    @Test func requestPoolDeduplicatesSimultaneousChapterLoads() async throws {
        let pool = ChapterRequestPool(), counter = Counter()
        let texts = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    try await pool.value(key: "same") {
                        await counter.begin()
                        try await Task.sleep(for: .milliseconds(40))
                        await counter.end()
                        return ChapterContent(chapterURL: "same", text: "正文")
                    }.text
                }
            }
            var values: [String] = []
            for try await text in group { values.append(text) }
            return values
        }
        #expect(texts.count == 8)
        #expect(await counter.count == 1)
    }
    @Test func aiBudgetIsSharedAcrossConcurrentCalls() async throws {
        let scheduler = AIRequestScheduler(limit: 2), counter = Counter()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    try await scheduler.run {
                        await counter.begin()
                        try await Task.sleep(for: .milliseconds(10))
                        await counter.end()
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(await counter.maximum == 2)
        #expect(await counter.count == 12)
    }
}

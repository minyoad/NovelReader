import Foundation

/// File based persistence. Small enough to stay dependency free, structured so
/// it can be swapped for SQLite later without touching the UI.
public actor LibraryStore {
    public let directory: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    /// How many utterances can be written between cache sweeps.
    ///
    /// 20 chunks is roughly a chapter, so the cache never drifts far past its
    /// cap while the directory scan stays off the hot path.
    static let speechTrimInterval = 20
    private var speechWritesSinceTrim = 0

    private var storageFailures: [String: StorageFailure] = [:]
    private var observers: [UUID: AsyncStream<StorageFailure>.Continuation] = [:]
    private var contentVersions: [String: Int] = [:]
    private var bookEpochs: [UUID: Int] = [:]
    private var lastBookSnapshotRevision = -Double.infinity
    private var sourceSnapshot: [BookSource]?

    public func failureEvents() -> AsyncStream<StorageFailure> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(8)) { continuation in
            observers[id] = continuation
            for failure in storageFailures.values { continuation.yield(failure) }
            continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        }
    }
    private func removeObserver(_ id: UUID) { observers[id] = nil }
    private func report(_ failure: StorageFailure) {
        storageFailures[failure.path] = failure
        for observer in observers.values { observer.yield(failure) }
    }
    private func critical(_ path: String) -> Bool {
        ["books.json", "sources.json", "settings.json", "subscriptions.json", "text-purification.json", "sync-progress-advances.json", "book-deletions.json"].contains(path)
    }
    private func checked<T: Decodable>(_ type: T.Type, path: String, fallback: T) throws -> T {
        if let value = read(type, from: path) { return value }
        if let failure = storageFailures[path] { throw failure }
        return fallback
    }
    public func loadBooksChecked() throws -> [Book] { try checked([Book].self, path: "books.json", fallback: []) }
    public func loadSourcesChecked() throws -> [BookSource] {
        let value = try checked([BookSource].self, path: "sources.json", fallback: [])
        sourceSnapshot = value
        return value
    }
    public func loadSubscriptionsChecked() throws -> [SourceSubscription] { try checked([SourceSubscription].self, path: "subscriptions.json", fallback: []) }

    public init(directory: URL? = nil) {
        let base = directory ?? LibraryStore.defaultDirectory()
        self.directory = base

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder

        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: base.appendingPathComponent("chapters"), withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: base.appendingPathComponent("speech"), withIntermediateDirectories: true)
    }

    public static func defaultDirectory() -> URL {
        let fileManager = FileManager.default
        #if os(iOS)
        let base = (try? fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? fileManager.temporaryDirectory
        #else
        let base = (try? fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? fileManager.temporaryDirectory
        #endif
        return base.appendingPathComponent("NovelReader", isDirectory: true)
    }

    // MARK: - Books

    public func loadBookDeletions() -> [BookDeletion] {
        read([BookDeletion].self, from: "book-deletions.json") ?? []
    }
    public func loadBookDeletionsChecked() throws -> [BookDeletion] {
        try checked([BookDeletion].self, path: "book-deletions.json", fallback: [])
    }
    @discardableResult
    public func saveBookDeletions(_ entries: [BookDeletion]) -> Bool {
        // A local removal during an upload must survive an older merge result.
        let merged = BookDeletion.merge(loadBookDeletions(), entries)
        return write(merged, to: "book-deletions.json")
    }

    public func loadTextPurification() -> [String: TextPurificationSettings] {
        read([String: TextPurificationSettings].self, from: "text-purification.json") ?? [:]
    }

    @discardableResult
    public func saveTextPurification(_ settings: [String: TextPurificationSettings]) -> Bool {
        write(settings, to: "text-purification.json")
    }

    public func loadBooks() -> [Book] {
        read([Book].self, from: "books.json") ?? []
    }

    @discardableResult
    public func saveBooks(_ books: [Book], revision: Double = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard revision >= lastBookSnapshotRevision else { return true }
        guard let deletions = try? loadBookDeletionsChecked() else { return false }
        // Progress saves must not decode a potentially large source catalogue
        // on every page/sentence. Source mutations keep this snapshot current.
        let active = deletions.isEmpty ? books : BookDeletion.keeping(books, deletions: deletions, sources: sourceSnapshot ?? loadSources())
        guard write(active, to: "books.json") else { return false }
        lastBookSnapshotRevision = revision
        return true
    }

    /// Re-read and merge inside one actor turn after upload. A reader, source
    /// import or deletion that changed disk during the upload must survive.
    /// Prompt persistence precedes progress adoption even on a partial IO error.
    public func commitSync(_ proposed: SyncMerge.Outcome) throws -> (outcome: SyncMerge.Outcome, advances: [SyncProgressAdvance]) {
        let liveBooks = try loadBooksChecked()
        let liveSources = try loadSourcesChecked()
        let liveSubscriptions = try loadSubscriptionsChecked()
        let local = SyncPayload(deviceID: "local-commit", books: liveBooks, sources: liveSources,
                                subscriptions: liveSubscriptions, deletedBooks: try loadBookDeletionsChecked())
        let incoming = SyncPayload(deviceID: "sync-commit", books: proposed.books, sources: proposed.sources,
                                   subscriptions: proposed.subscriptions, deletedBooks: proposed.deletedBooks)
        let merged = SyncMerge.merge(local: local, remote: incoming)
        let advances = SyncProgressAdvance.detect(local: liveBooks, merged: merged.books)
        let waiting = try checked([SyncProgressAdvance].self, path: "sync-progress-advances.json", fallback: [])
        var pending = Dictionary(waiting.filter { advance in
            merged.books.contains { $0.id == advance.id && $0.sourceID == advance.remoteBook.sourceID && $0.progress == advance.remoteBook.progress }
        }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for var advance in advances {
            advance.localProgress = waiting.first(where: { $0.id == advance.id })?.localProgress ?? advance.localProgress
            pending[advance.id] = advance
        }
        guard saveBookDeletions(merged.deletedBooks), saveSyncProgressAdvances(Array(pending.values)) else {
            throw StorageFailure(path: "同步确认记录", operation: "保存")
        }
        if merged.localChanged {
            guard saveBooks(merged.books), saveSources(merged.sources), saveSubscriptions(merged.subscriptions) else {
                throw StorageFailure(path: "同步数据", operation: "保存")
            }
        }
        return (merged, advances)
    }

    /// Local-only decisions: background sync must not bypass confirmation if
    /// the process ends before the user returns to the reader.
    public func loadSyncProgressAdvances() -> [SyncProgressAdvance] {
        read([SyncProgressAdvance].self, from: "sync-progress-advances.json") ?? []
    }

    @discardableResult
    public func saveSyncProgressAdvances(_ advances: [SyncProgressAdvance]) -> Bool {
        write(advances, to: "sync-progress-advances.json")
    }

    // MARK: - Sources

    public func loadRankings(_ provider: RankingProvider) -> RankingSnapshot? {
        guard let cache = read(RankingSnapshot.self, from: "rankings-\(provider.rawValue).json"),
              cache.version == 1, cache.provider == provider else { return nil }
        return cache
    }

    public func saveRankings(_ snapshot: RankingSnapshot) {
        guard snapshot.version == 1, !snapshot.boards.isEmpty else { return }
        if let existing = loadRankings(snapshot.provider), existing.updatedAt > snapshot.updatedAt { return }
        write(snapshot, to: "rankings-\(snapshot.provider.rawValue).json")
    }

    public func loadDiscoveryFeed() -> DiscoveryFeedCache? {
        read(DiscoveryFeedCache.self, from: "discovery-feed.json")
    }

    public func saveDiscoveryFeed(_ cache: DiscoveryFeedCache) {
        // An older, cancelled refresh must not overwrite a later preference
        // change or a newer streamed page that reached this actor first.
        if let existing = loadDiscoveryFeed(), existing.savedAt > cache.savedAt { return }
        var bounded = cache
        bounded.results = DiscoveryCatalog.boundedResults(Array(cache.results.suffix(DiscoveryCatalog.cacheLimit)))
        bounded.visibleIDs = Array(cache.visibleIDs.prefix(DiscoveryCatalog.batchSize))
        write(bounded, to: "discovery-feed.json")
    }

    public func loadSources() -> [BookSource] {
        let value = read([BookSource].self, from: "sources.json") ?? []
        sourceSnapshot = value
        return value
    }

    @discardableResult
    public func saveSources(_ sources: [BookSource]) -> Bool {
        guard write(sources, to: "sources.json") else { return false }
        sourceSnapshot = sources
        return true
    }

    // MARK: - Source subscriptions

    /// The subscription links, not the sources they deliver.
    ///
    /// Kept apart from `sources.json` on purpose: the sources are what the app
    /// reads every launch, the links are what a refresh reads once. A device
    /// that never subscribes has no such file, and one that unsubscribes from
    /// everything still keeps its sources.
    public func loadSubscriptions() -> [SourceSubscription] {
        read([SourceSubscription].self, from: "subscriptions.json") ?? []
    }

    @discardableResult
    public func saveSubscriptions(_ subscriptions: [SourceSubscription]) -> Bool {
        write(subscriptions, to: "subscriptions.json")
    }

    // MARK: - Settings

    public func loadSettings() -> AppSettings {
        var settings = read(AppSettings.self, from: "settings.json") ?? AppSettings()
        // Settings written before the AI timestamp existed have none, which the
        // sync merge reads as "never changed". Every upgraded device would then
        // report the same non-answer, and whichever file carried a timestamp —
        // any file written by a newer build — would win even over a
        // configuration the user set up by hand here.
        //
        // The day the AI block actually changed is not recorded anywhere, so
        // this backfills the best available guess: the file's own modification
        // time. That is not the change date, but it is the last time this
        // device wrote its settings, which is the closest thing to "when this
        // device last meant what it says".
        if settings.aiUpdatedAt == nil {
            settings.aiUpdatedAt = settingsFileModificationDate()
        }
        return settings
    }

    /// The on-disk modification time of `settings.json`, if it exists.
    private func settingsFileModificationDate() -> Date? {
        let url = directory.appendingPathComponent("settings.json")
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return attributes[.modificationDate] as? Date
    }

    /// Whether a settings file exists, as opposed to defaults being returned.
    ///
    /// Distinguishes "fresh install" from "user has settings this build may need
    /// to migrate" without exposing the directory to callers outside the actor.
    public func hasSettingsOnDisk() -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent("settings.json").path)
    }

    @discardableResult
    public func saveSettings(_ settings: AppSettings) -> Bool {
        write(settings, to: "settings.json")
    }

    // MARK: - Bootstrap flags

    /// One-shot launch flags (e.g. "preset sources have been seeded"). Kept in
    /// its own file so resetting settings does not re-run first-launch work.
    public func isFlagSet(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: flagURL(name).path)
    }

    public func setFlag(_ name: String) {
        try? FileManager.default.createDirectory(at: flagURL(name).deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? Data("1".utf8).write(to: flagURL(name), options: .atomic)
    }

    private func flagURL(_ name: String) -> URL {
        directory.appendingPathComponent("flags/\(name).flag")
    }

    // MARK: - Chapters

    public func loadChapters(bookID: UUID) -> [Chapter]? {
        read([Chapter].self, from: "chapters/\(bookID.uuidString)-toc.json")
    }

    public func saveChapters(_ chapters: [Chapter], bookID: UUID) {
        write(chapters, to: "chapters/\(bookID.uuidString)-toc.json")
    }

    public func loadContent(bookID: UUID, chapterURL: String) -> ChapterContent? {
        guard let content = read(ChapterContent.self, from: contentPath(bookID: bookID, chapterURL: chapterURL)) else { return nil }
        if content.cleaned, let original = content.originalText,
           AIResponseValidation.hasIntroducedRefusal(content.text, original: original) {
            let restored = content.restored()
            saveContent(restored, bookID: bookID)
            return restored
        }
        return content
    }

    @discardableResult
    public func saveContent(_ content: ChapterContent, bookID: UUID) -> Bool {
        let path = contentPath(bookID: bookID, chapterURL: content.chapterURL)
        guard write(content, to: path) else { return false }
        contentVersions[path, default: 0] += 1
        return true
    }
    public func contentRevision(bookID: UUID, chapterURL: String) -> String {
        "\(bookEpochs[bookID, default: 0]):\(contentVersions[contentPath(bookID: bookID, chapterURL: chapterURL), default: 0])"
    }
    @discardableResult
    public func saveContent(_ content: ChapterContent, bookID: UUID, ifRevision revision: String) -> Bool {
        guard contentRevision(bookID: bookID, chapterURL: content.chapterURL) == revision else { return false }
        return saveContent(content, bookID: bookID)
    }

    public func deleteContent(bookID: UUID, chapterURL: String) {
        contentVersions[contentPath(bookID: bookID, chapterURL: chapterURL), default: 0] += 1
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(contentPath(bookID: bookID, chapterURL: chapterURL)))
    }

    public func clearChapterCache(bookID: UUID) {
        bookEpochs[bookID, default: 0] += 1
        let folder = directory.appendingPathComponent("chapters", isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return }
        for file in files where file.lastPathComponent.hasPrefix(bookID.uuidString) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    public func cachedChapterCount(bookID: UUID) -> Int {
        let folder = directory.appendingPathComponent("chapters", isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return 0 }
        return files.filter { $0.lastPathComponent.hasPrefix(bookID.uuidString) && !$0.lastPathComponent.hasSuffix("-toc.json") }.count
    }

    /// Chapter URLs that already have a body on disk, mapped back from the file
    /// names via the saved table of contents (the file name is only a hash).
    public func cachedChapterURLs(bookID: UUID) -> Set<String> {
        let chapters = loadChapters(bookID: bookID) ?? []
        guard !chapters.isEmpty else { return [] }
        let folder = directory.appendingPathComponent("chapters", isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return [] }
        let present = Set(files.map { $0.lastPathComponent })

        var result: Set<String> = []
        for chapter in chapters {
            let name = "\(bookID.uuidString)-\(StableHash.hex(chapter.url)).json"
            if present.contains(name) { result.insert(chapter.url) }
        }
        return result
    }

    /// Byte size of one book's cached bodies (table of contents excluded).
    public func cachedSize(bookID: UUID) -> Int64 {
        let folder = directory.appendingPathComponent("chapters", isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.fileSizeKey]
        ) else { return 0 }

        var total: Int64 = 0
        for file in files where file.lastPathComponent.hasPrefix(bookID.uuidString)
            && !file.lastPathComponent.hasSuffix("-toc.json") {
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            total += Int64(size)
        }
        return total
    }

    /// Total bytes used by every book's chapter cache.
    public func totalCachedSize() -> Int64 {
        let folder = directory.appendingPathComponent("chapters", isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.fileSizeKey]
        ) else { return 0 }

        var total: Int64 = 0
        for file in files where !file.lastPathComponent.hasSuffix("-toc.json") {
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            total += Int64(size)
        }
        return total
    }

    // MARK: - Synthesized speech

    /// Where cached utterances live.
    ///
    /// Kept apart from `chapters/` so clearing one never touches the other: a
    /// reader who runs out of space wants to drop audio without losing the
    /// offline copy of the text they are reading.
    public var speechDirectory: URL {
        directory.appendingPathComponent("speech", isDirectory: true)
    }

    public func speechFileURL(key: String) -> URL {
        speechDirectory.appendingPathComponent("\(key).mp3")
    }

    public func hasSpeech(key: String) -> Bool {
        FileManager.default.fileExists(atPath: speechFileURL(key: key).path)
    }

    /// Bumps the access time so eviction treats a replayed utterance as recent.
    ///
    /// The modification date doubles as "last used" on purpose: it costs no
    /// extra index file, and a half-written cache can never disagree with it.
    public func touchSpeech(key: String) {
        let url = speechFileURL(key: key)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    public func saveSpeech(_ data: Data, key: String) {
        try? FileManager.default.createDirectory(at: speechDirectory, withIntermediateDirectories: true)
        try? data.write(to: speechFileURL(key: key), options: .atomic)
    }

    /// Saves an utterance and enforces the size cap.
    ///
    /// Trimming on every write would stat the whole directory once per
    /// sentence — with a 300 MB cache that is thousands of entries per
    /// sentence read aloud. Instead the sweep runs every `speechTrimInterval`
    /// saves, which keeps the cap approximate but the cost amortised to
    /// nothing.
    public func saveSpeech(_ data: Data, key: String, limitBytes: Int64) {
        saveSpeech(data, key: key)
        speechWritesSinceTrim += 1
        guard speechWritesSinceTrim >= Self.speechTrimInterval else { return }
        speechWritesSinceTrim = 0
        trimSpeechCache(limitBytes: limitBytes)
    }

    public func loadSpeech(key: String) -> Data? {
        try? Data(contentsOf: speechFileURL(key: key))
    }

    /// Sentence timings stored next to an utterance.
    ///
    /// Kept as a sidecar rather than in an index because it is only useful for
    /// the one file it belongs to, and losing it degrades highlighting to an
    /// estimate instead of breaking playback.
    public func saveSpeechBoundaries(_ boundaries: [EdgeSentenceBoundary], key: String) {
        guard !boundaries.isEmpty else { return }
        let url = speechFileURL(key: key).appendingPathExtension("json")
        guard let data = try? encoder.encode(boundaries) else { return }
        try? data.write(to: url, options: .atomic)
    }

    public func loadSpeechBoundaries(key: String) -> [EdgeSentenceBoundary] {
        let url = speechFileURL(key: key).appendingPathExtension("json")
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? decoder.decode([EdgeSentenceBoundary].self, from: data)) ?? []
    }

    public func speechEntries() -> [(key: String, size: Int64, lastUsed: Date)] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: speechDirectory,
            includingPropertiesForKeys: keys
        ) else { return [] }

        let fallback = Date(timeIntervalSince1970: 0)
        return files.compactMap { file in
            // Timings sidecars live in the same folder but are not cache
            // entries of their own: they belong to their `.mp3` and are deleted
            // with it, so counting them would double the reported size and let
            // eviction pick the same key twice.
            guard file.pathExtension == "mp3" else { return nil }
            guard let values = try? file.resourceValues(forKeys: Set(keys)) else { return nil }
            return (
                key: file.deletingPathExtension().lastPathComponent,
                size: Int64(values.fileSize ?? 0),
                lastUsed: values.contentModificationDate ?? fallback
            )
        }
    }

    public func speechCacheCount() -> Int {
        speechEntries().count
    }

    public func speechCacheSize() -> Int64 {
        speechEntries().reduce(Int64(0)) { $0 + $1.size }
    }

    /// Deletes least-recently-used utterances until the cache fits.
    ///
    /// Returns what was freed so the settings screen can report it without a
    /// second scan.
    @discardableResult
    public func trimSpeechCache(limitBytes: Int64) -> (removed: Int, freed: Int64) {
        guard limitBytes > 0 else { return (0, 0) }
        let entries = speechEntries()
        let doomed = SpeechCachePolicy.evictionOrder(entries: entries, limitBytes: limitBytes)
        guard !doomed.isEmpty else { return (0, 0) }

        let sizes = Dictionary(uniqueKeysWithValues: entries.map { ($0.key, $0.size) })
        var freed: Int64 = 0
        var removed = 0
        for key in doomed {
            let url = speechFileURL(key: key)
            if (try? FileManager.default.removeItem(at: url)) != nil {
                // The timings sidecar is useless without its audio, so it goes
                // with it — otherwise it would linger forever, invisible to the
                // size accounting.
                try? FileManager.default.removeItem(at: url.appendingPathExtension("json"))
                freed += sizes[key] ?? 0
                removed += 1
            }
        }
        return (removed, freed)
    }

    @discardableResult
    public func clearSpeechCache() -> (removed: Int, freed: Int64) {
        let entries = speechEntries()
        guard !entries.isEmpty else { return (0, 0) }
        var freed: Int64 = 0
        var removed = 0
        for entry in entries {
            let url = speechFileURL(key: entry.key)
            if (try? FileManager.default.removeItem(at: url)) != nil {
                try? FileManager.default.removeItem(at: url.appendingPathExtension("json"))
                freed += entry.size
                removed += 1
            }
        }
        return (removed, freed)
    }

    // MARK: - IO

    private func contentPath(bookID: UUID, chapterURL: String) -> String {
        "chapters/\(bookID.uuidString)-\(StableHash.hex(chapterURL)).json"
    }

    private func read<T: Decodable>(_ type: T.Type, from relativePath: String) -> T? {
        let url = directory.appendingPathComponent(relativePath)
        do {
            let value = try decoder.decode(type, from: Data(contentsOf: url))
            storageFailures[relativePath] = nil
            return value
        } catch {
            let ns = error as NSError
            if ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoSuchFileError { return nil }
            guard critical(relativePath) else { return nil }
            report(StorageFailure(path: relativePath, operation: "读取"))
            if let bytes = try? Data(contentsOf: url.appendingPathExtension("backup")),
               let backup = try? decoder.decode(type, from: bytes) { return backup }
            return nil
        }
    }

    @discardableResult
    private func write<T: Codable>(_ value: T, to relativePath: String) -> Bool {
        let url = directory.appendingPathComponent(relativePath)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try encoder.encode(value)
            if critical(relativePath) {
                // Validate as JSON before rotating a backup. A broken primary
                // is quarantined, never used to replace a valid backup.
                if FileManager.default.fileExists(atPath: url.path) {
                    let old = try Data(contentsOf: url)
                    if (try? decoder.decode(T.self, from: old)) != nil {
                        try old.write(to: url.appendingPathExtension("backup"), options: .atomic)
                    } else {
                        guard let bytes = try? Data(contentsOf: url.appendingPathExtension("backup")),
                              (try? decoder.decode(T.self, from: bytes)) != nil else {
                            throw StorageFailure(path: relativePath, operation: "保存（原文件异常）")
                        }
                        try old.write(to: url.appendingPathExtension("corrupt-" + UUID().uuidString), options: .atomic)
                    }
                }
            }
            try data.write(to: url, options: .atomic)
            if critical(relativePath), !FileManager.default.fileExists(atPath: url.appendingPathExtension("backup").path) {
                try data.write(to: url.appendingPathExtension("backup"), options: .atomic)
            }
            storageFailures[relativePath] = nil
            return true
        } catch {
            if critical(relativePath) { report(StorageFailure(path: relativePath, operation: "保存")) }
            return false
        }
    }

}

/// Stable across launches (unlike `Hashable`'s seeded hashing), used for file names.
public enum StableHash {
    public static func hex(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }
}

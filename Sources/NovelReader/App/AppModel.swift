#if canImport(SwiftUI)
import Foundation
import SwiftUI
import NovelKit

#if canImport(Security)
import Security
#endif

/// Keychain wrapper so the AI API key never lands in a plain JSON file.
enum Keychain {
    static let service = "com.yang.NovelReader"

    static func set(_ value: String, for account: String) {
        #if canImport(Security)
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(attributes as CFDictionary, nil)
        #endif
    }

    static func get(_ account: String) -> String? {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
        #else
        return nil
        #endif
    }

    static func delete(_ account: String) {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        #endif
    }
}

enum SearchState: Equatable {
    case idle
    /// - Parameters:
    ///   - query: what is being searched for.
    ///   - done: sources that have answered so far.
    ///   - total: sources taking part.
    ///
    /// Results stream in one source at a time, so the count is what tells the
    /// user the search is still working rather than stuck — waiting for the
    /// slowest source before showing anything made a 20-source search feel
    /// broken even when most had already answered.
    case searching(String, done: Int = 0, total: Int = 0)
    /// - Parameters:
    ///   - failed: sources that errored (network, site changed, …). Worth
    ///     retrying later.
    ///   - skipped: sources that cannot work in this build at all because their
    ///     search rule is JavaScript. Retrying will never help, so they are not
    ///     lumped in with the failures — that list would train the user to
    ///     ignore a permanent problem.
    case finished(count: Int, failed: [String], skipped: [String])
    case failed(String)

    /// A search is in flight, so the UI shows progress rather than empty states.
    var isSearching: Bool {
        if case .searching = self { return true }
        return false
    }
}

/// The tabs in the bottom bar, in display order.
///
/// Search is deliberately absent: it is presented over the discover page, so
/// it gets no slot. A case without a matching `.tabItem` still leaves a dead
/// gap in the bar, which is why this list matches the bar one-for-one.
enum AppTab: Hashable {
    case library
    case explore
    case settings
}

/// A source's discover page: categories, then the books in one of them.
enum ExploreState: Equatable {
    case idle
    case loading
    /// - Parameter more: whether another page may exist. Sources rarely say,
    ///   so the page asks until a page comes back empty.
    case loaded([SearchResult], page: Int, more: Bool)
    case failed(String)

    var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }

    var results: [SearchResult] {
        if case .loaded(let results, _, _) = self { return results }
        return []
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var settings: AppSettings
    @Published var books: [Book] = []
    @Published var sources: [BookSource] = []
    /// Book-source subscriptions: the links, not the sources they deliver.
    @Published var subscriptions: [SourceSubscription] = []
    /// What the last refresh of each subscription did, by subscription id.
    ///
    /// Kept in memory for the sources screen and the shelf banner; anything
    /// that must outlive the launch (the last result, the last update time) is
    /// also written onto the subscription itself.
    @Published var subscriptionReports: [UUID: SubscriptionRefreshResult] = [:]
    /// True while any subscription is being fetched.
    @Published var isRefreshingSubscriptions = false
    @Published var searchState: SearchState = .idle
    @Published var searchResults: [SearchResult] = []
    /// State of the discover page. Separate from `searchState` so switching
    /// tabs never disturbs a search the user left running.
    @Published var exploreState: ExploreState = .idle
    /// Which discover categories the current source offers.
    @Published var exploreCategories: [ExploreCategory] = []
    /// The category whose books are on screen.
    ///
    /// Held here rather than in the view because opening a source can skip
    /// past stale tabs, and the highlighted tab has to follow what was loaded.
    @Published var exploreCategory: ExploreCategory?
    /// The book source whose discover page is showing.
    @Published var exploreSourceID: UUID?
    /// Whether the search screen is presented over the discover page.
    ///
    /// Search used to be a tab of its own. It is now opened from the discover
    /// page, so this is a presentation flag rather than a tab selection.
    @Published var isSearching = false
    /// Identifies the search currently allowed to write results.
    ///
    /// Searching again while an older one is still in flight (or cancelling)
    /// invalidates the old ticket, so a late reply cannot overwrite whatever
    /// the user is looking at now.
    private var activeSearchTicket: UUID?
    @Published var banner: (text: String, isError: Bool)?

    /// Latches and counters used only by the discover-page probe.
    ///
    /// They live behind a lock because the probe updates them from the request
    /// tasks, which run off the main actor; keeping them here avoids touching
    /// `self` across those boundaries.
    nonisolated let probeCoordinator = ExploreProbeCoordinator()

    let store: LibraryStore
    private var client: HTTPClient
    /// Guards against a second run when the root view's task fires again.
    private var didBootstrap = false

    @Published private(set) var bookDeletions: [BookDeletion] = []
    @Published var storageWarning: String?
    @Published private(set) var purificationWarnings: [UUID: String] = [:]
    @Published private(set) var cleanupStatus: [UUID: String] = [:]
    private let chapterRequests = ChapterRequestPool()
    private let purificationProcessor = TextPurificationProcessor()
    private var storageObservation: Task<Void, Never>?

    @Published private(set) var textPurification: [String: TextPurificationSettings] = [:]

    func purificationSettings(for bookID: UUID) -> TextPurificationSettings {
        textPurification[bookID.uuidString] ?? TextPurificationSettings()
    }

    func savePurification(_ value: TextPurificationSettings, bookID: UUID) {
        textPurification[bookID.uuidString] = value
        let snapshot = textPurification
        Task { await store.saveTextPurification(snapshot) }
    }

    func purifiedContent(_ content: ChapterContent, bookID: UUID) async -> ChapterContent {
        let rules = purificationSettings(for: bookID)
        let processed = await purificationProcessor.process(content.text, settings: rules)
        guard rules == purificationSettings(for: bookID) else { return await purifiedContent(content, bookID: bookID) }
        purificationWarnings[bookID] = processed.warnings.isEmpty ? nil : processed.warnings.joined(separator: "\n")
        var result = content
        result.text = processed.text
        return result
    }


    init(store: LibraryStore = LibraryStore()) {
        self.store = store

        var loaded = AppSettings()
        loaded.ai.apiKey = Keychain.get("ai.apiKey") ?? ""
        loaded.tts.remote.apiKey = Keychain.get("tts.apiKey") ?? ""
        loaded.tts.remote.azure.apiKey = Keychain.get("tts.azure.apiKey") ?? ""
        loaded.tts.remote.doubao.apiKey = Keychain.get("tts.doubao.apiKey") ?? ""
        loaded.tts.remote.cosyVoice.apiKey = Keychain.get("tts.cosyVoice.apiKey") ?? ""
        loaded.sync.webdav.password = Keychain.get("sync.webdavPassword") ?? ""
        loaded.sync.s3.secretKey = Keychain.get("sync.s3SecretKey") ?? ""
        loaded.sync.s3.sessionToken = Keychain.get("sync.s3SessionToken") ?? ""
        // Settings are loaded asynchronously in bootstrap(); this placeholder only
        // carries the API keys so the first launch is not blocked by disk IO.
        _settings = Published(initialValue: loaded)
        self.client = HTTPClient(settings: loaded.network)
        storageObservation = Task { [weak self] in
            let events = await store.failureEvents()
            for await failure in events {
                guard !Task.isCancelled else { return }
                self?.storageWarning = failure.localizedDescription
            }
        }
    }

    deinit { storageObservation?.cancel() }

    var engine: SourceEngine {
        SourceEngine(client: client) { [weak self] message in
            Task { @MainActor in
                self?.showBanner(message, isError: false)
            }
        }
    }

    // MARK: - Lifecycle

    func bootstrap() async {
        guard !didBootstrap else { return }
        didBootstrap = true
        var loaded = await store.loadSettings()
        loaded.ai.apiKey = Keychain.get("ai.apiKey") ?? ""
        loaded.tts.remote.apiKey = Keychain.get("tts.apiKey") ?? ""
        loaded.tts.remote.azure.apiKey = Keychain.get("tts.azure.apiKey") ?? ""
        loaded.tts.remote.doubao.apiKey = Keychain.get("tts.doubao.apiKey") ?? ""
        loaded.tts.remote.cosyVoice.apiKey = Keychain.get("tts.cosyVoice.apiKey") ?? ""
        loaded.tts.remote.fishAudio.apiKey = Keychain.get("tts.fishAudio.apiKey") ?? ""
        loaded.sync.webdav.password = Keychain.get("sync.webdavPassword") ?? ""
        loaded.sync.s3.secretKey = Keychain.get("sync.s3SecretKey") ?? ""
        loaded.sync.s3.sessionToken = Keychain.get("sync.s3SessionToken") ?? ""
        loaded = await adoptSystemAppearanceIfNeeded(loaded)
        settings = loaded
        client = HTTPClient(settings: loaded.network)
        textPurification = await store.loadTextPurification()
        bookDeletions = await store.loadBookDeletions()
        books = await store.loadBooks()
        let waiting = await store.loadSyncProgressAdvances()
        pendingProgressAdvances = Dictionary(waiting.filter { advance in
            books.contains {
                $0.id == advance.id && $0.sourceID == advance.remoteBook.sourceID
                    && $0.progress == advance.remoteBook.progress
            }
        }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        preferredSyncJumpBookID = ReadingRecents.mostRecent(in: books)?.id
        sources = await store.loadSources()
        subscriptions = await store.loadSubscriptions()
        loadExploreAvailability()

        if sources.isEmpty {
            sources = [BuiltinContent.sampleSource] + BuiltinContent.presetSources
            await store.saveSources(sources)
            await store.setFlag("presetSourcesSeeded")
            await store.setFlag(BuiltinContent.presetVersionFlag)
        } else {
            if !(await store.isFlagSet("presetSourcesSeeded")) {
                // Fill in presets exactly once, for installs that predate them.
                let existing = Set(sources.map(\.id))
                let missing = BuiltinContent.presetSources.filter { !existing.contains($0.id) }
                if !missing.isEmpty {
                    sources.append(contentsOf: missing)
                    await store.saveSources(sources)
                }
                await store.setFlag("presetSourcesSeeded")
                await store.setFlag(BuiltinContent.presetVersionFlag)
            }
            await migratePresetsIfNeeded()
        }
        if books.isEmpty {
            await seedSampleBook()
        }
        Task { await repairBooksAfterPresetMigration() }
    }

    /// Turns on "follow system" exactly once for existing installs.
    ///
    /// `followSystemAppearance` used to default to off, so every install made
    /// before this build has it stored as `false` — and stored values win over
    /// the new default. Without this, those readers would keep a permanently
    /// white page at night and reasonably call it a bug.
    ///
    /// Guarded by a flag rather than by the stored value: once someone has
    /// deliberately switched the toggle off, it stays off.
    private func adoptSystemAppearanceIfNeeded(_ loaded: AppSettings) async -> AppSettings {
        let flag = "systemAppearanceAdopted"
        let alreadyAdopted = await store.isFlagSet(flag)

        var updated = loaded
        // The bundled typography defaults moved once; installs that never
        // touched the sliders need the new numbers written through, because
        // the stored blob would otherwise keep the old ones forever.
        let typographyFlag = "typographyDefaultsAdopted"
        let typographyAdopted = await store.isFlagSet(typographyFlag)
        let hasStoredSettings = await store.hasSettingsOnDisk()
        var changed = false
        if hasStoredSettings, updated.reading.adoptTypographyDefaults(hasMigrated: typographyAdopted) {
            changed = true
        }
        // A brand new install has nothing stored yet, so there is nothing to
        // migrate — the new default already applies.
        if hasStoredSettings, updated.reading.adoptSystemAppearance(hasMigrated: alreadyAdopted) {
            changed = true
        }
        if changed {
            // Persist right away: a crash before the next `saveSettings` would
            // otherwise redo the migration with the same result, which is fine,
            // but writing here keeps disk and memory in step. `strippingSecrets`
            // matters — the in-memory settings hold the Keychain values.
            await store.saveSettings(updated.strippingSecrets)
        }
        if !alreadyAdopted { await store.setFlag(flag) }
        if !typographyAdopted { await store.setFlag(typographyFlag) }
        return updated
    }

    /// Presets are replaced when the bundled set changes (for example when a
    /// site starts hiding chapters behind a paywall). Sources the user imported
    /// themselves have random IDs and are never touched.
    private func migratePresetsIfNeeded() async {
        guard !(await store.isFlagSet(BuiltinContent.presetVersionFlag)) else { return }

        // Preset IDs are reused across generations (an old build's "b5200" and
        // this build's "得奇" share `…-001`), so replace by ID instead of
        // assuming an ID match means the source is still correct.
        sources.removeAll { BuiltinContent.isPresetID($0.id) }
        sources.append(contentsOf: BuiltinContent.presetSources)

        await store.saveSources(sources)
        await store.setFlag(BuiltinContent.presetVersionFlag)
    }

    /// Books added from a preset keep only the source's ID and the detail URL,
    /// so when a preset is swapped for a different site those shelf entries end
    /// up pointing at a dead host. Re-resolve them against the new preset,
    /// ranking by title with the recorded author as a hint.
    ///
    /// The flag is only set once every book has been repointed, so an offline
    /// launch retries next time instead of leaving books stuck on a dead host.
    private func repairBooksAfterPresetMigration() async {
        let flag = "presetBooksRepairedV3"
        guard !(await store.isFlagSet(flag)) else { return }

        var allFixed = true
        for book in books {
            guard BuiltinContent.isPresetID(book.sourceID),
                  let source = sources.first(where: { $0.id == book.sourceID }),
                  let staleHost = URL(string: book.detailURL)?.host,
                  let sourceHost = URL(string: source.baseURL)?.host,
                  staleHost != sourceHost else { continue }

            let matches = await searchMatches(keyword: book.name, authorHint: book.author, in: [source])
            guard let hit = matches.first else {
                allFixed = false
                continue
            }
            do {
                _ = try await switchSource(of: book, to: hit)
            } catch {
                allFixed = false
            }
        }

        if allFixed {
            await store.setFlag(flag)
        }
    }

    private func seedSampleBook() async {
        guard let sourceIndex = sources.firstIndex(where: { $0.id == BuiltinContent.sampleSourceID }) else { return }
        sources[sourceIndex].enabled = true
        await store.saveSources(sources)

        let book = BuiltinContent.sampleBook
        books = [book]
        await store.saveBooks(books)
        await store.saveChapters(BuiltinContent.sampleChapters, bookID: book.id)
        for (index, chapter) in BuiltinContent.sampleChapters.enumerated() {
            if let text = BuiltinContent.content(forChapterAt: index) {
                await store.saveContent(
                    ChapterContent(chapterURL: chapter.url, text: TextProcessing.cleanupChapterText(text)),
                    bookID: book.id
                )
            }
        }
    }

    // MARK: - Settings

    func saveSettings() {
        if settings.ai.apiKey.isEmpty {
            Keychain.delete("ai.apiKey")
        } else {
            Keychain.set(settings.ai.apiKey, for: "ai.apiKey")
        }
        if settings.tts.remote.apiKey.isEmpty {
            Keychain.delete("tts.apiKey")
        } else {
            Keychain.set(settings.tts.remote.apiKey, for: "tts.apiKey")
        }
        for (key, value) in [("tts.azure.apiKey", settings.tts.remote.azure.apiKey),
                             ("tts.doubao.apiKey", settings.tts.remote.doubao.apiKey),
                             ("tts.cosyVoice.apiKey", settings.tts.remote.cosyVoice.apiKey),
                             ("tts.fishAudio.apiKey", settings.tts.remote.fishAudio.apiKey)] {
            if value.isEmpty { Keychain.delete(key) }
            else { Keychain.set(value, for: key) }
        }
        if settings.sync.webdav.password.isEmpty {
            Keychain.delete("sync.webdavPassword")
        } else {
            Keychain.set(settings.sync.webdav.password, for: "sync.webdavPassword")
        }
        if settings.sync.s3.secretKey.isEmpty {
            Keychain.delete("sync.s3SecretKey")
        } else {
            Keychain.set(settings.sync.s3.secretKey, for: "sync.s3SecretKey")
        }
        if settings.sync.s3.sessionToken.isEmpty {
            Keychain.delete("sync.s3SessionToken")
        } else {
            Keychain.set(settings.sync.s3.sessionToken, for: "sync.s3SessionToken")
        }
        let snapshot = settings.strippingSecrets
        Task { await store.saveSettings(snapshot) }
        client.update(settings: settings.network)
    }

    // MARK: - Sync

    /// Guard against two runs at once (launch and foreground can overlap).
    ///
    /// A timestamp rather than a bare flag, because the run it guards can be
    /// abandoned: the launch-time sync gives up waiting after eight seconds,
    /// and the request underneath may not unwind immediately — URLSession
    /// decides when. With a plain flag that window locked the manual sync
    /// button out with "上一次同步还没结束" for a sync the user could see
    /// nothing of.
    ///
    /// Two fixes, because either alone leaves a hole:
    ///
    /// - the claim expires, so an abandoned run cannot block forever;
    /// - the state is published, so while a sync really is running the button
    ///   is disabled and says so, instead of accepting a press and answering
    ///   with a message that reads like an error.
    private var syncClaim: Date?

    /// True while a sync is actually running. Published so the settings screen
    /// can disable the button and show progress, rather than letting the press
    /// through and rejecting it afterwards.
    @Published private(set) var syncInProgress = false

    /// When the running sync started, for the "正在同步…" line.
    @Published private(set) var syncStartedAt: Date?

    /// How long a claim is honoured before it is assumed abandoned.
    ///
    /// Comfortably longer than one sync: the WebDAV request timeout is 30s
    /// with a 50s resource cap, and a sync makes three requests (read, MKCOL
    /// optionally, write), so a slow-but-working server can take a couple of
    /// minutes in the worst case.
    private static let syncClaimTimeout: TimeInterval = 180

    private var syncInFlight: Bool {
        guard let claim = syncClaim else { return false }
        // An expired claim is no longer a claim. Clearing it here keeps
        // `syncInProgress` honest: the published flag is for the UI, this is
        // the guard, and they must agree or the button would look disabled
        // after the guard had already let a new run through.
        if Date().timeIntervalSince(claim) >= Self.syncClaimTimeout {
            syncClaim = nil
            return false
        }
        return true
    }

    @Published private(set) var pendingProgressAdvances: [UUID: SyncProgressAdvance] = [:]
    @Published private(set) var activeReaderBookID: UUID?
    @Published private(set) var preferredSyncJumpBookID: UUID?
    private var readerSessionID: UUID?

    func beginReadingSession(bookID: UUID, sessionID: UUID) {
        readerSessionID = sessionID
        activeReaderBookID = bookID
    }

    func endReadingSession(sessionID: UUID) {
        guard readerSessionID == sessionID else { return }
        readerSessionID = nil
        activeReaderBookID = nil
    }

    /// Opening a reader while a decision is pending must retain the local
    /// position, otherwise auto-resume would jump before asking the question.
    func bookForReading(_ book: Book) -> Book {
        guard let advance = pendingProgressAdvances[book.id] else { return book }
        var local = book
        local.progress = advance.localProgress
        return local
    }

    @discardableResult
    func resolveSyncedProgress(bookID: UUID, useRemote: Bool) -> Book? {
        guard let advance = pendingProgressAdvances.removeValue(forKey: bookID),
              let index = books.firstIndex(where: { $0.id == bookID }) else { return nil }
        if preferredSyncJumpBookID == bookID { preferredSyncJumpBookID = nil }
        persistPendingSyncProgress()
        guard books[index].sourceID == advance.remoteBook.sourceID,
              books[index].detailURL == advance.remoteBook.detailURL else { return nil }
        books[index].progress = useRemote ? advance.remoteBook.progress : advance.localProgress
        // Choosing to stay here is intentional, including when re-reading an
        // earlier chapter; the timestamp rule must respect that choice later.
        books[index].progress.updatedAt = Date()
        books[index].lastReadAt = Date()
        let snapshot = books
        let snapshotRevision = ProcessInfo.processInfo.systemUptime
        Task { await store.saveBooks(snapshot, revision: snapshotRevision) }
        return books[index]
    }

    private func persistPendingSyncProgress() {
        let snapshot = Array(pendingProgressAdvances.values)
        Task { await store.saveSyncProgressAdvances(snapshot) }
    }

    /// What a manual sync produced. Carries the failure reason so the settings
    /// screen can say why, instead of a button that silently does nothing.
    enum SyncRunOutcome: Sendable {
        case succeeded(SyncService.Result)
        case failed(String)

        var isSuccess: Bool {
            if case .succeeded = self { return true }
            return false
        }

        /// One line for the settings screen.
        var summary: String {
            switch self {
            case .succeeded(let result):
                return "同步完成：\(result.booksAfter) 本书、\(result.sourcesAfter) 个书源"
            case .failed(let message):
                return "同步失败：\(message)"
            }
        }
    }

    /// Syncs books, sources and progress with the configured backend.
    ///
    /// Failures are reported once and swallowed: sync runs on launch and on
    /// backgrounding, and neither is a place to block the user with an alert.
    /// A manual run instead returns a message the settings screen shows inline
    /// — a banner elsewhere in the app is invisible from that screen, which
    /// made a failed press look like a dead button.
    @discardableResult
    func runSync(reportErrors: Bool = false) async -> SyncRunOutcome {
        guard settings.sync.isUsable else {
            return .failed("同步还没配置好：打开开关，并填完整地址和账号")
        }
        guard !syncInFlight else {
            return .failed("上一次同步还没结束，请稍等")
        }
        syncClaim = Date()
        syncStartedAt = Date()
        syncInProgress = true
        // Cleared explicitly rather than in `defer`, and here specifically:
        // `defer` does run on the normal paths, but a cancelled `Task` can
        // still be unwinding inside `URLSession` when this function's stack
        // goes away, and the flag has to be down before the user sees the
        // button again either way. Publishing it makes the UI wait instead of
        // letting a press through to be rejected.
        defer {
            syncClaim = nil
            syncInProgress = false
            syncStartedAt = nil
        }

        let transport: SyncTransport
        switch settings.sync.backend {
        case .webdav:
            transport = WebDAVTransport(configuration: settings.sync.webdav)
        case .s3:
            transport = S3Transport(configuration: settings.sync.s3)
        }
        let service = SyncService(
            transport: transport,
            store: store,
            deviceID: settings.sync.deviceID,
            endpoint: SyncEndpoint(settings.sync),
            // Nothing configured here means nothing worth publishing: a fresh
            // install must not overwrite the other device's provider with the
            // defaults every device starts with.
            ai: SyncedAISettings(settings).isConfigured ? SyncedAISettings(settings) : nil
        )
        let booksBeforeSync = books
        // Finish an in-memory progress update before the service snapshots disk.
        guard await store.saveBookDeletions(bookDeletions), await store.saveBooks(booksBeforeSync) else {
            return .failed("本地数据未能保存，已停止同步以保护现有数据")
        }
        do {
            let result = try await service.run()
            if result.downloaded {
                var downloadedBooks = await store.loadBooks()
                bookDeletions = BookDeletion.merge(bookDeletions, await store.loadBookDeletions())
                downloadedBooks = BookDeletion.keeping(downloadedBooks, deletions: bookDeletions, sources: sources + (await store.loadSources()))
                await store.saveBookDeletions(bookDeletions)
                let downloadedSources = await store.loadSources()
                let downloadedSubscriptions = await store.loadSubscriptions()
                let liveBooks = books
                // A reader can keep moving while upload is in flight. A newer
                // local edit must survive the disk reload after sync completes.
                for local in liveBooks {
                    guard let before = booksBeforeSync.first(where: { $0.id == local.id }),
                          local.progress != before.progress,
                          let index = downloadedBooks.firstIndex(where: { $0.id == local.id }),
                          (local.progress.updatedAt ?? .distantPast) > (downloadedBooks[index].progress.updatedAt ?? .distantPast)
                    else { continue }
                    downloadedBooks[index].progress = local.progress
                    downloadedBooks[index].lastReadAt = local.lastReadAt
                }
                let previousAdvances = pendingProgressAdvances
                // A later sync or source switch can invalidate a question that
                // was waiting in the background. Never jump to an obsolete copy.
                pendingProgressAdvances = pendingProgressAdvances.filter { id, advance in
                    downloadedBooks.contains {
                        $0.id == id && $0.sourceID == advance.remoteBook.sourceID
                            && $0.progress == advance.remoteBook.progress
                    }
                }
                for var advance in result.progressAdvances {
                    guard let local = liveBooks.first(where: { $0.id == advance.id }),
                          let adopted = downloadedBooks.first(where: { $0.id == advance.id }),
                          adopted.progress == advance.remoteBook.progress,
                          advance.remoteBook.progress.isAhead(of: local.progress) else { continue }
                    // Preserve the actual local position at completion, not an
                    // old position from before the network request started.
                    advance.localProgress = previousAdvances[advance.id]?.localProgress ?? local.progress
                    pendingProgressAdvances[advance.id] = advance
                }
                preferredSyncJumpBookID = activeReaderBookID
                    ?? ReadingRecents.mostRecent(in: booksBeforeSync)?.id
                    ?? ReadingRecents.mostRecent(in: downloadedBooks)?.id
                persistPendingSyncProgress()
                books = downloadedBooks
                sources = downloadedSources
                subscriptions = downloadedSubscriptions
                let snapshot = books
                let snapshotRevision = ProcessInfo.processInfo.systemUptime
                await store.saveBooks(snapshot, revision: snapshotRevision)
                // The other device's deletions are now this device's too, so a
                // pin can point at a source that is gone.
                prunePinnedSources()
            }
            // Whose settings win was decided in the merge, on each block's own
            // timestamp; these two just apply the result.
            adoptSyncedEndpoint(result.endpoint)
            adoptSyncedAI(result.ai)
            settings.sync.lastSyncedAt = result.remoteUpdatedAt ?? Date()
            // Takes the adopted values to disk. The API key goes to the
            // Keychain here too — `saveSettings` is the one path that splits
            // secrets out of the file.
            saveSettings()
            if reportErrors {
                showBanner("同步完成：\(result.booksAfter) 本书", isError: false)
            }
            return .succeeded(result)
        } catch {
            if reportErrors {
                showBanner("同步失败：\(error.localizedDescription)", isError: true)
            }
            return .failed(error.localizedDescription)
        }
    }

    /// Stamps the AI block when it changes on this device.
    ///
    /// Called from the settings observer, which sees every edit made anywhere.
    /// Only the AI fields are compared: a font-size slider must not make this
    /// device look like it has newer AI settings than the other phone.
    ///
    /// The timestamp is written back onto `settings`, which re-runs the
    /// observer — the second run finds the AI block unchanged and does
    /// nothing, so this settles immediately instead of looping.
    func noteAIChange(from old: AppSettings) {
        var comparableOld = SyncedAISettings(old)
        var comparableNew = SyncedAISettings(settings)
        // Ignore the timestamp itself, or every call would look like a change.
        comparableOld.updatedAt = nil
        comparableNew.updatedAt = nil
        guard comparableOld != comparableNew else { return }
        // Any real edit stamps the block, including clearing it — that is a
        // deliberate act and has to beat the other phone's copy. But the *first*
        // edit on a device that has never recorded a timestamp, while the block
        // is still unconfigured, is the user filling the page in from empty.
        // Those keystrokes are not a configuration yet, and stamping them would
        // make a half-typed address the newest AI settings in the file.
        guard settings.aiUpdatedAt != nil || comparableNew.isConfigured else { return }
        settings.aiUpdatedAt = Date()
    }

    /// Applies the merged AI block, which `SyncMerge` has already decided.
    ///
    /// The decision of *whose* settings win is made in the merge, on each
    /// block's own timestamp — not here. This method only has to tell the
    /// difference between "the merge produced my own block" (nothing to do)
    /// and "it produced the other phone's" (apply it), which is what the
    /// equality check does.
    ///
    /// It never applies an unconfigured block. A half-set-up device that
    /// somehow got published must not be able to erase a working setup just
    /// because its block carried a later timestamp.
    private func adoptSyncedAI(_ ai: SyncedAISettings?) {
        guard let ai, ai.isConfigured else { return }
        let current = SyncedAISettings(settings)
        guard current != ai else { return }
        ai.apply(to: &settings)
    }

    /// Takes the sync server's address from the file, if this device has none
    /// or the file has a newer one.
    ///
    /// Only blank-on-this-device fields are filled, so a password-only setup on
    /// a new phone becomes complete without ever undoing a deliberate change
    /// made here. Secrets are untouched: they come from the Keychain and are
    /// never in the file.
    private func adoptSyncedEndpoint(_ endpoint: SyncEndpoint?) {
        guard let endpoint else { return }
        let current = SyncEndpoint(settings.sync)
        guard current != endpoint else { return }
        // Something to gain: this device is missing details or the file moved
        // the server. `hasSameServerSettings` keeps a backend-only difference
        // (phone on WebDAV, tablet on S3) from rewriting anything.
        let fillsAGap = (current.directoryURL.isEmpty && !endpoint.directoryURL.isEmpty)
            || (current.username.isEmpty && !endpoint.username.isEmpty)
            || (current.s3Endpoint.isEmpty && !endpoint.s3Endpoint.isEmpty)
            || (current.s3Bucket.isEmpty && !endpoint.s3Bucket.isEmpty)
        let movedServer = !current.isEmpty && !endpoint.isEmpty && !current.hasSameServerSettings(as: endpoint)
        guard fillsAGap || movedServer else { return }
        endpoint.apply(to: &settings.sync)
    }

    /// The launch-time sync, capped so a dead server cannot hold up the resume.
    ///
    /// The reader is opened after this returns, and that order matters: it is
    /// what makes the resumed position the newer of the two devices. But the
    /// sync is bounded, because waiting minutes on the shelf is worse than
    /// resuming one chapter early and correcting on the next sync.
    func runStartupSync() async {
        // Subscriptions first, so the sync that follows uploads sources that
        // are already up to date rather than a list this device is about to
        // replace. Both are deadline-bounded, so a slow or dead host costs at
        // most the deadline, not the launch.
        if !subscriptions.isEmpty {
            await withDeadline(seconds: 8) {
                await self.refreshSubscriptions()
                return true
            }
        }
        guard settings.sync.isUsable else { return }
        // Not wrapped in a deadline, unlike the subscriptions above.
        //
        // The eight seconds were the wrong shape for this one: a sync that
        // uploads a few hundred sources takes longer than that on a good day,
        // so the deadline fired almost every launch and abandoned a run that
        // then held the "syncing" state while the user was already on the
        // shelf — which is exactly when they press 立即同步 and get told a
        // sync is still running. The network layer already has its own
        // timeouts (30s per request, 50s per resource), so a dead server ends
        // in bounded time without a deadline here. What matters at launch is
        // that the shelf is not blocked, and it is not: this runs in a Task
        // from the app's `.task`, and the reader opens from its own path.
        await runSync()
    }

    /// Runs `work` but stops waiting after `seconds`.
    ///
    /// The task is cancelled on timeout, which URLSession's `data(for:)`
    /// honours in practice by tearing the connection down. It is not relied on
    /// for correctness: a cancelled task can still be unwinding inside
    /// `URLSession`, so `runSync`'s claim also expires on its own rather than
    /// trusting that cancellation ends the run promptly.
    private func withDeadline(seconds: Double, _ work: @escaping @MainActor () async -> Bool) async {
        let task = Task { @MainActor in await work() }
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { await task.value }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return false
            }
            let finished = await group.next() ?? false
            group.cancelAll()
            if finished == false { task.cancel() }
        }
    }

    /// Tests the configured backend without touching the user's data.
    ///
    /// Writes the current state only when the file does not exist yet, so a
    /// wrong URL shows a clear error instead of silently creating files.
    func testSyncConnection() async -> String {
        let transport: SyncTransport
        switch settings.sync.backend {
        case .webdav:
            guard settings.sync.webdav.isUsable else { return "请先填写目录地址" }
            transport = WebDAVTransport(configuration: settings.sync.webdav)
        case .s3:
            guard settings.sync.s3.isUsable else { return "请先填写接入点、存储桶和密钥" }
            transport = S3Transport(configuration: settings.sync.s3)
        }
        do {
            if let data = try await transport.read() {
                // Same tolerance as the real sync: a trailing stray brace must
                // not read as "cannot parse" when the payload is fine.
                if let payload = try? SyncService.decodeForPreview(data) {
                    return "连接成功，云端有 \(payload.books.count) 本书、\(payload.sources.count) 个书源"
                }
                let text = String(decoding: data.prefix(160), as: UTF8.self)
                    .replacingOccurrences(of: "\n", with: " ")
                let looksJSON = (try? JSONSerialization.jsonObject(with: data)) != nil
                let kind = looksJSON ? "是 JSON 但字段不匹配" : "不是 JSON"
                return "连接成功，但云端文件无法解析（\(data.count) 字节，\(kind)）：\(text)"
            }
            return "连接成功，云端还没有同步文件"
        } catch {
            return "连接失败：\(error.localizedDescription)"
        }
    }

    // MARK: - Sources

    @discardableResult
    func importSources(fromJSON text: String) -> (added: Int, warnings: [String]) {
        guard let data = text.data(using: .utf8) else {
            return (0, ["书源文本编码无法识别"])
        }
        return importSources(from: data)
    }

    /// Imports a legado bundle and merges it into the shelf.
    ///
    /// A source is matched by name and site, the same pair the sync merge uses,
    /// so re-importing a collection refreshes the rules in place instead of
    /// piling up duplicates. Matching the URL alone was enough while every
    /// import came from one device; it is not enough now that two devices can
    /// import the same collection and the second one has to recognise what is
    /// already there.
    @discardableResult
    func importSources(from data: Data) -> (added: Int, warnings: [String]) {
        do {
            let result = try LegadoImporter.importSources(from: data)
            var added = 0
            for var source in result.sources {
                let identity = SourceIdentity(of: source)
                if let index = sources.firstIndex(where: { SourceIdentity(of: $0) == identity }) {
                    // Refresh in place: keep the identity (books point at it)
                    // and whatever the user chose about enabling it.
                    source.id = sources[index].id
                    source.isBuiltIn = sources[index].isBuiltIn
                    source.enabled = sources[index].enabled
                    sources[index] = source
                    // The rules changed, so any verdict learned from the old
                    // ones no longer applies.
                    forgetExploreFailures(of: source)
                } else {
                    sources.append(source)
                    added += 1
                }
            }
            if added > 0 { persistSources() }
            return (added, result.warnings)
        } catch {
            return (0, [error.localizedDescription])
        }
    }

    func upsert(_ source: BookSource) {
        if let index = sources.firstIndex(where: { $0.id == source.id }) {
            sources[index] = source
        } else {
            sources.append(source)
        }
        forgetExploreFailures(of: source)
        persistSources()
    }

    func deleteSource(_ source: BookSource) {
        sources.removeAll { $0.id == source.id }
        forgetExploreFailures(of: source)
        persistSources()
    }

    /// Removes several sources at once, keeping the shelf as it was.
    ///
    /// One save for the whole batch: a hundred sources would otherwise queue a
    /// hundred writes to the same file.
    func deleteSources(withIDs ids: Set<UUID>) {
        let removed = sources.filter { ids.contains($0.id) }
        guard !removed.isEmpty else { return }
        sources.removeAll { ids.contains($0.id) }
        for source in removed { forgetExploreFailures(of: source) }
        persistSources()
    }

    /// Switches several sources off at once.
    ///
    /// Disabling is the reversible half of deleting: the rules stay, the books
    /// keep their link, and flipping them back on costs nothing.
    func setSources(_ ids: Set<UUID>, enabled: Bool) {
        var changed = false
        for index in sources.indices where ids.contains(sources[index].id) {
            guard sources[index].enabled != enabled else { continue }
            sources[index].enabled = enabled
            changed = true
        }
        guard changed else { return }
        persistSources()
    }

    /// Shelf books that would lose their source.
    ///
    /// Deleting a source does not touch the shelf, but those books can no
    /// longer be refreshed or read further, so the reader is told before the
    /// decision rather than after. Disabling leaves the books working, so it is
    /// reported as a count instead of a warning.
    func booksOnShelf(from sourceIDs: Set<UUID>) -> [Book] {
        books.filter { sourceIDs.contains($0.sourceID) }
    }

    func toggleSourceEnabled(_ source: BookSource) {
        guard let index = sources.firstIndex(where: { $0.id == source.id }) else { return }
        sources[index].enabled.toggle()
        persistSources()
    }

    // MARK: - Pinned sources

    /// Whether this source is pinned to the top of the source list.
    func isPinned(_ source: BookSource) -> Bool {
        settings.pinnedSourceIDs.contains(source.id)
    }

    /// Pins or unpins a source.
    ///
    /// New pins go to the *end* of the list rather than the front: pinning a
    /// few sources in a row would otherwise leave them in reverse order of
    /// when they were pinned, which reads as random.
    func togglePin(_ source: BookSource) {
        if let index = settings.pinnedSourceIDs.firstIndex(of: source.id) {
            settings.pinnedSourceIDs.remove(at: index)
        } else {
            settings.pinnedSourceIDs.append(source.id)
        }
        saveSettings()
    }

    /// Moves a pinned source one place up or down in the pinned block.
    func movePinned(_ source: BookSource, by offset: Int) {
        guard let index = settings.pinnedSourceIDs.firstIndex(of: source.id) else { return }
        let target = index + offset
        guard settings.pinnedSourceIDs.indices.contains(target) else { return }
        settings.pinnedSourceIDs.swapAt(index, target)
        saveSettings()
    }

    /// Drops pins for sources that no longer exist.
    ///
    /// Called after deletions and after a sync merges another device's
    /// sources in: without it, `pinnedSourceIDs` grows with ids that match
    /// nothing, and the pinned block quietly gains empty rows over time.
    func prunePinnedSources() {
        let existing = Set(sources.map(\.id))
        let kept = settings.pinnedSourceIDs.filter { existing.contains($0) }
        guard kept.count != settings.pinnedSourceIDs.count else { return }
        settings.pinnedSourceIDs = kept
        saveSettings()
    }

    private func persistSources() {
        let snapshot = sources
        Task { await store.saveSources(snapshot) }
    }

    func source(for book: Book) -> BookSource? {
        sources.first { $0.id == book.sourceID }
    }

    // MARK: - Source subscriptions

    /// Subscription ids whose sources have been deleted and whose books can no
    /// longer be read until a new source is picked.
    ///
    /// A book keeps its `sourceName` after the source is gone, so it still
    /// shows on the shelf — and taps straight into a reader with no rules. The
    /// shelf banner is what tells the reader why, and what to do about it.
    var booksWithMissingSource: [Book] {
        let ids = Set(sources.map(\.id))
        return books.filter { !ids.contains($0.sourceID) }
    }

    /// Adds a subscription and fetches it once immediately.
    ///
    /// Fetching on add rather than waiting for the next launch is what makes
    /// the button feel like it did something: a URL that is wrong, points at
    /// HTML, or lists nothing reports that right away instead of leaving an
    /// empty row until tomorrow.
    @discardableResult
    func addSubscription(name: String, url: String) async -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: trimmed),
              parsed.scheme?.hasPrefix("http") == true else {
            return "请输入以 http(s) 开头的链接"
        }
        guard !subscriptions.contains(where: { $0.url == trimmed }) else {
            return "这个地址已经订阅过了"
        }

        let subscription = SourceSubscription(name: name, url: trimmed)
        subscriptions.append(subscription)
        persistSubscriptions()

        let result = await refreshSubscription(id: subscription.id)
        if let error = result.error {
            // A link that does not work is removed again rather than left as a
            // dead row: the user can paste it again once it is fixed, and an
            // empty subscription would otherwise be re-fetched forever.
            subscriptions.removeAll { $0.id == subscription.id }
            persistSubscriptions()
            return error
        }
        return result.summary
    }

    func removeSubscription(_ subscription: SourceSubscription) {
        // The sources stay. Unsubscribing means "stop following this list",
        // not "delete everything it ever gave me" — a book on the shelf may
        // still be reading from one of them, and their rules do not expire.
        for index in sources.indices where sources[index].subscriptionID == subscription.id {
            sources[index].subscriptionID = nil
        }
        subscriptions.removeAll { $0.id == subscription.id }
        subscriptionReports[subscription.id] = nil
        persistSubscriptions()
        persistSources()
    }

    func setSubscriptionEnabled(_ subscription: SourceSubscription, _ enabled: Bool) {
        guard let index = subscriptions.firstIndex(where: { $0.id == subscription.id }) else { return }
        subscriptions[index].isEnabled = enabled
        persistSubscriptions()
    }

    /// Refreshes every enabled subscription, one after another.
    ///
    /// Sequential rather than in parallel: a list of ten subscriptions hitting
    /// ten hosts at once on a phone is more likely to get throttled than to
    /// finish sooner, and the whole refresh is bounded by the launch deadline
    /// anyway.
    @discardableResult
    func refreshSubscriptions() async -> [UUID: SubscriptionRefreshResult] {
        guard !isRefreshingSubscriptions else { return subscriptionReports }
        isRefreshingSubscriptions = true
        defer { isRefreshingSubscriptions = false }

        for subscription in subscriptions where subscription.isEnabled {
            // Read the list again each time: `subscriptions` is reassigned as
            // each result lands, and a captured copy would lose the last one.
            guard subscriptions.contains(where: { $0.id == subscription.id }) else { continue }
            _ = await refreshSubscription(id: subscription.id)
        }
        return subscriptionReports
    }

    /// Refreshes one subscription and applies what it delivered.
    @discardableResult
    func refreshSubscription(id: UUID) async -> SubscriptionRefreshResult {
        guard let index = subscriptions.firstIndex(where: { $0.id == id }) else {
            return SubscriptionRefreshResult(error: "订阅不存在")
        }
        let subscription = subscriptions[index]
        let client = SourceSubscriptionClient(client: client)

        let delivered: [BookSource]
        do {
            delivered = try await client.fetch(subscription)
        } catch {
            var failed = SubscriptionRefreshResult(error: error.localizedDescription)
            failed.summary = "刷新失败"
            applyReport(failed, to: id)
            return failed
        }

        let shelfSourceIDs = Set(books.map(\.sourceID))
        var shelfBookNames: [UUID: [String]] = [:]
        for book in books {
            shelfBookNames[book.sourceID, default: []].append(book.name)
        }

        let outcome = SourceSubscriptionSync.apply(
            current: sources,
            delivered: delivered,
            subscriptionID: id,
            shelfSourceIDs: shelfSourceIDs,
            shelfBookNames: shelfBookNames
        )

        if outcome.changed {
            sources = outcome.sources
            persistSources()
            // A removed source may be a pinned one, or the one the discover
            // page was showing.
            prunePinnedSources()
            if let exploreSourceID, !sources.contains(where: { $0.id == exploreSourceID }) {
                self.exploreSourceID = nil
            }
        }

        applyReport(outcome.report, to: id)
        return outcome.report
    }

    private func applyReport(_ report: SubscriptionRefreshResult, to id: UUID) {
        subscriptionReports[id] = report
        if let index = subscriptions.firstIndex(where: { $0.id == id }) {
            if !report.isFailure {
                subscriptions[index].lastUpdatedAt = Date()
            }
            subscriptions[index].lastResult = report.error ?? report.summary
            persistSubscriptions()
        }
    }

    private func persistSubscriptions() {
        let snapshot = subscriptions
        Task { await store.saveSubscriptions(snapshot) }
    }

    // MARK: - Collections

    /// Browse the online 书源合集 list.
    ///
    /// Kept here rather than in the view so the network client (with its cookie
    /// jar and timeout settings) stays the app's single entry point.
    func collectionClient() -> SourceCollectionClient {
        SourceCollectionClient(client: client)
    }

    // MARK: - Search

    func search(_ keyword: String) async {
        let query = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }

        // A newer search supersedes any older one still running; the older
        // task checks this before writing so its results never land on top of
        // a search the user has moved on from.
        let ticket = UUID()
        activeSearchTicket = ticket

        searchResults = []

        let available = sources.filter { $0.enabled && $0.type == .text && ($0.canSearch || $0.isBuiltIn) }
        let active = settings.searchAllSources ? available : Array(available.prefix(1))
        guard !active.isEmpty else {
            searchState = .failed("没有可用的书源，请前往「设置 → 书源管理」导入")
            return
        }

        searchState = .searching(query, done: 0, total: active.count)

        var collected: [SearchResult] = []
        var failures: [String] = []
        var done = 0

        // Publish at a bounded rate rather than after every answer. The
        // slowest source used to hold back everything the fast ones had
        // already returned, which made a many-source search feel hung. But
        // publishing on *every* answer is the opposite problem, and the one
        // that actually froze the list: with a few hundred sources the two
        // costs collide. `searchResults = sorted` re-sorts everything
        // collected so far and hands SwiftUI a new array to diff, and
        // `searchState` changes again for the counter — both on the main
        // actor, both happening hundreds of times during one search. The
        // table never got a frame to scroll or take a tap in.
        //
        // Ten times a second is faster than the eye reading arrives and orders
        // of magnitude less work than one update per source.
        var lastPublished = Date.distantPast
        var remembered = false

        // The fan-out is bounded too: see `ConcurrencyWindow` for why putting
        // every source on the network at once was the other half of the freeze.
        //
        // `engine` is read here, on the main actor, and captured: it is a
        // main-actor property, and the closure passed to `forEach` runs off
        // this actor.
        let engine = self.engine
        await ConcurrencyWindow.forEach(active, limit: ConcurrencyWindow.searchSources) { source in
            if source.isBuiltIn {
                let sample = BuiltinContent.sampleBook
                if sample.name.contains(query) || sample.author.contains(query) {
                    let result = SearchResult(
                        sourceID: source.id,
                        sourceName: source.name,
                        name: sample.name,
                        author: sample.author,
                        intro: sample.intro,
                        detailURL: sample.detailURL
                    )
                    return (source.name, Result<[SearchResult], Error>.success([result]))
                }
                return (source.name, Result<[SearchResult], Error>.success([]))
            }
            do {
                let results = try await engine.search(keyword: query, source: source)
                return (source.name, Result<[SearchResult], Error>.success(results))
            } catch {
                return (source.name, Result<[SearchResult], Error>.failure(error))
            }
        } onEach: { (name, result) in
            guard self.activeSearchTicket == ticket else { return }
            done += 1
            switch result {
            case .success(let results): collected.append(contentsOf: results)
            case .failure: failures.append(name)
            }
            // Record the keyword the moment anything is found, not at the
            // end. Cancelling while the slow sources are still running
            // returns early, and a search that did produce results is
            // exactly the one worth repeating.
            if !remembered, !collected.isEmpty {
                remembered = true
                self.rememberSearch(query)
            }
            guard Date().timeIntervalSince(lastPublished) >= 0.1 else { return }
            lastPublished = Date()
            // Compare identity only: a full `SearchResult` is a dozen
            // strings, and `!=` on the array walks all of them. Ids are
            // one string per row and are what the list actually keys off.
            let sorted = Self.rankResults(collected, for: query)
            if sorted.map(\.id) != self.searchResults.map(\.id) {
                self.searchResults = sorted
            }
            self.searchState = .searching(query, done: done, total: active.count)
        }

        guard activeSearchTicket == ticket else { return }

        // A source whose search rule is JavaScript-only is not a transient
        // failure; say so once, up front, instead of listing it as "失败".
        var skipped: [String] = []
        for source in active where source.compatibility.blockingRoles.contains("搜索列表") {
            skipped.append(source.name)
        }
        failures.removeAll { name in skipped.contains(name) }

        searchResults = Self.rankResults(collected, for: query)
        searchState = .finished(count: collected.count, failed: failures, skipped: skipped)
    }

    /// Drops results of an in-flight search and returns to the empty state.
    ///
    /// Cancelling used to leave the previous results on screen, so the list no
    /// longer matched what was typed in the field.
    func cancelSearch() {
        activeSearchTicket = nil
        searchState = .idle
        searchResults = []
    }

    /// Records a successful search so it can be tapped again later.
    ///
    /// Only results-bearing searches are kept: remembering every abandoned
    /// keystroke would fill the list with typos nobody wants to revisit.
    func rememberSearch(_ keyword: String) {
        let query = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        var history = settings.searchHistory.filter { $0 != query }
        history.insert(query, at: 0)
        settings.searchHistory = Array(history.prefix(Self.searchHistoryLimit))
        saveSettings()
    }

    func removeSearchHistory(_ keyword: String) {
        settings.searchHistory.removeAll { $0 == keyword }
        saveSettings()
    }

    func clearSearchHistory() {
        guard !settings.searchHistory.isEmpty else { return }
        settings.searchHistory = []
        saveSettings()
    }

    /// Enough to cover a session's worth of looking things up, short enough to
    /// read at a glance.
    static let searchHistoryLimit = 12

    // MARK: - Explore

    /// Sources whose discover page can actually be opened.
    ///
    /// A source that has failed here is remembered and dropped from the list:
    /// a dead site or a page that no longer matches its selectors will fail
    /// every time, and leaving it in the picker only produces the same error on
    /// the next attempt. Both lists are remembered across launches and can be
    /// reset from the picker's footer.
    var explorableSources: [BookSource] {
        sources.filter {
            $0.enabled
                && $0.type == .text
                && $0.canExplore
                && !unavailableExploreSourceIDs.contains($0.id.uuidString)
                && !openCategories(of: $0).isEmpty
        }
    }

    /// Sources that are explorable on paper but currently filtered out.
    var hiddenExploreSources: [BookSource] {
        sources.filter {
            $0.enabled
                && $0.type == .text
                && $0.canExplore
                && (unavailableExploreSourceIDs.contains($0.id.uuidString)
                    || openCategories(of: $0).isEmpty)
        }
    }

    /// The categories of a source that have not failed yet.
    ///
    /// Failures are tracked per category as well as per source. A source whose
    /// 玄幻 tab answers 404 usually still has a dozen other sections, and
    /// hiding the whole source over one stale address was what emptied the
    /// list while working sources were still in it.
    func openCategories(of source: BookSource) -> [ExploreCategory] {
        let failed = unavailableExploreCategories[source.id.uuidString] ?? []
        return source.openableExploreCategories.filter { !failed.contains($0.name) }
    }

    /// Category names that failed to open, keyed by source id.
    @Published private(set) var unavailableExploreCategories: [String: Set<String>] = [:] {
        didSet { persistExploreAvailability() }
    }

    /// Sources with every category failed, or whose host does not answer.
    @Published private(set) var unavailableExploreSourceIDs: Set<String> = [] {
        didSet { persistExploreAvailability() }
    }

    private static let unavailableExploreKey = "explore.unavailableSources"
    private static let failedCategoriesKey = "explore.failedCategories"
    private static let availabilityVersionKey = "explore.availabilityVersion"

    /// Bumped when the filtering rules change, so verdicts reached by older
    /// ones are thrown away instead of hiding sources that now qualify.
    private static let availabilityVersion = 3

    /// How many tabs opening a source will try before giving up.
    ///
    /// Two would cover the usual case — the first tab is stale, the second
    /// works — and three keeps a dead source from costing a minute of timeouts.
    private static let exploreAttempts = 3

    /// Brings hidden sources and categories back, for when the failure was the
    /// network rather than the site.
    func restoreHiddenExploreSources() {
        guard !unavailableExploreSourceIDs.isEmpty || !unavailableExploreCategories.isEmpty else { return }
        unavailableExploreSourceIDs = []
        unavailableExploreCategories = [:]
    }

    /// Drops the learned state for one source, after its rules were re-imported
    /// or edited: the old verdict was about the old rules.
    func forgetExploreFailures(of source: BookSource) {
        unavailableExploreSourceIDs.remove(source.id.uuidString)
        unavailableExploreCategories[source.id.uuidString] = nil
    }

    private func persistExploreAvailability() {
        let defaults = UserDefaults.standard
        defaults.set(Array(unavailableExploreSourceIDs), forKey: Self.unavailableExploreKey)
        let categories = unavailableExploreCategories.mapValues { Array($0) }
        defaults.set(categories, forKey: Self.failedCategoriesKey)
    }

    private func loadExploreAvailability() {
        let defaults = UserDefaults.standard
        if defaults.integer(forKey: Self.availabilityVersionKey) < Self.availabilityVersion {
            // Earlier builds hid a whole source as soon as any one of its tabs
            // failed, which threw away sources that still had working
            // sections. Those verdicts cannot be trusted, so start clean.
            unavailableExploreSourceIDs = []
            unavailableExploreCategories = [:]
            defaults.set(Self.availabilityVersion, forKey: Self.availabilityVersionKey)
            return
        }

        unavailableExploreSourceIDs = Set(defaults.stringArray(forKey: Self.unavailableExploreKey) ?? [])
        let stored = defaults.dictionary(forKey: Self.failedCategoriesKey) as? [String: [String]] ?? [:]
        unavailableExploreCategories = stored.mapValues(Set.init)
    }

    /// Loads the first page of a source's discover page.
    ///
    /// Only categories the source can actually read are offered: a tab that is
    /// guaranteed to fail is worse than no tab at all. When the first tab does
    /// fail anyway — the site moved a section, the page was rewritten — the
    /// next one is tried, so a source with one stale link still opens.
    func startExplore(source: BookSource) async {
        exploreSourceID = source.id
        exploreCategories = openCategories(of: source)
        guard !exploreCategories.isEmpty else {
            exploreState = .failed("这个书源的发现页没有配置可用的分类规则")
            return
        }

        exploreState = .loading
        var lastError: Error?
        for category in exploreCategories.prefix(Self.exploreAttempts) {
            switch await fetchExplore(category: category, source: source, page: 1) {
            case .success(let results):
                exploreCategories = openCategories(of: source)
                exploreCategory = category
                exploreState = .loaded(results, page: 1, more: !results.isEmpty)
                return
            case .failure(let error):
                lastError = error
                // A whole-source failure would only repeat on the next tab;
                // the source is hidden by now, so stop wasting the reader's
                // time on timeouts.
                if unavailableExploreSourceIDs.contains(source.id.uuidString) { break }
            }
        }

        exploreCategories = openCategories(of: source)
        exploreCategory = exploreCategories.first
        exploreState = .failed(lastError?.localizedDescription ?? "发现页打不开")
    }

    func loadExplore(category: ExploreCategory, source: BookSource, page: Int) async {
        // Named for the page it shows; the list above is rebuilt from page 1
        // when the first tab fails.
        _ = page
        exploreState = .loading
        var lastError: Error?
        // Tapping a stale tab should land on books, not on its error: carry on
        // to the next tab the same way opening the source does. A failure that
        // condemns the whole source is not worth repeating on its neighbours.
        for attempt in categoriesAfter(category, of: source).prefix(Self.exploreAttempts) {
            switch await fetchExplore(category: attempt, source: source, page: 1) {
            case .success(let results):
                exploreCategories = openCategories(of: source)
                exploreCategory = attempt
                exploreState = .loaded(results, page: 1, more: !results.isEmpty)
                return
            case .failure(let error):
                lastError = error
                if unavailableExploreSourceIDs.contains(source.id.uuidString) { break }
            }
        }

        exploreCategories = openCategories(of: source)
        if !exploreCategories.contains(category) {
            exploreCategory = exploreCategories.first
        }
        exploreState = .failed(lastError?.localizedDescription ?? "这个分类打不开")
    }

    /// The tapped tab first, then the others in the order they are listed.
    private func categoriesAfter(_ category: ExploreCategory, of source: BookSource) -> [ExploreCategory] {
        let open = openCategories(of: source)
        guard open.contains(category) else { return open }
        return [category] + open.filter { $0 != category }
    }

    /// Fetches one page and records whether the category opened.
    ///
    /// Only the first page is judged: a later page failing can be a timeout or
    /// the end of the list, and hiding a tab that just showed books would be
    /// wrong.
    private func fetchExplore(
        category: ExploreCategory,
        source: BookSource,
        page: Int
    ) async -> Result<[SearchResult], Error> {
        do {
            let results = try await engine.explore(category: category, page: page, source: source)
            if page == 1 { recordExploreSuccess(category: category, source: source) }
            return .success(results)
        } catch {
            if Task.isCancelled || error is CancellationError { return .failure(error) }
            if page == 1 { recordExploreFailure(category: category, source: source, error: error) }
            return .failure(error)
        }
    }

    /// Clears the marks on a category and on its source.
    ///
    /// A page that returns books proves both, so a site that came back is
    /// offered again without the reader having to reset anything.
    private func recordExploreSuccess(category: ExploreCategory, source: BookSource) {
        let key = source.id.uuidString
        unavailableExploreSourceIDs.remove(key)
        guard var failed = unavailableExploreCategories[key] else { return }
        failed.remove(category.name)
        if failed.isEmpty {
            unavailableExploreCategories[key] = nil
        } else {
            unavailableExploreCategories[key] = failed
        }
    }

    private func recordExploreFailure(category: ExploreCategory, source: BookSource, error: Error) {
        recordExploreFailure(
            category: category,
            source: source,
            wholeSource: ExploreFailure.failsWholeSource(error)
        )
    }

    private func recordExploreFailure(
        category: ExploreCategory,
        source: BookSource,
        wholeSource: Bool
    ) {
        let key = source.id.uuidString
        if wholeSource {
            unavailableExploreCategories[key] = Set(source.openableExploreCategories.map(\.name))
            unavailableExploreSourceIDs.insert(key)
        } else {
            unavailableExploreCategories[key, default: []].insert(category.name)
            if openCategories(of: source).isEmpty {
                unavailableExploreSourceIDs.insert(key)
            }
        }
    }

    // MARK: - Explore probe

    /// Progress of "open every discover page once", for the picker's footer.
    enum ExploreProbeState: Equatable {
        case idle
        case running(done: Int, total: Int, working: Int)
        case finished(working: Int, total: Int)

        var isRunning: Bool {
            if case .running = self { return true }
            return false
        }
    }

    @Published private(set) var exploreProbe: ExploreProbeState = .idle
    private var probeTask: Task<Void, Never>?

    /// How many sources are checked at once.
    ///
    /// Each source walks its own tabs in turn, so this only decides how many
    /// sites are being talked to at the same time; six spreads the load and
    /// still finishes a few hundred sources in a couple of minutes.
    private static let probeConcurrency = 6

    /// Opens every discover page and keeps whatever answers.
    ///
    /// Imported collections are mostly dead, and finding the live ones by
    /// tapping each source in turn is hopeless. This walks the visible list in
    /// the background, records the verdicts and leaves a short list of sources
    /// that actually returned books.
    func probeExploreSources() {
        guard probeTask == nil else { return }
        let queue = explorableSources
        guard !queue.isEmpty else {
            exploreProbe = .finished(working: 0, total: 0)
            return
        }
        probeCoordinator.reset()
        exploreProbe = .running(done: 0, total: queue.count, working: 0)
        probeTask = Task { [weak self] in
            await self?.runExploreProbe(queue)
            self?.probeTask = nil
        }
    }

    func cancelExploreProbe() {
        probeTask?.cancel()
    }

    /// One source's verdict, as produced by the request tasks.
    private struct ProbeOutcome: Sendable {
        let source: BookSource
        let workingCategory: ExploreCategory?
        let failures: [ExploreCategory]
        /// The first failure that condemns the whole source, if any.
        let sourceError: Error?

        var isWorking: Bool { workingCategory != nil }
    }

    private func runExploreProbe(_ queue: [BookSource]) async {
        let total = queue.count
        var done = 0
        var working = 0

        // A dead host is known within seconds; the reader's own timeout is far
        // too long to spend on a hundred of them.
        var quick = settings.network
        quick.timeout = min(quick.timeout, 6)
        let probeClient = HTTPClient(settings: quick)
        let coordinator = probeCoordinator
        let categories = Dictionary(
            uniqueKeysWithValues: queue.map { ($0.id, openCategories(of: $0)) }
        )

        await withTaskGroup(of: ProbeOutcome.self) { group in
            var next = 0
            func enqueue(_ source: BookSource) {
                let tabs = categories[source.id] ?? []
                group.addTask {
                    let verdict = await Self.probeSource(
                        source,
                        categories: tabs,
                        client: probeClient,
                        coordinator: coordinator
                    )
                    return ProbeOutcome(
                        source: source,
                        workingCategory: verdict.working,
                        failures: verdict.failures,
                        sourceError: verdict.sourceError
                    )
                }
            }

            for _ in 0..<min(Self.probeConcurrency, total) {
                enqueue(queue[next])
                next += 1
            }

            for await outcome in group {
                guard !Task.isCancelled else { break }
                done += 1
                applyProbeOutcome(outcome)
                if outcome.isWorking { working += 1 }
                exploreProbe = .running(done: done, total: total, working: working)

                if next < total {
                    enqueue(queue[next])
                    next += 1
                }
                if Task.isCancelled { break }
            }
            group.cancelAll()
        }

        // The source on screen may have lost every tab it had.
        if let id = exploreSourceID, let source = sources.first(where: { $0.id == id }) {
            exploreCategories = openCategories(of: source)
            if let shown = exploreCategory, !exploreCategories.contains(shown) {
                exploreCategory = exploreCategories.first
            }
        }
        exploreProbe = Task.isCancelled
            ? .finished(working: working, total: done)
            : .finished(working: working, total: total)
    }

    /// Walks one source's tabs until one answers.
    ///
    /// Checking only the first tab was what hid sources with one stale link;
    /// checking all of them on a dead host is what made the run slow. So the
    /// tabs are tried in order and the walk stops at the first page that comes
    /// back with books — or as soon as the source is clearly broken.
    private nonisolated static func probe(
        _ source: BookSource,
        categories: [ExploreCategory],
        client: HTTPClient,
        coordinator: ExploreProbeCoordinator
    ) async -> ProbeOutcome {
        let verdict = await probeSource(
            source,
            categories: categories,
            client: client,
            coordinator: coordinator
        )
        return ProbeOutcome(
            source: source,
            workingCategory: verdict.working,
            failures: verdict.failures,
            sourceError: verdict.sourceError
        )
    }

    /// The check one source gets, shared by the discover-page run and the
    /// source list's "only keep the ones that work" button.
    ///
    /// It leaves no record of its own: the caller decides what a verdict means
    /// (the discover page records failures, the source list just keeps the
    /// survivors).
    nonisolated static func probeSource(
        _ source: BookSource,
        categories: [ExploreCategory],
        client: HTTPClient,
        coordinator: ExploreProbeCoordinator
    ) async -> (working: ExploreCategory?, failures: [ExploreCategory], sourceError: Error?) {
        guard let host = URL(string: source.baseURL)?.host else {
            return (nil, categories, nil)
        }
        if coordinator.isDead(host: host) {
            return (nil, categories, nil)
        }

        let engine = SourceEngine(client: client)
        var failures: [ExploreCategory] = []

        for category in categories {
            if Task.isCancelled { break }
            if coordinator.shouldSkip(source: source.id) { break }
            do {
                _ = try await engine.explore(category: category, page: 1, source: source)
                // A tab that returns books proves both the tab and the source,
                // so the failures on the way here are not worth keeping.
                return (category, [], nil)
            } catch {
                failures.append(category)
                coordinator.recordFailure(source: source.id)
                if ExploreFailure.failsWholeSource(error) {
                    return (nil, categories, error)
                }
                // Only the first host-level failure is conclusive: a site that
                // cannot be resolved at all is gone, while one bad section is
                // not.
                if let http = error as? HTTPError, case .transport = http {
                    coordinator.markDead(host: host)
                    return (nil, categories, error)
                }
            }
        }
        return (nil, failures, nil)
    }

    /// Records a finished source on the main actor.
    private func applyProbeOutcome(_ outcome: ProbeOutcome) {
        let key = outcome.source.id.uuidString
        if let working = outcome.workingCategory {
            unavailableExploreSourceIDs.remove(key)
            unavailableExploreCategories[key] = nil
            // Keeps what the check learned for the picker's row count without
            // marking anything: the source is offered as a whole.
            probeWorkingCategory[outcome.source.id] = working
            return
        }
        probeWorkingCategory[outcome.source.id] = nil
        if outcome.sourceError != nil {
            unavailableExploreCategories[key] = Set(outcome.source.openableExploreCategories.map(\.name))
        } else {
            unavailableExploreCategories[key] = Set(outcome.failures.map(\.name))
        }
        if openCategories(of: outcome.source).isEmpty {
            unavailableExploreSourceIDs.insert(key)
        }
    }

    /// Which tab worked for a source during the last check.
    @Published private(set) var probeWorkingCategory: [UUID: ExploreCategory] = [:]

    /// Opens a source at the tab the last check found working.
    func startExploreAtProbedCategory(source: BookSource) async {
        await startExplore(source: source)
        guard let working = probeWorkingCategory[source.id],
              exploreCategories.contains(working),
              exploreCategories.first != working else { return }
        await loadExplore(category: working, source: source, page: 1)
    }

    /// Appends the next page of the category already on screen.
    func loadMoreExplore(category: ExploreCategory, source: BookSource) async {
        guard case .loaded(let existing, let page, true) = exploreState else { return }
        do {
            let next = try await engine.explore(category: category, page: page + 1, source: source)
            if next.isEmpty {
                exploreState = .loaded(existing, page: page, more: false)
            } else {
                exploreState = .loaded(existing + next, page: page + 1, more: true)
            }
        } catch {
            // Keep what is on screen: losing a loaded page because the next one
            // failed is worse than simply not having more.
            exploreState = .loaded(existing, page: page, more: false)
        }
    }

    /// Exact title first, then titles containing the query, then the rest.
    static func rankResults(_ results: [SearchResult], for query: String) -> [SearchResult] {
        results.sorted { lhs, rhs in
            let lhsExact = lhs.name == query ? 0 : (lhs.name.contains(query) ? 1 : 2)
            let rhsExact = rhs.name == query ? 0 : (rhs.name.contains(query) ? 1 : 2)
            if lhsExact != rhsExact { return lhsExact < rhsExact }
            return lhs.name < rhs.name
        }
    }

    // MARK: - Shelf

    func bookOnShelf(for result: SearchResult) -> Book? {
        books.first { $0.sourceID == result.sourceID && $0.detailURL == result.detailURL }
    }

    /// Everything needed to decide whether a search result is worth keeping.
    ///
    /// Reading the detail page and the TOC is the only way to answer the two
    /// questions a search result cannot: how long the book is and whether the
    /// chapters actually load. Nothing here touches the shelf or the disk, so
    /// browsing results does not leave empty books behind.
    struct BookPreview {
        var result: SearchResult
        var book: Book
        var chapters: [Chapter]
        /// True when the detail page failed but the search row still had enough
        /// to show; the page then reads as a degraded preview instead of an error.
        var isPartial: Bool
        var error: String?
    }

    func preview(for result: SearchResult) async -> BookPreview {
        guard let source = sources.first(where: { $0.id == result.sourceID }) else {
            return BookPreview(
                result: result,
                book: Self.placeholderBook(from: result),
                chapters: [],
                isPartial: true,
                error: "找不到对应的书源"
            )
        }
        if source.isBuiltIn {
            return BookPreview(
                result: result,
                book: BuiltinContent.sampleBook,
                chapters: BuiltinContent.sampleChapters,
                isPartial: false,
                error: nil
            )
        }

        var book = Self.placeholderBook(from: result)
        var detailError: String?
        do {
            book = try await engine.fetchBookDetail(result, source: source)
        } catch {
            // The search row already carries name/author/cover, which is enough
            // for the preview header, so a failed detail page degrades to a
            // partial preview instead of an error screen. The TOC below may
            // still work, because many sites serve it on the detail URL anyway.
            detailError = error.localizedDescription
        }

        do {
            let chapters = try await engine.fetchChapters(book: book, source: source)
            return BookPreview(
                result: result,
                book: book,
                chapters: chapters,
                isPartial: detailError != nil,
                error: detailError
            )
        } catch {
            return BookPreview(
                result: result,
                book: book,
                chapters: [],
                isPartial: true,
                error: detailError ?? error.localizedDescription
            )
        }
    }

    /// A `Book` built only from what the search result knew, used when the
    /// detail page is unreachable or before the network answers.
    private static func placeholderBook(from result: SearchResult) -> Book {
        Book(
            sourceID: result.sourceID,
            sourceName: result.sourceName,
            detailURL: result.detailURL,
            name: result.name,
            author: result.author,
            intro: result.intro,
            kind: result.kind,
            coverURL: result.coverURL,
            lastChapterTitle: result.lastChapterTitle,
            updateTime: result.updateTime
        )
    }

    func addToShelf(_ result: SearchResult, preview: BookPreview? = nil) async throws -> Book {
        if let existing = bookOnShelf(for: result) { return existing }
        guard let source = sources.first(where: { $0.id == result.sourceID }) else {
            throw SourceError.notFound("找不到对应的书源")
        }

        var book: Book
        var chapters: [Chapter] = []

        if source.isBuiltIn {
            book = BuiltinContent.sampleBook
            chapters = BuiltinContent.sampleChapters
        } else if let preview, !preview.chapters.isEmpty {
            // The preview screen already paid for these two requests; repeating
            // them here made "加入书架" sit on a spinner for seconds after the
            // user had just read the same data.
            book = preview.book
            chapters = preview.chapters
        } else {
            book = try await engine.fetchBookDetail(result, source: source)
            chapters = try await engine.fetchChapters(book: book, source: source)
        }

        if let existing = books.first(where: { $0.sourceID == book.sourceID && $0.detailURL == book.detailURL }) {
            return existing
        }

        for index in bookDeletions.indices where bookDeletions[index].matches(book, sources: sources) {
            if !bookDeletions[index].readdedIDs.contains(book.id) { bookDeletions[index].readdedIDs.append(book.id) }
        }
        let deletionSnapshot = bookDeletions
        books.append(book)
        let snapshot = books
        let snapshotRevision = ProcessInfo.processInfo.systemUptime
        let chapterSnapshot = chapters
        let bookID = book.id
        let shouldCacheAll = settings.cache.autoCacheOnAdd && !book.detailURL.hasPrefix("local://")
        Task {
            guard await store.saveBookDeletions(deletionSnapshot) else { return }
            await store.saveBooks(snapshot, revision: snapshotRevision)
            await store.saveChapters(chapterSnapshot, bookID: bookID)
        }
        if shouldCacheAll {
            // Off the main path: adding to the shelf must stay instant.
            Task { await self.cacheWholeBookInBackground(book: book, chapters: chapters) }
        }
        return book
    }

    /// Caches every chapter of a freshly added book when the user asked for it.
    ///
    /// Locking the screen would otherwise suspend the app and freeze the
    /// downloads mid-book. `CacheBackgroundKeeper` holds a background task
    /// assertion for as long as the system allows (a few minutes), so a walk
    /// with the phone pocketed keeps filling the cache; after the window
    /// closes the loop stops cleanly and the next app open resumes from where
    /// it stopped, because every iteration skips chapters already on disk.
    private func cacheWholeBookInBackground(book: Book, chapters: [Chapter]) async {
        let cached = await store.cachedChapterURLs(bookID: book.id)
        let cachedIndices = Set(chapters.enumerated().filter { cached.contains($0.element.url) }.map { $0.offset })
        let plan = CachePlanner.missingForWholeBook(chapterCount: chapters.count, alreadyCached: cachedIndices)
        guard !plan.isEmpty else { return }

        #if canImport(UIKit)
        let keeper = CacheBackgroundKeeper.shared
        keeper.begin(reason: "whole-book-cache")
        defer { keeper.end() }
        #endif

        var done = 0
        var failed = 0
        for index in plan {
            if Task.isCancelled { break }
            #if canImport(UIKit)
            // The assertion's expiry callback ended it; keep looping but stop
            // starting new downloads — the app is about to be suspended and
            // an in-flight request would be killed mid-body anyway.
            if !keeper.isHolding { break }
            #endif
            if await cacheChapter(book: book, chapter: chapters[index]) {
                done += 1
            } else {
                failed += 1
            }
        }
        // Cleaning what was just downloaded runs inside the same background
        // window: a chapter cached but not cleaned still forces the speech
        // path into a synchronous whole-chapter AI pass on arrival, which is
        // the "switching chapters takes forever" wait. Same resume semantics
        // as the downloads — a window that closed early continues next open.
        var cleaned = 0
        if settings.aiAutoClean, settings.ai.isUsable {
            for index in plan {
                if Task.isCancelled { break }
                #if canImport(UIKit)
                if !keeper.isHolding { break }
                #endif
                guard let content = await store.loadContent(bookID: book.id, chapterURL: chapters[index].url),
                      !content.cleaned else { continue }
                if await autoCleanAndSave(content, bookID: book.id) != nil {
                    cleaned += 1
                }
            }
        }
        let stoppedEarly = done + failed < plan.count || cleaned > 0 && cleaned < plan.count
        showBanner(
            failed == 0 && settings.aiAutoClean && settings.ai.isUsable
                ? (stoppedEarly
                    ? "「\(book.name)」已缓存 \(done) 章、已清理 \(cleaned) 章（后台时间用完，下次打开续传）"
                    : "「\(book.name)」全本缓存完成（\(done) 章，已 AI 清理 \(cleaned) 章）")
                : (failed == 0
                    ? "「\(book.name)」全本缓存完成（\(done) 章）"
                    : "「\(book.name)」缓存完成，\(failed) 章失败"),
            isError: failed > 0
        )
    }

    func removeFromShelf(_ book: Book, synchronize: Bool = false) {
        if synchronize {
            bookDeletions = BookDeletion.merge(bookDeletions, [BookDeletion(book: book, sources: sources)])
        }
        let deletions = bookDeletions
        pendingProgressAdvances[book.id] = nil
        persistPendingSyncProgress()
        if preferredSyncJumpBookID == book.id { preferredSyncJumpBookID = nil }
        books.removeAll { $0.id == book.id }
        let snapshot = books
        let snapshotRevision = ProcessInfo.processInfo.systemUptime
        Task {
            guard await store.saveBookDeletions(deletions), await store.saveBooks(snapshot, revision: snapshotRevision) else { return }
            await store.clearChapterCache(bookID: book.id)
        }
    }

    func updateProgress(bookID: UUID, chapterIndex: Int, chapterTitle: String, characterOffset: Int = 0) {
        guard let index = books.firstIndex(where: { $0.id == bookID }) else { return }
        let progress = ReadingProgress(
            chapterIndex: chapterIndex,
            characterOffset: characterOffset,
            chapterTitle: chapterTitle,
            updatedAt: Date()
        )
        if let advance = pendingProgressAdvances[bookID],
           books[index].sourceID != advance.remoteBook.sourceID {
            pendingProgressAdvances[bookID] = nil
            persistPendingSyncProgress()
        }
        if var advance = pendingProgressAdvances[bookID] {
            advance.localProgress = progress
            if advance.remoteBook.progress.isAhead(of: progress) {
                // Keep the synced position intact until the user chooses. Page
                // restoration and TTS callbacks must not erase the proposal.
                pendingProgressAdvances[bookID] = advance
                persistPendingSyncProgress()
                return
            }
            pendingProgressAdvances[bookID] = nil
            persistPendingSyncProgress()
            if preferredSyncJumpBookID == bookID { preferredSyncJumpBookID = nil }
        }
        books[index].progress = progress
        books[index].lastReadAt = Date()
        let snapshot = books
        let snapshotRevision = ProcessInfo.processInfo.systemUptime
        Task { await store.saveBooks(snapshot, revision: snapshotRevision) }
    }

    // MARK: - Reading

    func chapters(for book: Book, forceReload: Bool = false) async throws -> [Chapter] {
        if !forceReload, let cached = await store.loadChapters(bookID: book.id), !cached.isEmpty {
            return cached
        }
        guard let source = sources.first(where: { $0.id == book.sourceID }) else {
            throw SourceError.notFound("书源已被删除，无法加载目录")
        }
        let chapters: [Chapter]
        if source.isBuiltIn {
            chapters = BuiltinContent.sampleChapters
        } else {
            chapters = try await engine.fetchChapters(book: book, source: source)
        }
        await store.saveChapters(chapters, bookID: book.id)
        return chapters
    }

    /// Fetches one chapter body.
    ///
    /// `cache: false` is what a trial read passes: the book is not on the shelf,
    /// so writing the body to disk would leave a chapter file for a book the
    /// library does not know about, and nothing would ever expire it.
    func chapterContent(book: Book, chapter: Chapter, cache: Bool = true) async throws -> ChapterContent {
        if cache, let cached = await store.loadContent(bookID: book.id, chapterURL: chapter.url) {
            // Older builds cached whatever the site returned, including
            // "内容正在获取中，稍候重试" paywall stubs. Drop those instead of
            // showing them as prose.
            if !TextProcessing.isPlaceholderContent(cached.text, chapterTitle: chapter.title) {
                return cached
            }
            await store.deleteContent(bookID: book.id, chapterURL: chapter.url)
        }
        let key = "\(book.id)|\(book.sourceID)|\(chapter.url)|\(cache)"
        let store = self.store
        return try await chapterRequests.value(key: key) { [weak self] in
            guard let self else { throw CancellationError() }
            if cache, let cached = await store.loadContent(bookID: book.id, chapterURL: chapter.url) { return cached }
            let revision = await store.contentRevision(bookID: book.id, chapterURL: chapter.url)
            let content = try await self.downloadChapterContent(book: book, chapter: chapter)
            try Task.checkCancellation()
            if cache, !(await store.saveContent(content, bookID: book.id, ifRevision: revision)) {
                if let latest = await store.loadContent(bookID: book.id, chapterURL: chapter.url) { return latest }
                if await store.contentRevision(bookID: book.id, chapterURL: chapter.url) != revision { throw CancellationError() }
            }
            return content
        }
    }

    private func downloadChapterContent(book: Book, chapter: Chapter) async throws -> ChapterContent {
        let content: ChapterContent
        if chapter.url.hasPrefix("local://") {
            let index = chapter.index
            guard let text = BuiltinContent.content(forChapterAt: index) else {
                throw SourceError.emptyContent("示例章节不存在")
            }
            content = ChapterContent(chapterURL: chapter.url, text: TextProcessing.cleanupChapterText(text))
        } else {
            guard let source = sources.first(where: { $0.id == book.sourceID }) else {
                throw SourceError.notFound("书源已被删除")
            }
            content = try await engine.fetchContent(book: book, chapter: chapter, source: source)
        }
        return content
    }

    /// Fetches one chapter's text — the single source of truth for what both
    /// silent reading and speech see.
    ///
    /// The cache decides the variant: a cleaned copy on disk is returned as
    /// is, and a cached original is returned uncleaned. Nothing here ever runs
    /// a model inline; `synchronous` only exists for callers that must have a
    /// cleaned copy and can afford to wait, and the reader no longer passes
    /// `true` — cleaning happens ahead of the reader (`cleanAhead`) or after a
    /// whole-book cache, so reading and listening always show the same text
    /// and a page turn or chapter switch never waits on an AI call.
    ///
    /// Only when the text is fetched fresh *and* the caller is the speech
    /// path waiting for it is it cleaned immediately, so the ads never get
    /// read aloud during that first listen.
    func chapterContentPrepared(
        book: Book,
        chapter: Chapter,
        cache: Bool = true,
        synchronous: Bool = false
    ) async throws -> ChapterContent {
        let content = try await chapterContent(book: book, chapter: chapter, cache: cache)
        guard synchronous,
              shouldAutoClean(content, chapter: chapter),
              settings.aiAutoClean, settings.ai.isUsable else {
            return content
        }
        return await autoClean(content, bookID: book.id) ?? content
    }

    /// Downloads and cleans the next few chapters while the reader is here.
    ///
    /// This is what makes the option feel free: the cost is paid during the
    /// minutes spent on the current chapter, not at the page turn. It runs one
    /// chapter at a time, in reading order, and stops as soon as the caller
    /// cancels it (the reader left the book or skipped ahead).
    ///
    /// `onChapterCached` fires after each chapter's body is on disk, cleaned or
    /// not, so the reader can update its cache count.
    func cleanAhead(
        book: Book,
        chapters: [Chapter],
        from index: Int,
        ahead: Int,
        onChapterCached: (@MainActor (Int) -> Void)? = nil
    ) async {
        guard settings.aiAutoClean, settings.ai.isUsable, ahead > 0 else { return }
        guard let source = sources.first(where: { $0.id == book.sourceID }) else { return }

        // Work out what still needs doing. The cached URL set comes from one
        // directory scan; only chapters inside the window are opened.
        let cachedURLs = await store.cachedChapterURLs(bookID: book.id)
        let window = Array((index + 1)..<min(index + 1 + ahead, chapters.count))
        var alreadyCleaned: Set<Int> = []
        for chapterIndex in window where cachedURLs.contains(chapters[chapterIndex].url) {
            if let cached = await store.loadContent(bookID: book.id, chapterURL: chapters[chapterIndex].url),
               cached.cleaned {
                alreadyCleaned.insert(chapterIndex)
            }
        }
        let targets = AutoCleanup.cleanAheadIndices(
            currentIndex: index,
            chapterCount: chapters.count,
            ahead: ahead,
            alreadyCleaned: alreadyCleaned,
            failed: []
        )

        for chapterIndex in targets where chapters.indices.contains(chapterIndex) {
            if Task.isCancelled { return }
            let chapter = chapters[chapterIndex]
            guard !chapter.url.hasPrefix("local://") else { continue }
            do {
                let raw = try await chapterContent(book: book, chapter: chapter)
                await MainActor.run { onChapterCached?(chapterIndex) }
                if Task.isCancelled { return }
                _ = await autoCleanAndSave(raw, bookID: book.id)
            } catch {
                // One unreachable chapter must not stop the rest of the queue.
                continue
            }
        }
    }

    private func shouldAutoClean(_ content: ChapterContent, chapter: Chapter) -> Bool {
        // Local sample chapters are ours, not scraped: nothing to strip, and an
        // API call there would only spend quota.
        guard !chapter.url.hasPrefix("local://") else { return false }
        return AutoCleanup.shouldRun(
            content: content,
            enabled: settings.aiAutoClean && settings.ai.isUsable,
            chapterTitle: chapter.title
        )
    }

    /// Cleans a whole chapter: ads, site notices and trailers anywhere in it.
    ///
    /// The chapter is split into paragraph-aligned chunks (see
    /// `AutoCleanup.chunks(for:limit:)`) and the chunks are sent **concurrently**.
    /// A chapter that fits in one request is sent as one — splitting it would
    /// only pay for the system prompt twice. The split exists for long chapters
    /// where a single reply would exceed `maxTokens` and lose its ending.
    ///
    /// Returns nil when there was nothing to change. A failure keeps the
    /// original and reports nothing here: it is normal for one chapter of a
    /// prefetch to miss while offline, and a banner per chapter would bury the
    /// one that matters.
    private func autoClean(_ content: ChapterContent, bookID: UUID) async -> ChapterContent? {
        let limit = AutoCleanup.effectiveChunkLength(
            chunkSize: settings.ai.chunkSize,
            maxTokens: settings.ai.maxTokens
        )
        let chunks = AutoCleanup.chunks(for: content.text, limit: limit)
        guard !chunks.isEmpty else { return nil }
        let system = AIPrompt.systemPrompt(for: .stripAds)
        let client = AIClient(configuration: settings.ai, priority: .background)
        do {
            // Indexed results: the reply order must be the chapter order, not
            // the order in which the requests happened to finish.
            var replies = [String?](repeating: nil, count: chunks.count)
            try await withThrowingTaskGroup(of: (Int, String).self) { group in
                for (index, chunk) in chunks.enumerated() {
                    group.addTask {
                        (index, try await client.chat(system: system, user: chunk))
                    }
                }
                for try await (index, reply) in group {
                    replies[index] = try AIResponseValidation.validated(reply, original: chunks[index], task: .stripAds)
                }
            }
            let cleaned = replies.compactMap { $0 }
            let text = AutoCleanup.reassemble(chunks: chunks, cleaned: cleaned)
            let finalText = TextProcessing.cleanupChapterText(text)
            guard !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                cleanupStatus[bookID] = "AI 未返回可用正文，保留原文"
                return nil
            }
            cleanupStatus[bookID] = finalText == content.text ? "未发现需要移除的内容" : "已完成去广告"
            return ChapterContent(
                chapterURL: content.chapterURL,
                text: finalText,
                cleaned: true,
                originalText: content.originalText ?? content.text
            )
        } catch {
            cleanupStatus[bookID] = error is CancellationError ? "已取消，保留原文" : "去广告失败，保留原文：\(error.localizedDescription)"
            return nil
        }
    }

    /// Cleans a chapter and writes the cleaned copy back to the cache.
    ///
    /// The whole-book sweep calls this after downloading: AI cleanup is what
    /// the speech path otherwise has to do synchronously on arrival, so a
    /// cleaned cache is what makes switching chapters while listening instant.
    /// Returns the cleaned content, or nil when the pass changed nothing or
    /// failed — the cached original stays either way.
    func autoCleanAndSave(_ content: ChapterContent, bookID: UUID) async -> ChapterContent? {
        let revision = await store.contentRevision(bookID: bookID, chapterURL: content.chapterURL)
        guard let current = await store.loadContent(bookID: bookID, chapterURL: content.chapterURL),
              current.text == content.text, current.cleaned == content.cleaned, current.originalText == content.originalText else {
            cleanupStatus[bookID] = "正文已更新，跳过过期整理任务"
            return nil
        }
        guard let cleaned = await autoClean(content, bookID: bookID), !Task.isCancelled else { return nil }
        guard await store.saveContent(cleaned, bookID: bookID, ifRevision: revision) else {
            cleanupStatus[bookID] = "正文已更新，放弃过期整理结果"
            return nil
        }
        return cleaned
    }

    func aiClean(
        _ content: ChapterContent,
        task: AIPrompt.ChapterTask,
        format: AIPrompt.OutputFormat = .paragraphs,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> ChapterContent {
        guard settings.ai.isUsable else { throw AIError.notConfigured }
        let client = AIClient(configuration: settings.ai)
        let cleaned = try await client.cleanChapter(
            content.text,
            instruction: task,
            customInstruction: settings.ai.customInstruction,
            format: format,
            progress: progress
        )
        let result = ChapterContent(
            chapterURL: content.chapterURL,
            text: TextProcessing.cleanupChapterText(cleaned),
            cleaned: true,
            // Keep the downloaded text so a cleanup can be undone without a
            // network round trip.
            originalText: content.originalText ?? content.text
        )
        return result
    }

    /// Fetches one chapter and writes it to disk without touching the reader
    /// state. Returns false when the chapter could not be cached (offline,
    /// paywall, deleted source), so callers can count failures.
    @discardableResult
    func cacheChapter(book: Book, chapter: Chapter) async -> Bool {
        if await store.loadContent(bookID: book.id, chapterURL: chapter.url) != nil {
            return true
        }
        if chapter.url.hasPrefix("local://") {
            return false
        }
        guard let source = sources.first(where: { $0.id == book.sourceID }) else { return false }
        do {
            let content = try await engine.fetchContent(book: book, chapter: chapter, source: source)
            await store.saveContent(content, bookID: book.id)
            return true
        } catch {
            return false
        }
    }

    func persistContent(_ content: ChapterContent, for book: Book) {
        let bookID = book.id
        Task { await store.saveContent(content, bookID: bookID) }
    }

    func summarizeIntro(_ book: Book) async -> String? {
        guard settings.ai.isUsable, !book.intro.isEmpty else { return nil }
        let client = AIClient(configuration: settings.ai)
        let system = "你是一个图书简介整理助手。把用户给的小说简介整理成 3-5 句通顺的中文，去掉广告和网址，不要剧透结局，不要添加原文没有的信息。只输出整理后的简介。"
        return try? await client.chat(system: system, user: book.intro)
    }

    // MARK: - Switching sources

    /// Searches every other enabled source for the same book, so a chapter that
    /// the current site refuses to serve can be read somewhere else.
    func alternatives(for book: Book) async -> [SearchResult] {
        let candidates = sources.filter {
            $0.enabled && $0.type == .text && $0.canSearch && $0.id != book.sourceID && !$0.isBuiltIn
        }
        return await searchMatches(keyword: book.name, authorHint: book.author, in: candidates)
    }

    /// Searches `candidates` and ranks the hits by how likely they are the same
    /// book.
    ///
    /// See `SourceMatcher`: author is only a tie-breaker, because mirrors
    /// routinely mislabel it.
    func searchMatches(keyword: String, authorHint: String, in candidates: [BookSource]) async -> [SearchResult] {
        let query = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, !candidates.isEmpty else { return [] }

        var collected: [SearchResult] = []
        await withTaskGroup(of: [SearchResult].self) { group in
            for source in candidates {
                let engine = self.engine
                group.addTask {
                    (try? await engine.search(keyword: query, source: source)) ?? []
                }
            }
            for await results in group {
                collected.append(contentsOf: results)
            }
        }

        return SourceMatcher.rank(collected, wantedTitle: query, wantedAuthor: authorHint)
    }

    /// Checks that `result` can really serve the chapter the reader is on.
    ///
    /// A search hit is not enough: paywalled mirrors (bqg6 and friends) show up
    /// in results and in the table of contents, then answer with
    /// "内容正在获取中，稍候重试" instead of prose. Switching there just moves
    /// the problem, so probe the body before offering the source.
    func canReadChapter(_ result: SearchResult, of book: Book, chapterTitle: String?) async -> Bool {
        guard let source = sources.first(where: { $0.id == result.sourceID }) else { return false }
        do {
            let detail = try await engine.fetchBookDetail(result, source: source)
            let chapters = try await engine.fetchChapters(book: detail, source: source)
            guard !chapters.isEmpty else { return false }
            let target: Chapter
            if let chapterTitle, let matched = chapters.first(where: { $0.title == chapterTitle }) {
                target = matched
            } else {
                let index = min(max(book.progress.chapterIndex, 0), chapters.count - 1)
                target = chapters[index]
            }
            // Probe only. Caching it would leave an orphan file: `switchSource`
            // clears the cache anyway, and if the user backs out the URL belongs
            // to a site this book is not on.
            _ = try await engine.fetchContent(book: detail, chapter: target, source: source)
            return true
        } catch {
            return false
        }
    }

    /// Re-points a shelf book at another source while keeping its identity, so
    /// reading progress, bookmarks and the shelf entry survive.
    @discardableResult
    func switchSource(of book: Book, to result: SearchResult) async throws -> Book {
        guard let source = sources.first(where: { $0.id == result.sourceID }) else {
            throw SourceError.notFound("找不到对应的书源")
        }
        let detail = try await engine.fetchBookDetail(result, source: source)
        let chapters = try await engine.fetchChapters(book: detail, source: source)
        guard !chapters.isEmpty else {
            throw SourceError.notFound("新书源没有返回目录")
        }

        guard let index = books.firstIndex(where: { $0.id == book.id }) else {
            throw SourceError.notFound("书籍不在书架中")
        }
        var updated = books[index]
        let oldProgress = updated.progress
        updated.sourceID = detail.sourceID
        updated.sourceName = detail.sourceName
        updated.detailURL = detail.detailURL
        updated.tocURL = detail.tocURL
        updated.name = detail.name.isEmpty ? updated.name : detail.name
        updated.author = detail.author.isEmpty ? updated.author : detail.author
        updated.intro = detail.intro.isEmpty ? updated.intro : detail.intro
        updated.coverURL = detail.coverURL ?? updated.coverURL
        updated.lastChapterTitle = chapters.last?.title ?? updated.lastChapterTitle

        // Try to keep the reader on the same chapter by matching its title.
        let matched = chapters.first { $0.title == oldProgress.chapterTitle }
        let newIndex = matched?.index ?? min(max(oldProgress.chapterIndex, 0), chapters.count - 1)
        updated.progress = ReadingProgress(
            chapterIndex: newIndex,
            characterOffset: 0,
            chapterTitle: chapters[newIndex].title,
            updatedAt: Date()
        )

        books[index] = updated
        let snapshot = books
        let snapshotRevision = ProcessInfo.processInfo.systemUptime
        await store.saveBooks(snapshot, revision: snapshotRevision)
        // Cached bodies are keyed by the old site's chapter URLs; leaving them
        // behind wastes space and confuses anything that matches by URL.
        await store.clearChapterCache(bookID: updated.id)
        await store.saveChapters(chapters, bookID: updated.id)
        return updated
    }

    // MARK: - Banner

    func showBanner(_ text: String, isError: Bool) {
        banner = (text, isError)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            if self.banner?.text == text { self.banner = nil }
        }
    }
}
#endif

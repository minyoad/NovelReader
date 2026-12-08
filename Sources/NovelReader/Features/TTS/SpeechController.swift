#if canImport(AVFoundation) && canImport(SwiftUI)
import AVFoundation
import Foundation
import os
import NovelKit

/// Reads a chapter aloud.
///
/// Three engines share this one façade so the reader never has to care which is
/// active:
///
///  * `system` — `AVSpeechSynthesizer`, offline and instant.
///  * `edge` — Microsoft's read-aloud service, natural voices, free.
///  * `openAICompatible` — any `/audio/speech` server, including a local one.
///
/// The remote engines synthesize whole groups of sentences per request and keep
/// the resulting MP3 on disk, so pausing, jumping back or reopening a chapter
/// costs nothing. Highlighting still advances sentence by sentence: the service
/// reports timings per sentence, and when it does not the durations are
/// estimated by character count.
@MainActor
final class SpeechController: NSObject, ObservableObject {
    /// Playback diagnostics. Shows in Console.app filtered by the `tts`
    /// subsystem: every interruption, cancellation and failure leaves a line
    /// here, so "reading stopped a few times" can be answered after the fact.
    static let log = Logger(subsystem: "com.yang.NovelReader", category: "tts")
    @Published private(set) var isSpeaking = false
    @Published private(set) var isPaused = false
    @Published private(set) var currentIndex = 0
    @Published private(set) var sentences: [String] = []
    /// True while a remote utterance is being fetched, so the reader can show a
    /// spinner instead of a play button that appears to do nothing.
    @Published private(set) var isPreparing = false
    /// Set when a remote engine fails, so the reader can explain why the voice
    /// did not start instead of silently doing nothing.
    @Published private(set) var lastError: String?

    /// Called whenever a new sentence starts.
    var onSentenceChange: ((Int) -> Void)?
    /// Called when the queue is exhausted.
    var onFinished: (() -> Void)?
    /// Called when a remote engine could not produce audio.
    var onError: ((String) -> Void)?
    /// Called when the system asks to move between chapters — headphone
    /// buttons, Control Center, CarPlay. Bubbled up to the reader because only
    /// it knows the table of contents.
    var onNextChapterRequest: (() -> Void)?
    var onPreviousChapterRequest: (() -> Void)?

    /// Supplies the sentences of the chapter that follows the current one, or
    /// `nil` when there is none.
    ///
    /// Only the reader knows the table of contents, so the controller asks for
    /// this instead of guessing. Used to synthesize the next chapter's opening
    /// chunk before the current one ends: without it every chapter boundary
    /// started with a silent network round trip.
    var nextChapterSentences: (() -> [String]?)?

    /// Called when the first chunk of the *next* chapter has been synthesized
    /// ahead of time. The reader uses it to drop the background grace as soon
    /// as one of the two look-aheads succeeded.
    var onNextChapterReady: (() -> Void)?

    private let synthesizer = AVSpeechSynthesizer()
    private var settings = TTSSettings()
    private var didConfigureSession = false

    /// Lock Screen / Control Center / headset integration.
    let nowPlaying = NowPlayingCenter()
    /// Set by the reader so the system UI can show what is being read.
    private var trackInfo = NowPlayingCenter.Track.empty
    /// Turns the sentence list into the position and duration the system
    /// progress bar needs. Rebuilt with the queue, so it always matches
    /// `sentences`.
    private var timeline = SpeechTimeline(sentences: [])

    // MARK: Remote playback

    private var store: LibraryStore?
    private var chunks: [SpeechChunk] = []
    private var currentChunkIndex = 0
    private var audioPlayer: AVAudioPlayer?
    /// Plays a chunk whose audio is still arriving. Mutually exclusive with
    /// `audioPlayer`: a chunk either came from the disk cache (complete, so
    /// `AVAudioPlayer` is fastest) or from the network (partial, so it needs
    /// `AVPlayer` reading a growing file).
    private var streamingPlayer: StreamingAudioPlayer?
    /// The growing copy of the chunk being streamed, kept so it can be written
    /// to the speech cache once complete.
    private var streamingAudio = Data()
    private var progressTimer: Timer?
    private var loadTask: Task<Void, Never>?
    private var prefetchTasks: [Int: Task<Void, Never>] = [:]
    private var prefetchNextChapterTask: Task<Void, Never>?
    private var currentChunkBoundaries: [EdgeSentenceBoundary] = []
    /// A speed/pitch change made while a chunk was playing, held until the
    /// next chunk starts so the current one is not interrupted mid-sentence.
    private var pendingTuningSettings: TTSSettings?
    /// The sentence playback actually started from inside the current chunk.
    ///
    /// A chunk is synthesized from its own first sentence, so starting at
    /// sentence 80 of a chunk that begins at 75 plays audio whose timeline
    /// still starts at 75. The progress timer read that timeline and reported
    /// sentence 75 the moment playback began, dragging the index — and with it
    /// the page — backwards. Progress may never report an earlier sentence
    /// than the one the user pressed read on.
    private var chunkStartSentence = 0
    /// Keeps the app alive across the silent gap while the next chunk or
    /// chapter is still being fetched with the screen locked.
    private let grace = BackgroundGrace()
    /// Holds the chunk fetched ahead of the one playing.
    ///
    /// Needed even with the disk cache off: otherwise "prefetch" would fetch
    /// audio, throw it away and fetch it again when the chunk starts, which is
    /// worse than not prefetching at all. Only the next chunk is kept, so this
    /// never grows past one utterance.
    /// Audio fetched ahead of the chunk playing, keyed by cache key.
    ///
    /// Needed even with the disk cache off: otherwise "prefetch" would fetch
    /// audio, throw it away and fetch it again when the chunk starts, which is
    /// worse than not prefetching at all.
    ///
    /// A dictionary rather than a single slot, because one chunk ahead is not
    /// enough once the opening chunk is short: an 80-character first chunk is
    /// roughly fifteen seconds of audio, and a 300-character one after it can
    /// take longer than that to synthesize. Without a second one ready, the
    /// reader would start quickly and then stall at the first boundary.
    ///
    /// Bounded to `prefetchDepth` entries; the ones furthest ahead are dropped
    /// first, since they are the least likely to be reached.
    private var prefetched: [String: (audio: Data, boundaries: [EdgeSentenceBoundary])] = [:]

    /// How many chunks beyond the current one to keep synthesized.
    private static let prefetchDepth = 3
    /// The next chapter's opening chunk, synthesized while the current chapter
    /// is still playing. Held separately from `prefetched` because it belongs
    /// to a different chapter's chunk list and must not be matched by index.
    private var prefetchedNextChapter: (key: String, audio: Data, boundaries: [EdgeSentenceBoundary])?
    /// Memoised sentence-end offsets for the current chapter text; invalidated
    /// whenever the text changes (chapter switch, AI cleanup).
    private var offsetsCache: (text: String, offsets: [Int])?

    override init() {
        super.init()
        synthesizer.delegate = self
        nowPlaying.onTogglePlayPause = { [weak self] in self?.toggle() }
        nowPlaying.onPlay = { [weak self] in self?.resumeOrPlay() }
        nowPlaying.onPause = { [weak self] in self?.pause() }
        nowPlaying.onNextChapter = { [weak self] in self?.onNextChapterRequest?() }
        nowPlaying.onPreviousChapter = { [weak self] in self?.onPreviousChapterRequest?() }
        nowPlaying.onNextSentence = { [weak self] in self?.next(resuming: false) }
        nowPlaying.onPreviousSentence = { [weak self] in self?.previous(resuming: false) }
        nowPlaying.onSeek = { [weak self] seconds in self?.seek(to: seconds) }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
    }

    var currentSentence: String? {
        guard sentences.indices.contains(currentIndex) else { return nil }
        return sentences[currentIndex]
    }

    var hasContent: Bool { !sentences.isEmpty }

    /// Whether the bar should be visible: audio is playing, paused, or being
    /// fetched. Without the preparing case, pressing play on a remote engine
    /// would hide the controls for the second before audio arrives.
    var isActive: Bool { isSpeaking || isPaused || isPreparing }

    /// Whether the sentence highlight should be drawn.
    ///
    /// Requires an active session, not merely a loaded queue: `stop()` keeps
    /// `sentences` around so the reader can resume, and the highlight lingering
    /// on a chapter nobody is reading looks like the app is still talking.
    var showsHighlight: Bool { isActive && hasContent }

    /// True while audio is actually coming out, as opposed to paused or still
    /// being fetched. Drives the play/pause icon.
    var isPlaying: Bool { isSpeaking && !isPaused }

    var engine: TTSEngine { settings.engine }

    /// Gives the controller access to the audio cache.
    func attach(store: LibraryStore) {
        self.store = store
    }

    func configure(_ settings: TTSSettings) {
        // Changing engine, voice or speed mid-sentence would otherwise leave the
        // old audio playing while the UI claims the new one. Restarting from the
        // current sentence is what the reader expects, and it also rebuilds the
        // chunk table (which is engine specific: the system engine has none).
        let changed = settings.engine != self.settings.engine
            || (settings.engine != .system && settings.remote != self.settings.remote)
            || settings.rate != self.settings.rate
            || settings.pitch != self.settings.pitch
            || settings.voiceIdentifier != self.settings.voiceIdentifier
        guard changed else {
            self.settings = settings
            return
        }

        // A speed or pitch tweak is a tuning knob, not a command to stop: a
        // remote chunk can take seconds to synthesize, and killing the one
        // already playing to re-synthesize it at the new speed leaves the
        // listener staring at a spinner. Let the current chunk finish and pick
        // the new settings up from the next one. Anything else — engine, voice,
        // server — genuinely changes the audio source and does have to restart.
        let onlyTuning = settings.engine == self.settings.engine
            && settings.remote == self.settings.remote
            && settings.voiceIdentifier == self.settings.voiceIdentifier
        // Either player counts: streaming engines use `streamingPlayer`, the
        // buffered ones `audioPlayer`, and a tuning change must not interrupt
        // whichever is currently making sound.
        let playerIsPlaying = audioPlayer?.isPlaying == true || streamingPlayer?.isPlaying == true
        if onlyTuning, isSpeaking, playerIsPlaying {
            self.settings = settings
            // Drop ahead-of-time work made for the old speed; the next chunk
            // and the next chapter will be re-planned from the new settings.
            prefetchTasks.values.forEach { $0.cancel() }
            prefetchTasks.removeAll()
            prefetched.removeAll()
            prefetchNextChapterTask?.cancel()
            prefetchNextChapterTask = nil
            prefetchedNextChapter = nil
            pendingTuningSettings = settings
            return
        }

        let wasPlaying = isActive
        stop(keepingSession: wasPlaying)
        self.settings = settings
        rebuildChunks()
        guard wasPlaying else { return }
        play()
    }

    /// Replaces the queue. When `autoPlay` is true reading starts immediately.
    ///
    /// The audio session stays alive whenever a queue is loaded, not just while
    /// audio is playing. That is how a paused player is expected to behave — the
    /// Lock Screen card and its buttons remain available — and a chapter change
    /// made from the background must not drop the session even for a moment, or
    /// iOS suspends the app before the next chapter's audio has been fetched.
    func load(sentences newSentences: [String], startAt index: Int = 0, autoPlay: Bool = true) {
        stop(keepingSession: !newSentences.isEmpty)
        sentences = newSentences
        offsetsCache = nil
        currentIndex = min(max(index, 0), max(newSentences.count - 1, 0))
        rebuildChunks()
        // Drop a look-ahead that does not belong to this chapter. It survives
        // `stop` so a real hand-over keeps its synthesized opening, and this is
        // what stops it from lingering after a jump to an unrelated chapter.
        if let cached = prefetchedNextChapter, dropStaleLookahead(cached) {
            prefetchedNextChapter = nil
        }
        rebuildTimeline()
        // Publish the new chapter's opening position right away: the previous
        // chapter's progress would otherwise sit on the Lock Screen until the
        // first audio of this one has been fetched.
        publishNowPlaying()
        guard !newSentences.isEmpty else { return }
        guard autoPlay else {
            // Loaded but silent: report "paused" so the reader keeps showing its
            // controls and the system keeps the chapter as a paused track the
            // user can resume, rather than pretending nothing is loaded.
            isPaused = true
            publishNowPlaying()
            return
        }
        play()
    }

    /// Names what is being read in the system UI.
    ///
    /// The card shows the book on the title line and, once playback starts, the
    /// sentence on the second line. The author is carried but yields that line
    /// to the sentence — see `NowPlayingCenter.push()`. The sentence arrives
    /// separately through `setSubtitle` because it changes every few seconds.
    func describe(bookTitle: String, author: String, artworkURL: String?) {
        trackInfo = NowPlayingCenter.Track(
            title: bookTitle,
            artist: author,
            // Unused by the system card; kept empty rather than overloaded
            // with the chapter title, which nothing would display.
            album: "",
            artworkURL: artworkURL
        )
        // Registering here too, not only in `play()`: a chapter can be loaded
        // paused, and the card should still be visible and controllable.
        nowPlaying.activate()
        nowPlaying.setTrack(trackInfo)
        publishNowPlaying()
    }

    func play() {
        guard sentences.indices.contains(currentIndex) else { return }
        lastError = nil
        // Session first: iOS only treats an app as the Now Playing source once
        // its session is an active, non-mixable playback session. Publishing
        // before that is silently dropped.
        activateSession()
        nowPlaying.activate()

        if settings.engine == .system {
            playSystem()
        } else {
            playRemote()
        }
        publishNowPlaying()
    }

    /// Play button semantics from the system: resume when there is a paused
    /// queue, start from the current sentence otherwise.
    private func resumeOrPlay() {
        // A fetch already in flight is not something to restart: doing so would
        // cancel the request and begin the same download again.
        guard !isPreparing else { return }
        if !isPlaying { play() }
    }

    func pause() {
        switch settings.engine {
        case .system:
            guard synthesizer.isSpeaking else { return }
            synthesizer.pauseSpeaking(at: .immediate)
        case .edge, .openAICompatible, .azure, .doubao, .cosyVoice, .fishAudio:
            if isPreparing {
                // Still waiting on the network: there is nothing to pause, so
                // cancel the fetch instead of leaving a spinner that never
                // resolves into audio.
                loadTask?.cancel()
                loadTask = nil
                isPreparing = false
            } else if let player = audioPlayer, player.isPlaying {
                player.pause()
            } else if let player = streamingPlayer, player.isPlaying {
                player.pause()
            } else {
                return
            }
            progressTimer?.invalidate()
            progressTimer = nil
        }
        isPaused = true
        isSpeaking = false
        grace.end()
        publishNowPlaying()
    }

    func toggle() {
        // `isSpeaking` covers the paused state too, so the test has to be
        // "audio is coming out right now": a paused reader has to resume, and a
        // playing one has to pause. `isPreparing` pauses the pending fetch.
        if isSpeaking || isPreparing { pause() } else { play() }
    }

    /// Stops playback.
    ///
    /// `keepingSession` exists for chapter changes: the audio session has to
    /// stay active across the gap while the next chapter is fetched, otherwise
    /// iOS suspends the app in the background and the fetch never completes —
    /// which is exactly when hands-free listening matters.
    func stop(keepingSession: Bool = false) {
        synthesizer.stopSpeaking(at: .immediate)
        loadTask?.cancel()
        loadTask = nil
        prefetchTasks.values.forEach { $0.cancel() }
        prefetchTasks.removeAll()
        // The look-ahead for the next chapter outlives a chapter switch — that
        // is the whole point of it, and cancelling here would throw away the
        // synthesis exactly when it is about to be used. It is dropped only
        // when reading stops for good, below.
        if !keepingSession {
            prefetchNextChapterTask?.cancel()
            prefetchNextChapterTask = nil
            prefetchedNextChapter = nil
        }
        audioPlayer?.stop()
        audioPlayer = nil
        stopStreamingPlayer()
        progressTimer?.invalidate()
        progressTimer = nil
        isSpeaking = false
        isPaused = false
        isPreparing = false
        prefetched.removeAll()
        pendingTuningSettings = nil
        // The system UI is cleared only when reading ends for good; a chapter
        // switch keeps it up and the pending play() refreshes the progress.
        if !keepingSession {
            grace.end()
            nowPlaying.deactivate()
            deactivateSession()
        }
    }

    func next(resuming: Bool = true) {
        guard currentIndex + 1 < sentences.count else {
            // While paused there is no audio to finish, and ending the queue
            // would auto-advance to the next chapter — which must not start
            // talking just because a skip button was pressed.
            if isPaused { return }
            finishQueue()
            return
        }
        step(to: currentIndex + 1, resuming: resuming)
    }

    func previous(resuming: Bool = true) {
        step(to: max(currentIndex - 1, 0), resuming: resuming)
    }

    func jump(to index: Int, resuming: Bool = true) {
        step(to: index, resuming: resuming)
    }

    /// Moves to a sentence, optionally keeping a paused reader paused.
    ///
    /// `resuming` is false for the Lock Screen controls, where a skip or a
    /// scrub is a position change rather than a command to start talking; the
    /// in-app buttons keep their old behaviour of continuing playback.
    private func step(to index: Int, resuming: Bool) {
        guard sentences.indices.contains(index) else { return }
        if isPaused && !resuming {
            park(at: index)
        } else {
            currentIndex = index
            restartCurrent()
        }
    }

    /// Moves to a sentence without producing audio, leaving the queue paused.
    private func park(at index: Int) {
        synthesizer.stopSpeaking(at: .immediate)
        loadTask?.cancel()
        loadTask = nil
        prefetchTasks.values.forEach { $0.cancel() }
        prefetchTasks.removeAll()
        prefetchNextChapterTask?.cancel()
        prefetchNextChapterTask = nil
        audioPlayer?.stop()
        audioPlayer = nil
        stopStreamingPlayer()
        progressTimer?.invalidate()
        progressTimer = nil
        currentIndex = index
        isPaused = true
        isSpeaking = false
        isPreparing = false
        // The session is deliberately kept: a paused reader still has to answer
        // the Lock Screen, and an app whose session went away gets suspended
        // and stops receiving those commands.
        onSentenceChange?(index)
        publishNowPlaying()
    }

    /// Turns a position from the Lock Screen scrubber into a sentence.
    ///
    /// The chapter has no single duration — it is synthesized in chunks — so
    /// the total comes from `SpeechTimeline`. That keeps the scrubber
    /// proportional to the text, which is what it is used for: jumping to a
    /// rough place, then letting the reader adjust by sentence.
    private func seek(to seconds: Double) {
        guard !sentences.isEmpty else { return }
        jump(to: timeline.sentenceIndex(atSeconds: seconds, rate: settings.rate), resuming: false)
    }

    /// Pushes the current state to the Lock Screen.
    ///
    /// Skipped while no chapter has been named yet: an empty title would show up
    /// as a blank Now Playing card, which looks like a bug.
    private func publishNowPlaying() {
        guard !trackInfo.title.isEmpty else { return }
        // The sentence takes the second line only while it is being read: on
        // the Lock Screen that line is the "now playing" detail, and a stale
        // one after stopping would describe something no longer happening. When
        // it is empty the line falls back to the author.
        nowPlaying.setSubtitle(isActive ? (currentSentence ?? "") : "")
        nowPlaying.update(
            elapsed: timeline.elapsed(before: currentIndex, atRate: settings.rate),
            duration: timeline.duration(atRate: settings.rate),
            isPlaying: isPlaying
        )
    }

    /// Jump to the sentence that best matches an offset inside the chapter text.
    /// Sentence to start from when reading the page that begins at `offset`.
    ///
    /// Finds the first sentence that *starts at or after* `offset` — the page's
    /// opening line — rather than the last one that ends before it. Sentences
    /// are split off the text with whitespace trimmed, so summing their lengths
    /// drifts from the original offsets; that drift is what made playback start
    /// a sentence or two into the page instead of at its top.
    ///
    /// A sentence straddling the page break used to win here, because it
    /// "contains" the page top. Its start lies on the *previous* page, and the
    /// follow-along turned to wherever the sentence begins — so pressing read
    /// on a page that opened mid-paragraph jumped back a page. Starting on the
    /// first sentence that begins on the visible page keeps the page still.
    ///
    /// `sentences` is passed in rather than read from the instance: the caller
    /// has just split the text and the controller may still be holding the
    /// previous chapter's list.
    func sentenceIndex(forCharactersBefore offset: Int, in text: String, sentences: [String]) -> Int {
        guard offset > 0 else { return 0 }
        let target = text.index(text.startIndex, offsetBy: min(offset, text.count))

        var cursor = text.startIndex
        var straddling: Int?
        for (index, sentence) in sentences.enumerated() {
            // Locate the sentence in the original text, searching forward from
            // the previous match so repeated lines do not all resolve to the
            // first occurrence.
            guard let range = text.range(of: sentence, range: cursor..<text.endIndex) else { continue }
            cursor = range.upperBound
            if range.lowerBound >= target { return index }
            // Only reached when no sentence starts before the page top, so the
            // first one ending past it is the last hope.
            if straddling == nil, range.upperBound > target { straddling = index }
        }
        // The page holds nothing but the tail of a sentence that began on the
        // previous one: read it rather than skip the visible text.
        if let straddling { return straddling }
        // The offset is past the last sentence: start at the final one rather
        // than silently reading nothing.
        return max(sentences.count - 1, 0)
    }

    /// Raw-chapter character offset of the *start* of a sentence.
    ///
    /// The caller works in raw-text coordinates (that is what pages and saved
    /// progress use), but sentences were located in `body` — the one text the
    /// layout was built from. The conversion happens here, using the same
    /// `PaginatedText` the reader paginated with, so the two never disagree.
    func characterOffset(ofSentence index: Int, in text: String) -> Int {
        guard sentences.indices.contains(index) else { return 0 }
        let paginated = PaginatedText(rawText: text)
        let bodyOffset = sentenceBodyOffsets(in: paginated)[index]
        return paginated.originalOffset(forBody: bodyOffset)
    }

    /// Character offset of the *start* of every sentence, in `body`
    /// coordinates, computed in one forward pass.
    ///
    /// Searching per call was both O(n²) and wrong for repeated sentences: a
    /// chapter full of "他说。" would map every occurrence to the first one, so
    /// the saved reading position jumped backwards. Walking forward from the
    /// previous match keeps the offsets monotonic and does the work once.
    ///
    /// The start, not the end: this drives which page to turn to while reading
    /// aloud. Using the sentence's last character put the position at the tail
    /// of the sentence, which for a sentence straddling a page break lands on
    /// the *next* page — the view jumped forward the moment playback began.
    private func sentenceBodyOffsets(in paginated: PaginatedText) -> [Int] {
        let body = paginated.body
        if let cache = offsetsCache, cache.text == body { return cache.offsets }

        var offsets: [Int] = []
        offsets.reserveCapacity(sentences.count)
        var cursor = body.startIndex
        for sentence in sentences {
            if let range = body.range(of: sentence, range: cursor..<body.endIndex) {
                offsets.append(body.distance(from: body.startIndex, to: range.lowerBound))
                cursor = range.upperBound
            } else {
                // The text no longer contains this sentence verbatim (AI
                // cleanup, for instance). Keep the position monotonic instead
                // of snapping back to the top.
                offsets.append(offsets.last ?? 0)
            }
        }
        offsetsCache = (body, offsets)
        return offsets
    }

    // MARK: - Chunking

    private func rebuildChunks() {
        guard settings.engine != .system else {
            chunks = []
            return
        }
        chunks = SpeechChunker.sentenceChunks(sentences)
    }

    /// Rebuilds the mapping used for the system progress bar.
    private func rebuildTimeline() {
        timeline = SpeechTimeline(sentences: sentences)
    }

    private func chunkIndex(containing sentence: Int) -> Int? {
        chunks.firstIndex { sentence >= $0.sentenceStart && sentence < $0.sentenceStart + $0.sentenceCount }
    }

    /// Everything that changes the produced audio belongs in the key, so
    /// switching voice or speed never replays the previous recording.
    private func cacheKey(for chunk: SpeechChunk) -> String {
        SpeechCacheKey.key(
            text: chunk.text,
            engine: settings.engine,
            voice: voiceDescriptor,
            rate: settings.rate,
            pitch: settings.pitch
        )
    }

    private var voiceDescriptor: String {
        switch settings.engine {
        case .system:
            return settings.voiceIdentifier ?? "system-default"
        case .edge:
            return settings.remote.edgeVoice
        case .azure, .doubao, .cosyVoice, .fishAudio:
            return settings.providerVoiceIdentity
        case .openAICompatible:
            // Two servers with the same voice name do not sound alike, so the
            // endpoint and model are part of the identity.
            return [
                settings.remote.baseURL,
                settings.remote.model,
                settings.remote.voice,
            ].joined(separator: "@")
        }
    }

    // MARK: - Remote playback

    private func playRemote() {
        if let player = audioPlayer, isPaused {
            // The session may have been deactivated by an interruption or a
            // route change, in which case the player is silent until it is
            // reactivated.
            activateSession()
            player.play()
            isPaused = false
            isSpeaking = true
            startProgressTimer()
            return
        }
        if let player = streamingPlayer, isPaused {
            // Resuming a streamed chunk: the download finished while paused or
            // is still running, but the player already holds what it needs.
            activateSession()
            player.play()
            isPaused = false
            isSpeaking = true
            startProgressTimer()
            publishNowPlaying()
            return
        }
        guard let index = chunkIndex(containing: currentIndex) else { return }
        startChunk(at: index, fromSentence: currentIndex)
    }

    /// Fetches a chunk, retrying until it succeeds or the reader gives up.
    ///
    /// Originally this gave up after three attempts. That was wrong for the
    /// way this engine is actually used: reading aloud in a car means the
    /// network drops out for far longer than two seconds — a tunnel, a cell
    /// handover, a car park — and ending the session on a blip is the one
    /// failure a listener cannot work around without pulling over.
    ///
    /// So the rule is now: keep trying while the chapter is still wanted, and
    /// back off so that a long outage costs nothing. The delays ramp to a
    /// steady six seconds rather than growing forever, because the thing being
    /// waited for is a better signal, not a quieter server.
    ///
    /// Only two errors stop it: a rejected token and an empty body, both of
    /// which would come back the same however long it waited. Cancellation —
    /// stop, jump, next book — ends it immediately too.
    ///
    /// - Returns: the audio.
    /// - Throws: `CancellationError` when the reader stopped or moved, or one
    ///   of the permanent errors above.
    private func fetchChunkWithRetry(
        _ chunk: SpeechChunk,
        key: String,
        settings: TTSSettings,
        store: LibraryStore?,
        chunkIndex: Int
    ) async throws -> (audio: Data, boundaries: [EdgeSentenceBoundary]) {
        var attempt = 0
        var lastError: Error?
        // The whole retry story of one fetch, dumped on final failure. A
        // "gave up after 47 attempts over 4 minutes" line answers the
        // in-transit failure question ("the tunnel") that the error text
        // alone cannot.
        let startedAt = Date()
        defer {
            if attempt > 0 {
                Self.log.notice(
                    "chunk \(chunkIndex) 拉取结束: 共尝试 \(attempt) 次, 历时 \(Int(-startedAt.timeIntervalSinceNow))s, 结果 \(lastError.map { String(describing: $0) } ?? "成功"), 网络 \(Self.networkRecovery.isSatisfied ? "正常" : "不可达")"
                )
            }
        }

        while true {
            try Task.checkCancellation()
            do {
                let audio = try await Self.audio(for: chunk, key: key, settings: settings, store: store)
                if attempt > 0 {
                    // The recovery itself used to be silent: a listener in a
                    // tunnel saw silence, then audio, and the log had no
                    // record the wait-for-network loop had done its job.
                    Self.log.info("chunk \(chunkIndex) 在第 \(attempt) 次重试后成功（网络已恢复）")
                }
                return audio
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A rejected token or an empty body fails identically every
                // time; waiting will not fix either. Everything else — a reset
                // socket, a timeout, a handover — is worth waiting out.
                if SpeechRetryRules.isPermanent(error) {
                    Self.log.error("chunk \(chunkIndex) 失败且重试无用（第 \(attempt + 1) 次）: \(String(describing: error), privacy: .public)")
                    throw error
                }

                attempt += 1
                lastError = error
                let delay = SpeechRetryRules.retryDelay(afterFailure: attempt)
                Self.log.info(
                    "chunk \(chunkIndex) 第 \(attempt) 次失败，\(delay)ms 后重试: \(String(describing: error), privacy: .public)"
                )
                markWaitingForNetwork(chunkIndex: chunkIndex, attempt: attempt)

                // Wait the delay, or less if the network comes back first.
                //
                // Both exits matter: the timer covers a path that never flips
                // (a router that answers but has no uplink), the wake covers
                // the common case of a handover, where retrying on the timer
                // would leave the book silent for the rest of the delay after
                // the signal had already returned.
                //
                // Cancellation is the third exit. It is checked every quarter
                // second rather than wired into the wait, so stop and jump
                // take effect promptly without the wait owning cancellation
                // plumbing it does not need.
                try await Self.wait(
                    for: delay,
                    orUntil: Self.networkRecovery
                )
            }
        }
    }

    /// Waits `milliseconds`, waking early if the network comes back.
    ///
    /// Polls the path monitor rather than subscribing: a subscription per
    /// retry during a long outage allocates a closure per second, and a
    /// quarter-second granularity is invisible to a listener compared with the
    /// multi-second delays this is used for.
    private static func wait(for milliseconds: Int, orUntil monitor: NetworkRecoveryMonitor) async throws {
        let deadline = Date().addingTimeInterval(Double(milliseconds) / 1000)
        let wasSatisfied = monitor.isSatisfied
        // A path that was already down when the wait began is waiting for a
        // change; one that was up has nothing to wake for.
        while Date() < deadline {
            try Task.checkCancellation()
            if !wasSatisfied, monitor.isSatisfied {
                return
            }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    /// The shared path monitor. One per process is enough; Network framework
    /// multiplexes subscribers cheaply, but a new `NWPathMonitor` per retry
    /// would still mean a new socket per retry during a long outage.
    static let networkRecovery: NetworkRecoveryMonitor = {
        let monitor = NetworkRecoveryMonitor()
        monitor.start()
        return monitor
    }()

    /// How long to wait after the `attempt`-th consecutive failure.
    ///
    /// The numbers live in `SpeechRetryRules` so they can be tested without
    /// AVFoundation; this is here to keep the call site short.

    /// Tells the UI the fetch is still going, without resetting the spinner.
    /// Kept separate from `startChunk` so the reader's play button shows the
    /// same preparing state across a whole outage instead of flickering
    /// between spinner and idle every few seconds.
    ///
    /// Deliberately silent: an alert per retry would interrupt a driver every
    /// few seconds to say what the spinner already says. `lastError` is left
    /// for `fail()` — the one case the reader has to act on.
    private func markWaitingForNetwork(chunkIndex: Int, attempt: Int) {
        isPreparing = true
        grace.begin(reason: "network-retry-\(chunkIndex)-\(attempt)")
    }

    private func startChunk(at index: Int, fromSentence sentence: Int) {
        // A speed/pitch tweak made while audio was playing was deferred so the
        // current chunk could finish; this is the next chunk, so apply it now.
        if let pending = pendingTuningSettings {
            pendingTuningSettings = nil
            settings = pending
        }
        guard chunks.indices.contains(index) else {
            finishQueue()
            return
        }
        loadTask?.cancel()
        audioPlayer?.stop()
        audioPlayer = nil
        stopStreamingPlayer()
        progressTimer?.invalidate()
        progressTimer = nil

        currentChunkIndex = index
        currentChunkBoundaries = []
        chunkStartSentence = sentence
        isPreparing = true
        isSpeaking = false
        isPaused = false
        onSentenceChange?(sentence)

        let chunk = chunks[index]
        let settings = self.settings
        let key = cacheKey(for: chunk)
        let store = self.store

        // A prefetched chunk starts instantly; play it without a second trip
        // through the network or the disk cache.
        if let cached = prefetched[key] {
            prefetched[key] = nil
            beginPlayback(audio: cached.audio, boundaries: cached.boundaries, chunkIndex: index, fromSentence: sentence)
            return
        }

        // A new chapter's first chunk can already be synthesized if the reader
        // handed over at a boundary we prepared for. Check it before asking the
        // network again.
        if index == 0, let cached = prefetchedNextChapter, cached.key == key {
            prefetchedNextChapter = nil
            beginPlayback(audio: cached.audio, boundaries: cached.boundaries, chunkIndex: index, fromSentence: sentence)
            return
        }

        // Nothing cached: ask whether the engine can start sending before it
        // has finished. If it can, playback begins on the first piece instead
        // of after the last one.
        let streaming = Self.streamingEngine(settings: settings)
        loadTask = Task { [weak self] in
            do {
                if let streaming {
                    try await self?.streamChunk(
                        chunk, key: key, settings: settings, store: store,
                        chunkIndex: index, fromSentence: sentence, streaming: streaming
                    )
                    return
                }
                let audio = try await self?.fetchChunkWithRetry(
                    chunk, key: key, settings: settings, store: store, chunkIndex: index
                )
                guard !Task.isCancelled else { return }
                self?.beginPlayback(
                    audio: audio?.audio ?? Data(),
                    boundaries: audio?.boundaries ?? [],
                    chunkIndex: index,
                    fromSentence: sentence
                )
            } catch is CancellationError {
                SpeechController.log.info("chunk \(index) 拉取被取消（用户停止/跳转）")
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                SpeechController.log.error("chunk \(index) 拉取失败（已重试）: \(String(describing: error), privacy: .public)")
                self.fail(error)
            }
        }
    }

    /// Which engines can start playback before the whole chunk has arrived.
    ///
    /// The disk cache always wins when it has the chunk: a complete file plays
    /// instantly and costs nothing to fetch.
    nonisolated static func streamingEngine(settings: TTSSettings) -> String? {
        ProviderSpeechClient.streamingContainerIfAny(settings)
    }

    /// Downloads a chunk while playing it.
    ///
    /// The first piece of audio starts the player immediately; the rest are
    /// appended to the same temporary file. Once the download finishes the
    /// complete audio is written to the speech cache under the same key a
    /// non-streaming fetch would use, so replaying the chapter later is instant
    /// exactly as before.
    private func streamChunk(
        _ chunk: SpeechChunk,
        key: String,
        settings: TTSSettings,
        store: LibraryStore?,
        chunkIndex index: Int,
        fromSentence sentence: Int,
        streaming container: String
    ) async throws {
        // The disk cache comes first, always, and before anything is opened.
        // A complete file loads into `AVAudioPlayer` instantly and costs no
        // request at all, which is strictly better than streaming one that is
        // already saved. Checking it here rather than only on the non-streaming
        // path is what keeps "a chapter you have listened to starts at once"
        // true after streaming was introduced: without it every replay went
        // back to the network and the cache only grew.
        if settings.cacheEnabled, let store, let cached = await store.loadSpeech(key: key) {
            guard !Task.isCancelled else { return }
            await store.touchSpeech(key: key)
            let cachedBoundaries = await store.loadSpeechBoundaries(key: key)
            beginPlayback(
                audio: cached, boundaries: cachedBoundaries,
                chunkIndex: index, fromSentence: sentence
            )
            Self.log.debug("chunk \(index) 命中朗读缓存")
            return
        }

        guard let player = try? StreamingAudioPlayer(containerHint: container) else {
            // No player (unexpected): fall back to the whole-file path rather
            // than failing.
            let audio = try await fetchChunkWithRetry(
                chunk, key: key, settings: settings, store: store, chunkIndex: index
            )
            guard !Task.isCancelled else { return }
            beginPlayback(audio: audio.audio, boundaries: audio.boundaries, chunkIndex: index, fromSentence: sentence)
            return
        }

        streamingPlayer = player
        streamingAudio = Data()
        var started = false
        var boundaries: [EdgeSentenceBoundary] = []

        player.onFinish = { [weak self] in
            Task { @MainActor in
                guard let self, self.streamingPlayer === player else { return }
                player.cleanup()
                self.streamingPlayer = nil
                self.progressTimer?.invalidate()
                self.progressTimer = nil
                self.advanceRemote()
            }
        }
        player.onFailure = { [weak self] error in
            Task { @MainActor in
                guard let self, self.streamingPlayer === player else { return }
                self.fail(error)
            }
        }

        // Started once enough audio is on disk to keep the player busy for a
        // moment. Starting on the very first bytes makes AVPlayer hit the end of
        // a file that is still being written, and it does not always recover
        // from that cleanly. ~24 KB of 48 kbps MP3 is roughly four seconds of
        // speech, so this costs far less than waiting for the whole chunk.
        var queuedBytes = 0
        let startupBytes = 24 * 1024

        func startIfNeeded(force: Bool = false) {
            guard !started else { return }
            // Nothing to play means nothing to start; `finishWriting` on an
            // empty file would only make a player that immediately fails.
            guard queuedBytes > 0 else { return }
            guard force || queuedBytes >= startupBytes else { return }
            started = true
            attachStreamingPlayback(player, chunkIndex: index, fromSentence: sentence)
        }

        do {
            var attempt = 0
            while true {
                try Task.checkCancellation()
                do {
                    if settings.engine == .edge {
                        let result = try await EdgeTTSClient().synthesize(
                            text: chunk.text,
                            voice: settings.remote.edgeVoice,
                            rate: settings.rate,
                            pitch: settings.pitch,
                            volume: settings.volume,
                            proxy: settings.proxy,
                            onAudio: { [weak self, player] piece in
                                await MainActor.run {
                                    guard let self, self.streamingPlayer === player else { return }
                                    player.append(piece)
                                    self.streamingAudio.append(piece)
                                    queuedBytes += piece.count
                                    startIfNeeded()
                                    if started { player.play() }
                                }
                            }
                        )
                        boundaries = result.boundaries
                    } else {
                        try await ProviderSpeechClient().stream(text: chunk.text, settings: settings) { [weak self, player] piece in
                            await MainActor.run {
                                guard let self, self.streamingPlayer === player else { return }
                                player.append(piece)
                                self.streamingAudio.append(piece)
                                queuedBytes += piece.count
                                startIfNeeded()
                                if started { player.play() }
                            }
                        }
                    }
                    break
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Retry exactly as the whole-file path does, so a tunnel is
                    // still waited out. Only before audio started: once the
                    // listener has heard something, a reconnect would restart
                    // the chunk from its first word and sound like a rewind.
                    if started || SpeechRetryRules.isPermanent(error) {
                        throw error
                    }
                    attempt += 1
                    let delay = SpeechRetryRules.retryDelay(afterFailure: attempt)
                    Self.log.info("chunk \(index) 流式第 \(attempt) 次失败，\(delay)ms 后重试: \(String(describing: error), privacy: .public)")
                    markWaitingForNetwork(chunkIndex: index, attempt: attempt)
                    try await Self.wait(for: delay, orUntil: Self.networkRecovery)
                }
            }
        } catch is CancellationError {
            player.stop()
            if streamingPlayer === player { streamingPlayer = nil }
            throw CancellationError()
        } catch {
            if started, !streamingAudio.isEmpty {
                Self.log.info("chunk \(index) 流式拉取中断，已有 \(self.streamingAudio.count) 字节")
            }
            player.stop()
            if streamingPlayer === player { streamingPlayer = nil }
            throw error
        }

        // A short chunk may have finished before it reached the startup buffer.
        // Start it now: everything is on disk, so there is nothing left to wait
        // for.
        startIfNeeded(force: true)
        guard started else { throw ProviderSpeechError.incomplete }
        player.finishWriting()
        currentChunkBoundaries = boundaries

        if settings.cacheEnabled, let store, !streamingAudio.isEmpty {
            let limit = Int64(settings.cacheLimitMB) * 1024 * 1024
            let audio = streamingAudio
            await store.saveSpeech(audio, key: key, limitBytes: limit)
            await store.saveSpeechBoundaries(boundaries, key: key)
        }
    }

    /// Points the controller at a streaming player that is already playing.
    private func attachStreamingPlayback(
        _ player: StreamingAudioPlayer,
        chunkIndex index: Int,
        fromSentence sentence: Int
    ) {
        guard chunks.indices.contains(index) else { return }
        activateSession()
        grace.end()
        audioPlayer = nil
        let chunk = chunks[index]
        if sentence > chunk.sentenceStart {
            let start = seekTime(forSentence: sentence, chunk: chunk, duration: player.duration)
            if start > 0 { player.seek(to: start) }
        }
        isPreparing = false
        isSpeaking = true
        isPaused = false
        startProgressTimer()
        publishNowPlaying()
        Self.log.info("chunk \(index) 流式开播（已收到 \(self.streamingAudio.count) 字节）")
    }

    private func stopStreamingPlayer() {
        streamingPlayer?.stop()
        streamingPlayer = nil
        streamingAudio = Data()
    }

    /// Fetches the audio for one chunk, from the cache when possible.
    ///
    /// `nonisolated` and free of controller state so it can run off the main
    /// actor: the network call and the disk write are the slow parts.
    nonisolated static func audio(
        for chunk: SpeechChunk,
        key: String,
        settings: TTSSettings,
        store: LibraryStore?
    ) async throws -> (audio: Data, boundaries: [EdgeSentenceBoundary]) {
        if settings.cacheEnabled, let store, let cached = await store.loadSpeech(key: key) {
            await store.touchSpeech(key: key)
            // Timings survive the round trip, so a second listen highlights
            // exactly like the first instead of falling back to an estimate.
            let boundaries = await store.loadSpeechBoundaries(key: key)
            return (cached, boundaries)
        }

        var audio: Data
        var boundaries: [EdgeSentenceBoundary] = []

        switch settings.engine {
        case .system:
            throw EdgeTTSError.noAudio
        case .edge:
            let result = try await EdgeTTSClient().synthesize(
                text: chunk.text,
                voice: settings.remote.edgeVoice,
                rate: settings.rate,
                pitch: settings.pitch,
                volume: settings.volume,
                proxy: settings.proxy
            )
            audio = result.audio
            boundaries = result.boundaries
        case .azure, .doubao, .cosyVoice, .fishAudio:
            let started = Date()
            audio = try await ProviderSpeechClient().synthesize(text: chunk.text, settings: settings)
            // Kept at debug: useful when a slow model makes start-up feel
            // broken, but too chatty for a normal listening session.
            Self.log.debug(
                "\(settings.engine.rawValue, privacy: .public) 合成 \(audio.count) B, 耗时 \(Int(-started.timeIntervalSinceNow * 1000))ms, 文本 \(chunk.text.count) 字"
            )
        case .openAICompatible:
            audio = try await OpenAISpeechClient().synthesize(
                text: chunk.text,
                settings: settings.remote,
                rate: settings.rate,
                proxy: settings.proxy
            )
        }

        if settings.cacheEnabled, let store, !audio.isEmpty {
            let limit = Int64(settings.cacheLimitMB) * 1024 * 1024
            await store.saveSpeech(audio, key: key, limitBytes: limit)
            await store.saveSpeechBoundaries(boundaries, key: key)
        }
        return (audio, boundaries)
    }

    private func beginPlayback(
        audio: Data,
        boundaries: [EdgeSentenceBoundary],
        chunkIndex index: Int,
        fromSentence sentence: Int
    ) {
        guard chunks.indices.contains(index) else { return }
        activateSession()
        grace.end()

        do {
            let player = try AVAudioPlayer(data: audio)
            player.delegate = self
            player.volume = Float(max(0, min(settings.volume, 1)))
            player.prepareToPlay()
            // The chunk was synthesized from its own first sentence, but reading
            // may have been asked to start partway in. Seek past the sentences
            // that come before, or playback would audibly rewind to the top of
            // the chunk while the page jumps back with it.
            let chunk = chunks[index]
            if sentence > chunk.sentenceStart {
                currentChunkBoundaries = boundaries
                let start = seekTime(forSentence: sentence, chunk: chunk, duration: player.duration)
                if start > 0, start < player.duration {
                    player.currentTime = start
                }
            }
            guard player.play() else { throw EdgeTTSError.noAudio }
            audioPlayer = player
            currentChunkBoundaries = boundaries
            isPreparing = false
            isSpeaking = true
            isPaused = false
            startProgressTimer()
            // Audio is now actually coming out, so publish the playing state:
            // the pre-play publish said "paused", and nothing else would correct
            // it until the first sentence change.
            publishNowPlaying()
            prefetchNextChunk(after: index)
            prefetchNextChapter(after: index)
        } catch {
            fail(error)
        }
    }

    private func startProgressTimer() {
        progressTimer?.invalidate()
        // 0.1s is well under a sentence, so the highlight never lags audibly,
        // and it is cheap enough to run for hours.
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateHighlight() }
        }
    }

    private func updateHighlight() {
        let elapsed: Double
        let duration: Double
        if let player = audioPlayer {
            guard player.isPlaying else { return }
            elapsed = player.currentTime
            duration = player.duration
        } else if let player = streamingPlayer {
            guard player.isPlaying else { return }
            elapsed = player.currentTime
            duration = player.duration
        } else {
            return
        }
        let chunk = chunks.indices.contains(currentChunkIndex) ? chunks[currentChunkIndex] : nil
        guard let chunk else { return }

        let offsetInChunk = sentenceOffset(at: elapsed, chunk: chunk, duration: duration)
        // Never report a position before the sentence playback started from:
        // the chunk's audio starts at its own first sentence, not the one the
        // reader asked for.
        let sentence = max(
            min(chunk.sentenceStart + offsetInChunk,
                chunk.sentenceStart + chunk.sentenceCount - 1),
            chunkStartSentence
        )
        guard sentence != currentIndex else { return }
        currentIndex = sentence
        onSentenceChange?(sentence)
        publishNowPlaying()
    }

    /// Where inside a chunk a given sentence begins, for seeking on "previous".
    private func seekTime(forSentence sentence: Int, chunk: SpeechChunk, duration: Double) -> Double {
        let offset = max(0, min(sentence - chunk.sentenceStart, chunk.sentenceCount - 1))
        if currentChunkBoundaries.count == chunk.sentenceCount, currentChunkBoundaries.indices.contains(offset) {
            return currentChunkBoundaries[offset].start
        }
        // No timings from the engine: split the duration by character count,
        // which is close enough for a re-read of the previous sentence.
        let texts = Array(sentences[chunk.sentenceStart..<(chunk.sentenceStart + chunk.sentenceCount)])
        let total = max(texts.reduce(0) { $0 + $1.count }, 1)
        let before = texts.prefix(offset).reduce(0) { $0 + $1.count }
        return duration * Double(before) / Double(total)
    }

    /// Which sentence of the chunk is playing at `elapsed` seconds.
    ///
    /// Uses the service's own timings when they line up one-to-one with the
    /// sentences that were sent; otherwise falls back to a character-count
    /// estimate, which is accurate enough for highlighting and works for
    /// engines that report no timings at all.
    private func sentenceOffset(at elapsed: Double, chunk: SpeechChunk, duration: Double) -> Int {
        if currentChunkBoundaries.count == chunk.sentenceCount, !currentChunkBoundaries.isEmpty {
            var result = 0
            for (index, boundary) in currentChunkBoundaries.enumerated() where boundary.start <= elapsed {
                result = index
            }
            return result
        }

        let total = max(duration, 0.01)
        let progress = max(0, min(1, elapsed / total))
        let texts = Array(sentences[chunk.sentenceStart..<(chunk.sentenceStart + chunk.sentenceCount)])
        let totalCharacters = max(texts.reduce(0) { $0 + $1.count }, 1)
        var accumulated = 0
        for (index, text) in texts.enumerated() {
            accumulated += text.count
            if Double(accumulated) / Double(totalCharacters) >= progress { return index }
        }
        return max(texts.count - 1, 0)
    }

    /// One prefetch attempt, with a couple of retries.
    ///
    /// Prefetch is only a head start: if it fails, the chunk is fetched again
    /// when it is actually needed, and that path retries indefinitely. So this
    /// gives up quietly after a few tries rather than holding a task open
    /// through a long outage — but a single dropped packet should not waste
    /// the head start either, which is what a bare `try?` did.
    private static func prefetchAudio(
        _ chunk: SpeechChunk,
        key: String,
        settings: TTSSettings,
        store: LibraryStore?
    ) async -> (audio: Data, boundaries: [EdgeSentenceBoundary])? {
        for attempt in 1...3 {
            if Task.isCancelled { return nil }
            do {
                return try await audio(for: chunk, key: key, settings: settings, store: store)
            } catch is CancellationError {
                return nil
            } catch {
                if SpeechRetryRules.isPermanent(error) { return nil }
                guard attempt < 3 else { return nil }
                try? await Task.sleep(for: .milliseconds(SpeechRetryRules.retryDelay(afterFailure: attempt)))
            }
        }
        return nil
    }

    /// Synthesizes the following chunk while the current one plays, so a
    /// chapter does not stutter between groups of sentences.
    /// Synthesizes the chunks after `index`, up to `prefetchDepth` ahead.
    ///
    /// Called when playback starts, and again after each chunk begins, so the
    /// window slides along with the reader rather than being filled once.
    private func prefetchNextChunk(after index: Int) {
        for offset in 1...Self.prefetchDepth {
            let next = index + offset
            guard chunks.indices.contains(next), prefetchTasks[next] == nil else { continue }
            startPrefetch(at: next)
        }
        // Drop anything that has fallen behind the playhead: a chunk already
        // played, or one the reader skipped past. Held audio is expensive
        // memory and this is the only place it is pruned while reading.
        prunePrefetched(before: index, within: index + Self.prefetchDepth)
    }

    private func startPrefetch(at next: Int) {
        let chunk = chunks[next]
        let key = cacheKey(for: chunk)
        let settings = self.settings
        let store = self.store

        prefetchTasks[next] = Task { [weak self] in
            defer { Task { @MainActor in self?.prefetchTasks[next] = nil } }
            guard !Task.isCancelled else { return }
            guard let result = await Self.prefetchAudio(chunk, key: key, settings: settings, store: store) else {
                return
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                // Keep it if it is still ahead of the reader and inside the
                // window. The check is on the index, not on "is this the very
                // next one": several prefetches now run at once and only some
                // of them will still be wanted.
                guard let self,
                      next > self.currentChunkIndex,
                      next <= self.currentChunkIndex + Self.prefetchDepth else { return }
                self.prefetched[key] = (audio: result.audio, boundaries: result.boundaries)
            }
        }
    }

    /// Releases prefetch results that are behind `index` or past `limit`.
    ///
    /// Keyed by cache key rather than index, so this rebuilds the set of keys
    /// still wanted and drops the rest. Called with a small window, so the cost
    /// is a handful of string hashes per chunk.
    private func prunePrefetched(before index: Int, within limit: Int) {
        guard !prefetched.isEmpty else { return }
        var keep = Set<String>()
        for i in max(0, index + 1)...max(0, min(chunks.count - 1, limit)) where chunks.indices.contains(i) {
            keep.insert(cacheKey(for: chunks[i]))
        }
        prefetched = prefetched.filter { keep.contains($0.key) }
    }

    /// Whether a held look-ahead cannot be used for the queue that was just
    /// loaded, in which case it should be released.
    private func dropStaleLookahead(_ cached: (key: String, audio: Data, boundaries: [EdgeSentenceBoundary])) -> Bool {
        guard let first = chunks.first else { return true }
        return cacheKey(for: first) != cached.key
    }

    /// Synthesizes the *next chapter's* opening chunk while the current chapter
    /// is still playing.
    ///
    /// `prefetchNextChunk` stops at the chapter's last chunk, so every chapter
    /// boundary used to start with a silent network round trip for the first
    /// utterance. Starting a few chunks early gives that request the time a
    /// chunk takes to play, which is far more than the round trip needs — so
    /// the hand-over happens with no audible gap.
    private func prefetchNextChapter(after index: Int) {
        // Not when this is already the looked-ahead-for chapter: the reader
        // supplies what follows, and asking again mid-chapter would keep
        // synthesizing two chapters ahead for no benefit.
        guard index >= chunks.count - Self.nextChapterLookaheadChunks else { return }
        guard prefetchNextChapterTask == nil else { return }
        guard settings.engine != .system else { return }
        guard let nextSentences = nextChapterSentences?(), !nextSentences.isEmpty else { return }

        let nextChunks = SpeechChunker.sentenceChunks(nextSentences)
        guard let first = nextChunks.first else { return }

        let key = cacheKey(for: first)
        let settings = self.settings
        let store = self.store

        prefetchNextChapterTask = Task { [weak self] in
            defer { Task { @MainActor in self?.prefetchNextChapterTask = nil } }
            guard !Task.isCancelled else { return }
            guard let result = await Self.prefetchAudio(first, key: key, settings: settings, store: store) else {
                return
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                self.prefetchedNextChapter = (key: key, audio: result.audio, boundaries: result.boundaries)
                self.onNextChapterReady?()
            }
        }
    }

    /// How many chunks before the end of a chapter the look-ahead starts.
    ///
    /// Four chunks rather than two: short closing lines (dialogue, single-word
    /// paragraphs) make the last chunks quick to play, and a two-chunk window
    /// can be under a minute — not much slack for a slow network plus the one
    /// retry. A bigger window only moves the same single request earlier, so
    /// the extra cost is a request that may be discarded when the reader stops.
    private static let nextChapterLookaheadChunks = 4

    private func advanceRemote() {
        let next = currentChunkIndex + 1
        guard chunks.indices.contains(next) else {
            finishQueue()
            return
        }
        startChunk(at: next, fromSentence: chunks[next].sentenceStart)
    }

    private func fail(_ error: Error) {
        // The error alone says what broke; the context says where. Together
        // they distinguish "the first fetch of a session died instantly" (a
        // configuration or account problem) from "an outage outlasted every
        // retry deep into a chapter" (the road), which need opposite fixes.
        Self.log.error(
            "TTS 失败并停止播放: \(String(describing: error), privacy: .public) — 引擎 \(self.settings.engine.rawValue, privacy: .public), chunkIndex \(self.chunkIndex(containing: self.currentIndex).map(String.init(describing:)) ?? "无"), 句子 \(self.currentIndex)/\(self.sentences.count), 网络 \(Self.networkRecovery.isSatisfied ? "正常" : "不可达")"
        )
        isSpeaking = false
        isPaused = false
        isPreparing = false
        // A streamed chunk can be mid-playback when the download under it dies.
        // Stopping it here is what makes "reading stopped" actually mean it.
        stopStreamingPlayer()
        progressTimer?.invalidate()
        progressTimer = nil
        grace.end()
        lastError = error.localizedDescription
        publishNowPlaying()
        onError?(error.localizedDescription)
    }

    // MARK: - System playback

    private func playSystem() {
        guard sentences.indices.contains(currentIndex) else { return }
        if isPaused, synthesizer.isPaused {
            synthesizer.continueSpeaking()
            isPaused = false
            isSpeaking = true
            return
        }
        activateSession()
        speakCurrentSystem()
    }

    private func restartCurrent() {
        let wasPlaying = isSpeaking || isPaused || isPreparing

        if settings.engine == .system {
            synthesizer.stopSpeaking(at: .immediate)
            isPaused = false
            guard wasPlaying else {
                onSentenceChange?(currentIndex)
                return
            }
            activateSession()
            speakCurrentSystem()
        } else {
            loadTask?.cancel()
            progressTimer?.invalidate()
            progressTimer = nil
            isPaused = false
            guard wasPlaying else {
                audioPlayer?.stop()
                audioPlayer = nil
                stopStreamingPlayer()
                onSentenceChange?(currentIndex)
                return
            }
            guard let index = chunkIndex(containing: currentIndex) else { return }
            // Inside the chunk already loaded there is no need to refetch: seek
            // instead, which keeps "next sentence" instant.
            if index == currentChunkIndex, let player = audioPlayer {
                player.currentTime = seekTime(forSentence: currentIndex, chunk: chunks[index], duration: player.duration)
                player.play()
                isSpeaking = true
                startProgressTimer()
            } else if index == currentChunkIndex, let player = streamingPlayer {
                player.seek(to: seekTime(forSentence: currentIndex, chunk: chunks[index], duration: player.duration))
                player.play()
                isSpeaking = true
                startProgressTimer()
            } else {
                startChunk(at: index, fromSentence: currentIndex)
            }
        }
    }

    private func speakCurrentSystem() {
        guard sentences.indices.contains(currentIndex) else {
            finishQueue()
            return
        }
        let utterance = AVSpeechUtterance(string: sentences[currentIndex])
        if let identifier = settings.voiceIdentifier, let voice = AVSpeechSynthesisVoice(identifier: identifier) {
            utterance.voice = voice
        } else {
            utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        }
        utterance.rate = Float(max(0.1, min(settings.rate, 1.0)))
        utterance.pitchMultiplier = Float(max(0.5, min(settings.pitch, 2.0)))
        utterance.volume = Float(max(0, min(settings.volume, 1)))

        isSpeaking = true
        isPaused = false
        grace.end()
        onSentenceChange?(currentIndex)
        publishNowPlaying()
        synthesizer.speak(utterance)
    }

    private func advanceSystem() {
        guard isSpeaking else { return }
        if currentIndex + 1 < sentences.count {
            currentIndex += 1
            speakCurrentSystem()
        } else {
            finishQueue()
        }
    }

    private func finishQueue() {
        isSpeaking = false
        isPaused = false
        isPreparing = false
        progressTimer?.invalidate()
        progressTimer = nil
        grace.end()
        publishNowPlaying()
        onFinished?()
    }

    // MARK: - Audio session

    /// Configures a **non-mixable** long-form playback session.
    ///
    /// The options matter more than they look: `.duckOthers` implies
    /// `.mixWithOthers`, and a mixing session is never promoted to the system's
    /// Now Playing source. That single option was why the Lock Screen and the
    /// Now Playing widget stayed empty while audio played fine — the info
    /// dictionary was published, but the system had no reason to show it.
    private func activateSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            // `.longFormAudio` is what tells the system this is a podcast-like
            // session rather than a sound effect: it is what earns the Lock
            // Screen card and the remote command routing. It is also the default
            // policy, but asking for it explicitly costs nothing.
            try session.setCategory(
                .playback,
                mode: .spokenAudio,
                policy: .longFormAudio,
                options: []
            )
        } catch {
            // The policy overload can be rejected on some configurations; the
            // category itself is what matters, so retry without it rather than
            // silently ending up in the default, mixable session — that is
            // exactly what keeps the Now Playing card away.
            try? session.setCategory(.playback, mode: .spokenAudio, options: [])
        }
        do {
            try session.setActive(true)
            didConfigureSession = true
        } catch {
            // Reading still works without a properly configured session; it just
            // may not continue in the background.
            didConfigureSession = false
        }
    }

    private func deactivateSession() {
        guard didConfigureSession else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        didConfigureSession = false
    }

    /// Winds down after the last sentence without tearing down Now Playing.
    ///
    /// The session is deliberately left active. Media apps keep theirs for a
    /// paused player, and deactivating it is what makes the Lock Screen card
    /// vanish even though the info was published — the exact symptom of "audio
    /// stopped and the widget went blank". Only the background allowance is
    /// returned, since nothing more is being fetched.
    func releaseSessionWhenIdle() {
        grace.end()
    }

    /// Holds the app awake while the next chapter is fetched with the screen
    /// locked.
    ///
    /// Audio keeps a background app alive only while something is playing, and
    /// a chapter boundary is a silent gap: the download, the sentence split and
    /// the first chunk's synthesis can easily outlast the few seconds iOS
    /// waits before suspending. Called by the reader, released as soon as audio
    /// starts or playback stops.
    func beginBackgroundFetch() {
        grace.begin(reason: "继续朗读")
    }

    // MARK: - Audio interruptions

    /// Pauses for a phone call or another app taking the session, and resumes
    /// afterwards only if the system says it is appropriate.
    ///
    /// Resuming unconditionally would start talking over whatever interrupted
    /// it — a call in particular — so the interruption options are respected.
    @objc private func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }

        switch type {
        case .began:
            Self.log.info("音频会话被打断（来电/其他 App 抢占），暂停朗读")
            guard isActive else { return }
            // `isActive`, not `isPlaying`. A remote engine spends real time
            // between chunks with `isPreparing` set and nothing coming out of
            // the speaker; judging "was it playing" by sound alone recorded
            // "no" for that whole window, and an interruption landing there
            // left the reader paused for good once the call ended.
            wasPlayingBeforeInterruption = isActive
            pause()
        case .ended:
            let options = AVAudioSession.InterruptionOptions(
                rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            )
            Self.log.info("打断结束 shouldResume=\(options.contains(.shouldResume))")
            guard wasPlayingBeforeInterruption, options.contains(.shouldResume), isPaused else { return }
            wasPlayingBeforeInterruption = false
            play()
        @unknown default:
            break
        }
    }

    /// Pausing when the headphones are unplugged.
    ///
    /// Without this a chapter keeps reading out loud through the phone speaker,
    /// which is the worst possible outcome of taking an earbud out.
    @objc private func handleRouteChange(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
        guard reason == .oldDeviceUnavailable, isActive else { return }
        Self.log.info("音频输出设备断开（拔出耳机），暂停朗读")
        pause()
    }

    /// Remembers whether audio was actually coming out, so an interrupted pause
    /// does not turn into an unexpected resume of something already paused.
    private var wasPlayingBeforeInterruption = false

    static func availableChineseVoices() -> [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("zh") }
            .sorted { $0.name < $1.name }
    }
}

extension SpeechController: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard self.settings.engine == .system, self.isSpeaking else { return }
            self.advanceSystem()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            SpeechController.log.info("系统引擎语句被取消")
            // Cancellation happens on stop/jump; state is already handled there.
            if self.isSpeaking && self.settings.engine == .system {
                self.isSpeaking = false
            }
        }
    }
}

extension SpeechController: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard self.settings.engine != .system, self.audioPlayer === player else { return }
            self.audioPlayer = nil
            self.progressTimer?.invalidate()
            self.progressTimer = nil
            self.advanceRemote()
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in
            guard self.audioPlayer === player else { return }
            self.fail(error ?? EdgeTTSError.noAudio)
        }
    }
}
#endif

#if canImport(AVFoundation) && canImport(SwiftUI)
import AVFoundation
import Foundation
import os

/// Plays audio that is still arriving.
///
/// Why this exists: every remote speech engine returns its audio over one HTTP
/// response, and most of them start sending bytes long before they have
/// finished generating. `AVAudioPlayer(data:)` cannot use that — it parses a
/// complete file and refuses anything it cannot see the end of — so the reader
/// sat on a spinner until the last byte arrived.
///
/// `AVPlayer` can read a file that is still being appended to: it plays what is
/// there and pauses when it reaches the end. That pause is not an error and not
/// an end — more bytes may be on the way. So the only reliable signal is
/// "playback position stopped advancing while we still expect data", which is
/// what `tick` watches for.
///
/// MP3 needs no special handling because it is self-framing: frames decode as
/// they arrive with no header that has to be rewritten. WAV declares its length
/// up front, so a WAV stream may stop at the point where the header claimed the
/// file ended; that is reported as a failure rather than silence.
@MainActor
final class StreamingAudioPlayer {
    static let log = Logger(subsystem: "com.yang.NovelReader", category: "tts")

    private let player: AVPlayer
    private let item: AVPlayerItem
    private let url: URL
    private var handle: FileHandle?
    private var written = 0
    /// Set once the download has finished: from then on, reaching the end of
    /// the file means the chunk is genuinely over.
    private var finishedWriting = false
    private var reported = false
    /// Last observed playback position, for detecting a stall.
    private var lastTime: Double = 0
    private var stallTicks = 0
    private var watchdog: Task<Void, Never>?

    var onFinish: (() -> Void)?
    var onFailure: ((Error) -> Void)?

    /// Opens a temporary file for writing and points a player at it.
    /// - Parameter containerHint: the extension to use for the file. The
    ///   system picks the decoder from it, and AVFoundation does not sniff a
    ///   headerless temp file reliably.
    init(containerHint: String) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("novelreader-stream", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ext = containerHint.isEmpty ? "mp3" : containerHint
        url = dir.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        handle = try FileHandle(forWritingTo: url)
        item = AVPlayerItem(url: url)
        player = AVPlayer(playerItem: item)
        // Let it buffer a little ahead so a burst of writes is played smoothly.
        player.automaticallyWaitsToMinimizeStalling = true
        item.automaticallyPreservesTimeOffsetFromLive = false
        item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            let error = item.error ?? CocoaError(.fileReadCorruptFile)
            Task { @MainActor in self?.fail(error) }
        }
    }

    deinit {
        watchdog?.cancel()
    }

    var isPlaying: Bool { player.rate != 0 }

    var currentTime: Double {
        let t = player.currentTime().seconds
        return t.isFinite ? max(0, t) : 0
    }

    /// The file's declared duration, which for a growing MP3 is however much
    /// has been written so far. Used only to map positions to sentences, so an
    /// underestimate is harmless.
    var duration: Double {
        let d = item.duration.seconds
        return d.isFinite && d > 0 ? d : Double(written) / 32_000
    }

    func append(_ data: Data) {
        guard !data.isEmpty, let handle else { return }
        // A write failure means the temporary file is gone (purged while
        // backgrounded). The watchdog below notices the resulting stall.
        try? handle.write(contentsOf: data)
        written += data.count
    }

    func finishWriting() {
        try? handle?.synchronize()
        try? handle?.close()
        handle = nil
        finishedWriting = true
        Self.log.debug("stream: download finished, \(self.written) bytes")
        // Close enough to the end that playback will stop on its own: treat the
        // next stall as the end instead of waiting for a notification that a
        // growing file may never send.
        if player.timeControlStatus != .playing { finishPlayback() }
    }

    func play() {
        player.play()
        startWatchdog()
    }

    func pause() {
        player.pause()
    }

    func stop() {
        player.pause()
        cleanup()
    }

    func seek(to seconds: Double) {
        guard seconds > 0 else { return }
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
        lastTime = seconds
        stallTicks = 0
    }

    func cleanup() {
        watchdog?.cancel()
        watchdog = nil
        try? handle?.close()
        handle = nil
        try? FileManager.default.removeItem(at: url)
    }

    /// Watches for two things `AVPlayer` will not tell us about directly: it
    /// has run out of buffered audio and is waiting for more (normal mid
    /// stream), or it has reached the end of a complete file (done).
    private func startWatchdog() {
        guard watchdog == nil else { return }
        watchdog = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard let self, self.player.rate != 0 || !self.finishedWriting else { return }
                self.tick()
            }
        }
    }

    private func tick() {
        let now = currentTime
        let advanced = now - lastTime > 0.02
        lastTime = now
        if advanced {
            stallTicks = 0
            return
        }
        stallTicks += 1
        // About a second of no progress. Mid-stream that is a buffer under-run
        // and more data is coming; on a finished download it is the end.
        guard stallTicks >= 5 else { return }
        if finishedWriting {
            finishPlayback()
        } else {
            // Nudge the player so it re-reads the file after new bytes landed.
            player.seek(to: player.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                guard let self, !self.finishedWriting else { return }
                self.player.play()
            }
        }
    }

    private func finishPlayback() {
        guard !reported else { return }
        reported = true
        watchdog?.cancel()
        watchdog = nil
        onFinish?()
    }

    private func fail(_ error: Error) {
        guard !reported else { return }
        reported = true
        watchdog?.cancel()
        watchdog = nil
        Self.log.error("stream: player failed: \(String(describing: error))")
        cleanup()
        onFailure?(error)
    }
}
#endif

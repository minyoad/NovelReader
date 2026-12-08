import Testing
import Foundation

@testable import NovelKit

/// The "wait for enough bytes before starting" rule.
///
/// Starting playback on the first few kilobytes makes `AVPlayer` reach the end
/// of a file that is still being written, and it does not always recover from
/// that. The cost of waiting is a second or two rather than the tens of seconds
/// that waiting for the whole chunk used to take.
@Suite("朗读流式：攒够一小段再开播")
struct StreamStartupTests {

    /// Mirrors the threshold in `SpeechController.streamChunk`.
    private let startupBytes = 24 * 1024

    /// Starts once enough audio is on disk, or immediately when the download
    /// has ended — but never with nothing to play.
    private func shouldStart(queued: Int, force: Bool) -> Bool {
        guard queued > 0 else { return false }
        return force || queued >= startupBytes
    }

    @Test("第一批字节不够时不开播")
    func waitsForFirstPieces() {
        #expect(!shouldStart(queued: 4 * 1024, force: false))
        #expect(!shouldStart(queued: 20 * 1024, force: false))
    }

    @Test("攒够门槛就开播")
    func startsAtThreshold() {
        #expect(shouldStart(queued: 24 * 1024, force: false))
        #expect(shouldStart(queued: 64 * 1024, force: false))
    }

    @Test("下载结束时即使不够也要开播，否则短章节永远不出声")
    func forceStartsAtEnd() {
        #expect(shouldStart(queued: 1024, force: true))
        #expect(shouldStart(queued: 0, force: true) == false, "没有音频就没有可播的东西")
    }

    @Test("门槛换算成时长是几秒，不是几十秒")
    func thresholdIsSmallInTime() {
        // 48 kbps 的 MP3 每秒约 6 KB，24 KB 约 4 秒音频。
        let seconds = Double(startupBytes) / 6000
        #expect(seconds > 2)
        #expect(seconds < 8)
    }
}

import Testing
import Foundation

@testable import NovelKit

@Suite("朗读分块：首块要短，否则第一次出声要等很久")
struct SpeechChunkerFirstChunkTests {

    /// Builds `count` sentences of roughly `length` characters each.
    private func sentences(_ count: Int, length: Int = 20) -> [String] {
        (0..<count).map { _ in String(repeating: "字", count: length) + "。" }
    }

    @Test("首块明显小于后续块")
    func firstChunkIsSmaller() {
        let chunks = SpeechChunker.sentenceChunks(sentences(40))
        let first = try? #require(chunks.first)
        #expect(first != nil)
        #expect((first?.text.count ?? 0) <= SpeechChunker.firstChunkCharacters + 25)
        // 后续块回到正常大小，不能整体变短：那样请求数翻倍，反而更容易卡。
        let later = chunks.dropFirst().first
        #expect((later?.text.count ?? 0) > (first?.text.count ?? 0))
    }

    @Test("首块只装得下很少几句")
    func firstChunkHoldsFewSentences() {
        // 一句 21 字（20 个「字」加句号），80 字的额度大约三句。
        let chunks = SpeechChunker.sentenceChunks(sentences(20))
        #expect((chunks.first?.sentenceCount ?? 99) <= 4)
        #expect((chunks.first?.sentenceCount ?? 0) >= 1)
    }

    @Test("所有句子一句不漏，顺序连续")
    func coversEverySentence() {
        let all = sentences(37)
        let chunks = SpeechChunker.sentenceChunks(all)
        #expect(chunks.map(\.sentenceCount).reduce(0, +) == all.count)
        var expectedStart = 0
        for chunk in chunks {
            #expect(chunk.sentenceStart == expectedStart)
            expectedStart += chunk.sentenceCount
        }
        #expect(chunks.map(\.text).joined() == all.joined())
    }

    @Test("首块不超过正常块，即使调用方给了更大的首块值")
    func firstChunkNeverLargerThanNormal() {
        let chunks = SpeechChunker.sentenceChunks(sentences(10), maxCharacters: 60, firstChunkCharacters: 500)
        #expect((chunks.first?.text.count ?? 0) <= 60 + 25)
    }

    @Test("传相同的值等于关掉这个优化")
    func canDisableByPassingSameValue() {
        let chunks = SpeechChunker.sentenceChunks(sentences(30), maxCharacters: 100, firstChunkCharacters: 100)
        let first = try? #require(chunks.first)
        let second = chunks.dropFirst().first
        // 两块的容量相同，句子等长时长度应一致。
        #expect(first?.sentenceCount == second?.sentenceCount)
    }

    @Test("只有一句时仍然只有一个块")
    func singleSentence() {
        let chunks = SpeechChunker.sentenceChunks(["只有这一句。"])
        #expect(chunks.count == 1)
        #expect(chunks.first?.sentenceCount == 1)
    }

    @Test("空输入不产生块")
    func emptyInput() {
        #expect(SpeechChunker.sentenceChunks([]).isEmpty)
    }

    @Test("首块长度是个有意义的数：够短，但不像被切成碎块")
    func firstChunkSizeIsSane() {
        // 太短会听起来一顿一顿的，太长又会回到「等很久」。
        #expect(SpeechChunker.firstChunkCharacters >= 40)
        #expect(SpeechChunker.firstChunkCharacters < SpeechChunker.maxCharacters)
    }
}

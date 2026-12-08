import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import NovelKit

/// Streaming playback, at the layer that can be checked without a device.
///
/// The parts worth pinning down here are the decisions around streaming rather
/// than the socket itself: which engines are allowed to stream, which container
/// the player is told to expect, and that the豆包 event parser treats a line
/// split across reads as one line rather than two broken ones.
@Suite("朗读流式：哪些引擎走流式、按什么容器播放")
struct SpeechStreamingTests {
    private func configured(_ engine: TTSEngine) -> TTSSettings {
        var settings = TTSSettings(engine: engine)
        settings.remote.apiKey = "key"
        settings.remote.azure.apiKey = "azure-key"
        settings.remote.doubao.apiKey = "doubao-key"
        settings.remote.doubao.voice = "speaker"
        settings.remote.cosyVoice.baseURL = "http://192.168.1.10:8880/v1"
        settings.remote.fishAudio.apiKey = "sk-fish"
        settings.remote.fishAudio.voice = "ref"
        return settings
    }

    @Test("HTTP 类引擎都支持流式，系统朗读不支持")
    func supportsStreaming() {
        // supportsStreaming describes the service protocol; fish.audio does use
        // a chunked HTTP response. Whether the player actually streams it is a
        // separate decision in streamingContainerIfAny (see below).
        #expect(ProviderSpeechClient.supportsStreaming(.fishAudio))
        #expect(ProviderSpeechClient.supportsStreaming(.azure))
        #expect(ProviderSpeechClient.supportsStreaming(.doubao))
        #expect(ProviderSpeechClient.supportsStreaming(.cosyVoice))
        #expect(ProviderSpeechClient.supportsStreaming(.openAICompatible))
        #expect(!ProviderSpeechClient.supportsStreaming(.system))
    }

    @Test("播放器按引擎拿到正确的容器扩展名")
    func streamingContainer() {
        #expect(ProviderSpeechClient.streamingContainer(configured(.fishAudio)) == "mp3")
        #expect(ProviderSpeechClient.streamingContainer(configured(.azure)) == "mp3")
        #expect(ProviderSpeechClient.streamingContainer(configured(.doubao)) == "mp3")
        #expect(ProviderSpeechClient.streamingContainer(configured(.openAICompatible)) == "mp3")
        // CosyVoice 默认返回 wav，容器判断错了播放器会解不出声。
        #expect(ProviderSpeechClient.streamingContainer(configured(.cosyVoice)) == "wav")
    }

    @Test("流式判断只看引擎，缓存与否由调用方先查——顺序不能反")
    func streamingIsEngineLevel() {
        // 这条测试约束一个顺序：流式判断本身不查缓存，因此调用方必须先查
        // 磁盘缓存再决定是否请求。曾经漏掉这一步，结果是缓存只写不读。
        for engine in [TTSEngine.edge, .azure, .doubao, .cosyVoice, .openAICompatible] {
            #expect(ProviderSpeechClient.streamingContainerIfAny(configured(engine)) != nil,
                    "\(engine) 应当可以流式，缓存命中由调用方拦截")
        }
        // fish.audio 整体合成完才吐音频，流式没有首声收益，且 AVPlayer 读空临时
        // 文件会报 -11849 导致无声，因此明确不走流式。
        #expect(ProviderSpeechClient.streamingContainerIfAny(configured(.fishAudio)) == nil)
        #expect(ProviderSpeechClient.streamingContainerIfAny(TTSSettings(engine: .system)) == nil)
    }

    @Test("系统朗读永远不走网络流式")
    func systemNeverStreams() {
        var settings = TTSSettings(engine: .system)
        settings.cacheEnabled = true
        #expect(ProviderSpeechClient.streamingContainerIfAny(settings) == nil)
        #expect(ProviderSpeechClient.streamingContainerIfAny(configured(.fishAudio)) == nil)
        #expect(ProviderSpeechClient.streamingContainerIfAny(configured(.edge)) == "mp3")
    }

    @Test("豆包按 SSE 逐行解析，半行不会当成音频")
    func doubaoLineSplitAcrossReads() async throws {
        // 一帧被拆成两段，模拟 TCP 分包：前半行单独送来时不能当音频解。
        let frame = #"data:{"code":0,"data":"QUJD"}"# + "\n"
        let cut = frame.index(frame.startIndex, offsetBy: 12)
        let first = String(frame[frame.startIndex..<cut])
        let rest = String(frame[cut...]) + #"data:{"code":20000000}"# + "\n"

        var received = Data()
        var parser = DoubaoStreamParser()
        try await parser.feed(Data(first.utf8)) { received.append($0) }
        // 还没凑成完整一行，什么都不该交出去。
        #expect(received.isEmpty)
        try await parser.feed(Data(rest.utf8)) { received.append($0) }
        try await parser.finish { received.append($0) }
        #expect(received == Data("ABC".utf8))
    }

    @Test("豆包错误码直接报错，不把空音频当成成功")
    func doubaoErrorCodeFails() async {
        let line = Data(#"data:{"code":401,"data":""}"# .utf8) + Data([0x0A])
        await #expect(throws: ProviderSpeechError.self) {
            var parser = DoubaoStreamParser()
            try await parser.feed(line) { _ in }
        }
    }
}


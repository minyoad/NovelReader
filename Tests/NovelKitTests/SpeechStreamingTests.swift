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

    @Test("所有引擎都走整体播放：流式读空临时文件会在设备上无声且进度乱跳")
    func streamingIsEngineLevel() {
        // AVPlayerItem 指向还在写入的临时文件时，设备上会立刻判定格式错误
        // （AVFoundationErrorDomain -11849），之后再也不恢复：无声，且 watchdog
        // 反复 seek 让高亮前后乱跳。fish.audio 与 Edge 都已实测中招。整体播放
        // （AVAudioPlayer(data:)）播同样的字节可靠，因此所有引擎统一不走流式。
        for engine in TTSEngine.allCases where engine != .system {
            #expect(ProviderSpeechClient.streamingContainerIfAny(configured(engine)) == nil,
                    "\(engine) 不应走流式播放路径")
        }
        #expect(ProviderSpeechClient.streamingContainerIfAny(TTSSettings(engine: .system)) == nil)
    }

    @Test("系统朗读永远不走网络流式")
    func systemNeverStreams() {
        var settings = TTSSettings(engine: .system)
        settings.cacheEnabled = true
        #expect(ProviderSpeechClient.streamingContainerIfAny(settings) == nil)
        #expect(ProviderSpeechClient.streamingContainerIfAny(configured(.fishAudio)) == nil)
        #expect(ProviderSpeechClient.streamingContainerIfAny(configured(.edge)) == nil)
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


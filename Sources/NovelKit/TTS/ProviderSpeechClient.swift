import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum ProviderSpeechError: LocalizedError {
    case configuration, http(Int), service(Int), invalidAudio, incomplete
    public var errorDescription: String? {
        switch self {
        case .configuration: return "朗读服务配置不完整，请检查区域、密钥、音色或网关地址。"
        case .http(let status): return "语音服务返回 HTTP \(status)，请检查密钥、服务权限、额度和网络。"
        case .service(let code): return "豆包语音返回错误 \(code)，请检查语音 API Key、资源 ID、音色权限和额度。"
        case .invalidAudio: return "语音接口未返回可播放的 MP3/WAV 音频。"
        case .incomplete: return "语音返回不完整，已放弃本次音频，请重试。"
        }
    }
}

public struct ProviderSpeechClient: Sendable {
    public init() {}
    public func synthesize(text: String, settings: TTSSettings) async throws -> Data {
        let request = try Self.request(text: text, settings: settings)
        let session = SpeechSession.bounded(proxy: settings.proxy, maximumBytes: 64 * 1024 * 1024)
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let response = response as? HTTPURLResponse else { throw ProviderSpeechError.invalidAudio }
        guard (200...299).contains(response.statusCode) else { throw ProviderSpeechError.http(response.statusCode) }
        guard data.count <= 64 * 1024 * 1024 else { throw ProviderSpeechError.invalidAudio }
        let audio = settings.engine == .doubao ? try Self.doubaoAudio(data) : data
        try Self.validateAudio(audio)
        return audio
    }

    /// Whether the service answers with audio as it generates, over one
    /// `Transfer-Encoding: chunked` response.
    ///
    /// fish.audio's `POST /v1/tts` does. Its own SDK calls this "HTTP streaming"
    /// and uses it whenever the text is already in hand — the exact case a
    /// reader is in. `synthesize` above used `session.data(for:)`, which waits
    /// for the last byte before returning: the service streamed, this side
    /// buffered, and the reader waited for the whole chunk regardless. That is
    /// what made an uncached chapter slow to start and a cached one instant.
    ///
    /// Azure, CosyVoice and OpenAI-compatible servers answer the same way — one
    /// chunked body of audio — so they use the same path. Edge is excluded: it
    /// already streams over a WebSocket and is handled elsewhere.
    public static func supportsStreaming(_ engine: TTSEngine) -> Bool {
        switch engine {
        case .azure, .doubao, .cosyVoice, .fishAudio, .openAICompatible:
            return true
        case .edge, .system:
            return false
        }
    }

    /// The audio container a streaming request produces, as a file extension.
    ///
    /// The player chooses its decoder from the extension, and a temporary file
    /// has no header to sniff, so this has to be right.
    public static func streamingContainer(_ settings: TTSSettings) -> String {
        switch settings.engine {
        case .azure: return "mp3"
        case .doubao: return "mp3"
        case .cosyVoice: return "wav"
        case .fishAudio: return "mp3"
        case .openAICompatible: return "mp3"
        case .edge, .system: return "mp3"
        }
    }

    /// The container to stream into, or `nil` when this request must be
    /// fetched whole.
    ///
    /// The disk cache always wins when it already has the chunk: a complete
    /// file plays instantly and costs nothing to fetch, so there is no reason
    /// to stream it again. Everything else that knows how to stream is allowed
    /// to.
    public static func streamingContainerIfAny(_ settings: TTSSettings) -> String? {
        // Streaming playback points AVPlayerItem at a temporary file that is
        // still being written. On device AVPlayer opens that empty file at once,
        // decides the format is unrecognizable (AVFoundationErrorDomain -11849),
        // and never recovers: silence, while the watchdog keeps seeking the
        // dead player and the highlight jumps back and forth. Confirmed with
        // both fish.audio and Edge. The whole-file AVAudioPlayer(data:) path
        // plays the very same bytes reliably, so route every engine through it.
        // The streaming machinery stays compiled but unused; deleting this
        // early return re-enables it once the player can be created only after
        // enough bytes have landed on disk.
        switch settings.engine {
        case .system, .fishAudio, .edge, .azure, .doubao, .cosyVoice, .openAICompatible:
            return nil
        }
    }

    /// Synthesizes `text`, handing each playable piece of audio over as it
    /// arrives instead of returning the whole file.
    ///
    /// `onAudio` is called from the task doing the download, possibly many
    /// times and in order; concatenating every piece gives the same bytes
    /// `synthesize` would have returned. Callers that want the complete file
    /// only need to append.
    ///
    /// Two body shapes are handled. fish.audio, Azure, CosyVoice and
    /// OpenAI-compatible servers send raw audio bytes with no framing, which go
    /// straight through. 豆包 sends Server-Sent Events, where each line carries
    /// a base64 audio slice and a status code; those are decoded as whole lines
    /// arrive so a partial line is never misparsed.
    ///
    /// Errors surface the same way as `synthesize`, plus `incomplete` when the
    /// connection closes before any audio arrived.
    public func stream(
        text: String,
        settings: TTSSettings,
        onAudio: @Sendable (Data) async throws -> Void
    ) async throws {
        let request = try Self.request(text: text, settings: settings)
        let session = SpeechSession.make(proxy: settings.proxy)
        let (body, _) = try await ResponseChunks.start(session: session, request: request)

        if settings.engine == .doubao {
            try await Self.streamDoubao(chunks: body, onAudio: onAudio)
            return
        }

        var received = 0
        var pending = Data()
        for try await piece in body {
            try Task.checkCancellation()
            pending.append(piece)
            received += piece.count
            guard received <= 64 * 1024 * 1024 else { throw ProviderSpeechError.invalidAudio }
            // Hand over as soon as something playable has accumulated. The
            // first hand-off is deliberately eager (the first few KB are enough
            // for a decoder to start), because waiting for a bigger buffer is
            // exactly the latency this method exists to remove.
            if pending.count >= Self.streamFlushBytes(received: received) {
                try await onAudio(pending)
                pending.removeAll(keepingCapacity: true)
            }
        }
        if !pending.isEmpty { try await onAudio(pending) }
        guard received > 0 else { throw ProviderSpeechError.incomplete }
    }

    /// How much to gather before handing audio over.
    ///
    /// The first piece is tiny: a decoder only needs a frame or two to start,
    /// and every byte counted here is a delay before the first word. Later
    /// pieces are larger so the file is not written thousands of times over a
    /// long chapter.
    private static func streamFlushBytes(received: Int) -> Int {
        received < 64 * 1024 ? 4 * 1024 : 32 * 1024
    }

    /// 豆包's event stream, decoded line by line.
    ///
    /// Bytes are accumulated until a newline rather than parsed per chunk: an
    /// SSE line can be split across reads, and decoding half a base64 payload
    /// is indistinct from corrupt audio.
    private static func streamDoubao(
        chunks: ResponseChunks,
        onAudio: @Sendable (Data) async throws -> Void
    ) async throws {
        var parser = DoubaoStreamParser()
        for try await piece in chunks {
            try Task.checkCancellation()
            try await parser.feed(piece, onAudio: onAudio)
        }
        try await parser.finish(onAudio: onAudio)
    }

    static func request(text: String, settings: TTSSettings) throws -> URLRequest {
        guard settings.isRemoteUsable else { throw ProviderSpeechError.configuration }
        var request: URLRequest
        switch settings.engine {
        case .azure:
            let service = settings.remote.azure
            let url = URL(string: "https://\(ServiceText.clean(service.region)).tts.speech.microsoft.com/cognitiveservices/v1")!
            request = URLRequest(url: url)
            request.setValue(ServiceText.clean(service.apiKey), forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
            request.setValue("application/ssml+xml", forHTTPHeaderField: "Content-Type")
            request.setValue("audio-24khz-48kbitrate-mono-mp3", forHTTPHeaderField: "X-Microsoft-OutputFormat")
            request.setValue("NovelReader", forHTTPHeaderField: "User-Agent")
            request.httpBody = Data(EdgeTTSClient.ssml(text: text, voice: ServiceText.clean(service.voice), rate: settings.rate,
                                                      pitch: settings.pitch, volume: settings.volume).utf8)
        case .doubao:
            let service = settings.remote.doubao
            request = URLRequest(url: URL(string: "https://openspeech.bytedance.com/api/v3/tts/unidirectional/sse")!)
            request.setValue(ServiceText.clean(service.apiKey), forHTTPHeaderField: "X-Api-Key")
            request.setValue(ServiceText.clean(service.resourceID), forHTTPHeaderField: "X-Api-Resource-Id")
            request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Api-Request-Id")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "user": ["uid": "novelreader"],
                "req_params": ["text": text, "speaker": ServiceText.clean(service.voice),
                               "audio_params": ["format": "mp3", "sample_rate": 24000,
                                                "speech_rate": max(-50, min(100, Int(((settings.rate / 0.5 - 1) * 100).rounded())))]]
            ])
        case .cosyVoice:
            let service = settings.remote.cosyVoice
            guard let url = service.speechURL else { throw ProviderSpeechError.configuration }
            request = URLRequest(url: url)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !ServiceText.clean(service.apiKey).isEmpty {
                request.setValue("Bearer \(ServiceText.clean(service.apiKey))", forHTTPHeaderField: "Authorization")
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "model": ServiceText.clean(service.model), "input": text, "voice": ServiceText.clean(service.voice),
                "response_format": "wav", "speed": max(0.5, min(2, settings.rate / 0.5))
            ])
        case .fishAudio:
            let service = settings.remote.fishAudio
            // `ServiceText.clean`, not `trimmingCharacters`: a pasted key can
            // carry a zero-width space, which survives the plain trim and
            // poisons the Authorization header. See `ServiceText`.
            let key = ServiceText.clean(service.apiKey)
            guard !key.isEmpty else { throw ProviderSpeechError.configuration }
            request = URLRequest(url: URL(string: "https://api.fish.audio/v1/tts")!)
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            request.setValue(ServiceText.clean(service.model).isEmpty ? "s3-pro-free" : ServiceText.clean(service.model),
                             forHTTPHeaderField: "model")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            var body: [String: Any] = [
                "text": text,
                "format": "mp3",
                "normalize": true,
                "chunk_length": 300,
                // Prefer time-to-first-audio over the last bit of quality:
                // the reader is waiting for the next sentence.
                "latency": "low",
                // Fish accepts 0.5...2.0 only; the slider maps to 0.5...2.0 of
                // normal speed, so clamp rather than send an out-of-range value
                // the service may reject or mis-synthesize.
                "prosody": ["speed": max(0.5, min(2.0, settings.rate / 0.5)), "volume": 0]
            ]
            let reference = ServiceText.clean(service.voice)
            if !reference.isEmpty { body["reference_id"] = reference }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        default: throw ProviderSpeechError.configuration
        }
        request.httpMethod = "POST"
        request.timeoutInterval = 90
        return request
    }

    static func doubaoAudio(_ data: Data) throws -> Data {
        guard let text = String(data: data, encoding: .utf8) else { throw ProviderSpeechError.invalidAudio }
        var audio = Data()
        var finished = false
        var sawFrame = false
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("data:") else { continue }
            sawFrame = true
            guard !finished,
                  let bytes = String(line.dropFirst(5)).data(using: .utf8),
                  let frame = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
                  let code = frame["code"] as? Int else { throw ProviderSpeechError.invalidAudio }
            guard code == 0 || code == 20000000 else { throw ProviderSpeechError.service(code) }
            if let base64 = frame["data"] as? String, !base64.isEmpty {
                guard let part = Data(base64Encoded: base64), audio.count + part.count <= 32 * 1024 * 1024 else {
                    throw ProviderSpeechError.invalidAudio
                }
                audio.append(part)
            }
            if code == 20000000 { finished = true }
        }
        guard sawFrame else { throw ProviderSpeechError.invalidAudio }
        guard finished else { throw ProviderSpeechError.incomplete }
        guard !audio.isEmpty else { throw ProviderSpeechError.invalidAudio }
        return audio
    }

    static func validateAudio(_ data: Data) throws {
        let bytes = [UInt8](data.prefix(12))
        let mp3 = bytes.starts(with: [0x49, 0x44, 0x33]) || (bytes.count >= 2 && bytes[0] == 0xff && bytes[1] & 0xe0 == 0xe0)
        let wav = bytes.count == 12 && bytes.starts(with: [0x52, 0x49, 0x46, 0x46]) && Array(bytes[8...11]) == [0x57, 0x41, 0x56, 0x45]
        guard mp3 || wav else { throw ProviderSpeechError.invalidAudio }
    }
}

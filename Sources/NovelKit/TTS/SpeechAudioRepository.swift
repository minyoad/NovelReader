import Foundation

/// Audio transport/cache are independent of playback, highlighting and the
/// audio session. The controller owns only the lifecycle of its fetch task.
public enum SpeechAudioRepository {
    public static func audio(for chunk: SpeechChunk, key: String, settings: TTSSettings,
                             store: LibraryStore?) async throws -> (audio: Data, boundaries: [EdgeSentenceBoundary]) {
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
            audio = try await ProviderSpeechClient().synthesize(text: chunk.text, settings: settings)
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
}

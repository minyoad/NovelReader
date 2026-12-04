import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Which speech engine reads a chapter aloud.
public enum TTSEngine: String, Codable, CaseIterable, Identifiable, Sendable {
    /// `AVSpeechSynthesizer`. Offline, zero setup, but robotic on long prose.
    case system
    /// Microsoft's Edge read-aloud service. Free, no key, but needs the network
    /// and is an unofficial endpoint.
    case edge
    /// Any OpenAI-compatible `/audio/speech` endpoint, including local ones.
    case azure
    case doubao
    case cosyVoice
    case fishAudio
    case openAICompatible

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .azure: return "Azure 语音"
        case .doubao: return "豆包语音"
        case .cosyVoice: return "CosyVoice 自部署"
        case .fishAudio: return "Fish Audio"
        case .system: return "系统朗读"
        case .edge: return "Edge 在线（推荐）"
        case .openAICompatible: return "自定义接口"
        }
    }

    public var detail: String {
        switch self {
        case .azure:
            return "微软官方语音接口，需填写 Speech 资源区域和密钥；免费额度与可用音色以 Azure 账户为准。"
        case .doubao:
            return "豆包语音合成，使用新版控制台的语音 API Key。需开通对应资源与音色，试用结束后按服务计费。"
        case .cosyVoice:
            return "连接电脑或服务器上自部署的 CosyVoice 网关；模型在服务器运行，不会下载到手机。"
        case .fishAudio:
            return "fish.audio 语音合成，音色自然，需在 fish.audio 注册并填写 API Key；免费模型可填模型名（如 s1-pro-free），可留空参考音色使用默认声音。"
        case .system:
            return "iOS 内置语音，完全离线、没有延迟，但长句听起来机械。可在系统「辅助功能 → 朗读内容」里下载更好的中文语音。"
        case .edge:
            return "微软 Edge 的朗读音色，自然度接近真人，免费且无需注册。需要联网，属于未公开接口，可能随时失效。"
        case .openAICompatible:
            return "任何兼容 OpenAI /audio/speech 的服务，可以指向本地部署的模型。需要自行填写地址、音色和密钥。"
        }
    }

    /// Whether audio has to be fetched before it can be played.
    public var needsNetwork: Bool { self != .system }
}

/// Settings for the remote engines.
public struct RemoteTTSSettings: Codable, Hashable, Sendable {
    public var azure = SpeechServiceSettings(voice: "zh-CN-XiaoxiaoNeural", region: "eastasia")
    public var doubao = SpeechServiceSettings(voice: "", resourceID: "seed-tts-2.0")
    public var cosyVoice = SpeechServiceSettings(model: "cosyvoice", voice: "default")
    public var fishAudio = SpeechServiceSettings(model: "s3-pro-free", voice: "")

    /// Edge voice short name, e.g. `zh-CN-YunxiNeural`.
    public var edgeVoice: String
    /// Base URL of an OpenAI-compatible server, without the trailing path.
    public var baseURL: String
    /// Model name for the `/audio/speech` request.
    public var model: String
    /// Voice name passed through to the server.
    public var voice: String
    public var apiKey: String

    public init(
        edgeVoice: String = "zh-CN-YunxiNeural",
        baseURL: String = "",
        model: String = "",
        voice: String = "alloy",
        apiKey: String = ""
    ) {
        self.edgeVoice = edgeVoice
        self.baseURL = baseURL
        self.model = model
        self.voice = voice
        self.apiKey = apiKey
    }

    public var speechURL: URL? {
        var text = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        guard !text.isEmpty else { return nil }
        if text.hasSuffix("/audio/speech") { return URL(string: text) }
        if text.hasSuffix("/v1") { return URL(string: text + "/audio/speech") }
        return URL(string: text + "/v1/audio/speech")
    }

    private enum CodingKeys: String, CodingKey {
        case edgeVoice, baseURL, model, voice, apiKey, azure, doubao, cosyVoice, fishAudio
    }

    /// Tolerant decoding so adding a field never wipes the rest.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = RemoteTTSSettings()
        azure = try container.decodeIfPresent(SpeechServiceSettings.self, forKey: .azure) ?? defaults.azure
        doubao = try container.decodeIfPresent(SpeechServiceSettings.self, forKey: .doubao) ?? defaults.doubao
        cosyVoice = try container.decodeIfPresent(SpeechServiceSettings.self, forKey: .cosyVoice) ?? defaults.cosyVoice
        fishAudio = try container.decodeIfPresent(SpeechServiceSettings.self, forKey: .fishAudio) ?? defaults.fishAudio
        edgeVoice = try container.decodeIfPresent(String.self, forKey: .edgeVoice) ?? defaults.edgeVoice
        baseURL = try container.decodeIfPresent(String.self, forKey: .baseURL) ?? defaults.baseURL
        model = try container.decodeIfPresent(String.self, forKey: .model) ?? defaults.model
        voice = try container.decodeIfPresent(String.self, forKey: .voice) ?? defaults.voice
        apiKey = try container.decodeIfPresent(String.self, forKey: .apiKey) ?? defaults.apiKey
    }
}

/// A voice offered by a remote engine, for the settings picker.
public struct TTSVoiceOption: Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var detail: String?

    public init(id: String, name: String, detail: String? = nil) {
        self.id = id
        self.name = name
        self.detail = detail
    }
}

/// One voice model from fish.audio's public library (`GET /model`).
public struct FishAudioModel: Identifiable, Hashable, Sendable, Codable {
    public var id: String
    public var title: String
    public var taskCount: Int

    private enum CodingKeys: String, CodingKey {
        case id = "_id"
        case title
        case taskCount = "task_count"
    }

    public init(id: String, title: String, taskCount: Int = 0) {
        self.id = id
        self.title = title
        self.taskCount = taskCount
    }
}

/// Fetches fish.audio's voice list for the settings picker.
///
/// The library is paginated; a couple of pages of the most-used Chinese
/// voices is enough to pick from, and a hand-pasted ID stays supported for
/// anything not in the list.
public enum FishAudioVoiceList {
    /// Hand-picked voices that suit long-form novel narration. The library's
    /// popularity ranking is dominated by meme and advertisement voices, so
    /// these are pinned to the top of the picker instead of being left to be
    /// found by scrolling.
    public static let recommended: [FishAudioModel] = [
        FishAudioModel(id: "6fc59d2b56cf402eb572934114c8d8aa", title: "仿真人 · 故事男声", taskCount: 53_000),
        FishAudioModel(id: "59cb5986671546eaa6ca8ae6f29f6d22", title: "央视配音 · 男声旁白", taskCount: 162_000),
        FishAudioModel(id: "faccba1a8ac54016bcfc02761285e67f", title: "温柔动听女声", taskCount: 87_000),
        FishAudioModel(id: "c7cbda1c101c4ce8906c046f01eca1a2", title: "董宇辉 · 温暖男声", taskCount: 60_000),
        FishAudioModel(id: "bbfff76fd7c74f35a04a33366574f2d6", title: "江湖 · 评书男声", taskCount: 45_000),
        FishAudioModel(id: "80cf680e668c44fc8d5795f80d903f7a", title: "贾小军 · 纪录片旁白", taskCount: 41_000),
        FishAudioModel(id: "0ab6ea77e6684c76b57bada57c414698", title: "齐静春 · 仙侠男声", taskCount: 32_000),
    ]

    public static func fetch(
        apiKey: String,
        language: String = "zh",
        pages: Int = 2,
        pageSize: Int = 30,
        proxy: String = ""
    ) async throws -> [FishAudioModel] {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw ProviderSpeechError.configuration }
        var seen = Set<String>()
        var models: [FishAudioModel] = []
        let session = SpeechSession.make(proxy: proxy)
        var components = URLComponents(string: "https://api.fish.audio/model")!
        components.queryItems = [
            URLQueryItem(name: "page_size", value: String(pageSize)),
            URLQueryItem(name: "language", value: language),
            URLQueryItem(name: "sort_by", value: "task_count"),
        ]
        let baseURLString = components.url!.absoluteString
        for page in 1...max(1, pages) {
            guard let url = URL(string: baseURLString + "&page_number=\(page)") else {
                throw ProviderSpeechError.configuration
            }
            var request = URLRequest(url: url)
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            request.timeoutInterval = 30
            let (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { throw ProviderSpeechError.invalidAudio }
            guard (200...299).contains(http.statusCode) else { throw ProviderSpeechError.http(http.statusCode) }
            struct Page: Decodable { var items: [FishAudioModel] }
            let decoded = try JSONDecoder().decode(Page.self, from: data)
            for model in decoded.items where seen.insert(model.id).inserted {
                models.append(model)
            }
        }
        return models.sorted { $0.taskCount > $1.taskCount }
    }
}

/// The Edge voices worth offering. This is the full set of mainland and
/// dialect Chinese voices the service exposes; fetching the live list is also
/// supported, but a built-in list means the picker works before the first
/// network call and keeps the settings screen usable offline.
public enum EdgeVoiceCatalog {
    public static let chinese: [TTSVoiceOption] = [
        TTSVoiceOption(id: "zh-CN-YunxiNeural", name: "云希 · 男声", detail: "活泼阳光，长篇小说最耐用"),
        TTSVoiceOption(id: "zh-CN-YunjianNeural", name: "云健 · 男声", detail: "激昂，适合热血、体育"),
        TTSVoiceOption(id: "zh-CN-YunyangNeural", name: "云扬 · 男声", detail: "专业沉稳，适合旁白"),
        TTSVoiceOption(id: "zh-CN-YunxiaNeural", name: "云夏 · 男声", detail: "可爱，适合轻小说"),
        TTSVoiceOption(id: "zh-CN-XiaoxiaoNeural", name: "晓晓 · 女声", detail: "温柔，适合言情、都市"),
        TTSVoiceOption(id: "zh-CN-XiaoyiNeural", name: "晓伊 · 女声", detail: "活泼，适合故事"),
        TTSVoiceOption(id: "zh-CN-liaoning-XiaobeiNeural", name: "小北 · 东北话", detail: "幽默"),
        TTSVoiceOption(id: "zh-CN-shaanxi-XiaoniNeural", name: "小妮 · 陕西话", detail: "明快"),
        TTSVoiceOption(id: "zh-HK-HiuMaanNeural", name: "曉曼 · 粤语女声", detail: "亲切"),
        TTSVoiceOption(id: "zh-HK-WanLungNeural", name: "雲龍 · 粤语男声", detail: "亲切"),
        TTSVoiceOption(id: "zh-TW-HsiaoChenNeural", name: "曉臻 · 台湾女声", detail: "亲切"),
        TTSVoiceOption(id: "zh-TW-YunJheNeural", name: "雲哲 · 台湾男声", detail: "亲切"),
    ]

    public static func name(for id: String) -> String {
        chinese.first { $0.id == id }?.name ?? id
    }
}

/// Each service keeps its own credentials and voice; changing engines never
/// sends a different provider's key to the newly selected endpoint.
public struct SpeechServiceSettings: Codable, Hashable, Sendable {
    public var baseURL: String
    public var model: String
    public var voice: String
    public var region: String
    public var resourceID: String
    public var apiKey: String
    public init(baseURL: String = "", model: String = "", voice: String = "", region: String = "", resourceID: String = "", apiKey: String = "") {
        self.baseURL = baseURL; self.model = model; self.voice = voice
        self.region = region; self.resourceID = resourceID; self.apiKey = apiKey
    }
    public var speechURL: URL? {
        var text = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        if !text.hasSuffix("/audio/speech") { text += text.hasSuffix("/v1") ? "/audio/speech" : "/v1/audio/speech" }
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return nil }
        return url
    }
    public var hasVoiceAndKey: Bool { !voice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    public var validAzureRegion: Bool {
        !region.isEmpty && region.count < 64 && region.unicodeScalars.allSatisfy { (97...122).contains($0.value) || (48...57).contains($0.value) || $0 == "-" }
    }
}

extension TTSSettings {
    public var providerVoiceIdentity: String {
        switch engine {
        case .azure: return [remote.azure.region, remote.azure.voice, "mp3-v1"].joined(separator: "@")
        case .doubao: return [remote.doubao.resourceID, remote.doubao.voice, "mp3-v1"].joined(separator: "@")
        case .cosyVoice: return [remote.cosyVoice.baseURL, remote.cosyVoice.model, remote.cosyVoice.voice, "wav-v1"].joined(separator: "@")
        case .fishAudio: return [remote.fishAudio.model, remote.fishAudio.voice, "mp3-v1"].joined(separator: "@")
        default: return ""
        }
    }
}

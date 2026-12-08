import Testing
import Foundation

@testable import NovelKit

@Suite("服务参数：粘贴带进来的零宽字符")
struct ServiceTextTests {

    // iPhone 17 上 fish.audio 的真实密钥就是这样：结尾多了一个 U+200B。
    // trimmingCharacters(in: .whitespacesAndNewlines) 不认它，于是它原样进了
    // Authorization 头，服务端拒绝，重试，再等——表现就是「开始朗读要很久」。

    @Test("结尾的零宽空格被剥掉")
    func trailingZeroWidth() {
        let pasted = "sk-fish-abc\u{200B}"
        #expect(ServiceText.clean(pasted) == "sk-fish-abc")
        #expect(ServiceText.isPolluted(pasted))
    }

    @Test("开头和中间的零宽字符也剥掉")
    func anywhere() {
        #expect(ServiceText.clean("\u{FEFF}sk-abc") == "sk-abc")
        #expect(ServiceText.clean("sk-\u{200D}abc") == "sk-abc")
        #expect(ServiceText.clean("sk\u{200E}-ab\u{2060}c") == "sk-abc")
    }

    @Test("周围的普通空白照旧去掉")
    func plainWhitespace() {
        #expect(ServiceText.clean("  sk-abc \n") == "sk-abc")
    }

    @Test("干净的密钥原样返回，且不算被污染")
    func cleanKeyUntouched() {
        let key = "sk-fish-IzbXfRgsIzVAV3U9"
        #expect(ServiceText.clean(key) == key)
        #expect(!ServiceText.isPolluted(key))
    }

    @Test("只有零宽字符的等于空")
    func onlyInvisible() {
        #expect(ServiceText.clean("\u{200B}\u{200B}") == "")
        // 这一点很关键：空判断也走 clean，否则「看着有值其实发不出去」。
        var service = SpeechServiceSettings(apiKey: "\u{200B}")
        #expect(!service.hasVoiceAndKey || ServiceText.clean(service.apiKey).isEmpty)
        service = SpeechServiceSettings(voice: "v", apiKey: "\u{200B}")
        #expect(!service.hasVoiceAndKey)
    }

    @Test("带零宽字符的地址清洗后能被 URL 解析")
    func pollutedBaseURL() {
        let polluted = SpeechServiceSettings(baseURL: "http://127.0.0.1:8000\u{200B}/v1")
        #expect(polluted.speechURL?.absoluteString == "http://127.0.0.1:8000/v1/audio/speech")
    }

    @Test("fish.audio 的请求头里没有零宽字符")
    func fishRequestHeaderIsClean() throws {
        var settings = TTSSettings()
        settings.engine = .fishAudio
        settings.remote.fishAudio = SpeechServiceSettings(
            model: "s3-pro-free",
            voice: "4066d617",
            apiKey: "sk-fish-abcdef\u{200B}"
        )

        let request = try ProviderSpeechClient.request(text: "测试", settings: settings)
        let auth = try #require(request.value(forHTTPHeaderField: "Authorization"))
        #expect(auth == "Bearer sk-fish-abcdef")
        #expect(!auth.unicodeScalars.contains { $0.value == 0x200B })
        #expect(request.value(forHTTPHeaderField: "model") == "s3-pro-free")
    }

    @Test("音色 id 里的零宽字符不会进请求体")
    func voiceReferenceIsClean() throws {
        var settings = TTSSettings()
        settings.engine = .fishAudio
        settings.remote.fishAudio = SpeechServiceSettings(
            voice: "4066d617\u{200B}",
            apiKey: "sk-fish-abcdef"
        )

        let request = try ProviderSpeechClient.request(text: "测试", settings: settings)
        let body = try JSONSerialization.jsonObject(with: try #require(request.httpBody)) as? [String: Any]
        #expect(body?["reference_id"] as? String == "4066d617")
    }
}

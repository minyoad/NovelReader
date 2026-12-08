import Foundation

/// Decodes 豆包's Server-Sent Events body into audio pieces.
///
/// 豆包 is the only engine whose streaming body is not raw audio: each event
/// carries a base64 slice plus a status code, and a non-zero code means the
/// request failed even though the HTTP status said 200. A line can also be cut
/// across two reads, so bytes are accumulated until a newline before anything
/// is parsed — decoding half a base64 string is indistinguishable from corrupt
/// audio, and that failure would only show up as a decoding error mid-playback.
///
/// Kept as a value type with an explicit `feed`/`finish` pair so the split-line
/// behaviour can be tested without a socket.
struct DoubaoStreamParser {
    private var pending = Data()
    private var finished = false
    private var sawFrame = false
    private var sent = 0

    private static let sizeLimit = 64 * 1024 * 1024

    init() {}

    /// Consumes one read's worth of bytes.
    mutating func feed(
        _ data: Data,
        onAudio: (Data) async throws -> Void
    ) async throws {
        pending.append(data)
        while let newline = pending.firstIndex(of: 0x0A) {
            let line = pending[pending.startIndex..<newline]
            let rest = pending[pending.index(after: newline)...]
            pending = Data(rest)
            try await consume(Data(line), onAudio: onAudio)
        }
    }

    /// Handles a last line with no trailing newline, then checks the stream
    /// actually completed.
    mutating func finish(
        onAudio: (Data) async throws -> Void
    ) async throws {
        if !pending.isEmpty {
            let last = pending
            pending = Data()
            try await consume(last, onAudio: onAudio)
        }
        guard sawFrame else { throw ProviderSpeechError.invalidAudio }
        guard finished else { throw ProviderSpeechError.incomplete }
        guard sent > 0 else { throw ProviderSpeechError.invalidAudio }
    }

    /// True once the terminal frame (`code == 20000000`) has arrived.
    var isComplete: Bool { finished }

    private mutating func consume(
        _ line: Data,
        onAudio: (Data) async throws -> Void
    ) async throws {
        let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        guard text.hasPrefix("data:") else { return }
        sawFrame = true
        guard !finished,
              let frameBytes = String(text.dropFirst(5)).data(using: .utf8),
              let frame = (try? JSONSerialization.jsonObject(with: frameBytes)) as? [String: Any],
              let code = frame["code"] as? Int else { throw ProviderSpeechError.invalidAudio }
        guard code == 0 || code == 20000000 else { throw ProviderSpeechError.service(code) }
        if let base64 = frame["data"] as? String, !base64.isEmpty {
            guard let part = Data(base64Encoded: base64), sent + part.count <= Self.sizeLimit else {
                throw ProviderSpeechError.invalidAudio
            }
            sent += part.count
            try await onAudio(part)
        }
        if code == 20000000 { finished = true }
    }
}

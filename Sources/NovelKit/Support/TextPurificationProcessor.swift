import Foundation

/// CPU work is actor-isolated away from MainActor. Cache identity contains the
/// full input and settings, so changes in AI text or rules cannot reuse stale
/// output. The bounded cache also supplies identical text to reading and TTS.
public actor TextPurificationProcessor {
    private struct Key: Hashable { let text: String; let settings: TextPurificationSettings }
    private var cache: [Key: TextPurificationResult] = [:]
    private var order: [Key] = []
    private var units = 0
    public init() {}
    public func process(_ text: String, settings: TextPurificationSettings) -> TextPurificationResult {
        let key = Key(text: text, settings: settings)
        if let value = cache[key] { return value }
        let value = TextPurification.apply(text, settings: settings)
        // Warnings/timeouts are transient and must not freeze a partial result.
        let size = text.utf16.count + value.text.utf16.count
        guard value.warnings.isEmpty, size <= 4_000_000 else { return value }
        while !order.isEmpty && (order.count >= 8 || units + size > 4_000_000) {
            let old = order.removeFirst()
            if let result = cache.removeValue(forKey: old) { units -= old.text.utf16.count + result.text.utf16.count }
        }
        cache[key] = value; order.append(key); units += size
        return value
    }
}

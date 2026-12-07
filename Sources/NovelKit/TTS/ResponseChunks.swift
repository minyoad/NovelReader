import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A response body delivered in pieces as it arrives.
///
/// `URLSession.bytes(for:)` only exists on Apple platforms. Linux builds have no
/// player and only serve to run the engine tests, so there the whole body is
/// fetched up front and handed over in one piece. Callers never care which
/// happened: they see a sequence of chunks either way.
public struct ResponseChunks: AsyncSequence, Sendable {
    public typealias Element = Data

    private let makeIteratorBody: @Sendable () -> AsyncStream<Data>

    init(_ body: @Sendable @escaping () -> AsyncStream<Data>) {
        self.makeIteratorBody = body
    }

    public func makeAsyncIterator() -> AsyncStream<Data>.AsyncIterator {
        makeIteratorBody().makeAsyncIterator()
    }

    /// Starts `request` and produces its body in chunks.
    ///
    /// The HTTP status is checked before any chunk is produced, so a 401 from a
    /// bad key throws here instead of looking like a short audio file.
    public static func start(
        session: URLSession,
        request: URLRequest
    ) async throws -> (chunks: ResponseChunks, response: HTTPURLResponse) {
        #if canImport(Darwin)
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ProviderSpeechError.invalidAudio
        }
        guard (200...299).contains(http.statusCode) else {
            throw ProviderSpeechError.http(http.statusCode)
        }
        // `AsyncBytes` yields one byte at a time; grouping them here keeps the
        // caller from doing a million one-byte appends.
        let stream = AsyncStream<Data> { continuation in
            let task = Task {
                var buffer = Data()
                buffer.reserveCapacity(16 * 1024)
                do {
                    for try await byte in bytes {
                        try Task.checkCancellation()
                        buffer.append(byte)
                        if buffer.count >= 4096 {
                            continuation.yield(buffer)
                            buffer.removeAll(keepingCapacity: true)
                        }
                    }
                    if !buffer.isEmpty { continuation.yield(buffer) }
                    continuation.finish()
                } catch {
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (ResponseChunks { stream }, http)
        #else
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ProviderSpeechError.invalidAudio
        }
        guard (200...299).contains(http.statusCode) else {
            throw ProviderSpeechError.http(http.statusCode)
        }
        let stream = AsyncStream<Data> { continuation in
            if !data.isEmpty { continuation.yield(data) }
            continuation.finish()
        }
        return (ResponseChunks { stream }, http)
        #endif
    }
}

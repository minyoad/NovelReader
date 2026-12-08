import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum BoundedResponseError: LocalizedError {
    case tooLarge(Int)
    public var errorDescription: String? {
        switch self { case .tooLarge(let size): return "响应超过 \(size) 字节，已停止下载" }
    }
}

/// Checks the advertised length and each received data fragment before
/// buffering it. Cancelling the awaiting task cancels the URLSession task.
public final class BoundedDataSession: @unchecked Sendable {
    private let delegate: Receiver
    private let session: URLSession
    public init(configuration: URLSessionConfiguration = .default, maximumBytes: Int) {
        delegate = Receiver(limit: max(0, maximumBytes))
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }
    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let cancellation = CancellationBox()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                delegate.register(task: task, continuation: continuation)
                cancellation.attach(task)
                task.resume()
            }
        } onCancel: { cancellation.cancel() }
    }
    private final class CancellationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionTask?
        private var cancelled = false
        func attach(_ value: URLSessionTask) {
            lock.lock(); task = value; let stop = cancelled; lock.unlock()
            if stop { value.cancel() }
        }
        func cancel() {
            lock.lock(); cancelled = true; let current = task; lock.unlock()
            current?.cancel()
        }
    }
    private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        struct Pending {
            var data = Data()
            var response: URLResponse?
            var error: Error?
            let continuation: CheckedContinuation<(Data, URLResponse), Error>
        }
        let limit: Int
        let lock = NSLock()
        var pending: [Int: Pending] = [:]
        init(limit: Int) { self.limit = limit }
        func register(task: URLSessionTask, continuation: CheckedContinuation<(Data, URLResponse), Error>) {
            lock.lock(); pending[task.taskIdentifier] = Pending(continuation: continuation); lock.unlock()
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            lock.lock()
            pending[dataTask.taskIdentifier]?.response = response
            let oversized = response.expectedContentLength > Int64(limit)
            if oversized { pending[dataTask.taskIdentifier]?.error = BoundedResponseError.tooLarge(limit) }
            lock.unlock()
            completionHandler(oversized ? .cancel : .allow)
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock()
            guard var value = pending[dataTask.taskIdentifier] else { lock.unlock(); return }
            let oversized = data.count > limit - value.data.count
            if oversized { value.error = BoundedResponseError.tooLarge(limit) }
            else if value.error == nil { value.data.append(data) }
            pending[dataTask.taskIdentifier] = value
            lock.unlock()
            if oversized { dataTask.cancel() }
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock(); let value = pending.removeValue(forKey: task.taskIdentifier); lock.unlock()
            guard let value else { return }
            if let failure = value.error ?? error { value.continuation.resume(throwing: failure) }
            else if let response = value.response { value.continuation.resume(returning: (value.data, response)) }
            else { value.continuation.resume(throwing: URLError(.badServerResponse)) }
        }
    }
}

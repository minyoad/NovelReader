import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import NovelKit

private final class LimitedResponseProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        let headers = path == "/header" ? ["Content-Length": "1000000"] : [:]
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        if path == "/slow" { return }
        client?.urlProtocol(self, didLoad: Data("1234".utf8))
        client?.urlProtocol(self, didLoad: Data((path == "/fragments" ? "567890abcdef" : "56").utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

struct BoundedDataSessionTests {
    private func session() -> BoundedDataSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LimitedResponseProtocol.self]
        return BoundedDataSession(configuration: config, maximumBytes: 10)
    }
    @Test func normalResponsePreservesAllBytes() async throws {
        let (data, response) = try await session().data(for: URLRequest(url: URL(string: "https://test/small")!))
        #expect(data == Data("123456".utf8))
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
    }
    @Test func contentLengthAndChunkedBodiesAreLimited() async {
        for path in ["header", "fragments"] {
            await #expect(throws: BoundedResponseError.self) {
                _ = try await session().data(for: URLRequest(url: URL(string: "https://test/\(path)")!))
            }
        }
    }
    @Test func cancellationEndsTheWaitingTask() async throws {
        let client = session()
        let task = Task { try await client.data(for: URLRequest(url: URL(string: "https://test/slow")!)) }
        try await Task.sleep(for: .milliseconds(20))
        task.cancel()
        await #expect(throws: (any Error).self) { _ = try await task.value }
    }
}

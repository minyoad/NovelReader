import Foundation
import Testing
@testable import NovelKit

struct AIRequestSchedulerTests {
    actor Gate {
        var ready = false
        var continuation: CheckedContinuation<Void, Never>?
        func wait() async { await withCheckedContinuation { continuation = $0; ready = true } }
        func open() { continuation?.resume(); continuation = nil }
    }
    actor Order {
        var values: [Int] = []
        func add(_ value: Int) { values.append(value) }
    }
    @Test func foregroundJumpsQueuedBackgroundAndCancellationDoesNotLeakSlots() async throws {
        let scheduler = AIRequestScheduler(limit: 1), gate = Gate(), order = Order()
        let first = Task { try await scheduler.run { await gate.wait(); await order.add(0) } }
        while !(await gate.ready) { await Task.yield() }
        let background = Task { try await scheduler.run(priority: .background) { await order.add(2) } }
        while await scheduler.queuedRequestCount < 1 { await Task.yield() }
        let foreground = Task { try await scheduler.run { await order.add(1) } }
        while await scheduler.queuedRequestCount < 2 { await Task.yield() }
        let cancelled = Task { try await scheduler.run { await order.add(99) } }
        while await scheduler.queuedRequestCount < 3 { await Task.yield() }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        await gate.open()
        try await first.value
        try await foreground.value
        try await background.value
        #expect(await order.values == [0, 1, 2])
        let value = try await scheduler.run { 42 }
        #expect(value == 42)
    }
}

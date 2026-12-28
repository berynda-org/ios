import Foundation

/// A one-shot rendezvous. Both signals are buffered so either task can arrive first.
actor RequestGate {
    private let start = AsyncStream<Void>.makeStream()
    private let finish = AsyncStream<Void>.makeStream()
    private var entered = false

    nonisolated func signal() { start.continuation.finish() }
    nonisolated func release() { finish.continuation.finish() }

    func pauseFirst() async {
        guard !entered else { return }
        entered = true
        signal()
        for await _ in finish.stream {}
    }

    private struct RequestDidNotStart: Error {}

    func waitForStart() async throws {
        let stream = start.stream
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { for await _ in stream {} }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                throw RequestDidNotStart()
            }
            defer { group.cancelAll() }
            do { try await group.next() } catch {
                release()
                throw error
            }
        }
    }
}

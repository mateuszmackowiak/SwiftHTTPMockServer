//
//
//  Created by Mateusz
//

import Foundation

/// Tracks request-handling tasks running off the event loop, so `MockServer.stop()` can cancel them
/// and wait for them before shutting the event loop down. Otherwise a late task would try to
/// schedule its response write on an already shut-down event loop.
final class InFlightRequests: @unchecked Sendable {
    private let lock = NSLock()
    private let group = DispatchGroup()
    private var tasks: [UInt64: Task<Void, Never>] = [:]
    private var nextID: UInt64 = 0

    func run(_ operation: @escaping @Sendable () async -> Void) {
        group.enter()
        lock.withLock {
            let id = nextID
            nextID += 1
            // Created under the lock, so the task's own removal cannot run before the insertion.
            tasks[id] = Task {
                await operation()
                self.finish(id)
            }
        }
    }

    /// Cancels all running tasks and blocks until they finish or `timeout` elapses.
    func cancelAllAndWait(timeout: TimeInterval) {
        let running = lock.withLock { Array(tasks.values) }
        running.forEach { $0.cancel() }
        _ = group.wait(timeout: .now() + timeout)
    }

    private func finish(_ id: UInt64) {
        lock.withLock { _ = tasks.removeValue(forKey: id) }
        group.leave()
    }
}

import AutoColorCore
import Foundation
import os

/// C.4 backpressure: bounds in-flight GPU frames (and, separately, output-pool buffers) with exactly-once permits.
///
/// Ownership protocol: the submitting task owns a permit until command-buffer submission and releases it on every
/// early exit. Before `commit` it installs a completion handler and hands the permit to it (`transferToCompletion`);
/// only GPU completion then releases it. Releasing twice is a no-op that is recorded (`duplicateReleases`).
package actor CapacityController {
    /// An exactly-once capacity permit.
    package final class Permit: Sendable {
        private let released = OSAllocatedUnfairLock(initialState: false)
        private let controller: CapacityController
        package let id: UInt64

        init(controller: CapacityController, id: UInt64) {
            self.controller = controller
            self.id = id
        }

        /// Releases capacity. Safe to call from any thread (e.g. a Metal completion handler); only the first call counts.
        package func release() {
            let first = released.withLock { wasReleased -> Bool in
                defer { wasReleased = true }
                return !wasReleased
            }
            let controller = controller
            Task { await controller.didRelease(first: first) }
        }

        package var isReleased: Bool { released.withLock { $0 } }
    }

    package let limit: Int
    private(set) package var available: Int
    private(set) package var duplicateReleases = 0
    private var nextID: UInt64 = 0
    private var waiters: [(id: UInt64, continuation: CheckedContinuation<Void, Error>)] = []
    private var waiterID: UInt64 = 0

    package init(limit: Int) {
        self.limit = max(1, limit)
        available = max(1, limit)
    }

    /// Acquires a permit, suspending while at capacity. Cancellable: a cancelled waiter throws `.cancelled` and
    /// never takes capacity.
    package func acquire() async throws -> Permit {
        try Task.checkCancellation()
        if available == 0 {
            waiterID += 1
            let id = waiterID
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                    waiters.append((id, c))
                }
            } onCancel: {
                Task { await self.cancelWaiter(id) }
            }
        } else {
            available -= 1
        }
        nextID += 1
        return Permit(controller: self, id: nextID)
    }

    private func cancelWaiter(_ id: UInt64) {
        guard let i = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: i).continuation.resume(throwing: AutoColorError.cancelled)
    }

    fileprivate func didRelease(first: Bool) {
        guard first else {
            duplicateReleases += 1
            return
        }
        if !waiters.isEmpty {
            // Hand capacity directly to the oldest waiter.
            waiters.removeFirst().continuation.resume()
        } else {
            available = min(available + 1, limit)
        }
    }

    /// Waits until every permit has been released (used at end of export).
    package func drain() async {
        while available < limit || !waiters.isEmpty { await Task.yield() }
    }
}

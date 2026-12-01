import Foundation
import os

/// Cooperative cancellation for the mesh and toolpath parsers.
///
/// Parsers poll this at loop boundaries and abort with `CancellationError`. Quick Look
/// cancels the token on dismissal so a multi-million-triangle parse stops instead of
/// running to completion for a preview nobody will see.
public final class ParseCancellation: Sendable {
    /// Work items between polls. Large enough that the lock acquisition is noise against
    /// the per-item parse cost, small enough to abort within a few milliseconds.
    public static let checkStride = 1 << 16

    private let flag = OSAllocatedUnfairLock(initialState: false)
    private let deadlineUptimeNanoseconds: UInt64?

    public init() {
        deadlineUptimeNanoseconds = nil
    }

    /// A token that also reports cancelled once `timeout` seconds have elapsed, for callers
    /// such as the thumbnail extension that have no dismissal event to cancel on.
    public init(timeout: TimeInterval) {
        if timeout.isNaN || timeout <= 0 {
            deadlineUptimeNanoseconds = 0
        } else if timeout == .infinity {
            deadlineUptimeNanoseconds = nil
        } else {
            // Clamp to ~100 years so Double -> UInt64 and uptime addition never trap.
            let clampedSeconds = min(timeout, 3_153_600_000)
            let nanoseconds = UInt64((clampedSeconds * 1_000_000_000).rounded(.down))
            let now = DispatchTime.now().uptimeNanoseconds
            let (deadline, overflow) = now.addingReportingOverflow(nanoseconds)
            deadlineUptimeNanoseconds = overflow ? UInt64.max : deadline
        }
    }

    public func cancel() {
        flag.withLock { $0 = true }
    }

    public var isCancelled: Bool {
        if let deadlineUptimeNanoseconds, DispatchTime.now().uptimeNanoseconds >= deadlineUptimeNanoseconds {
            return true
        }
        return flag.withLock { $0 }
    }

    public func check() throws {
        if isCancelled {
            throw CancellationError()
        }
    }
}

/// Amortizes cancellation polling across a hot loop: decrements a local counter and only
/// touches the shared flag once per ``ParseCancellation/checkStride`` items.
struct CancellationPoller {
    private let cancellation: ParseCancellation?
    private var remaining: Int

    init(_ cancellation: ParseCancellation?) {
        self.cancellation = cancellation
        // Poll on the first tick so a token cancelled before the parse started aborts at
        // once instead of after a full stride of work.
        remaining = 1
    }

    @inline(__always)
    mutating func tick() throws {
        remaining -= 1
        guard remaining <= 0 else { return }
        remaining = ParseCancellation.checkStride
        try cancellation?.check()
    }

    /// Variant for `DispatchQueue.concurrentPerform` bodies, which cannot throw. Callers
    /// return early from the chunk and re-check the token after the barrier.
    @inline(__always)
    mutating func tickIsCancelled() -> Bool {
        remaining -= 1
        guard remaining <= 0 else { return false }
        remaining = ParseCancellation.checkStride
        return cancellation?.isCancelled ?? false
    }
}

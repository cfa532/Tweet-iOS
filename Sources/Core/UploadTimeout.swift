//
//  UploadTimeout.swift
//  Tweet
//
//  Foundation only, so scripts/test_upload_timeout.sh can compile it alone.
//

import Foundation

/// The time one upload stage may go without progress, shared by all its attempts.
/// It does not limit the total: a slow link can need far longer than any fixed
/// time for a large video.
final class UploadDeadline: @unchecked Sendable {
    private let budget: Duration
    private let lock = NSLock()
    private var end: ContinuousClock.Instant
    private var mostBytes: [String: Int64] = [:]

    init(budget: TimeInterval) {
        self.budget = .seconds(budget)
        end = ContinuousClock.now.advanced(by: self.budget)
    }

    var limit: ContinuousClock.Instant { lock.withLock { end } }

    var hasExpired: Bool { ContinuousClock.now >= limit }

    var remaining: TimeInterval {
        let parts = ContinuousClock.now.duration(to: limit).components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    /// Restarts the budget after confirmed progress. An expired stage stays expired.
    func progressed() {
        lock.withLock { restart() }
    }

    /// `bytes` is how much of `file` has been sent. A retry sends the same bytes
    /// again, so only a new maximum is progress.
    func progressed(bytes: Int64, of file: String) {
        lock.withLock {
            guard bytes > mostBytes[file, default: 0] else { return }
            mostBytes[file] = bytes
            restart()
        }
    }

    private func restart() {
        let now = ContinuousClock.now
        if now < end { end = now.advanced(by: budget) }
    }
}

enum UploadTimeout {
    // The pool retains a session per (URL, timeout). Use whole-minute size
    // bands so different file sizes can share clients.
    // Allow one minute per started MiB through 5 MiB. The 100 MiB tier
    // also covers larger inputs without changing upload eligibility.
    static func attachment(bytes: Int64?) -> TimeInterval {
        let mib: Int64 = 1024 * 1024
        guard let bytes else { return 4 * 60 }
        switch bytes {
        case ...(5 * mib):    return max(1, ceil(Double(bytes) / Double(mib))) * 60
        case ...(20 * mib):   return 6 * 60
        case ...(50 * mib):   return 8 * 60
        default:              return 10 * 60
        }
    }

    static let json: TimeInterval = 60

    // Bounds a new post's server conversion however long it reports running.
    // TweetWeb allows the same hour.
    static let videoProcessing: TimeInterval = 60 * 60

    // Inherited by route lookup, session negotiation and every RPC in this
    // stage. The pool still has a finite set of timeout classes.
    @TaskLocal static var deadline: UploadDeadline?

    // Cancel only this stage, never the queue worker. Await its cleanup so a
    // late receipt cannot overwrite a newer checkpoint or race manual retry.
    @MainActor
    static func run<T: Sendable>(
        within stage: UploadDeadline?,
        operation: @escaping @MainActor @Sendable () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        guard let stage else { return try await operation() }
        guard !stage.hasExpired else { throw URLError(.timedOut) }
        let work = Task { @MainActor in
            try await $deadline.withValue(stage) {
                try Task.checkCancellation()
                return try await operation()
            }
        }
        let timer = Task { @MainActor in
            // Progress moves the limit, so check it again after each wait.
            while !stage.hasExpired {
                do { try await Task.sleep(until: stage.limit, clock: .continuous) } catch { return }
            }
            work.cancel()
        }
        defer { timer.cancel() }
        do {
            return try await withTaskCancellationHandler {
                try await work.value
            } onCancel: {
                work.cancel()
            }
        } catch {
            try Task.checkCancellation()
            if stage.hasExpired { throw URLError(.timedOut) }
            throw error
        }
    }
}

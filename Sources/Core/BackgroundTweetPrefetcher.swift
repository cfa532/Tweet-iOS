//
//  BackgroundTweetPrefetcher.swift
//  Tweet
//
//  Warms a tweet list's cache while the user is on it: the main feed, a profile's
//  tweets, and a user's bookmark and favorite lists.
//
//  The visible list only fetches the page the user has scrolled to. This walks ahead of
//  them — one page at a time, and only while the network is otherwise quiet — so the
//  pages they have not reached yet are already in Core Data when they get there.
//
//  Pages decode to TweetRecord and write Core Data without creating Tweet singletons
//  or growing the visible list. Their authors are then warmed one at a time through
//  the ordinary user cache, waiting for spare bandwidth before each read. Avatar bytes
//  belong to the table's bounded directional idle preload, not this page read-ahead.
//
//  One list is warmed at a time: the one the user most recently opened. Each list keeps
//  its own cursor for the session, so returning to a list resumes where its read-ahead
//  stopped. Read-ahead runs until the backend returns a short page. Cache size is
//  bounded by TweetCacheManager's own row cap and 30-day expiry, not by anything here.
//

import Foundation
import UIKit

@MainActor
final class BackgroundTweetPrefetcher {
    static let shared = BackgroundTweetPrefetcher()

    /// A list the read-ahead can warm.
    enum Feed: Hashable, CustomStringConvertible {
        /// The app user's following feed.
        case main(appUserId: String)
        /// A user's own tweets, as their profile lists them.
        case profile(userId: String)
        /// A user's bookmark or favorite list.
        case savedList(userId: String, type: UserContentType)

        var description: String {
            switch self {
            case .main: return "main feed"
            case .profile(let userId): return "profile \(userId.prefix(8))"
            case .savedList(let userId, let type):
                return "\(type == .BOOKMARKS ? "bookmarks" : "favorites") \(userId.prefix(8))"
            }
        }
    }

    private struct Cursor {
        /// The next page to read.
        var nextPage: UInt = 0
        /// The backend has run out of pages.
        var isExhausted = false
    }

    private static let pageSize: UInt = 20
    /// How often to re-check the network while something else is downloading.
    private static let busyPollInterval: Duration = .seconds(3)
    /// Breathing room between two prefetched pages, so a burst of RPCs can never line
    /// up with the user starting to scroll.
    private static let pageInterval: Duration = .seconds(1)
    private static let maxConsecutiveFailures = 3

    /// How far each list's read-ahead has reached. Session-scoped: a list resumes across
    /// visits and starts over only on `reset()`.
    private var cursors: [Feed: Cursor] = [:]
    /// The list being warmed, if any.
    private var activeFeed: Feed?
    private var task: Task<Void, Never>?
    /// Bumped whenever `task` is replaced, so a finishing task can tell whether it is
    /// still the current one.
    private var generation = 0

    private init() {}

    /// Warm the app user's following feed. Called when the main feed appears.
    func prefetchMainFeed() {
        let appUser = HproseInstance.shared.appUser
        // A guest's main feed is served by fetchUserTweets against the alpha account,
        // not by get_tweet_feed. Prefetching the feed entry for a guest would cache rows
        // under the main-feed key that the visible list never asked for.
        guard !appUser.isGuest else { return }

        start(.main(appUserId: appUser.mid)) { page, pageSize in
            try await HproseInstance.shared.cacheMainFeedPage(pageNumber: page, pageSize: pageSize)
        }
    }

    /// Warm a user's tweets. Called when their profile list appears.
    func prefetchProfile(of user: User) {
        let userId = user.mid
        start(.profile(userId: userId)) { page, pageSize in
            // Read per page: the route can change while the read-ahead runs.
            try await HproseInstance.shared.cacheUserTweetsPage(
                userId: userId,
                readNodeURL: user.baseUrl,
                pageNumber: page,
                pageSize: pageSize
            )
        }
    }

    /// Warm a user's bookmark or favorite list. Called when that list appears.
    func prefetchSavedList(of user: User, type: UserContentType) {
        let userId = user.mid
        start(.savedList(userId: userId, type: type)) { page, pageSize in
            try await HproseInstance.shared.cacheSavedListPage(
                userId: userId,
                accessRoute: UserRoutes.shared.accessRoute(for: userId),
                type: type,
                pageNumber: page,
                pageSize: pageSize
            )
        }
    }

    /// Stop warming `feed` if it is the list being warmed. Called when a profile or
    /// saved list disappears: its pages are only worth reading while the user is on it.
    /// Its cursor is kept, so the read-ahead resumes if the user comes back.
    func stop(_ feed: Feed) {
        guard activeFeed == feed else { return }
        replaceTask(with: nil)
        activeFeed = nil
    }

    /// Stop and forget every cursor. Called when the session they belong to ends
    /// (logout), so the next account does not inherit them.
    func reset() {
        replaceTask(with: nil)
        activeFeed = nil
        cursors.removeAll()
    }

    /// Switch the read-ahead to `feed`. Whatever was being warmed stops; its cursor is kept.
    private func start(_ feed: Feed, fetchPage: @escaping @MainActor (UInt, UInt) async throws -> HproseInstance.CachedTweetPage) {
        if activeFeed == feed, task != nil { return }
        activeFeed = feed
        guard cursors[feed]?.isExhausted != true else {
            replaceTask(with: nil)
            return
        }
        replaceTask(with: { [weak self] in
            await self?.run(feed, fetchPage: fetchPage)
        })
    }

    private func replaceTask(with body: (@MainActor () async -> Void)?) {
        task?.cancel()
        task = nil
        generation += 1
        guard let body else { return }
        let taskGeneration = generation
        task = Task { [weak self] in
            await body()
            guard let self, self.generation == taskGeneration else { return }
            self.task = nil
        }
    }

    // MARK: - The loop

    private func run(_ feed: Feed, fetchPage: @MainActor (UInt, UInt) async throws -> HproseInstance.CachedTweetPage) async {
        var consecutiveFailures = 0

        while !Task.isCancelled, cursors[feed]?.isExhausted != true {
            guard await waitForQuietNetwork() else { return }

            let page = cursors[feed]?.nextPage ?? 0
            do {
                let result = try await fetchPage(page, Self.pageSize)
                for authorId in result.authorIds.sorted() {
                    guard await waitForQuietNetwork() else { return }
                    do {
                        _ = try await HproseInstance.shared.preloadTweetAuthor(authorId)
                    } catch {
                        guard !Task.isCancelled else { return }
                        print("⚠️ [PREFETCH] Author \(authorId.prefix(8)) failed: \(error)")
                    }
                }
                let rowCount = result.rowCount
                // Cancelled mid-read: reset() may have dropped this cursor, and a stale
                // write would recreate it.
                guard !Task.isCancelled else { return }
                // A short page is the backend's end-of-feed signal — the same rule
                // TweetListView's pagination uses.
                let isExhausted = rowCount < Int(Self.pageSize)
                cursors[feed] = Cursor(nextPage: page + 1, isExhausted: isExhausted)
                consecutiveFailures = 0
                if isExhausted {
                    print("🧊 [PREFETCH] \(feed) page \(page) → \(rowCount) row(s), feed exhausted")
                    return
                }
                print("🧊 [PREFETCH] \(feed) page \(page) → \(rowCount) row(s) cached")
            } catch {
                guard !Task.isCancelled else { return }
                consecutiveFailures += 1
                print("⚠️ [PREFETCH] \(feed) page \(page) failed (\(consecutiveFailures)/\(Self.maxConsecutiveFailures)): \(error)")
                guard consecutiveFailures < Self.maxConsecutiveFailures else { return }
            }

            do {
                try await Task.sleep(for: Self.pageInterval)
            } catch {
                return
            }
        }
    }

    // MARK: - Traffic gate

    /// Suspends until nothing else is using the network. Returns false if the task was
    /// cancelled while waiting.
    private func waitForQuietNetwork() async -> Bool {
        while !Task.isCancelled {
            if await isTrafficLow() { return true }
            do {
                try await Task.sleep(for: Self.busyPollInterval)
            } catch {
                return false
            }
        }
        return false
    }

    private func isTrafficLow() async -> Bool {
        // Backgrounded: MemoryCapManager is releasing caches, and the app should not be
        // opening connections the user did not ask for.
        guard UIApplication.shared.applicationState == .active else { return false }
        // Before initialization completes the app user's route is not settled.
        guard HproseInstance.shared.isAppInitialized else { return false }
        // Images the user can actually see come first, as does video player setup.
        guard GlobalImageLoadManager.shared.activeLoadCount == 0 else { return false }
        guard VideoLoadingManager.shared.activeLoadingCount == 0 else { return false }
        // Posts, comments and messages: attachment transfers, video conversion and the
        // publish RPC, which can hold the author's node for minutes while it commits.
        guard !UploadProgressManager.shared.hasActiveOrQueuedUploads else { return false }
        // Any request the user is waiting on — feed pages, comments, profiles, writes.
        guard HproseTransport.foregroundInFlightCount == 0 else { return false }
        // Video is the app's real bandwidth consumer. Defer to the judgement it already
        // makes about its own preloads: bandwidth is spare once the primary and every
        // visible player has the buffer it wants.
        return NodePoolRegistry.shared.hasSpareBandwidth()
    }
}

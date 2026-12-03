import CoreData
import Foundation
import UIKit

final class TweetCacheManager: @unchecked Sendable {
    static let shared = TweetCacheManager()
    private static let savedListOrderBaseTime = Date(timeIntervalSince1970: 4_102_444_800) // 2100-01-01
    private static let savedListOrderStep: TimeInterval = 0.001

    static func mainFeedCacheKey(appUserId: String) -> String {
        "main_feed_\(appUserId)"
    }

    static func bookmarkCacheKey(userId: String) -> String {
        "\(UserContentType.BOOKMARKS.rawValue)_\(userId)"
    }

    static func favoriteCacheKey(userId: String) -> String {
        "\(UserContentType.FAVORITES.rawValue)_\(userId)"
    }

    static func savedListCacheTime(page: UInt, index: Int, pageSize: UInt) -> Date {
        let globalIndex = Int(page * pageSize) + index
        return savedListOrderBaseTime.addingTimeInterval(-TimeInterval(globalIndex) * savedListOrderStep)
    }

    private static func savedListPageTimeBounds(page: UInt, pageSize: UInt) -> (upper: Date, lower: Date) {
        let startIndex = Int(page * pageSize)
        let endIndex = startIndex + Int(pageSize)
        return (
            savedListOrderBaseTime.addingTimeInterval(-TimeInterval(startIndex) * savedListOrderStep),
            savedListOrderBaseTime.addingTimeInterval(-TimeInterval(endIndex) * savedListOrderStep)
        )
    }

    private let coreDataManager = CoreDataManager.shared
    // 30 days, matching Android's TweetCacheManager.CACHE_EXPIRATION_TIME. Comment lists
    // are cached as tweets bucketed under their parent's mid, so they expire on this clock
    // too — keeping both clients' cached content on the same lifetime.
    private let maxCacheAge: TimeInterval = 30 * 24 * 60 * 60
    private let maxCacheSize: Int = 5000 // Maximum number of tweets to cache
    private nonisolated(unsafe) var cleanupTimer: Timer?
    
    // Track last access time for tweets (in memory, persisted to UserDefaults).
    // TweetCacheManager is @unchecked Sendable; all access to this dict goes through
    // locked helpers so a future off-main caller can't race the dict.
    private var tweetAccessTimes: [String: Date] = [:]
    private let accessTimesLock = NSLock()
    private let accessTimesKey = "TweetAccessTimes"

    // saveUser persists on the Core Data queue. Keep the accepted write time in
    // memory as well so a burst of callers cannot observe the old Core Data
    // timestamp and start another user refresh while that save is still queued.
    private let userCacheLifetime: TimeInterval = 30 * 60
    private var userCacheWriteTimes: [String: Date] = [:]
    private let userCacheWriteTimesLock = NSLock()

    private func isBlockedByDeletion(_ record: TweetRecord) -> Bool {
        TweetDeletionRegistry.shared.isDeleted(record.mid)
    }

    @MainActor
    private func isBlockedByDeletion(_ tweet: Tweet) -> Bool {
        isBlockedByDeletion(TweetRecord(tweet: tweet))
    }

    private func lockedAccessTime(for id: String) -> Date? {
        accessTimesLock.lock(); defer { accessTimesLock.unlock() }
        return tweetAccessTimes[id]
    }
    private func lockedSetAccessTime(_ date: Date, for id: String) {
        accessTimesLock.lock(); defer { accessTimesLock.unlock() }
        tweetAccessTimes[id] = date
    }
    private func lockedAccessCount() -> Int {
        accessTimesLock.lock(); defer { accessTimesLock.unlock() }
        return tweetAccessTimes.count
    }
    private func lockedRemoveAccessTime(for id: String) {
        accessTimesLock.lock(); defer { accessTimesLock.unlock() }
        tweetAccessTimes.removeValue(forKey: id)
    }
    private func lockedClearAccessTimes() {
        accessTimesLock.lock(); defer { accessTimesLock.unlock() }
        tweetAccessTimes.removeAll()
    }
    private func lockedSnapshotAccessTimes() -> [String: Date] {
        accessTimesLock.lock(); defer { accessTimesLock.unlock() }
        return tweetAccessTimes
    }
    private func lockedSetAccessTimes(_ times: [String: Date]) {
        accessTimesLock.lock(); defer { accessTimesLock.unlock() }
        tweetAccessTimes = times
    }

    private func lockedUserCacheWriteTime(for id: String) -> Date? {
        userCacheWriteTimesLock.lock(); defer { userCacheWriteTimesLock.unlock() }
        return userCacheWriteTimes[id]
    }

    private func lockedSetUserCacheWriteTime(_ date: Date, for id: String) {
        userCacheWriteTimesLock.lock(); defer { userCacheWriteTimesLock.unlock() }
        userCacheWriteTimes[id] = date
    }

    private func lockedRemoveUserCacheWriteTime(for id: String) {
        userCacheWriteTimesLock.lock(); defer { userCacheWriteTimesLock.unlock() }
        userCacheWriteTimes.removeValue(forKey: id)
    }

    private func lockedClearUserCacheWriteTimes() {
        userCacheWriteTimesLock.lock(); defer { userCacheWriteTimesLock.unlock() }
        userCacheWriteTimes.removeAll()
    }

    private init() {
        // Load access times from UserDefaults
        loadAccessTimes()
        
        // Set up periodic cleanup
        setupPeriodicCleanup()

        wipeCachedCommentListsOnce()
    }

    private static let commentListsWipedKey = "commentListsWipedAfterDeletionFix"

    /// One-time removal of every cached comment list, for comments deleted before the
    /// deletion fix of Dec 2026. Those rows stayed in their lists, and the comment merge
    /// never drops a row, so a deleted comment kept showing until the cache expired.
    /// A list is keyed by its parent's mid and every comment carries that parent in
    /// `parentTweetId`, so one row filed under its own parent identifies the whole list.
    /// Lists refill from the server the next time their detail screen opens.
    private func wipeCachedCommentListsOnce() {
        guard !UserDefaults.standard.bool(forKey: Self.commentListsWipedKey) else { return }
        context.perform { [self] in
            let request: NSFetchRequest<CDTweet> = CDTweet.fetchRequest()
            guard let rows = try? context.fetch(request) else { return }

            var listKeys = Set<String>()
            for row in rows {
                guard let uid = row.uid, !listKeys.contains(uid),
                      let record = try? decodeTweetRecord(from: row),
                      record.parentTweetId == uid else { continue }
                listKeys.insert(uid)
            }

            var removed = 0
            for row in rows where row.uid.map(listKeys.contains) == true {
                context.delete(row)
                removed += 1
            }
            do {
                if context.hasChanges { try context.save() }
                UserDefaults.standard.set(true, forKey: Self.commentListsWipedKey)
                print("DEBUG: [TweetCacheManager] Wiped \(removed) rows from \(listKeys.count) cached comment lists")
            } catch {
                print("ERROR: [TweetCacheManager] Cached comment list wipe failed: \(error)")
            }
        }
    }

    deinit {
        cleanupTimer?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }
    
    private func setupPeriodicCleanup() {
        // Clean up every hour
        cleanupTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            self?.performPeriodicCleanup()
        }
    }
    
    // Load access times from UserDefaults
    private func loadAccessTimes() {
        if let data = UserDefaults.standard.data(forKey: accessTimesKey),
           let times = try? JSONDecoder().decode([String: Date].self, from: data) {
            lockedSetAccessTimes(times)
            print("DEBUG: [TweetCacheManager] Loaded \(times.count) tweet access times")
        }
    }
    
    // Save access times to UserDefaults
    private func saveAccessTimes() {
        if let data = try? JSONEncoder().encode(lockedSnapshotAccessTimes()) {
            UserDefaults.standard.set(data, forKey: accessTimesKey)
        }
    }
    
    // Mark tweet as accessed (called when tweet is viewed)
    func markTweetAccessed(_ tweetId: String) {
        lockedSetAccessTime(Date(), for: tweetId)
        // Save periodically, not on every access (performance)
        if lockedAccessCount() % 20 == 0 {
            saveAccessTimes()
        }
    }
    
    private func performPeriodicCleanup() {
        // perform (not performAndWait): the hourly timer fires on the main run loop and
        // cleanup has no completion dependency, so don't block main on the CoreData queue.
        context.perform { [self] in
            // Delete expired tweets (30 days old, excluding private tweets)
            deleteExpiredTweets()
            
            // Save access times after cleanup
            saveAccessTimes()
            
            trimCacheToSizeLimit()
        }
    }

    /// Enforce `maxCacheSize` by dropping the least recently cached rows.
    ///
    /// This previously set `fetchLimit = maxCacheSize` and then tested
    /// `count > maxCacheSize`, which the limit itself made impossible — the cap had
    /// never deleted a single row, leaving the 30-day expiry as the only bound on cache
    /// growth. Counting first and fetching only the excess also avoids faulting in every
    /// cached tweet, blob included, just to trim a handful off the end.
    ///
    /// Permanence follows the same rule as `deleteExpiredTweets`: private tweets and
    /// rows belonging to a bookmark or favorite list are never trimmed, so the cache can
    /// legitimately sit above the cap.
    ///
    /// Rows only — no media is deleted here. A row is one (tweet, cache key) pair and a
    /// tweet usually has several, so a trimmed row is no evidence its media is unused.
    /// Video and image caches are reclaimed on their own schedules by
    /// DiskCacheCleanupManager and ImageCacheManager.
    private func trimCacheToSizeLimit() {
        let totalRequest: NSFetchRequest<CDTweet> = CDTweet.fetchRequest()
        let total = (try? context.count(for: totalRequest)) ?? 0
        guard total > maxCacheSize else { return }

        let request: NSFetchRequest<CDTweet> = CDTweet.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(key: "timeCached", ascending: true)]
        request.fetchLimit = total - maxCacheSize
        guard let candidates = try? context.fetch(request), !candidates.isEmpty else { return }

        var deletedTweetIds: Set<String> = []
        for cdTweet in candidates {
            guard let tweetId = cdTweet.tid,
                  let record = try? decodeTweetRecord(from: cdTweet) else { continue }

            let isBookmarkOrFavorite = cdTweet.uid?.hasPrefix("bookmark_list_") == true
                || cdTweet.uid?.hasPrefix("favorite_list_") == true
            if record.isPrivate == true || isBookmarkOrFavorite { continue }

            context.delete(cdTweet)
            deletedTweetIds.insert(tweetId)
        }

        guard !deletedTweetIds.isEmpty else { return }
        try? context.save()

        // Access times and measured heights are keyed by tweet, not by row, so they may
        // only be dropped once a tweet's last row is gone.
        let survivorRequest: NSFetchRequest<CDTweet> = CDTweet.fetchRequest()
        survivorRequest.predicate = NSPredicate(format: "tid IN %@", deletedTweetIds)
        let survivingIds = Set(((try? context.fetch(survivorRequest)) ?? []).compactMap { $0.tid })
        let fullyRemovedIds = deletedTweetIds.subtracting(survivingIds)

        print("DEBUG: [TweetCacheManager] Trimmed \(deletedTweetIds.count) cached row(s) over the \(maxCacheSize) cap (\(total) before)")

        guard !fullyRemovedIds.isEmpty else { return }
        for tweetId in fullyRemovedIds {
            lockedRemoveAccessTime(for: tweetId)
        }
        saveAccessTimes()
        Task { @MainActor in
            for tweetId in fullyRemovedIds {
                self.clearHeightCache(for: tweetId)
            }
        }
    }
    
    var context: NSManagedObjectContext { coreDataManager.cacheContext }
    private var readContext: NSManagedObjectContext { coreDataManager.cacheReadContext }
    
    // MARK: - Media Cleanup

    @MainActor
    private func clearHeightCache(for tweetId: String) {
        if let tweet = Tweet.getInstance(for: tweetId) {
            // Clears the typeset string and the measured text height too — a cached
            // payload that changed means the body changed, so the row must re-typeset,
            // not just re-measure.
            tweet.invalidateRenderCaches()
        } else {
            TweetHeightCache.shared.removeHeight(for: tweetId)
            TweetHeightPrewarmer.shared.invalidate(tweetId: tweetId)
        }
    }

    /// Delete media files associated with a tweet
    @MainActor
    private func deleteMediaForTweet(_ tweet: Tweet) {
        // Collect all media IDs from attachments
        var mediaIds: [String] = []
        
        if let attachments = tweet.attachments {
            for attachment in attachments {
                mediaIds.append(attachment.mid)
            }
        }
        
        if mediaIds.isEmpty { return }
        
        print("DEBUG: [TweetCacheManager] Deleting \(mediaIds.count) media files for tweet \(tweet.mid)")
        
        // Delete from SharedAssetCache (videos/audio) on main actor
        Task { @MainActor in
            for mediaId in mediaIds {
                SharedAssetCache.shared.clearAssetCache(for: mediaId)
            }
        }
        
        // Delete from ImageCacheManager (images)
        for mediaId in mediaIds {
            ImageCacheManager.shared.clearCache(for: mediaId)
        }
    }

    // MARK: - Permanent media

    /// Media that automatic cleanup must never delete: attachments of private posts and
    /// of posts on any bookmark or favorite list. Only a manual "Clear Media Cache"
    /// (manualClearAllCache) removes them; logout keeps them.
    ///
    /// Read from the saved post cache, whose bookmark/favorite/private rows survive
    /// relaunches and logouts. The previous in-memory list was filled only when those
    /// lists were loaded during the session, so cleanups that ran at launch saw it
    /// empty and could delete bookmarked media.
    func permanentMediaIDs() async -> Set<String> {
        await context.perform { [self] in permanentMediaIDsOnContextQueue() }
    }

    /// Call only on `context`'s queue.
    private func permanentMediaIDsOnContextQueue() -> Set<String> {
        let request: NSFetchRequest<CDTweet> = CDTweet.fetchRequest()
        guard let rows = try? context.fetch(request) else { return [] }
        var ids = Set<String>()
        for cdTweet in rows {
            guard let record = try? decodeTweetRecord(from: cdTweet) else { continue }
            let isBookmarkOrFavorite = cdTweet.uid?.hasPrefix("bookmark_list_") == true
                || cdTweet.uid?.hasPrefix("favorite_list_") == true
            guard record.isPrivate == true || isBookmarkOrFavorite else { continue }
            for attachment in record.attachments ?? [] where !attachment.mid.isEmpty {
                ids.insert(attachment.mid)
            }
        }
        return ids
    }

    /// Deletes the cached media of an expired post, except media a permanent post also
    /// uses: the same post is often cached both in a feed row and on a bookmark list.
    private func deleteMediaForTweetRecord(_ tweet: TweetRecord, keeping permanent: Set<String> = []) {
        let mediaIds = (tweet.attachments?.map(\.mid) ?? []).filter { !permanent.contains($0) }
        guard !mediaIds.isEmpty else { return }

        print("DEBUG: [TweetCacheManager] Deleting \(mediaIds.count) media files for tweet \(tweet.mid)")

        Task { @MainActor in
            for mediaId in mediaIds {
                SharedAssetCache.shared.clearAssetCache(for: mediaId)
            }
        }

        for mediaId in mediaIds {
            ImageCacheManager.shared.clearCache(for: mediaId)
        }
    }
    
    // MARK: - Manual Cleanup (Settings Screen)
    
    /// Manual cleanup from settings screen - clears everything including private tweets
    @MainActor
    func manualClearAllCache() async {
        print("DEBUG: [TweetCacheManager] Manual cache clear - clearing EVERYTHING")

        // Log initial state
        let initialTweetCount = await context.perform { [context] in
            let request: NSFetchRequest<CDTweet> = CDTweet.fetchRequest()
            return (try? context.fetch(request).count) ?? 0
        }
        print("DEBUG: [TweetCacheManager] Initial tweet count: \(initialTweetCount)")

        await context.perform { [self, context] in
            // Get all tweets
            let request: NSFetchRequest<CDTweet> = CDTweet.fetchRequest()
            if let allTweets = try? context.fetch(request) {
                print("DEBUG: [TweetCacheManager] Manual clear: deleting \(allTweets.count) tweets and their media")

                for cdTweet in allTweets {
                    // Delete associated media (clears from caches per media ID)
                    if let tweet = try? decodeTweetRecord(from: cdTweet) {
                        deleteMediaForTweetRecord(tweet)
                    }

                    // Delete tweet from CoreData
                    context.delete(cdTweet)
                }

                try? context.save()
                print("DEBUG: [TweetCacheManager] CoreData tweets deleted successfully")
            }
        }

        // Clear access times
        lockedClearAccessTimes()
        saveAccessTimes()
        print("DEBUG: [TweetCacheManager] Access times cleared")
        TweetHeightCache.shared.clearAll()
        clearAllCachedPinnedTweetIds()

        // Final sweep: clear any remaining caches that might not be tweet-associated
        Task { @MainActor in
            SharedAssetCache.shared.clearAllCaches()
            print("DEBUG: [TweetCacheManager] SharedAssetCache cleared")
        }
        ImageCacheManager.shared.clearAllCache()
        print("DEBUG: [TweetCacheManager] ImageCacheManager cleared")

        // Clear memory cache
        Tweet.clearAllInstances()
        print("DEBUG: [TweetCacheManager] Memory cache cleared")

        // Verify cleanup
        let finalTweetCount = await context.perform { [context] in
            let request: NSFetchRequest<CDTweet> = CDTweet.fetchRequest()
            return (try? context.fetch(request).count) ?? 0
        }
        print("✅ Manual cache clear complete - final tweet count: \(finalTweetCount)")
    }
    
}

// MARK: - Tweet Caching
extension TweetCacheManager {
    /// One Core Data row maps to either no list slot (skipped) or one slot in `[Tweet?]` (tweet or `nil` placeholder).
    private struct CachedTweetPayload: Sendable {
        var tweet: TweetRecord
        var author: UserRecord?
        var originalTweet: TweetRecord?
        var originalAuthor: UserRecord?
    }

    private enum CachedTweetListSlot {
        case skip
        case emit(CachedTweetPayload?)
    }

    /// Maps a cached row to a profile/main-feed list slot using the same rules as `fetchCachedTweets`.
    private func decodeTweetRecord(from cdTweet: CDTweet) throws -> TweetRecord {
        guard let tweetData = cdTweet.tweetData else {
            throw NSError(domain: "TweetCacheManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Cached tweet row has no tweetData"])
        }
        return try TweetRecord.fromCacheData(tweetData)
    }

    private func cachedUserRecord(mid: String, in context: NSManagedObjectContext) -> UserRecord? {
        let userRequest: NSFetchRequest<CDUser> = CDUser.fetchRequest()
        userRequest.predicate = NSPredicate(format: "mid == %@", mid)
        guard let cdUser = try? context.fetch(userRequest).first,
              let userData = cdUser.userData else {
            return nil
        }
        return try? UserRecord.fromCacheData(userData)
    }

    /// Maps a cached row to a profile/main-feed list slot using the same rules as `fetchCachedTweets`.
    private func cachedTweetListSlot(
        cdTweet: CDTweet,
        userId: String,
        shouldFilterByAuthorId: Bool,
        currentUserId: String?,
        in context: NSManagedObjectContext
    ) -> CachedTweetListSlot {
        do {
            let tweet = try decodeTweetRecord(from: cdTweet)

            if shouldFilterByAuthorId && tweet.authorId != userId {
                return .skip
            }

            // Comments are authored by their writer but are not top-level profile
            // tweets. Older toggle code could cache them under the writer's profile
            // key, so keep those polluted rows out of profile results.
            if shouldFilterByAuthorId && tweet.parentTweetId != nil {
                return .skip
            }

            let authorRecord = cachedUserRecord(mid: tweet.authorId, in: context)

            let isBookmarkOrFavorite = userId.hasPrefix("bookmark_list_") || userId.hasPrefix("favorite_list_")
            let embeddedTweetId = tweet.originalTweetId ?? (isBookmarkOrFavorite ? tweet.parentTweetId : nil)

            var originalTweetRecord: TweetRecord?
            var originalAuthorRecord: UserRecord?
            if let embeddedTweetId {
                let origRequest: NSFetchRequest<CDTweet> = CDTweet.fetchRequest()
                origRequest.predicate = NSPredicate(format: "tid == %@", embeddedTweetId)
                origRequest.fetchLimit = 1
                if let cdOrigTweet = try? context.fetch(origRequest).first,
                   let decodedOriginal = try? decodeTweetRecord(from: cdOrigTweet) {
                    originalTweetRecord = decodedOriginal
                    originalAuthorRecord = cachedUserRecord(mid: decodedOriginal.authorId, in: context)
                }
            }

            if tweet.timestamp.timeIntervalSince1970 <= 0 {
                print("ERROR: [TweetCacheManager] Found cached tweet with invalid timestamp: \(tweet.timestamp), skipping")
                return .emit(nil)
            }

            if tweet.isPrivate == true && !isBookmarkOrFavorite {
                if shouldFilterByAuthorId && currentUserId != nil && userId == currentUserId {
                    return .emit(CachedTweetPayload(tweet: tweet, author: authorRecord, originalTweet: originalTweetRecord, originalAuthor: originalAuthorRecord))
                } else {
                    return .skip
                }
            } else {
                return .emit(CachedTweetPayload(tweet: tweet, author: authorRecord, originalTweet: originalTweetRecord, originalAuthor: originalAuthorRecord))
            }
        } catch {
            print("Error processing tweet: \(error)")
            return .emit(nil)
        }
    }

    func fetchCachedTweets(
        for userId: String,
        page: UInt,
        pageSize: UInt,
        currentUserId: String? = nil,
        isProfileView: Bool = false
    ) async -> [Tweet?] {
        let cachedSlots = await withCheckedContinuation { (continuation: CheckedContinuation<[CachedTweetPayload?], Never>) in
            let readContext = self.readContext
            readContext.perform {
                readContext.refreshAllObjects()
                let request: NSFetchRequest<CDTweet> = CDTweet.fetchRequest()

                // For profile views: load from the profile user's cache key and filter by authorId.
                // For main feed/list views: load from the explicit list cache key, no authorId filtering.
                let shouldFilterByAuthorId = isProfileView

                // For bookmarks and favorites, sort by timeCached (when bookmarked/favorited)
                // For other types, sort by timestamp (tweet creation time)
                let isBookmarkOrFavorite = userId.hasPrefix("bookmark_list_") || userId.hasPrefix("favorite_list_")
                if isBookmarkOrFavorite {
                    let bounds = Self.savedListPageTimeBounds(page: page, pageSize: pageSize)
                    request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                        NSPredicate(format: "uid == %@", userId),
                        NSPredicate(format: "timeCached <= %@", bounds.upper as NSDate),
                        NSPredicate(format: "timeCached > %@", bounds.lower as NSDate)
                    ])
                    request.sortDescriptors = [NSSortDescriptor(key: "timeCached", ascending: false)]
                } else {
                    // For profile views this cache key equals the author's ID.
                    request.predicate = NSPredicate(format: "uid == %@", userId)
                    request.sortDescriptors = [NSSortDescriptor(key: "timestamp", ascending: false)]
                }

                let pageSizeInt = Int(pageSize)
                let startSlot = Int(page) * pageSizeInt
                let endSlot = startSlot + pageSizeInt

                if shouldFilterByAuthorId {
                    // Profile: offset/limit on Core Data rows does NOT match filtered list slots (skipped rows
                    // don't count). Paginate by advancing through sorted CD rows in batches and counting emitted slots.
                    var slotIndex = 0
                    var pageTweets: [CachedTweetPayload?] = []
                    var cdOffset = 0
                    let batchSize = max(pageSizeInt * 4, 64)

                    fetchLoop: while pageTweets.count < pageSizeInt {
                        request.fetchOffset = cdOffset
                        request.fetchLimit = batchSize
                        guard let batch = try? readContext.fetch(request), !batch.isEmpty else { break }

                        for cdTweet in batch {
                            switch self.cachedTweetListSlot(
                                cdTweet: cdTweet,
                                userId: userId,
                                shouldFilterByAuthorId: shouldFilterByAuthorId,
                                currentUserId: currentUserId,
                                in: readContext
                            ) {
                            case .skip:
                                break
                            case .emit(let value):
                                if slotIndex >= startSlot && slotIndex < endSlot {
                                    pageTweets.append(value)
                                }
                                slotIndex += 1
                                if pageTweets.count >= pageSizeInt { break fetchLoop }
                            }
                        }

                        cdOffset += batch.count
                        if batch.count < batchSize { break }
                    }

                    continuation.resume(returning: pageTweets)
                    return
                }

                request.fetchLimit = pageSizeInt
                request.fetchOffset = isBookmarkOrFavorite ? 0 : startSlot

                if let cdTweets = try? readContext.fetch(request) {
                    var tweets: [CachedTweetPayload?] = []
                    for cdTweet in cdTweets {
                        switch self.cachedTweetListSlot(
                            cdTweet: cdTweet,
                            userId: userId,
                            shouldFilterByAuthorId: shouldFilterByAuthorId,
                            currentUserId: currentUserId,
                            in: readContext
                        ) {
                        case .skip:
                            break
                        case .emit(let value):
                            tweets.append(value)
                        }
                    }

                    continuation.resume(returning: tweets)
                } else {
                    continuation.resume(returning: [])
                }
            }
        }

        let cachedAuthorIds = Set(cachedSlots.flatMap { payload -> [String] in
            guard let payload else { return [] }
            var authorIds = [payload.tweet.authorId]
            if let originalTweet = payload.originalTweet {
                authorIds.append(originalTweet.authorId)
            }
            return authorIds
        })

        let tweets: [Tweet?] = await MainActor.run {
            cachedSlots.map { payload in
                guard let payload else { return nil }

                if let originalTweet = payload.originalTweet {
                    let originalAuthor = payload.originalAuthor.map {
                        UserStore.shared.hydrateFromCache($0, shouldUpdateBaseUrl: true)
                    } ?? UserStore.shared.user(mid: originalTweet.authorId)
                    _ = TweetStore.shared.merge(originalTweet, author: originalAuthor)
                }

                let author = payload.author.map {
                    UserStore.shared.hydrateFromCache($0, shouldUpdateBaseUrl: true)
                } ?? UserStore.shared.user(mid: payload.tweet.authorId)
                return TweetStore.shared.merge(payload.tweet, author: author)
            }
        }

        // Keep the cache-first path fast, but do not let its cached User objects become
        // the final routing authority. Their read-node address may have changed since
        // the tweets were saved, so refresh those authors without delaying rendering.
        HproseInstance.shared.refreshTweetAuthorsInBackground(
            cachedAuthorIds,
            reason: "cached tweet page"
        )
        return tweets
    }

    /// Fetch a tweet by its mid (tweet ID) from cache
    /// IMPORTANT: Searches across ALL user caches, not just a specific user's cache
    /// This is necessary because:
    /// - Original tweets are cached under their authorId
    /// - Main feed entries are cached under `main_feed_<appUserId>`
    /// - When we only have a tweet mid, we don't know which user's cache it's in
    /// Synchronously fetch tweet from cache (in-memory singleton or Core Data)
    /// Used for height estimation and other synchronous operations
    /// Returns nil if tweet is not cached
    @MainActor
    func fetchTweetSync(mid: String) -> Tweet? {
        guard !TweetDeletionRegistry.shared.isDeleted(mid) else { return nil }

        // First check in-memory singleton
        if let tweetInstance = TweetStore.shared.tweet(mid: mid) {
            return isBlockedByDeletion(tweetInstance) ? nil : tweetInstance
        }
        
        // Otherwise, load from Core Data cache synchronously
        let cachedPayload = context.performAndWait { () -> (tweet: TweetRecord, author: UserRecord?)? in
            let request: NSFetchRequest<CDTweet> = CDTweet.fetchRequest()
            request.predicate = NSPredicate(format: "tid == %@", mid)
            request.sortDescriptors = [NSSortDescriptor(key: "timeCached", ascending: false)]
            
            guard let cdTweet = try? context.fetch(request).first else {
                return nil
            }
            
            do {
                let tweet = try decodeTweetRecord(from: cdTweet)
                let author = cachedUserRecord(mid: tweet.authorId, in: context)
                return (tweet, author)
            } catch {
                print("Error processing tweet synchronously: \(error)")
                return nil
            }
        }

        guard let cachedPayload, !isBlockedByDeletion(cachedPayload.tweet) else { return nil }
        let author = cachedPayload.author.map {
            UserStore.shared.hydrateFromCache($0, shouldUpdateBaseUrl: true)
        } ?? UserStore.shared.user(mid: cachedPayload.tweet.authorId)
        return TweetStore.shared.merge(cachedPayload.tweet, author: author)
    }
    
    func fetchTweet(mid: String) async -> Tweet? {
        guard !TweetDeletionRegistry.shared.isDeleted(mid) else { return nil }

        if let tweetInstance = await MainActor.run(body: { () -> Tweet? in
            guard let tweet = TweetStore.shared.tweet(mid: mid),
                  tweet.hasDisplayPayload,
                  !self.isBlockedByDeletion(tweet) else {
                return nil
            }
            return tweet
        }) {
            let authorId = await MainActor.run { tweetInstance.authorId }
            HproseInstance.shared.refreshTweetAuthorsInBackground(
                Set([authorId]),
                reason: "cached tweet detail"
            )
            return tweetInstance
        }

        let cachedPayload = await withCheckedContinuation { (continuation: CheckedContinuation<(tweet: TweetRecord, author: UserRecord?)?, Never>) in
            context.perform {
                let request: NSFetchRequest<CDTweet> = CDTweet.fetchRequest()
                request.predicate = NSPredicate(format: "tid == %@", mid)
                request.sortDescriptors = [NSSortDescriptor(key: "timeCached", ascending: false)]

                guard let cdTweet = try? self.context.fetch(request).first else {
                    continuation.resume(returning: nil)
                    return
                }

                do {
                    let tweetRecord = try self.decodeTweetRecord(from: cdTweet)
                    let authorRecord = self.cachedUserRecord(mid: tweetRecord.authorId, in: self.context)

                    cdTweet.timeCached = Date()
                    try? self.context.save()

                    continuation.resume(returning: (tweetRecord, authorRecord))
                } catch {
                    print("Error processing tweet: \(error)")
                    continuation.resume(returning: nil)
                }
            }
        }

        guard let cachedPayload, !isBlockedByDeletion(cachedPayload.tweet) else { return nil }

        let tweet = await MainActor.run {
            let author = cachedPayload.author.map {
                UserStore.shared.hydrateFromCache($0, shouldUpdateBaseUrl: true)
            } ?? UserStore.shared.user(mid: cachedPayload.tweet.authorId)
            return TweetStore.shared.merge(cachedPayload.tweet, author: author)
        }
        HproseInstance.shared.refreshTweetAuthorsInBackground(
            Set([cachedPayload.tweet.authorId]),
            reason: "cached tweet detail"
        )
        return tweet
    }

    /// Save a tweet to the cache. If tweet is nil, do nothing. To remove a tweet, use deleteTweet.
    /// If a tweet with the same mid already exists, it will be updated with new counts and favorites instead of being replaced.
    /// - Parameters:
    ///   - tweet: The tweet to save
    ///   - userId: The cache key (e.g., "main_feed_userId", "bookmark_list_userId", or user's mid)
    ///   - timeCached: Optional timestamp to use for timeCached. If nil, uses current Date().
    ///                 For bookmarks/favorites, this should be set to preserve server order.
    @MainActor
    func saveTweet(_ tweet: Tweet, userId: String, timeCached: Date? = nil) {
        saveTweetRecord(TweetRecord(tweet: tweet), userId: userId, timeCached: timeCached)
    }

    /// Cache a decoded tweet without a `Tweet` object. Everything below already worked
    /// off the record, so this is the same write path `saveTweet` has always used, minus
    /// the main-actor snapshot. BackgroundTweetPrefetcher calls it directly: read-ahead
    /// pages must land in Core Data without creating singletons that pin memory.
    func saveTweetRecord(_ record: TweetRecord, userId: String, timeCached: Date? = nil) {
        guard !isBlockedByDeletion(record) else { return }

        let tweetId = record.mid
        let timestamp = record.timestamp

        // Validate timestamp before caching
        if timestamp.timeIntervalSince1970 <= 0 {
            print("ERROR: [TweetCacheManager] Attempting to cache tweet with invalid timestamp: \(timestamp), skipping cache")
            return
        }

        // JSON encoding is moved inside context.perform so it runs on the CoreData
        // background queue rather than on @MainActor, preventing startup freezes when
        // saveTweet is called in a tight loop for many tweets.
        context.perform {
            // A deletion can be confirmed while this queued Core Data write is
            // waiting. Recheck on the context queue so stale work cannot restore it.
            guard !self.isBlockedByDeletion(record) else { return }

            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .millisecondsSince1970
            guard let tweetData = try? encoder.encode(record) else {
                print("ERROR: [TweetCacheManager] Failed to encode tweet record \(tweetId), skipping cache")
                return
            }
            // A tweet can belong to multiple cached lists at the same time: main feed,
            // the author's profile, bookmarks, favorites, etc. Keep list membership
            // keyed by (tweet id, cache key) so saving one list does not move the tweet
            // out of another list's cache.
            let request: NSFetchRequest<CDTweet> = CDTweet.fetchRequest()
            request.predicate = NSPredicate(format: "tid == %@", tweetId)
            let existingRows = (try? self.context.fetch(request)) ?? []
            let cdTweet = existingRows.first { $0.uid == userId } ?? CDTweet(context: self.context)

            let rowAlreadyExists = existingRows.contains { $0.objectID == cdTweet.objectID }
            let rowsToUpdate = rowAlreadyExists ? existingRows : existingRows + [cdTweet]
            if rowsToUpdate.contains(where: { $0.tweetData != nil && $0.tweetData != tweetData }) {
                Task { @MainActor in
                    self.clearHeightCache(for: tweetId)
                }
            }
            for row in rowsToUpdate {
                row.tweetData = tweetData
                row.tid = tweetId
                row.timestamp = timestamp
            }
                        
            // Update this list's membership fields.
            cdTweet.tid = tweetId
            cdTweet.uid = userId
            cdTweet.timestamp = timestamp
            // Use provided timeCached, or current time if not provided
            // For bookmarks/favorites, timeCached should be set to preserve server order
            cdTweet.timeCached = timeCached ?? Date()
            
            try? self.context.save()
        }
    }

    /// Update a tweet in cache for main feed.
    /// Main feed tweets are cached under a dedicated list key for efficient loading.
    /// Profile tweets should use saveTweet directly with their authorId.
    @MainActor
    func updateTweetInAppUserCaches(_ tweet: Tweet, appUserId: String) {
        saveTweet(tweet, userId: Self.mainFeedCacheKey(appUserId: appUserId))
    }

    func deleteExpiredTweets() {
        // Fire-and-forget on the background context queue (perform, not performAndWait):
        // this iterates and decodes every cached tweet, which stalled startup when run
        // synchronously on the @MainActor caller. Cleanup has no completion dependency.
        context.perform { [self] in
            let request: NSFetchRequest<CDTweet> = CDTweet.fetchRequest()
            let expirationDate = Date().addingTimeInterval(-maxCacheAge)
            
            if let allCachedTweets = try? context.fetch(request) {
                var deletedCount = 0
                var preservedPrivateCount = 0
                let permanentMedia = permanentMediaIDsOnContextQueue()
                
                for cdTweet in allCachedTweets {
                    guard let tweetId = cdTweet.tid else { continue }
                    
                    // Decode tweet to check if it's private
                    guard let tweet = try? decodeTweetRecord(from: cdTweet) else { continue }
                    
                    // NEVER auto-delete: private tweets OR bookmarks/favorites
                    let isPrivate = tweet.isPrivate == true
                    let isBookmarkOrFavorite = cdTweet.uid?.hasPrefix("bookmark_list_") == true || 
                                               cdTweet.uid?.hasPrefix("favorite_list_") == true
                    
                    if isPrivate || isBookmarkOrFavorite {
                        if isPrivate {
                            preservedPrivateCount += 1
                        }
                        print("💾 [TweetCacheManager] Preserving permanent tweet: \(tweetId) (private: \(isPrivate), bookmarked: \(isBookmarkOrFavorite))")
                        continue
                    }
                    
                    // Check last access time (if available), otherwise fall back to timeCached
                    let lastAccess = lockedAccessTime(for: tweetId) ?? (cdTweet.timeCached ?? Date.distantPast)
                    
                    if lastAccess < expirationDate {
                        // Tweet hasn't been accessed in 30 days - delete it and its media
                        print("DEBUG: [TweetCacheManager] Deleting expired tweet: \(tweetId) (last access: \(lastAccess))")
                        
                        // Delete associated media files
                        deleteMediaForTweetRecord(tweet, keeping: permanentMedia)
                        
                        // Remove from access times
                        lockedRemoveAccessTime(for: tweetId)
                        Task { @MainActor in
                            self.clearHeightCache(for: tweetId)
                        }
                        
                        // Delete tweet from CoreData
                        context.delete(cdTweet)
                        deletedCount += 1
                    }
                }
                
                if deletedCount > 0 {
                    try? context.save()
                    saveAccessTimes()
                    print("DEBUG: [TweetCacheManager] Deleted \(deletedCount) expired tweets, preserved \(preservedPrivateCount) private tweets")
                }
            }
        }
    }
    
    func deleteTweetsWithInvalidTimestamps() {
        context.performAndWait {
            let request: NSFetchRequest<CDTweet> = CDTweet.fetchRequest()
            // Find tweets with timestamps before 1970 (invalid dates)
            let invalidDate = Date(timeIntervalSince1970: 0)
            request.predicate = NSPredicate(format: "timestamp <= %@", invalidDate as NSDate)
            if let invalidTweets = try? context.fetch(request) {
                print("ERROR: [TweetCacheManager] Found \(invalidTweets.count) tweets with invalid timestamps, deleting them")
                for tweet in invalidTweets {
                    if let tweetId = tweet.tid {
                        Task { @MainActor in
                            self.clearHeightCache(for: tweetId)
                        }
                    }
                    context.delete(tweet)
                }
                try? context.save()
            }
        }
    }

    /// Delete only this tweet's cached copies. Retweets have their own IDs.
    @discardableResult
    func deleteTweet(mid: String) -> [String] {
        context.performAndWait {
            let request: NSFetchRequest<CDTweet> = CDTweet.fetchRequest()
            request.predicate = NSPredicate(format: "tid == %@", mid)
            if let matches = try? context.fetch(request), !matches.isEmpty {
                for tweet in matches { context.delete(tweet) }
                try? context.save()
            }
        }
        Task { @MainActor in self.clearHeightCache(for: mid) }
        return [mid]
    }

    /// Remove one tweet's membership from one cached list while preserving copies
    /// used by other feeds, profiles, or saved lists.
    func deleteTweet(mid: String, from cacheKey: String) async {
        let context = self.context
        await context.perform {
            let request: NSFetchRequest<CDTweet> = CDTweet.fetchRequest()
            request.predicate = NSPredicate(format: "tid == %@ AND uid == %@", mid, cacheKey)

            guard let cachedTweets = try? context.fetch(request), !cachedTweets.isEmpty else {
                return
            }

            for cachedTweet in cachedTweets {
                context.delete(cachedTweet)
            }
            try? context.save()
            print("DEBUG: [TweetCacheManager] Removed tweet \(mid) from cache list \(cacheKey)")
        }
    }

    /// Remove only one ranked page from a bookmark/favorite cache. A successful
    /// server response repopulates that range, while later cached pages and copies
    /// in other feeds remain intact.
    func clearSavedListCachePage(cacheKey: String, page: UInt, pageSize: UInt) async {
        let bounds = Self.savedListPageTimeBounds(page: page, pageSize: pageSize)
        let context = self.context
        await context.perform {
            let request: NSFetchRequest<CDTweet> = CDTweet.fetchRequest()
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                NSPredicate(format: "uid == %@", cacheKey),
                NSPredicate(format: "timeCached <= %@", bounds.upper as NSDate),
                NSPredicate(format: "timeCached > %@", bounds.lower as NSDate)
            ])

            guard let cachedTweets = try? context.fetch(request), !cachedTweets.isEmpty else {
                return
            }
            for cachedTweet in cachedTweets {
                context.delete(cachedTweet)
            }
            try? context.save()
            print("DEBUG: [TweetCacheManager] Cleared saved-list cache page \(page) from \(cacheKey)")
        }
    }
    
    /// Delete all tweets from a specific user from a specific cache (e.g., when unfollowing)
    func deleteTweetsFromUser(userId: String, cacheKey: String) {
        context.performAndWait {
            let request: NSFetchRequest<CDTweet> = CDTweet.fetchRequest()
            // Match tweets where uid (cache key) matches AND tweet's authorId matches userId
            request.predicate = NSPredicate(format: "uid == %@", cacheKey)
            
            if let cdTweets = try? context.fetch(request) {
                var deletedCount = 0
                for cdTweet in cdTweets {
                    // Decode tweet to check authorId
                    if let tweet = try? decodeTweetRecord(from: cdTweet), tweet.authorId == userId {
                        // Remove from access times
                        lockedRemoveAccessTime(for: tweet.mid)
                        Task { @MainActor in
                            self.clearHeightCache(for: tweet.mid)
                        }
                        context.delete(cdTweet)
                        deletedCount += 1
                    }
                }
                if deletedCount > 0 {
                    try? context.save()
                    saveAccessTimes()
                    print("DEBUG: [TweetCacheManager] Deleted \(deletedCount) tweets from user \(userId) in cache: \(cacheKey)")
                }
            }
        }
    }

    func clearAllCache() {
        context.performAndWait {
            let request: NSFetchRequest<CDTweet> = CDTweet.fetchRequest()
            if let allTweets = try? context.fetch(request) {
                for tweet in allTweets {
                    context.delete(tweet)
                }
                try? context.save()
            }
        }
        TweetHeightCache.shared.clearAll()
        clearAllCachedPinnedTweetIds()

        // Also clear all users for soft restart
        clearAllUsers()
    }
    
    /// Clear only memory cache (for memory management)
    @MainActor
    func clearMemoryCache() {
        // Drop only tweets no screen still holds; clearing the whole registry freed
        // nothing more and split displayed tweets into two unsynced objects.
        Tweet.releaseUnusedInstances()
        print("DEBUG: [TweetCacheManager] Cleared memory cache")
    }
    
    /// Release a percentage of tweet cache to free memory
    func releasePartialCache(percentage: Int) {
        let percentageToRemove = max(1, min(percentage, 90)) // Ensure 1-90% range
        
        context.performAndWait {
            let request: NSFetchRequest<CDTweet> = CDTweet.fetchRequest()
            
            // Sort by cache time (oldest first) for LRU strategy
            request.sortDescriptors = [NSSortDescriptor(key: "timeCached", ascending: true)]
            
            if let allTweets = try? context.fetch(request) {
                let countToRemove = max(1, (allTweets.count * percentageToRemove) / 100)
                let tweetsToRemove = Array(allTweets.prefix(countToRemove))
                
                for tweet in tweetsToRemove {
                    if let tweetId = tweet.tid {
                        Task { @MainActor in
                            self.clearHeightCache(for: tweetId)
                        }
                    }
                    context.delete(tweet)
                }
                
                try? context.save()
            }
        }
    }
    
    func clearCacheForUser(userId: String) {
        context.performAndWait {
            let request: NSFetchRequest<CDTweet> = CDTweet.fetchRequest()
            request.predicate = NSPredicate(format: "uid == %@", userId)
            if let userTweets = try? context.fetch(request) {
                for tweet in userTweets {
                    if let tweetId = tweet.tid {
                        Task { @MainActor in
                            self.clearHeightCache(for: tweetId)
                        }
                    }
                    context.delete(tweet)
                }
                try? context.save()
                print("[TweetCacheManager] Cleared cache for user: \(userId)")
            }
        }
        clearCachedPinnedTweetIds(for: userId)
    }
}

// MARK: - Pinned Tweet IDs
extension TweetCacheManager {
    /// A profile's pinned list is a handful of IDs, so it lives in UserDefaults instead of
    /// Core Data. The tweet bodies themselves come from the ordinary tweet cache; this list
    /// only records which of them are pinned, and in what order, so a profile can render its
    /// pinned rows on open instead of waiting for `get_pinned_tweets` to return and inserting
    /// rows above content the user is already reading.
    private static let pinnedTweetIdsKeyPrefix = "pinnedTweetIds_"

    private static func pinnedTweetIdsKey(for userId: String) -> String {
        "\(pinnedTweetIdsKeyPrefix)\(userId)"
    }

    func cachedPinnedTweetIds(for userId: String) -> [String] {
        UserDefaults.standard.stringArray(forKey: Self.pinnedTweetIdsKey(for: userId)) ?? []
    }

    /// The cached pinned list resolved to tweets, in stored order. IDs whose body is no
    /// longer cached are dropped: a caller that pinned such an ID would hide the tweet
    /// from the regular list without rendering anything in its place.
    @MainActor
    func cachedPinnedTweets(for userId: String) -> [Tweet] {
        let tweetIds = cachedPinnedTweetIds(for: userId)
        guard !tweetIds.isEmpty else { return [] }
        return tweetIds.compactMap { fetchTweetSync(mid: $0) }
    }

    /// Stores the pinned list in server order. An empty list removes the key so a user who
    /// unpinned everything doesn't keep a stale entry around.
    func savePinnedTweetIds(_ tweetIds: [String], for userId: String) {
        let key = Self.pinnedTweetIdsKey(for: userId)
        if tweetIds.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            UserDefaults.standard.set(tweetIds, forKey: key)
        }
    }

    func clearCachedPinnedTweetIds(for userId: String) {
        UserDefaults.standard.removeObject(forKey: Self.pinnedTweetIdsKey(for: userId))
    }

    func clearAllCachedPinnedTweetIds() {
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix(Self.pinnedTweetIdsKeyPrefix) {
            defaults.removeObject(forKey: key)
        }
    }
}

// MARK: - Tweet <-> Core Data Conversion
extension Tweet {
    static func from(cdTweet: CDTweet) throws -> Tweet {
        if let tweetData = cdTweet.tweetData {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .millisecondsSince1970
            let tweet = try decoder.decode(Tweet.self, from: tweetData)
            
            // CRITICAL: Replace decoded author with singleton instance
            // When decoding, a new User instance is created, but we need to use the singleton
            if let decodedAuthor = tweet.author {
                // Get the singleton instance
                let authorSingleton = User.getInstance(mid: decodedAuthor.mid)
                
                // Update singleton with decoded data (preserves existing baseUrl if present)
                UserStore.shared.hydrateFromCache(UserRecord(user: decodedAuthor))
                
                // Replace tweet's author with the singleton
                tweet.author = authorSingleton
                
                print("DEBUG: [Tweet.from(cdTweet)] Tweet \(tweet.mid) using author singleton for user \(authorSingleton.mid), baseUrl: \(authorSingleton.baseUrl?.absoluteString ?? "NIL")")
                
                // Trigger fetchUser if baseUrl is nil to resolve IP
                // (Rare case: old cache data before IP caching, or newly created user)
                // SKIP appUser - app initialization will handle it
                if authorSingleton.baseUrl == nil
                    && authorSingleton.mid != HproseInstance.shared.appUser.mid {
                    Task {
                        _ = try? await HproseInstance.shared.fetchUser(authorSingleton.mid)
                    }
                }
            }
            
            // CRITICAL: Use singleton pattern for Tweet instance as well
            // This ensures that the same tweet loaded from cache vs server uses the same instance
            // Without this, profile view (from cache) and main feed (from server) would have different instances
            // causing retweet count updates to not sync across views
            let instance = Tweet.getInstance(
                mid: tweet.mid,
                authorId: tweet.authorId,
                content: tweet.content,
                timestamp: tweet.timestamp,
                title: tweet.title,
                originalTweetId: tweet.originalTweetId,
                originalAuthorId: tweet.originalAuthorId,
                parentTweetId: tweet.parentTweetId,
                author: tweet.author,
                favorites: tweet.favorites,
                favoriteCount: tweet.favoriteCount ?? 0,
                bookmarkCount: tweet.bookmarkCount ?? 0,
                retweetCount: tweet.retweetCount ?? 0,
                commentCount: tweet.commentCount ?? 0,
                attachments: tweet.attachments,
                isPrivate: tweet.isPrivate,
                downloadable: tweet.downloadable
            )
            TweetHeightPrewarmer.shared.prewarm(instance)
            return instance
        }
        throw NSError(domain: "TweetCacheManager", code: -1,
                      userInfo: [NSLocalizedDescriptionKey: "Failed to decode tweet data from Core Data"])
    }
}

// MARK: - User Caching
/// Might need to update baseUrl of cached user, which might be outdated.
extension TweetCacheManager {
    func fetchUser(mid: String) async -> User {
        // Single @MainActor hop for the fast path: returns immediately if singleton has a username.
        let (fallbackUser, cachedSingleton) = await MainActor.run {
            let user = UserStore.shared.user(mid: mid)
            return (user, user.username != nil ? user : nil)
        }
        if let cachedSingleton {
            return cachedSingleton
        }

        let cachedRecord = await withCheckedContinuation { (continuation: CheckedContinuation<UserRecord?, Never>) in
            context.perform {
                let request: NSFetchRequest<CDUser> = CDUser.fetchRequest()
                request.predicate = NSPredicate(format: "mid == %@", mid)

                guard let cdUser = try? self.context.fetch(request).first,
                      let userData = cdUser.userData,
                      let record = try? UserRecord.fromCacheData(userData) else {
                    continuation.resume(returning: nil)
                    return
                }

                continuation.resume(returning: record)
            }
        }

        guard let cachedRecord else {
            return fallbackUser
        }

        return await MainActor.run {
            UserStore.shared.hydrateFromCache(cachedRecord, shouldUpdateBaseUrl: true)
        }
    }
    
    /// Internal method used by User.hasExpired computed property
    /// Checks if a user's cache has expired (30 minutes)
    func hasExpired(mid: String) async -> Bool {
        if let writeTime = lockedUserCacheWriteTime(for: mid) {
            if Date().timeIntervalSince(writeTime) < userCacheLifetime {
                return false
            }
            lockedRemoveUserCacheWriteTime(for: mid)
        }

        return await withCheckedContinuation { continuation in
            context.perform {
                let request: NSFetchRequest<CDUser> = CDUser.fetchRequest()
                request.predicate = NSPredicate(format: "mid == %@", mid)
                if let cdUser = try? self.context.fetch(request).first {
                    let hasExpired = cdUser.timeCached?.timeIntervalSinceNow ?? 0 < -self.userCacheLifetime
                    continuation.resume(returning: hasExpired)
                } else {
                    // If no cached user found, hasExpired is true
                    continuation.resume(returning: true)
                }
            }
        }
    }

    @MainActor
    func saveUser(_ user: User) {
        let record = UserRecord(user: user)
        guard record.hasValidUsername else {
            print("DEBUG: [TweetCacheManager] Skipping invalid user cache write for \(record.mid): username is empty")
            return
        }

        let cacheWriteTime = Date()
        lockedSetUserCacheWriteTime(cacheWriteTime, for: record.mid)

        // Use async perform to avoid blocking the main thread
        context.perform {
            let request: NSFetchRequest<CDUser> = CDUser.fetchRequest()
            request.predicate = NSPredicate(format: "mid == %@", record.mid)
            let cdUser = (try? self.context.fetch(request).first) ?? CDUser(context: self.context)
            cdUser.mid = record.mid
            cdUser.timeCached = cacheWriteTime

            var recordToSave = record
            if User.sanitizedAvatarId(record.avatar) == nil,
               let existingData = cdUser.userData,
               let existingUser = try? UserRecord.fromCacheData(existingData),
               let existingAvatar = User.sanitizedAvatarId(existingUser.avatar) {
                recordToSave.avatar = existingAvatar
            }

            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .millisecondsSince1970
            let encodedUserData = try? encoder.encode(recordToSave)
            if let userData = encodedUserData {
                cdUser.userData = userData
            }
            try? self.context.save()
        }
    }
    

    func deleteExpiredUsers() {
        // User metadata is treated as stale-but-useful rather than disposable.
        // fetchUser marks/refreshes stale users; it should not lose names,
        // avatars, or route hints just because the Core Data timestamp aged out.
    }

    func deleteUser(mid: String) {
        lockedRemoveUserCacheWriteTime(for: mid)
        context.performAndWait {
            let request: NSFetchRequest<CDUser> = CDUser.fetchRequest()
            request.predicate = NSPredicate(format: "mid == %@", mid)
            if let cdUser = try? context.fetch(request).first {
                context.delete(cdUser)
                try? context.save()
            }
        }
    }

    func clearAllUsers() {
        lockedClearUserCacheWriteTimes()
        context.performAndWait {
            let request: NSFetchRequest<CDUser> = CDUser.fetchRequest()
            if let allUsers = try? context.fetch(request) {
                for user in allUsers {
                    context.delete(user)
                }
                try? context.save()
            }
        }
    }
    
    /// Search for users by partial username or name match
    /// Only returns users with valid usernames (username is required, name is optional)
    /// Uses multi-source search with relevance scoring (matches Android implementation)
    @MainActor
    func searchUsers(query: String) async -> [User] {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }
        
        let normalizedQuery = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        var scoredResults: [String: (score: Int, user: User)] = [:]
        
        // Helper function to calculate match score (lower is better)
        func matchScore(for user: User, query: String) -> Int? {
            guard let username = user.username, !username.isEmpty else {
                return nil // Skip users without valid username
            }
            
            let usernameLower = username.lowercased()
            let nameLower = user.name?.lowercased() ?? ""
            
            // Prioritize matches: prefix > contains, username > name
            if usernameLower.hasPrefix(query) {
                return 0 // Best: username starts with query
            } else if usernameLower.contains(query) {
                return 1 // Good: username contains query
            } else if nameLower.hasPrefix(query) {
                return 2 // OK: name starts with query
            } else if nameLower.contains(query) {
                return 3 // Lower priority: name contains query
            }
            return nil
        }
        
        // Helper to consider a user for results
        func consider(_ user: User) {
            guard let score = matchScore(for: user, query: normalizedQuery) else { return }
            
            // Keep the best score for each user
            if let existing = scoredResults[user.mid] {
                if score < existing.score {
                    scoredResults[user.mid] = (score, user)
                }
            } else {
                scoredResults[user.mid] = (score, user)
            }
        }
        
        // Step 1: Search in-memory User singletons (fast)
        let memoryUsers = User.getAllInstances()
        for (_, user) in memoryUsers {
            consider(user)
        }
        
        // Step 2: Search cached users in Core Data
        let coreDataUserRecords = await withCheckedContinuation { (continuation: CheckedContinuation<[UserRecord], Never>) in
            context.perform {
                let request: NSFetchRequest<CDUser> = CDUser.fetchRequest()

                var users: [UserRecord] = []
                if let cdUsers = try? self.context.fetch(request) {
                    for cdUser in cdUsers {
                        guard let userData = cdUser.userData,
                              let user = try? UserRecord.fromCacheData(userData) else { continue }
                        users.append(user)
                    }
                }
                continuation.resume(returning: users)
            }
        }

        let coreDataUsers = await MainActor.run {
            coreDataUserRecords.map { UserStore.shared.hydrateFromCache($0, shouldUpdateBaseUrl: true) }
        }
        for user in coreDataUsers {
            consider(user)
        }
        
        // Step 3: Search users from cached tweets (tweet authors)
        let candidateUserIds = await withCheckedContinuation { (continuation: CheckedContinuation<Set<String>, Never>) in
            context.perform {
                let tweetRequest: NSFetchRequest<CDTweet> = CDTweet.fetchRequest()

                var userIds = Set<String>()
                if let cdTweets = try? self.context.fetch(tweetRequest) {
                    // Collect every unique author ID represented in the tweet cache.
                    for cdTweet in cdTweets {
                        if let tweetData = cdTweet.tweetData,
                           let tweet = try? TweetRecord.fromCacheData(tweetData) {
                            userIds.insert(tweet.authorId)
                        }
                    }
                }
                continuation.resume(returning: userIds)
            }
        }

        // Fetch and consider these users outside the closure
        for userId in candidateUserIds {
            if scoredResults[userId] != nil { continue } // Already have this user
            
            let user = User.getInstance(mid: userId)
            if user.username != nil {
                consider(user)
            }
        }
        
        // Sort by score (lower is better), then alphabetically by username
        let sortedResults = scoredResults.values
            .sorted { lhs, rhs in
                if lhs.score != rhs.score {
                    return lhs.score < rhs.score
                }
                let username1 = lhs.user.username?.lowercased() ?? ""
                let username2 = rhs.user.username?.lowercased() ?? ""
                return username1 < username2
            }
            .map { $0.user }
        
        return Array(sortedResults)
    }
    
    /// Search for users incrementally, calling the callback after each source completes
    /// This provides a responsive UI by showing results as they're found
    @MainActor
    func searchUsersIncremental(
        query: String,
        onResults: @escaping @MainActor @Sendable ([User]) async -> Void
    ) async {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            await onResults([])
            return
        }
        
        let normalizedQuery = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        var scoredResults: [String: (score: Int, user: User)] = [:]
        
        // Helper function to calculate match score (lower is better)
        func matchScore(for user: User, query: String) -> Int? {
            guard let username = user.username, !username.isEmpty else {
                return nil // Skip users without valid username
            }
            
            let usernameLower = username.lowercased()
            let nameLower = user.name?.lowercased() ?? ""
            
            // Prioritize matches: prefix > contains, username > name
            if usernameLower.hasPrefix(query) {
                return 0 // Best: username starts with query
            } else if usernameLower.contains(query) {
                return 1 // Good: username contains query
            } else if nameLower.hasPrefix(query) {
                return 2 // OK: name starts with query
            } else if nameLower.contains(query) {
                return 3 // Lower priority: name contains query
            }
            return nil
        }
        
        // Helper to consider a user for results
        func consider(_ user: User) {
            guard let score = matchScore(for: user, query: normalizedQuery) else { return }
            
            // Keep the best score for each user
            if let existing = scoredResults[user.mid] {
                if score < existing.score {
                    scoredResults[user.mid] = (score, user)
                }
            } else {
                scoredResults[user.mid] = (score, user)
            }
        }
        
        // Helper to sort and return current results
        func getSortedResults() -> [User] {
            let sorted = scoredResults.values
                .sorted { lhs, rhs in
                    if lhs.score != rhs.score {
                        return lhs.score < rhs.score
                    }
                    let username1 = lhs.user.username?.lowercased() ?? ""
                    let username2 = rhs.user.username?.lowercased() ?? ""
                    return username1 < username2
                }
                .map { $0.user }
            return Array(sorted)
        }
        
        // Step 1: Search in-memory User singletons (fast) - show immediately
        let memoryUsers = User.getAllInstances()
        for (_, user) in memoryUsers {
            consider(user)
        }
        
        // Show first results immediately
        if !scoredResults.isEmpty {
            await onResults(getSortedResults())
        }
        
        // Step 2: Search cached users in Core Data - update UI
        let coreDataUserRecords = await withCheckedContinuation { (continuation: CheckedContinuation<[UserRecord], Never>) in
            context.perform {
                let request: NSFetchRequest<CDUser> = CDUser.fetchRequest()

                var users: [UserRecord] = []
                if let cdUsers = try? self.context.fetch(request) {
                    for cdUser in cdUsers {
                        guard let userData = cdUser.userData,
                              let user = try? UserRecord.fromCacheData(userData) else { continue }
                        users.append(user)
                    }
                }
                continuation.resume(returning: users)
            }
        }

        let coreDataUsers = await MainActor.run {
            coreDataUserRecords.map { UserStore.shared.hydrateFromCache($0, shouldUpdateBaseUrl: true) }
        }
        for user in coreDataUsers {
            consider(user)
        }
        
        // Show updated results
        await onResults(getSortedResults())

        // Step 3: Search users from cached tweets (tweet authors) - final update
        let candidateUserIds = await withCheckedContinuation { (continuation: CheckedContinuation<Set<String>, Never>) in
            context.perform {
                let tweetRequest: NSFetchRequest<CDTweet> = CDTweet.fetchRequest()

                var userIds = Set<String>()
                if let cdTweets = try? self.context.fetch(tweetRequest) {
                    // Collect every unique author ID represented in the tweet cache.
                    for cdTweet in cdTweets {
                        if let tweetData = cdTweet.tweetData,
                           let tweet = try? TweetRecord.fromCacheData(tweetData) {
                            userIds.insert(tweet.authorId)
                        }
                    }
                }
                continuation.resume(returning: userIds)
            }
        }

        // Fetch and consider these users outside the closure
        for userId in candidateUserIds {
            if scoredResults[userId] != nil { continue }
            
            let user = User.getInstance(mid: userId)
            if user.username != nil {
                consider(user)
            }
        }

        // Show final results
        await onResults(getSortedResults())
    }
    
    /// Search every cached tweet and comment by content and title only (not author username/name).
    /// Comments and replies share the Tweet model and are included in the in-memory store.
    /// Publish in-memory matches before waiting for the persistent cache.
    @MainActor
    func searchTweetsIncremental(
        query: String,
        onResults: @escaping @MainActor @Sendable ([Tweet]) async -> Void
    ) async {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            await onResults([])
            return
        }
        
        let normalizedQuery = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        var scoredResults: [String: (score: Int, tweet: Tweet)] = [:]
        
        // Helper function to calculate match score (lower is better)
        // Only matches content and title, NOT author username/name
        func matchScore(for tweet: Tweet, query: String) -> Int? {
            // Skip private tweets
            if tweet.isPrivate ?? false {
                return nil
            }
            
            let contentLower = tweet.content?.lowercased() ?? ""
            let titleLower = tweet.title?.lowercased() ?? ""
            
            // Prioritize matches: prefix > contains, content > title
            if contentLower.hasPrefix(query) {
                return 0 // Best: content starts with query
            } else if contentLower.contains(query) {
                return 1 // Good: content contains query
            } else if titleLower.hasPrefix(query) {
                return 2 // OK: title starts with query
            } else if titleLower.contains(query) {
                return 3 // Lower priority: title contains query
            }
            return nil
        }
        
        // Helper to consider a tweet for results
        func consider(_ tweet: Tweet) {
            guard let score = matchScore(for: tweet, query: normalizedQuery) else { return }
            
            // Keep the best score for each tweet
            if let existing = scoredResults[tweet.mid] {
                if score < existing.score {
                    scoredResults[tweet.mid] = (score, tweet)
                }
            } else {
                scoredResults[tweet.mid] = (score, tweet)
            }
        }

        func getSortedResults() -> [Tweet] {
            let sortedResults = scoredResults.values
                .sorted { lhs, rhs in
                    if lhs.score != rhs.score {
                        return lhs.score < rhs.score
                    }
                    return lhs.tweet.timestamp > rhs.tweet.timestamp
                }
                .map { $0.tweet }

            // Every published batch needs authors ready for display.
            for tweet in sortedResults where tweet.author == nil {
                tweet.author = User.getInstance(mid: tweet.authorId)
            }
            return sortedResults
        }
        
        // Step 1: Search in-memory tweet singletons (fast)
        let memoryTweets = Tweet.getAllInstances()
        for (_, tweet) in memoryTweets {
            consider(tweet)
        }

        if !scoredResults.isEmpty {
            await onResults(getSortedResults())
        }
        
        // Step 2: Search cached tweets in Core Data
        let coreDataTweetRecords = await withCheckedContinuation { (continuation: CheckedContinuation<[TweetRecord], Never>) in
            context.perform {
                let request: NSFetchRequest<CDTweet> = CDTweet.fetchRequest()

                var tweets: [TweetRecord] = []
                if let cdTweets = try? self.context.fetch(request) {
                    for cdTweet in cdTweets {
                        if let tweetData = cdTweet.tweetData,
                           let tweet = try? TweetRecord.fromCacheData(tweetData) {
                            tweets.append(tweet)
                        }
                    }
                }
                continuation.resume(returning: tweets)
            }
        }

        let coreDataTweets = await MainActor.run {
            coreDataTweetRecords.map { record in
                TweetStore.shared.merge(record)
            }
        }
        for tweet in coreDataTweets {
            consider(tweet)
        }
        
        await onResults(getSortedResults())
    }
} 

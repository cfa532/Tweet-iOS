@preconcurrency import Foundation
import SwiftUI
import UIKit

struct TweetListNotification: Sendable {
    let name: Notification.Name
    let key: String
    let shouldAccept: @MainActor @Sendable (Tweet) -> Bool
    let action: @MainActor @Sendable (Tweet) -> Void
}

// Preference key to track content height
private struct TweetContentHeightPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

// Shared presentation keeps profile and main-feed notices visually consistent.
@available(iOS 16.0, *)
struct NewTweetsBanner: View {
    let tweets: [Tweet]
    let isPresented: Bool
    let onTap: () -> Void

    var body: some View {
        VStack {
            if isPresented && !tweets.isEmpty {
                Button(action: onTap) {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 13, weight: .semibold))

                        avatarCluster
                            .padding(.leading, -2)
                            .padding(.trailing, 5)

                        if shouldShowTitle {
                            Text(title)
                                .font(.system(size: 15, weight: .regular))
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundColor(.white)
                    .padding(.leading, 20)
                    .padding(.trailing, 22)
                    .padding(.vertical, 6)
                    .background(
                        Capsule()
                            .fill(bannerBackgroundColor)
                    )
                    .clipShape(Capsule())
                    .shadow(color: Color.black.opacity(0.18), radius: 8, x: 0, y: 3)
                    // Keep the tap target comfortable while the capsule hugs the avatars.
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            Spacer()
        }
        .padding(.top, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(isPresented && !tweets.isEmpty)
        .animation(.easeOut(duration: 0.22), value: isPresented)
    }

    private var title: String {
        let count = tweets.count
        let format = count == 1
            ? NSLocalizedString("new_tweets_banner_one", comment: "New tweet floating pill title")
            : NSLocalizedString("new_tweets_banner_many", comment: "New tweets floating pill title")
        return String(format: format, count > 9 ? "9+" : "\(count)")
    }

    private var shouldShowTitle: Bool {
        distinctAuthors.count <= 3
    }

    private var bannerBackgroundColor: Color {
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0

        guard XTheme.accent.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha) else {
            return XTheme.accentColor
        }

        return Color(uiColor: UIColor(
            hue: hue,
            saturation: saturation * 0.86,
            brightness: brightness,
            alpha: 1.0
        ))
    }

    private var distinctAuthors: [User] {
        tweets.reduce(into: [User]()) { result, tweet in
            let author = tweet.author ?? User.getInstance(mid: tweet.authorId)
            guard !result.contains(where: { $0.mid == author.mid }) else { return }
            result.append(author)
        }
    }

    private var avatarCluster: some View {
        let authors = Array(distinctAuthors.prefix(5))
        let avatarCount = authors.count
        let avatarSize: CGFloat = 32
        let trailingReveal: CGFloat = 20
        let width = avatarSize + CGFloat(avatarCount - 1) * trailingReveal

        return ZStack(alignment: .leading) {
            ForEach(Array(authors.enumerated()), id: \.element.mid) { index, author in
                Avatar(user: author, size: avatarSize)
                    .frame(width: avatarSize, height: avatarSize)
                    .offset(x: CGFloat(index) * trailingReveal)
                    .zIndex(Double(avatarCount - index))
            }
        }
        // Offsets do not expand the stack's layout bounds; anchor it before spreading avatars.
        .frame(width: width, height: avatarSize, alignment: .leading)
    }

}

private enum TweetPaginationState: Equatable {
    case canLoadMore
    case serverExhausted
    case memoryLimited

    var canLoadMore: Bool {
        switch self {
        case .canLoadMore:
            return true
        case .serverExhausted, .memoryLimited:
            return false
        }
    }

    var shouldShowNoMoreTweetsMessage: Bool {
        if case .serverExhausted = self {
            return true
        }
        return false
    }

    static func fromServerResponseCount(_ responseCount: Int, pageSize: UInt) -> TweetPaginationState {
        responseCount < pageSize ? .serverExhausted : .canLoadMore
    }
}

/// One server read put off by cache-first paging (TweetListView.readCacheShownPagesFromServer).
private struct DeferredPageRead {
    let page: UInt
    /// Read without `known`, for fresh counts on the page the user stopped on.
    let isFullRead: Bool
    /// The page was shown from the cache and its server read was owed.
    let wasOwed: Bool
}

private enum TweetServerLoadRole {
    case refresh
    case pagination
}

@available(iOS 16.0, *)
struct TweetListView: View {
    // MARK: - Properties
    let title: String
    let tweetFetcher: @MainActor @Sendable (UInt, UInt, Bool, [MimeiId]) async throws -> [Tweet?]
    let onForegroundRefresh: (() async -> Void)?
    let showTitle: Bool
    let header: (() -> AnyView)?
    let headerRefreshToken: Int
    let notifications: [TweetListNotification]
    let onScroll: ((CGFloat, CGFloat) -> Void)?  // (offset, delta)
    let onScrollStateChange: ((CGFloat, Bool, Bool) -> Void)?
    let leadingPadding: CGFloat  // Leading padding for cells
    let trailingPadding: CGFloat  // Trailing padding for cells
    /// Room reserved at the top for chrome that overlays the list (the main feed's
    /// floating app header). Zero for feeds whose chrome sits above them in a stack.
    var topContentInset: CGFloat = 0
    let pinnedTweets: [Tweet]  // Pinned tweets for video coordination
    let feedIdentifier: String  // Unique identifier for persistent scroll position
    let preserveOrder: Bool  // If true, preserve server order instead of sorting by timestamp (for bookmarks/favorites)
    let allowDeleteAll: Bool  // If true, appUser can delete any tweet (main feed); otherwise only own tweets
    /// True on the main feed: prepended tweets must not move scroll position. False on
    /// bounded feeds (profile/list/bookmarks) where new tweets should scroll to the top.
    let preservesScrollPositionOnPrepend: Bool
    /// External signal used by profile route recovery to reload page 0 while preserving currently visible tweets.
    let externalRefreshToken: Int
    let profileResyncedTweets: [Tweet]
    let profileResyncedTweetsToken: Int
    let emptyStateText: LocalizedStringKey?
    private let pageSize: UInt = 10

    // Navigation callbacks (passed through to UIKit cells)
    let onAvatarTap: ((User) -> Void)?
    let onTweetTap: ((Tweet) -> Void)?
    let onShowLogin: (() -> Void)?
    let onShowToast: ((String, Bool) -> Void)?

    @EnvironmentObject private var hproseInstance: HproseInstance
    @EnvironmentObject private var themeManager: ThemeManager
    @Environment(\.colorScheme) private var colorScheme
    @Binding var tweets: [Tweet]
    @State private var isLoading: Bool = false
    @State private var isLoadingMore: Bool = false
    @State private var paginationState: TweetPaginationState = .canLoadMore
    @State private var currentPage: UInt = 0
    @State private var initialCacheLoadComplete = false
    @State private var initialLoadComplete = false
    @StateObject private var videoLoadingManager = VideoLoadingManager.shared
    @State private var loadingStartTime: Date? = nil
    @State private var hasReceivedScrollState = false
    @State private var isFeedAtTop: Bool = true
    @State private var isFeedScrollInteractionActive: Bool = false
    @State private var contentHeight: CGFloat = 0
    @State private var screenHeight: CGFloat = 0
    @State private var needsMoreContent: Bool = true
    @State private var startupTime: Date = Date()
    @State private var foregroundObserver: NSObjectProtocol?
    @State private var notificationObservers: [NSObjectProtocol] = []
    @State private var videoManagerUpdateTask: Task<Void, Never>? = nil
    @State private var hasAppearedOnce: Bool = false  // Track if view has appeared before (to detect navigation return)
    @State private var lastCleanupTime: Date = Date()
    @State private var didConfirmEmptyFromServer: Bool = false
    @State private var pendingProfileNewTweets: [Tweet] = []
    @State private var showProfileNewTweetsBanner = false
    @State private var optimisticSavedListStates: [String: Bool] = [:]
    private let cleanupInterval: TimeInterval = 10.0  // Cleanup every 10 seconds max

    /// Per-feed video coordinator — main feed uses .shared, other feeds get independent instances
    /// to prevent cross-feed interference (separate allVideos, visibleTweetIds, tableView, etc.)
    private let videoCoordinator: VideoPlaybackCoordinator
    
    // Memory management - limit total tweets in memory
    private let maxTweetsInMemory: Int = 500  // Trigger a trim once the feed grows past this
    private let tweetsToKeepOnTrim: Int = 400  // Target window size after trimming
    // Safety valve only: with viewport-aware trimming keeping the array near
    // tweetsToKeepOnTrim, this should rarely if ever be hit during normal pagination.
    private let hardPaginationStopCount: Int = 1500
    @State private var trimRequestToken: Int = 0
    /// Incremented when loading the NEXT page (bottom pagination) fails; the table shows
    /// the failure in its footer, in the same place as the "No more tweets" label.
    @State private var loadMoreFailureToken: Int = 0

    // Cache-first paging. A page the cache can fill is shown from the cache only; its
    // server read waits until the scroll stops (or runs at once if the feed is not being
    // scrolled). Then the pages on screen are read in full to refresh their counts, and
    // every other cache-shown page is read once with `known`, so only tweets the cache
    // lacked come back in full. Scrolling again stops those reads between pages.
    // Page 0 is outside this: its own load and refresh paths read it.
    /// Tweet ids each page (>= 1) put on screen, from cache or server: the `known` window
    /// for a page's server read, and the map from rows on screen back to their page.
    @State private var pageTweetIds: [UInt: [MimeiId]] = [:]
    /// Pages shown from the cache whose server read is still owed.
    @State private var cacheOnlyPages: Set<UInt> = []
    /// When each page was last claimed for a full read, so a user who keeps stopping on
    /// the same page does not re-read it at every stop.
    @State private var pageFullReadAt: [UInt: Date] = [:]
    @State private var deferredPageReadTasks: [UUID: Task<Void, Never>] = [:]
    private let minimumFullReadInterval: TimeInterval = 60
    
    // Minimum duration to show the loading spinner (in seconds)
    private let minimumLoadingDuration: TimeInterval = 0.5
    
    // MARK: - Helper Methods
    
    /// Debounced memory maintenance for large feeds.
    private func scheduleMemoryMaintenance(delay: TimeInterval = 0) {
        // Cancel any pending update task
        videoManagerUpdateTask?.cancel()
        
        // Create new debounced task
        videoManagerUpdateTask = Task.detached(priority: .background) {
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            
            // Check if task was cancelled
            guard !Task.isCancelled else { return }
            
            // Throttle cleanup to prevent excessive calls
            let shouldCleanup = await MainActor.run {
                let timeSinceLastCleanup = Date().timeIntervalSince(self.lastCleanupTime)
                if timeSinceLastCleanup > self.cleanupInterval {
                    self.lastCleanupTime = Date()
                    return true
                }
                return false
            }
            
            if shouldCleanup {
                // Ask the controller to trim if the feed has grown past the cap.
                // It knows the current viewport and trims around it (not just the
                // newest rows) so it doesn't delete what the user is looking at.
                await MainActor.run { self.trimRequestToken += 1 }

                // Also release registered tweets no screen holds any more
                await Tweet.releaseUnusedInstances(whenOver: 1000)
            }
        }
    }

    private func visibleTweetsExcludingDeleted(_ candidateTweets: [Tweet]) -> [Tweet] {
        candidateTweets.filter {
            !TweetDeletionRegistry.shared.isDeleted($0.mid)
                && optimisticSavedListStates[$0.mid] != false
        }
    }

    /// A stale page-0 response must not overwrite a locally added saved item
    /// while its mutation is still propagating from the writable node.
    private func applyingOptimisticSavedListAdditions(
        to candidateTweets: [Tweet],
        page: UInt
    ) -> [Tweet] {
        guard page == 0,
              feedIdentifier.hasPrefix("favorites_") || feedIdentifier.hasPrefix("bookmarks_") else {
            return candidateTweets
        }

        var result = candidateTweets
        for (tweetId, isSaved) in optimisticSavedListStates where isSaved {
            guard let optimisticTweet = tweets.first(where: { $0.mid == tweetId }) else { continue }
            result.removeAll { $0.mid == tweetId }
            result.insert(optimisticTweet, at: 0)
        }
        return result
    }

    private func applyPaginatedTweets(_ paginatedTweets: [Tweet], page: UInt) {
        applyPaginatedTweets(paginatedTweets, appendingNewRows: preserveOrder || page > 0)
    }

    /// `appendingNewRows` puts tweets the list lacks at its end, in the order given;
    /// otherwise they are merged into place by time. A read made when the scroll stops
    /// covers a page in the middle of the list, so it merges (unless the list keeps server order): its
    /// missing tweets belong beside the rows the user is looking at, not at the bottom.
    private func applyPaginatedTweets(_ paginatedTweets: [Tweet], appendingNewRows: Bool) {
        // Merge into a copy and write `tweets` only when the rows changed. A mutating call
        // on the binding always runs its setter, which republishes the whole feed even when
        // the page brought nothing new; a server reply for a page the cache already painted
        // is usually exactly that. Rows already shown are updated in place by the merge
        // (Tweet.update(from:) writes only fields that differ), so the copy carries those.
        var merged = tweets
        if appendingNewRows {
            merged.appendTweetsPreservingOrder(paginatedTweets)
        } else {
            merged.mergeTweets(paginatedTweets)
        }
        guard merged != tweets else { return }
        tweets = merged
        scheduleMemoryMaintenance(delay: 0.2)
    }

    /// Bottom pagination state. For the main feed, page-0 refreshes are a freshness
    /// path and should not decide whether the bottom footer is exhausted.
    private func setPaginationState(_ newState: TweetPaginationState, reason: String) {
        if paginationState != newState {
            print("📊 [PAGINATION STATE] \(feedIdentifier): \(paginationState) -> \(newState) (\(reason))")
        }
        paginationState = newState
    }

    private func applyCachedPaginationTweets(
        _ cachedTweets: [Tweet],
        page: UInt
    ) {
        applyPaginatedTweets(cachedTweets, page: page)
        currentPage = max(currentPage, page)
        // Cache is only a fast paint. It may be incomplete or stale, so it must
        // not change whether pagination is exhausted.
    }

    private func shouldUpdateBottomPaginationState(role: TweetServerLoadRole) -> Bool {
        feedIdentifier != "mainFeed" || role == .pagination
    }

    private func setPaginationStateFromServerResponse(
        responseCount: Int,
        page: UInt,
        pageSize: UInt,
        role: TweetServerLoadRole,
        reason: String
    ) {
        guard shouldUpdateBottomPaginationState(role: role) else {
            print("📊 [PAGINATION STATE] \(feedIdentifier): keeping \(paginationState) (\(reason), refresh does not own bottom pagination)")
            return
        }

        setPaginationState(
            .fromServerResponseCount(responseCount, pageSize: pageSize),
            reason: reason
        )
    }

    private func applyServerPaginationTweets(
        _ serverTweets: [Tweet],
        responseCount: Int,
        page: UInt,
        pageSize: UInt,
        role: TweetServerLoadRole
    ) {
        applyPaginatedTweets(serverTweets, page: page)
        currentPage = max(currentPage, page)
        setPaginationStateFromServerResponse(
            responseCount: responseCount,
            page: page,
            pageSize: pageSize,
            role: role,
            reason: "applyServerPaginationTweets page=\(page) responseCount=\(responseCount)"
        )
    }

    private var shouldUseProfileNewTweetsBanner: Bool {
        feedIdentifier.hasPrefix("profile_")
    }

    private var shouldRenderProfileNewTweetsImmediately: Bool {
        guard shouldUseProfileNewTweetsBanner else { return true }
        guard !isFeedScrollInteractionActive else { return false }
        if hasReceivedScrollState {
            return isFeedAtTop
        }
        return ScrollPositionManager.shared.getScrollPosition(for: feedIdentifier) == nil
    }

    private var visiblePendingProfileNewTweets: [Tweet] {
        let visibleTweetIds = Set(tweets.map(\.mid))
        return pendingProfileNewTweets.filter { tweet in
            isPendingProfileNewTweet(tweet, visibleTweetIds: visibleTweetIds)
        }
    }

    private func isNewerThanCurrentTop(_ tweet: Tweet) -> Bool {
        guard let topTweet = tweets.first else { return false }
        if tweet.timestamp == topTweet.timestamp {
            return tweet.mid > topTweet.mid
        }
        return tweet.timestamp > topTweet.timestamp
    }

    private func isPendingProfileNewTweet(_ tweet: Tweet, visibleTweetIds: Set<String>) -> Bool {
        !TweetDeletionRegistry.shared.isDeleted(tweet.mid)
            && !visibleTweetIds.contains(tweet.mid)
            && isNewerThanCurrentTop(tweet)
    }

    private func visibleProfileResyncedTweets(_ resyncedTweets: [Tweet]) -> [Tweet] {
        guard shouldUseProfileNewTweetsBanner else { return [] }

        let profileUserId = String(feedIdentifier.dropFirst("profile_".count))
        let pinnedTweetIds = Set(pinnedTweets.map(\.mid))
        return resyncedTweets.filter { tweet in
            tweet.authorId == profileUserId
                && !TweetDeletionRegistry.shared.isDeleted(tweet.mid)
                && (!(tweet.isPrivate ?? false) || tweet.authorId == hproseInstance.appUser.mid)
                && !pinnedTweetIds.contains(tweet.mid)
        }
    }

    private func applyProfileResyncedTweets(_ resyncedTweets: [Tweet]) {
        let visibleResyncedTweets = visibleProfileResyncedTweets(resyncedTweets)
        guard !visibleResyncedTweets.isEmpty else { return }

        let visibleTweetIds = Set(tweets.map(\.mid))
        let existingTweets = visibleResyncedTweets.filter { visibleTweetIds.contains($0.mid) }
        let newTopTweets = visibleResyncedTweets.filter { tweet in
            !visibleTweetIds.contains(tweet.mid) && (tweets.isEmpty || isNewerThanCurrentTop(tweet))
        }

        let renderableNewTweets = newTopTweets.isEmpty
            ? []
            : stageProfileNewTweetsBehindBannerIfNeeded(
                newTopTweets,
                reason: "profile resync"
            ).tweetsToRender
        let renderableTweets = existingTweets + renderableNewTweets

        guard !renderableTweets.isEmpty else { return }
        tweets.mergeTweets(renderableTweets)
        scheduleMemoryMaintenance(delay: 0.2)
    }

    @discardableResult
    private func stageProfileNewTweetsBehindBannerIfNeeded(
        _ incomingTweets: [Tweet],
        reason: String
    ) -> (tweetsToRender: [Tweet], deferredTweetIds: Set<String>) {
        guard shouldUseProfileNewTweetsBanner,
              !tweets.isEmpty,
              !shouldRenderProfileNewTweetsImmediately else {
            return (incomingTweets, [])
        }

        var seenTweetIds = Set<String>()
        let uniqueIncomingTweets = incomingTweets.filter { tweet in
            seenTweetIds.insert(tweet.mid).inserted
        }

        let visibleTweetIds = Set(tweets.map(\.mid))
        let newTweets = uniqueIncomingTweets.filter { tweet in
            isPendingProfileNewTweet(tweet, visibleTweetIds: visibleTweetIds)
        }
        let snapshot = newTweets.sorted { lhs, rhs in
            if lhs.timestamp == rhs.timestamp {
                return lhs.mid > rhs.mid
            }
            return lhs.timestamp > rhs.timestamp
        }

        let combinedPendingTweets = pendingProfileNewTweets + snapshot
        var seenPendingTweetIds = Set<String>()
        pendingProfileNewTweets = combinedPendingTweets
            .filter { tweet in seenPendingTweetIds.insert(tweet.mid).inserted }
            .sorted { lhs, rhs in
                if lhs.timestamp == rhs.timestamp {
                    return lhs.mid > rhs.mid
                }
                return lhs.timestamp > rhs.timestamp
            }
        showProfileNewTweetsBanner = !pendingProfileNewTweets.isEmpty

        let deferredTweetIds = Set(snapshot.map(\.mid))
        guard !deferredTweetIds.isEmpty else {
            print("DEBUG: [TweetListView] No profile new tweets for banner during \(reason), feed=\(feedIdentifier)")
            return (incomingTweets, [])
        }

        print("DEBUG: [TweetListView] Deferred \(deferredTweetIds.count) profile tweet(s) behind banner during \(reason), feed=\(feedIdentifier)")
        return (
            incomingTweets.filter { !deferredTweetIds.contains($0.mid) },
            deferredTweetIds
        )
    }

    private func applyPendingProfileNewTweets() {
        let pendingTweets = visiblePendingProfileNewTweets
        guard !pendingTweets.isEmpty else {
            pendingProfileNewTweets.removeAll()
            showProfileNewTweetsBanner = false
            return
        }

        let firstNewTweetId = pendingTweets.first?.mid
        tweets.mergeTweets(pendingTweets)
        pendingProfileNewTweets.removeAll()
        showProfileNewTweetsBanner = false
        resetDeferredPageReads()
        currentPage = 0
        setPaginationState(.canLoadMore, reason: "applyPendingProfileNewTweets")
        scheduleMemoryMaintenance(delay: 0.2)
        DispatchQueue.main.async {
            var userInfo: [String: Any] = [
                "feedIdentifier": feedIdentifier,
                "scrollTarget": "tweetId"
            ]
            if let firstNewTweetId {
                userInfo["targetTweetId"] = firstNewTweetId
            }
            NotificationCenter.default.post(
                name: .scrollToTop,
                object: nil,
                userInfo: userInfo
            )
        }
        print("DEBUG: [TweetListView] Applied \(pendingTweets.count) pending profile tweet(s), feed=\(feedIdentifier)")
    }

    private func pendingBackgroundResumeSnapshotForInitialLoad() -> BackgroundFeedResumeSnapshot? {
        guard feedIdentifier == "mainFeed",
              !hproseInstance.appUser.isGuest else {
            return nil
        }

        return BackgroundResumeStateStore.shared.snapshot(
            feedIdentifier: feedIdentifier,
            appUserId: hproseInstance.appUser.mid
        )
    }

    // MARK: - Initialization
    /// Optional preparation that must finish before pull-to-refresh reads page 0.
    let onRefreshExtra: (() async -> Void)?
    
    init(
        title: String,
        tweets: Binding<[Tweet]>,
        tweetFetcher: @escaping @MainActor @Sendable (UInt, UInt, Bool, [MimeiId]) async throws -> [Tweet?],
        onForegroundRefresh: (() async -> Void)? = nil,
        showTitle: Bool = true,
        notifications: [TweetListNotification]? = nil,
        onScroll: ((CGFloat, CGFloat) -> Void)? = nil,
        onScrollStateChange: ((CGFloat, Bool, Bool) -> Void)? = nil,
        leadingPadding: CGFloat = 8,
        trailingPadding: CGFloat = 8,
        topContentInset: CGFloat = 0,
        pinnedTweets: [Tweet] = [],
        feedIdentifier: String = "mainFeed",
        preserveOrder: Bool = false,
        allowDeleteAll: Bool = false,
        preservesScrollPositionOnPrepend: Bool = false,
        externalRefreshToken: Int = 0,
        profileResyncedTweets: [Tweet] = [],
        profileResyncedTweetsToken: Int = 0,
        emptyStateText: LocalizedStringKey? = nil,
        header: (() -> AnyView)? = nil,
        headerRefreshToken: Int = 0,
        onRefreshExtra: (() async -> Void)? = nil,
        onAvatarTap: ((User) -> Void)? = nil,
        onTweetTap: ((Tweet) -> Void)? = nil,
        onShowLogin: (() -> Void)? = nil,
        onShowToast: ((String, Bool) -> Void)? = nil
    ) {
        self.title = title
        self._tweets = tweets
        self.tweetFetcher = tweetFetcher
        self.onForegroundRefresh = onForegroundRefresh
        self.showTitle = showTitle
        self.onScroll = onScroll
        self.onScrollStateChange = onScrollStateChange
        self.leadingPadding = leadingPadding
        self.trailingPadding = trailingPadding
        self.topContentInset = topContentInset
        self.pinnedTweets = pinnedTweets
        self.feedIdentifier = feedIdentifier
        self.preserveOrder = preserveOrder
        self.allowDeleteAll = allowDeleteAll
        self.preservesScrollPositionOnPrepend = preservesScrollPositionOnPrepend
        self.externalRefreshToken = externalRefreshToken
        self.profileResyncedTweets = profileResyncedTweets
        self.profileResyncedTweetsToken = profileResyncedTweetsToken
        self.emptyStateText = emptyStateText
        self.header = header
        self.headerRefreshToken = headerRefreshToken
        self.onRefreshExtra = onRefreshExtra
        self.onAvatarTap = onAvatarTap
        self.onTweetTap = onTweetTap
        self.onShowLogin = onShowLogin
        self.onShowToast = onShowToast
        // Main feed uses shared coordinator; other feeds get independent instances
        // to prevent cross-feed interference (separate allVideos, visibleTweetIds, tableView, etc.)
        let coordinator = (feedIdentifier == "mainFeed")
            ? VideoPlaybackCoordinator.shared
            : VideoPlaybackCoordinator()
        coordinator.directionalPlayerPreloadCount = FeedPlaybackTuning.directionalVideoPreloadCount
        self.videoCoordinator = coordinator
        self.notifications = notifications ?? [
            TweetListNotification(
                name: .newTweetCreated,
                key: "tweet",
                shouldAccept: { _ in true },
                action: { _ in }
            ),
            TweetListNotification(
                name: .tweetDeleted,
                key: "tweetId",
                shouldAccept: { _ in true },
                action: { _ in }
            ),
            TweetListNotification(
                name: .favoriteRemoved,
                key: "tweet",
                shouldAccept: { _ in true },
                action: { _ in }
            ),
            TweetListNotification(
                name: .favoriteAdded,
                key: "tweet",
                shouldAccept: { _ in true },
                action: { _ in }
            ),
            TweetListNotification(
                name: .bookmarkRemoved,
                key: "tweet",
                shouldAccept: { _ in true },
                action: { _ in }
            ),
            TweetListNotification(
                name: .bookmarkAdded,
                key: "tweet",
                shouldAccept: { _ in true },
                action: { _ in }
            )
        ]
    }

    // MARK: - Body

    /// Extracted so the body stays simple enough for the SwiftUI type-checker
    /// (the TweetTableView initializer has many parameters).
    private var feedTableView: TweetTableView {
        TweetTableView(
            tweets: $tweets,
            colorScheme: colorScheme,
            isDarkMode: themeManager.isDarkMode,
            header: header,
            headerRefreshToken: headerRefreshToken,
            hproseInstance: hproseInstance,
            hasMoreTweets: paginationState.canLoadMore && initialLoadComplete,
            canShowNoMoreTweetsMessage: paginationState.shouldShowNoMoreTweetsMessage,
            isLoading: isLoading,
            isLoadingMore: isLoadingMore,
            preservesScrollPositionOnPrepend: preservesScrollPositionOnPrepend,
            loadMoreTweets: { forceLoad in loadMoreTweets(forceLoad: forceLoad) },
            onRefresh: {
                await refreshTweetsFromUserPull()
            },
            onScroll: onScroll,
            onScrollStateChange: { offset, isAtTop, isInteracting in
                // Deferred to the next run-loop turn via DispatchQueue.main.async:
                // this callback usually fires from a genuine UIScrollViewDelegate event
                // (safe to mutate @State synchronously), but trimTweetsIfOverCapacity and
                // updateTweets' prepend-insert compensation both call tableView.setContentOffset
                // directly, which synchronously re-enters scrollViewDidScroll. When THAT call
                // originates from TweetTableView.updateUIViewController (itself invoked by
                // SwiftUI during a view update), mutating @State here would happen mid-update —
                // "Modifying state during view update, this will cause undefined behavior."
                // Hopping to the next run loop turn avoids that regardless of which path called in.
                DispatchQueue.main.async {
                    if !hasReceivedScrollState {
                        hasReceivedScrollState = true
                    }
                    let atTopChanged = isFeedAtTop != isAtTop
                    let interactingChanged = isFeedScrollInteractionActive != isInteracting
                    if atTopChanged {
                        isFeedAtTop = isAtTop
                    }
                    if interactingChanged {
                        isFeedScrollInteractionActive = isInteracting
                    }
                    // The only external consumer (FollowingsTweetView) ignores offset and
                    // only reacts to isAtTop/isInteracting transitions — skip the forward
                    // when neither changed to avoid a per-frame @Published republish.
                    if atTopChanged || interactingChanged {
                        onScrollStateChange?(offset, isAtTop, isInteracting)
                    }
                }
            },
            onScrollStopped: { visibleTweetIds in
                // Next run-loop turn, for the same reason as onScrollStateChange above.
                DispatchQueue.main.async {
                    readCacheShownPagesFromServer(visibleTweetIds: visibleTweetIds)
                }
            },
            trimRequestToken: trimRequestToken,
            loadMoreFailureToken: loadMoreFailureToken,
            trimMaxCount: maxTweetsInMemory,
            trimTargetCount: tweetsToKeepOnTrim,
            onTweetsTrimmed: { trimmedTweets in
                tweets = trimmedTweets
            },
            leadingPadding: leadingPadding,
            trailingPadding: trailingPadding,
            topContentInset: topContentInset,
            pinnedTweets: pinnedTweets,
            feedIdentifier: feedIdentifier,
            videoCoordinator: videoCoordinator,
            onAvatarTap: onAvatarTap,
            onTweetTap: onTweetTap,
            onShowLogin: onShowLogin,
            onShowToast: onShowToast,
            allowDeleteAll: allowDeleteAll
        )
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                // UIKit TABLE VIEW — pure UIKit cells, no UIHostingController per cell
                feedTableView
                .onAppear {
                    screenHeight = geometry.size.height
                }
                .background(XTheme.backgroundColor)

            // Profile opening and background updates stay silent; pull-to-refresh
            // already supplies its own user-initiated progress indicator.
            if isLoading && tweets.isEmpty && !feedIdentifier.hasPrefix("profile_") {
                ProgressView()
                    .scaleEffect(2.0)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(header == nil ? XTheme.backgroundColor : Color.clear)
                    .allowsHitTesting(false)
            }

            if let emptyStateText,
               didConfirmEmptyFromServer,
               tweets.isEmpty,
               pinnedTweets.isEmpty,
               !isLoading,
               !isLoadingMore {
                VStack {
                    Spacer()
                    Text(emptyStateText)
                        .font(.subheadline)
                        .foregroundColor(XTheme.secondaryTextColor)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
            }

            if showProfileNewTweetsBanner && !visiblePendingProfileNewTweets.isEmpty {
                NewTweetsBanner(
                    tweets: visiblePendingProfileNewTweets,
                    isPresented: showProfileNewTweetsBanner,
                    onTap: applyPendingProfileNewTweets
                )
                .zIndex(1000)
            }
            }  // Close ZStack
            .task {
                // Only load if tweets are empty and we haven't completed initial load
                if tweets.isEmpty && !initialLoadComplete {
                    await performInitialLoad()
                } else if !tweets.isEmpty {
                    // If we already have tweets, mark as loaded
                    initialLoadComplete = true
                    isLoading = false
                    didConfirmEmptyFromServer = false
                }
            }
            .task(id: initialCacheLoadComplete) {
                guard initialCacheLoadComplete, !initialLoadComplete else { return }

                // Starting this from a separate SwiftUI task creates a render boundary
                // after performInitialLoad assigns cached rows. The server refresh stays
                // silent when cache exists and owns the loading state after a cache miss.
                await loadFromServer(page: 0, pageSize: pageSize, role: .refresh) { _ in }
            }
        }  // Close GeometryReader
        .onReceive(NotificationCenter.default.publisher(for: .userDidLogin)) { _ in
            Task {
                await refreshTweets()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .appUserReady)) { _ in
            // Cold start guard: if initial page loaded before initialization finished
            // (or before any cache existed), force a retry once appUser/baseUrl is ready.
            Task {
                print("🚀 [INIT RETRY] .appUserReady received for feed=\(feedIdentifier), tweets=\(tweets.count), isLoading=\(isLoading), isLoadingMore=\(isLoadingMore)")
                var waitCount = 0
                while waitCount < 20 && (isLoading || isLoadingMore) {
                    try? await Task.sleep(nanoseconds: 100_000_000) // 100ms
                    waitCount += 1
                }
                if waitCount > 0 {
                    print("⏳ [INIT RETRY] Waited \(waitCount * 100)ms for loading to settle, feed=\(feedIdentifier)")
                }
                guard UIApplication.shared.applicationState == .active else {
                    print("🚀 [INIT RETRY] Deferred retry because app is not active, feed=\(feedIdentifier)")
                    return
                }
                guard tweets.isEmpty else {
                    print("✅ [INIT RETRY] Skipped retry because feed already has \(tweets.count) tweet(s), feed=\(feedIdentifier)")
                    return
                }
                print("🔄 [INIT RETRY] Triggering refreshTweets() after init completion, feed=\(feedIdentifier)")
                await refreshTweets()
            }
        }
        .onChange(of: externalRefreshToken) { _, _ in
            Task {
                await reloadFromServerAfterRouteChange()
            }
        }
        .onChange(of: profileResyncedTweetsToken) { _, _ in
            applyProfileResyncedTweets(profileResyncedTweets)
        }
        #if targetEnvironment(macCatalyst)
        .appRefreshable { await refreshTweetsFromUserPull() }
        #endif
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            videoCoordinator.directionalPlayerPreloadCount = FeedPlaybackTuning.directionalVideoPreloadCount

            // Set up foreground observer to fetch new tweets when app returns
            setupForegroundObserver()
            // Set up notification observers
            setupNotificationObservers()

            // Only notify feedViewDidAppear when RETURNING from navigation, not on initial load
            // This prevents unnecessary video stop/restart cycles that cause flickering
            if hasAppearedOnce {
                // Returning from navigation - notify to restart video playback
                // Notify promptly so the UIKit viewWillAppear fallback can stand down.
                // TweetTableViewController applies the actual settle delay before resuming.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    NotificationCenter.default.post(name: .feedViewDidAppear, object: nil,
                                                    userInfo: ["feedIdentifier": feedIdentifier])
                }
                // If returning from navigation and feed is empty (e.g. guest user's
                // initial load completed before server was ready), reload now.
                if tweets.isEmpty && initialLoadComplete {
                    Task {
                        await refreshTweets()
                    }
                }
            } else {
                // First appearance - just mark as appeared, video will start via normal flow
                hasAppearedOnce = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("CacheCleared"))) { _ in
            // Refresh tweets when cache is cleared
            print("DEBUG: [TweetListView] Received CacheCleared notification, refreshing tweets")
            Task {
                await refreshTweets()
            }
        }
        .onDisappear {
            // Clean up foreground observer
            if let observer = foregroundObserver {
                NotificationCenter.default.removeObserver(observer)
                foregroundObserver = nil
            }
            // NOTE: Do NOT clean up notification observers here.
            // onDisappear fires when navigating to detail view, but we still need
            // to handle .tweetDeleted (and other notifications) while the detail view
            // is shown. setupNotificationObservers() already cleans up before re-creating
            // when onAppear fires again, so there's no risk of duplicate observers.
        }
    }
    
    // MARK: - Helper Methods
    
    // MARK: - Methods
    
    /// Setup notification observers for tweet updates
    private func setupNotificationObservers() {
        // Remove existing observers if any
        cleanupNotificationObservers()
        
        // Get unique notification names
        let uniqueNames = Set(notifications.map { $0.name })
        
        // Capture binding and notification handlers by value to avoid capturing entire self
        // This is safe because:
        // 1. Binding is a lightweight value type (just a reference wrapper)
        // 2. We properly clean up observers in onDisappear
        // 3. No retain cycle since structs don't have reference semantics
        let tweetsBinding = _tweets
        let notificationHandlers = notifications
        
        // Set up one observer per unique notification name
        for name in uniqueNames {
            let observer = NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { notif in
                // Find matching notification handlers for this notification name
                for notification in notificationHandlers where notification.name == name {
                    let tweetPayload = notif.userInfo?[notification.key] as? Tweet
                    let tweetIdPayload = notif.userInfo?[notification.key] as? String
                    let isOptimistic = notif.userInfo?["optimistic"] as? Bool == true
                    let isRollback = notif.userInfo?["rollback"] as? Bool == true
                    MainActor.assumeIsolated {
                        if let tweet = tweetPayload, notification.shouldAccept(tweet) {
                            let appUserId = hproseInstance.appUser.mid
                            if name == .favoriteRemoved, feedIdentifier == "favorites_\(appUserId)" {
                                if isRollback {
                                    optimisticSavedListStates.removeValue(forKey: tweet.mid)
                                } else if isOptimistic {
                                    optimisticSavedListStates[tweet.mid] = false
                                }
                                tweetsBinding.wrappedValue.removeAll { $0.mid == tweet.mid }
                            } else if name == .favoriteAdded, feedIdentifier == "favorites_\(appUserId)" {
                                if isRollback {
                                    optimisticSavedListStates.removeValue(forKey: tweet.mid)
                                } else if isOptimistic {
                                    optimisticSavedListStates[tweet.mid] = true
                                }
                                tweetsBinding.wrappedValue.removeAll { $0.mid == tweet.mid }
                                tweetsBinding.wrappedValue.insert(tweet, at: 0)
                            } else if name == .bookmarkRemoved, feedIdentifier == "bookmarks_\(appUserId)" {
                                if isRollback {
                                    optimisticSavedListStates.removeValue(forKey: tweet.mid)
                                } else if isOptimistic {
                                    optimisticSavedListStates[tweet.mid] = false
                                }
                                tweetsBinding.wrappedValue.removeAll { $0.mid == tweet.mid }
                            } else if name == .bookmarkAdded, feedIdentifier == "bookmarks_\(appUserId)" {
                                if isRollback {
                                    optimisticSavedListStates.removeValue(forKey: tweet.mid)
                                } else if isOptimistic {
                                    optimisticSavedListStates[tweet.mid] = true
                                }
                                tweetsBinding.wrappedValue.removeAll { $0.mid == tweet.mid }
                                tweetsBinding.wrappedValue.insert(tweet, at: 0)
                            } else if name == .newTweetCreated, shouldUseProfileNewTweetsBanner {
                                let stagingResult = stageProfileNewTweetsBehindBannerIfNeeded([tweet], reason: "newTweetCreated notification")
                                if !stagingResult.deferredTweetIds.contains(tweet.mid) {
                                    notification.action(tweet)
                                }
                            } else {
                                notification.action(tweet)
                            }
                        }
                        // Special case: tweetId notifications send String instead of Tweet
                        if notification.key == "tweetId", let tweetId = tweetIdPayload {
                            // Find tweet once for efficiency (avoid multiple O(n) searches)
                            let tweetIndex = tweetsBinding.wrappedValue.firstIndex(where: { $0.mid == tweetId })
                            
                            if notification.name == .tweetDeleted {
                                TweetDeletionRegistry.shared.markDeleted(tweetId)
                                // For tweet deletion, handle directly in TweetListView
                                if let index = tweetIndex {
                                    tweetsBinding.wrappedValue.remove(at: index)
                                }
                                TweetCacheManager.shared.deleteTweet(mid: tweetId)
                            } else if notification.name == .tweetPrivacyChanged {
                                if let index = tweetIndex {
                                    let changedTweet = tweetsBinding.wrappedValue[index]
                                    notification.action(changedTweet)
                                }
                            } else {
                                // For other notifications, call the custom handler
                                if let index = tweetIndex {
                                    notification.action(tweetsBinding.wrappedValue[index])
                                }
                            }
                        }
                    }
                }
                // Special case: blockUser may send blockedUserId to remove all tweets from that user
                let blockedUserId = notif.userInfo?["blockedUserId"] as? String
                MainActor.assumeIsolated {
                    if let blockedUserId {
                        tweetsBinding.wrappedValue.removeAll { $0.authorId == blockedUserId }
                    }
                }
            }
            
            notificationObservers.append(observer)
        }

        // Always observe .tweetRestored to re-insert optimistically deleted tweets on failure
        let restoredObserver = NotificationCenter.default.addObserver(
            forName: .tweetRestored,
            object: nil,
            queue: .main
        ) { notif in
            guard let tweetId = notif.userInfo?["tweetId"] as? String else { return }
            MainActor.assumeIsolated {
                TweetDeletionRegistry.shared.unmarkDeleted(tweetId)
                // Only restore if not already in the list
                guard !tweetsBinding.wrappedValue.contains(where: { $0.mid == tweetId }) else { return }
                if let tweet = Tweet.getInstance(for: tweetId) {
                    tweetsBinding.wrappedValue.mergeTweets([tweet])
                }
            }
        }
        notificationObservers.append(restoredObserver)
    }

    /// Clean up notification observers
    private func cleanupNotificationObservers() {
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        notificationObservers.removeAll()
    }
    
    /// Setup observer to fetch new tweets when app comes to foreground
    private func setupForegroundObserver() {
        // Main feed foreground checks are handled centrally by AppDelegate so they
        // can queue the shared new-tweets banner instead of merging directly.
        guard feedIdentifier != "mainFeed" else { return }
        guard foregroundObserver == nil else { return }
        
        // Listen for app becoming active (returning from background or screen lock)
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                // Only fetch if initial load has completed (avoid interfering with app startup)
                guard self.initialLoadComplete else {
                    print("📱 [FOREGROUND] Skipping fetch - initial load not complete")
                    return
                }

                // Fetch new tweets when app comes to foreground
                print("📱 [FOREGROUND] App became active - fetching new tweets...")
                await self.fetchNewTweetsOnForeground()
            }
        }
    }
    
    /// Fetch new tweets when app comes to foreground
    /// This refreshes the first page and routes prepended tweets through the tap-to-load banner.
    private func fetchNewTweetsOnForeground() async {
        // Don't fetch if already loading or refreshing
        guard !isLoading && !isLoadingMore else {
            print("📱 [FOREGROUND] Skipping - already loading")
            return
        }

        // After a long background the video proxy needs to restart before this fetch triggers
        // rebuildVideoListAndRefreshVisibility. Racing the two paths causes the coordinator to
        // rebuild allVideos mid-recovery, which can leave the primary video stuck unplayed.
        // Wait up to 2s for video infrastructure to be ready before issuing the network call.
        if !AppDelegate.isVideoInfrastructureReady {
            var waited = 0
            while !AppDelegate.isVideoInfrastructureReady && waited < 20 {
                try? await Task.sleep(nanoseconds: 100_000_000) // 100ms
                waited += 1
            }
            print("📱 [FOREGROUND] Infrastructure wait: \(waited * 100)ms (\(AppDelegate.isVideoInfrastructureReady ? "ready" : "timed out"))")
        }

        print("📱 [FOREGROUND] Fetching fresh tweets from server...")

        if let onForegroundRefresh {
            await onForegroundRefresh()
            return
        }
        
        do {
            // Fetch fresh tweets from server (page 0, no cache)
            let freshTweets = try await tweetFetcher(0, pageSize, false, [])
            let validTweets = visibleTweetsExcludingDeleted(freshTweets.compactMap { $0 })
            
            await MainActor.run {
                if !validTweets.isEmpty {
                    let renderableTweets: [Tweet]
                    if shouldUseProfileNewTweetsBanner {
                        renderableTweets = stageProfileNewTweetsBehindBannerIfNeeded(
                            validTweets,
                            reason: "foreground refresh"
                        ).tweetsToRender
                    } else {
                        renderableTweets = validTweets
                    }

                    // For preserveOrder lists (bookmarks/favorites), append in server order
                    // For other lists, merge with timestamp sorting
                    if !renderableTweets.isEmpty {
                        if preserveOrder {
                            tweets.appendTweetsPreservingOrder(renderableTweets)
                        } else {
                            tweets.mergeTweets(renderableTweets)
                        }
                    }
                    resetDeferredPageReads()
                    currentPage = 0
                    setPaginationStateFromServerResponse(
                        responseCount: freshTweets.count,
                        page: 0,
                        pageSize: pageSize,
                        role: .refresh,
                        reason: "foregroundRefresh freshTweets=\(freshTweets.count)"
                    )

                    // Update video manager with debouncing
                    scheduleMemoryMaintenance(delay: 0.2)

                    print("📱 [FOREGROUND] ✅ Processed \(validTweets.count) fresh tweets")
                } else {
                    print("📱 [FOREGROUND] No new tweets found")
                }
            }
        } catch {
            print("📱 [FOREGROUND] ❌ Error fetching tweets: \(error)")
        }
    }
    
    func performInitialLoad() async {
        resetDeferredPageReads()
        currentPage = 0
        didConfirmEmptyFromServer = false
        setPaginationState(.canLoadMore, reason: "performInitialLoad")
        // First paint is cache-first. Do not show the blank loading spinner until
        // the first cache probe misses; otherwise a valid cached profile briefly
        // looks blocked by network even though cached rows are about to render.
        if tweets.isEmpty {
            isLoading = false
        }
        let page: UInt = 0
        var didLoadCachedContent = false

        do {
            // Step 1: Load the first cached page for the first paint. This mirrors
            // Android: if the requested cached page has anything renderable, show it
            // immediately and let server refresh / scroll pagination handle the rest.
            let tweetsFromCache = try await tweetFetcher(page, pageSize, true, [])
            let validPage = applyingOptimisticSavedListAdditions(
                to: visibleTweetsExcludingDeleted(tweetsFromCache.compactMap { $0 }),
                page: page
            )
            let resumeSnapshot = pendingBackgroundResumeSnapshotForInitialLoad()

            if let resumeSnapshot,
               let targetTweetId = resumeSnapshot.anchorTweetId ?? resumeSnapshot.topTweetId,
               !validPage.contains(where: { $0.mid == targetTweetId }) {
                BackgroundResumeStateStore.shared.clear(reason: "saved tweet not in first cached page")
                print("[BackgroundResume] Skipped deep cached resume search for saved tweet \(targetTweetId)")
            }

            let hasCachedContent = !validPage.isEmpty
            didLoadCachedContent = hasCachedContent

            if hasCachedContent {
                await MainActor.run {
                    // Use direct assignment for page 0 so cached order is not disturbed.
                    tweets = validPage
                    currentPage = page

                    // Schedule memory maintenance for the first visible cache page.
                    scheduleMemoryMaintenance(delay: 0.2)

                    // Don't mark as loaded yet - wait for server fetch to complete
                    // This prevents "No tweet yet" from showing prematurely if cached tweets
                    // are filtered out (e.g., pinned tweets) before server fetch completes
                    isLoading = false
                    initialLoadComplete = false  // Keep false until server fetch completes
                    didConfirmEmptyFromServer = false
                }

                await Task.yield()
            } else {
                // No cached content - keep showing loading spinner and wait for server
                await MainActor.run {
                    isLoading = true
                    initialLoadComplete = false
                }
            }

            // End startup phase after 3 seconds
            Task.detached(priority: .background) {
                try? await Task.sleep(nanoseconds: 3_000_000_000) // 3 seconds
                await videoLoadingManager.endStartupPhase()
            }
        } catch {
            await MainActor.run {
                if tweets.isEmpty {
                    isLoading = true
                    initialLoadComplete = false
                }
                didConfirmEmptyFromServer = false
            }
        }
        
        if feedIdentifier == "mainFeed",
           didLoadCachedContent,
           UIApplication.shared.applicationState != .active {
            await MainActor.run {
                isLoading = false
                initialLoadComplete = true
            }
            print("📋 [CACHE LOAD] Deferred main feed server refresh while app is not active; foreground refresh will queue banner")
            return
        }

        // Step 2 runs from the task keyed by this state. SwiftUI must observe this
        // transition before starting that task, so cached rows get a render pass first.
        initialCacheLoadComplete = true
    }
    


    /// Refresh tweets from server (pull-to-refresh)
    ///
    /// Uses the same pagination algorithm as updateTweetsWithServerData:
    /// - responseSize >= pageSize: keep loading (more entries might exist)
    /// - responseSize < pageSize: stop (server depleted)
    func refreshTweets() async {
        guard !isLoading else {
            return
        }

        isLoading = true
        initialLoadComplete = false
        didConfirmEmptyFromServer = false
        setPaginationState(.canLoadMore, reason: "refreshTweets")
        resetDeferredPageReads()
        currentPage = 0

        // DON'T clear existing tweets - keep them while refreshing for better UX
        // await MainActor.run {
        //     tweets.removeAll()
        // }

        await loadFromServer(page: 0, pageSize: pageSize, role: .refresh) { _ in }
    }

    private func refreshTweetsFromUserPull() async {
        guard initialLoadComplete, !isLoading, !isLoadingMore else {
            print("🔄 [PULL REFRESH] Skipped while feed is still loading, feed=\(feedIdentifier)")
            return
        }

        isLoading = true
        initialLoadComplete = false
        didConfirmEmptyFromServer = false
        setPaginationState(.canLoadMore, reason: "refreshTweetsFromUserPull")
        resetDeferredPageReads()
        currentPage = 0

        // Mark the list as refreshing before profile recovery mutates its User
        // or Tweets. This prevents layout-driven pagination from starting while
        // resync_user is updating the access node.
        await onRefreshExtra?()

        do {
            let cachedTweets = try await tweetFetcher(0, pageSize, true, [])
            let visibleCachedTweets = visibleTweetsExcludingDeleted(cachedTweets.compactMap { $0 })

            if !visibleCachedTweets.isEmpty {
                if preserveOrder {
                    tweets = visibleCachedTweets
                } else {
                    tweets.mergeTweets(visibleCachedTweets)
                }
                scheduleMemoryMaintenance(delay: 0.2)
                print("🔄 [PULL REFRESH] Rendered \(visibleCachedTweets.count) cached tweet(s) before server refresh, feed=\(feedIdentifier)")
            }
        } catch {
            print("🔄 [PULL REFRESH] Cache refresh failed before server refresh, feed=\(feedIdentifier): \(error)")
        }

        await loadFromServer(page: 0, pageSize: pageSize, role: .pagination) { _ in }
    }

    func loadMoreTweets(page: UInt? = nil, forceLoad: Bool = false) {
        // maxTweetsInMemory just triggers a viewport-aware trim (see scheduleMemoryMaintenance /
        // trimRequestToken) — it keeps the array bounded without blocking pagination, so users
        // can keep scrolling through hundreds of tweets. hardPaginationStopCount is only a rare
        // safety valve in case trimming can't keep up (e.g. table view detached).
        if tweets.count >= hardPaginationStopCount && !forceLoad {
            print("⚠️ [MEMORY] Reached hard pagination stop (\(hardPaginationStopCount)), stopping pagination")
            setPaginationState(.memoryLimited, reason: "loadMoreTweets hardPaginationStopCount")
            return
        }

        // Allow bypassing hasMoreTweets check for manual pull-to-load
        guard (paginationState.canLoadMore || forceLoad), !isLoadingMore, initialLoadComplete else {
            return 
        }
        
        // Set loading flag IMMEDIATELY to prevent duplicate calls
        isLoadingMore = true
        
        let nextPage = page ?? (currentPage + 1)
        
        // Load single page only (no batch prefetch)
        loadSinglePage(page: nextPage) { _ in }
    }
    
    // MARK: - Batch Loading (Removed - now using single page loads only)
    
    private func loadSinglePage(page: UInt, completion: @escaping (Bool) -> Void) {
        let pageSize = self.pageSize

        Task {
            // Record loading start time
            let startTime = Date()

            await MainActor.run {
                isLoadingMore = true
                loadingStartTime = startTime
            }

            // Step 1: the cache. When it puts new rows on screen, the page is done: no
            // server read now. The read is owed (cacheOnlyPages) and runs when the scroll
            // stops, so a fast scroll is fed from the cache alone and never waits on the
            // server for pages the user is only passing through.
            do {
                let tweetsFromCache = try await tweetFetcher(page, pageSize, true, [])

                if !tweetsFromCache.isEmpty {
                    let cacheAddedRows = await MainActor.run {
                        // For preserveOrder lists (bookmarks/favorites), append in server order
                        // For other lists, merge with timestamp sorting
                        let visibleCachedTweets = visibleTweetsExcludingDeleted(tweetsFromCache.compactMap { $0 })
                        let rowCountBefore = tweets.count
                        applyCachedPaginationTweets(
                            visibleCachedTweets,
                            page: page
                        )
                        guard tweets.count > rowCountBefore else { return false }
                        pageTweetIds[page] = visibleCachedTweets.map(\.mid)
                        cacheOnlyPages.insert(page)
                        isLoadingMore = false
                        loadingStartTime = nil
                        return true
                    }
                    print("✅ [PAGINATION] Loaded \(tweetsFromCache.count) tweets from cache for page \(page), addedRows=\(cacheAddedRows)")
                    if cacheAddedRows {
                        // Not scrolling (e.g. pages loaded to fill the screen): there is no
                        // scroll stop to wait for, so read now.
                        await MainActor.run {
                            if !isFeedScrollInteractionActive {
                                readCacheShownPagesFromServer(visibleTweetIds: [])
                            }
                        }
                        return
                    }
                }
            } catch {
                // Cache fetch failed - not critical, we'll try server next
                print("⚠️ [PAGINATION] Cache fetch failed for page \(page): \(error), will try server")
            }

            // Step 2: the cache added nothing, so the server supplies this page and the
            // spinner stays until it does. Tweets the list already holds come back as stubs.
            await loadFromServer(
                page: page,
                pageSize: pageSize,
                role: .pagination,
                knownTweetIds: await MainActor.run { knownTweetIds(around: page) },
                completion: completion
            )
            await MainActor.run {
                isLoadingMore = false
                loadingStartTime = nil
            }
        }
    }

    /// Ids for the `known` parameter of page `page`'s server read: what pages page-1 ...
    /// page+1 put on screen, limited to rows still in the list (the reply's stubs are
    /// filled from those rows, so an id must not be listed once its row is gone). The
    /// neighbouring pages absorb the small drift between cached and server page edges.
    private func knownTweetIds(around page: UInt) -> [MimeiId] {
        let window = (page > 0 ? page - 1 : page)...(page + 1)
        let listed = Set(tweets.map(\.mid))
        return window.flatMap { pageTweetIds[$0] ?? [] }.filter { listed.contains($0) }
    }

    /// Runs the server reads cache-first paging put off, once the scroll has stopped:
    /// pages with rows on screen in full (fresh counts), at most once per
    /// minimumFullReadInterval each; every other cache-shown page once with `known`.
    /// Pages are read one at a time, and the run stops between pages if the user starts
    /// scrolling again; unread pages stay owed for the next stop.
    private func readCacheShownPagesFromServer(visibleTweetIds: [MimeiId]) {
        guard initialLoadComplete, !isLoading else { return }
        let visible = Set(visibleTweetIds)
        let now = Date()
        let fullReads = pageTweetIds
            .filter { _, ids in ids.contains(where: visible.contains) }
            .map(\.key)
            .filter { page in pageFullReadAt[page].map { now.timeIntervalSince($0) >= minimumFullReadInterval } ?? true }
            .sorted()
        let knownReads = cacheOnlyPages.subtracting(fullReads).sorted()
        guard !fullReads.isEmpty || !knownReads.isEmpty else { return }

        // Claim the pages now, so a second stop while these reads run does not repeat them.
        let reads = fullReads.map { DeferredPageRead(page: $0, isFullRead: true, wasOwed: cacheOnlyPages.contains($0)) }
            + knownReads.map { DeferredPageRead(page: $0, isFullRead: false, wasOwed: true) }
        for read in reads {
            if read.isFullRead { pageFullReadAt[read.page] = now }
            cacheOnlyPages.remove(read.page)
        }

        let taskId = UUID()
        deferredPageReadTasks[taskId] = Task { @MainActor in
            defer { deferredPageReadTasks.removeValue(forKey: taskId) }
            for (index, read) in reads.enumerated() {
                guard !Task.isCancelled else { return }
                if isFeedScrollInteractionActive {
                    releaseUnreadPages(reads[index...])
                    return
                }
                let known = read.isFullRead ? [] : knownTweetIds(around: read.page)
                do {
                    let fetched = try await tweetFetcher(read.page, pageSize, false, known)
                    // A page-zero reset cancels this read even if the RPC itself finishes.
                    // Its old page must not be appended into the refreshed list.
                    guard !Task.isCancelled else { return }
                    let valid = visibleTweetsExcludingDeleted(fetched.compactMap { $0 })
                    applyPaginatedTweets(valid, appendingNewRows: preserveOrder)
                    pageTweetIds[read.page] = valid.map(\.mid)
                } catch {
                    guard !Task.isCancelled else { return }
                    DiagnosticLog.error("feed", "Deferred page read failed, feed=\(feedIdentifier) page=\(read.page) full=\(read.isFullRead): \(error)")
                    releaseUnreadPages([read][...])
                }
            }
        }
    }

    /// Page numbers belong to one pagination pass. Cancel its deferred reads before
    /// returning to page zero, together with the claims and ids those reads used.
    private func resetDeferredPageReads() {
        for task in deferredPageReadTasks.values { task.cancel() }
        deferredPageReadTasks.removeAll()
        pageTweetIds.removeAll()
        cacheOnlyPages.removeAll()
        pageFullReadAt.removeAll()
    }

    /// Undoes the claim on pages that were not read, so the next scroll stop picks them up.
    private func releaseUnreadPages(_ reads: ArraySlice<DeferredPageRead>) {
        for read in reads {
            if read.isFullRead { pageFullReadAt[read.page] = nil }
            if read.wasOwed { cacheOnlyPages.insert(read.page) }
        }
    }

    // MARK: - Server Loading (No Retry)
    private func loadFromServer(
        page: UInt,
        pageSize: UInt,
        role: TweetServerLoadRole,
        knownTweetIds: [MimeiId] = [],
        completion: @escaping (Bool) -> Void
    ) async {
        var pageToLoad = page
        var skippedEmptyFullPages = 0
        let maxEmptyFullPagesToSkip = 200
        var foundValidTweets = false
        var lastResponseSize: Int?

        while true {
            do {
                let tweetsFromServer = try await tweetFetcher(pageToLoad, pageSize, false, knownTweetIds)
                let validServerTweets = visibleTweetsExcludingDeleted(tweetsFromServer.compactMap { $0 })
                let shouldLoadNextPage = validServerTweets.isEmpty && tweetsFromServer.count >= pageSize
                foundValidTweets = foundValidTweets || !validServerTweets.isEmpty
                lastResponseSize = tweetsFromServer.count

                await MainActor.run {
                    updateTweetsWithServerData(
                        validServerTweets: validServerTweets,
                        tweetsFromServer: tweetsFromServer,
                        page: pageToLoad,
                        pageSize: pageSize,
                        role: role
                    )
                    if role == .pagination && pageToLoad > 0 {
                        pageTweetIds[pageToLoad] = validServerTweets.map(\.mid)
                    }
                }

                guard shouldLoadNextPage else {
                    break
                }

                skippedEmptyFullPages += 1
                if skippedEmptyFullPages >= maxEmptyFullPagesToSkip {
                    print("⚠️ [PAGINATION] Stopped auto-skipping after \(skippedEmptyFullPages) full empty pages from page \(page)")
                    await MainActor.run {
                        if page == 0 {
                            isLoading = false
                            initialLoadComplete = true
                            didConfirmEmptyFromServer = false
                        }
                    }
                    break
                }

                pageToLoad += 1
                print("📊 [PAGINATION] Auto-loading next page \(pageToLoad) after full empty page")
            } catch {
                // A failed page is otherwise invisible: the spinner stops, no rows arrive and
                // pagination state is left untouched (correctly — an error is not "no more").
                // Also written to diagnostics.log (Files app): print is lost in a Release build
                // that is not attached to Xcode.
                DiagnosticLog.error("feed", "Server load failed, feed=\(feedIdentifier) page=\(pageToLoad) role=\(role): \(error)")
                // Tell the user only when the NEXT page failed (they are at the bottom, waiting
                // on it); the table shows it in its footer where "No more tweets" appears.
                // Page-0 refreshes are a background freshness path with their own cached rows
                // on screen, so a failure there is not worth interrupting for. Pagination state
                // is left as it was (a failed page is not "no more tweets"), so the next scroll
                // retries. A cancelled load (scrolled away, view gone) is not a failure.
                if role == .pagination, page > 0,
                   !Task.isCancelled, !(error is CancellationError), (error as NSError).code != NSURLErrorCancelled {
                    await MainActor.run { loadMoreFailureToken += 1 }
                }
                await MainActor.run {
                    // Mark initial load as complete even on error for page 0
                    if page == 0 {
                        isLoading = false
                        initialLoadComplete = true
                        didConfirmEmptyFromServer = false
                    }
                    // Don't modify tweets array - keep cached data intact
                }
                break
            }
        }

        await MainActor.run {
            if page == 0 {
                isLoading = false
                initialLoadComplete = true

                if foundValidTweets {
                    didConfirmEmptyFromServer = false
                } else if let lastResponseSize, lastResponseSize < pageSize {
                    if tweets.isEmpty || emptyStateText != nil {
                        tweets = []
                        scheduleMemoryMaintenance()
                        didConfirmEmptyFromServer = true
                    } else {
                        didConfirmEmptyFromServer = false
                    }
                }
            }
        }
        completion(true)
    }

    private func reloadFromServerAfterRouteChange() async {
        await MainActor.run {
            if tweets.isEmpty {
                isLoading = true
                initialLoadComplete = false
                didConfirmEmptyFromServer = false
            }
        }
        await loadFromServer(page: 0, pageSize: pageSize, role: .refresh) { _ in }
    }
    
    // Helper function to update tweets with server data
    //
    // PAGINATION ALGORITHM - How It Works:
    // ====================================
    // This function is used by ALL tweet lists: main feed, bookmarks, favorites, user profiles
    //
    // Server Behavior (see TweetBackendApp/get_user_meta.js):
    // -------------------------------------------------------
    // 1. Server gets ALL bookmark/favorite entries from user's list
    // 2. Sorts by timestamp (newest first)
    // 3. **Slices to requested page range FIRST** (e.g., entries 0-9 for page 0)
    // 4. Then calls get_tweet() for each entry in the slice
    // 5. Returns array where:
    //    - Array count = number of bookmark/favorite ENTRIES in the slice
    //    - Array items can be null if the tweet was deleted (get_tweet returns null)
    //
    // Key Insight:
    // -----------
    // The array count reflects the number of bookmark/favorite ENTRIES, NOT valid tweets!
    //
    // Example: User has 100 bookmarks, 20 are deleted tweets, pageSize=10
    // - Page 0: Server slices entries 0-9 → returns array of 10 items (some null)
    // - Page 9: Server slices entries 90-99 → returns array of 10 items (some null)
    // - Page 10: Server slices entries 100-109 → returns array of 0 items (no more entries)
    //
    // Pagination Rule (SIMPLE):
    // ------------------------
    // if responseSize >= pageSize → more entries might exist, hasMoreTweets = true
    // if responseSize < pageSize → no more entries, hasMoreTweets = false
    //
    // This works because:
    // - Full page (count >= pageSize) means server had enough entries to fill the page
    // - Partial page (count < pageSize) means server ran out of entries
    //
    // NOTE: This is DIFFERENT from validCount (number of non-null tweets)
    // We must check responseSize, not validCount!
    private func updateTweetsWithServerData(
        validServerTweets: [Tweet],
        tweetsFromServer: [Tweet?],
        page: UInt,
        pageSize: UInt,
        role: TweetServerLoadRole
    ) {
        let validServerTweets = applyingOptimisticSavedListAdditions(
            to: validServerTweets,
            page: page
        )
        let renderableServerTweets: [Tweet]
        if page == 0 {
            renderableServerTweets = stageProfileNewTweetsBehindBannerIfNeeded(
                validServerTweets,
                reason: "server page 0 refresh"
            ).tweetsToRender
        } else {
            renderableServerTweets = validServerTweets
        }
        let hasValidTweet = !renderableServerTweets.isEmpty

        // BRANCH 1: Got valid tweets - check response size
        if hasValidTweet {
            didConfirmEmptyFromServer = false
            // For preserveOrder lists (bookmarks/favorites), page 0 should always REPLACE
            // to ensure correct server order (sorted by bookmark/favorite time)
            if page == 0 && preserveOrder {
                tweets = renderableServerTweets
                currentPage = max(currentPage, page)
                setPaginationStateFromServerResponse(
                    responseCount: tweetsFromServer.count,
                    page: page,
                    pageSize: pageSize,
                    role: role,
                    reason: "updateTweetsWithServerData BRANCH1 preserveOrder page=0 responseCount=\(tweetsFromServer.count)"
                )
                scheduleMemoryMaintenance(delay: 0.2)
            } else if page == 0 && tweets.isEmpty {
                tweets = renderableServerTweets
                currentPage = max(currentPage, page)
                setPaginationStateFromServerResponse(
                    responseCount: tweetsFromServer.count,
                    page: page,
                    pageSize: pageSize,
                    role: role,
                    reason: "updateTweetsWithServerData BRANCH1 page=0 tweets.isEmpty responseCount=\(tweetsFromServer.count)"
                )
                scheduleMemoryMaintenance(delay: 0.2)
            } else {
                // For preserveOrder lists (bookmarks/favorites), append in server order
                // For other lists, merge with timestamp sorting
                applyServerPaginationTweets(
                    renderableServerTweets,
                    responseCount: tweetsFromServer.count,
                    page: page,
                    pageSize: pageSize,
                    role: role
                )
            }

            print("📊 [PAGINATION] Page \(page): got \(tweetsFromServer.count) entries (\(validServerTweets.count) valid), hasMoreTweets = \(paginationState.canLoadMore)")

            // Mark initial load as complete for page 0 only if we got valid tweets
            if page == 0 {
                isLoading = false
                initialLoadComplete = true
            }

        // BRANCH 1b: Valid profile page contained only new top tweets deferred behind the banner.
        } else if !validServerTweets.isEmpty {
            didConfirmEmptyFromServer = false
            currentPage = max(currentPage, page)
            setPaginationStateFromServerResponse(
                responseCount: tweetsFromServer.count,
                page: page,
                pageSize: pageSize,
                role: role,
                reason: "updateTweetsWithServerData BRANCH1b deferred-behind-banner page=\(page) responseCount=\(tweetsFromServer.count)"
            )
            if page == 0 {
                isLoading = false
                initialLoadComplete = true
            }
            print("📊 [PAGINATION] Page \(page): deferred \(validServerTweets.count) profile entries behind banner, hasMoreTweets = \(paginationState.canLoadMore)")

        // BRANCH 2: No valid tweets AND partial page - server depleted
        } else if tweetsFromServer.count < pageSize {
            // Partial page means server ran out of bookmark/favorite entries
            setPaginationStateFromServerResponse(
                responseCount: tweetsFromServer.count,
                page: page,
                pageSize: pageSize,
                role: role,
                reason: "updateTweetsWithServerData BRANCH2 partial-page page=\(page) responseCount=\(tweetsFromServer.count) validCount=\(validServerTweets.count)"
            )
            print("📊 [PAGINATION] Page \(page): got \(tweetsFromServer.count) entries (0 valid), PARTIAL PAGE - no more tweets")
            if page == 0 && (preserveOrder || tweets.isEmpty || emptyStateText != nil) {
                // Server confirmed an empty first page. Profile lists opt into
                // clearing stale cached rows so the empty state can be shown.
                // Saved lists are also authoritative on a successful empty response.
                tweets = []
                scheduleMemoryMaintenance()
                isLoading = false
                initialLoadComplete = true
                didConfirmEmptyFromServer = true
            } else if page == 0 {
                // Have cached tweets but server returned empty — keep cached content visible.
                // Either network failed (fetcher should have thrown) or server is temporarily empty.
                isLoading = false
                initialLoadComplete = true
                didConfirmEmptyFromServer = false
            }

        // BRANCH 3: No valid tweets BUT full page - keep trying next page
        } else {
            // Full page (all nils) means server had enough entries, continue to next page
            // Example: Page has 10 deleted bookmarks (all nils) - more entries might exist
            if page == 0 && preserveOrder {
                // The cached first page is entirely stale. Remove it while the
                // pagination loop searches later server pages for renderable rows.
                tweets = []
                scheduleMemoryMaintenance()
            }
            currentPage = max(currentPage, page)
            if shouldUpdateBottomPaginationState(role: role) {
                setPaginationState(.canLoadMore, reason: "updateTweetsWithServerData BRANCH3 full-page-all-nil page=\(page)")
            } else {
                print("📊 [PAGINATION STATE] \(feedIdentifier): keeping \(paginationState) (updateTweetsWithServerData BRANCH3 full-page-all-nil page=\(page), refresh does not own bottom pagination)")
            }
            print("📊 [PAGINATION] Page \(page): got \(tweetsFromServer.count) entries (0 valid), FULL PAGE - trying next page")
        }
    }

    // MARK: - Optimistic UI Methods
    func insertTweet(_ tweet: Tweet) {
        tweets.insert(tweet, at: 0)
    }
    
    // MARK: - Screen Filling
    /// Automatically loads more tweets until the screen is filled
    private func loadMoreToFillScreen() async {
        guard paginationState.canLoadMore, !isLoadingMore, !isLoading, initialLoadComplete else { return }
        
        
        // Temporarily disable auto-fill to prevent infinite loop
        await MainActor.run {
            needsMoreContent = false
        }
        
        // Load next page
        loadMoreTweets()
        
        // Re-enable after a short delay to allow UI to update
        Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000) // 1 second delay
            await MainActor.run {
                needsMoreContent = true
            }
        }
    }
}

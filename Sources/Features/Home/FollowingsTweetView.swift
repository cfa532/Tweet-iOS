import SwiftUI

struct FollowingsTweetView: View {
    @StateObject private var viewModel = FollowingsTweetViewModel.shared
    let onAvatarTap: (User) -> Void
    let onTweetTap: (Tweet) -> Void
    let onScroll: ((CGFloat, CGFloat) -> Void)?  // (offset, delta)
    let onShowLogin: (() -> Void)?
    let onShowToast: ((String, Bool) -> Void)?
    /// Height of the app header floating over this feed. Reserved as content inset so
    /// the header can hide without moving the table.
    var topContentInset: CGFloat = 0
    
    
    var body: some View {
        TweetListView(
            title: "",
            tweets: $viewModel.tweets,
            tweetFetcher: { page, size, isFromCache, knownTweetIds in
                let startTime = Date()
                if isFromCache {
                    print("📋 [CACHE LOAD] Fetching page \(page) from cache")
                    let cacheKey = TweetCacheManager.mainFeedCacheKey(appUserId: viewModel.hproseInstance.appUser.mid)
                    let cachedTweets = await TweetCacheManager.shared.fetchCachedTweets(
                        for: cacheKey, page: page, pageSize: size, currentUserId: viewModel.hproseInstance.appUser.mid, isProfileView: false)
                    let tweetsToReturn: [Tweet?]
                    if cachedTweets.isEmpty {
                        tweetsToReturn = await TweetCacheManager.shared.fetchCachedTweets(
                            for: viewModel.hproseInstance.appUser.mid, page: page, pageSize: size, currentUserId: viewModel.hproseInstance.appUser.mid, isProfileView: false)
                    } else {
                        tweetsToReturn = cachedTweets
                    }

                    let elapsed = Date().timeIntervalSince(startTime) * 1000
                    let validCount = tweetsToReturn.compactMap{$0}.count
                    print("✅ [CACHE LOAD] Returned \(validCount) tweets in \(String(format: "%.1f", elapsed))ms - rendering immediately!")
                    return tweetsToReturn
                } else {
                    print("🌐 [SERVER LOAD] Fetching page \(page) from server")
                    let serverTweets = try await viewModel.fetchTweets(page: page, pageSize: size, knownTweetIds: knownTweetIds)
                    let elapsed = Date().timeIntervalSince(startTime) * 1000
                    let validCount = serverTweets.compactMap{$0}.count
                    print("✅ [SERVER LOAD] Returned \(validCount) tweets in \(String(format: "%.1f", elapsed))ms")
                    return serverTweets
                }
            },
            showTitle: false,
            notifications: [
                TweetListNotification(
                    name: .newTweetCreated,
                    key: "tweet",
                    shouldAccept: { tweet in
                        print("DEBUG: [FollowingsTweetView] newTweetCreated notification received - tweetId: \(tweet.mid), isPrivate: \(tweet.isPrivate ?? false)")
                        return !(tweet.isPrivate ?? false)
                    },
                    action: { tweet in
                        print("DEBUG: [FollowingsTweetView] Calling handleNewTweet for: \(tweet.mid)")
                        viewModel.handleNewTweet(tweet)
                    }
                ),
                TweetListNotification(
                    name: .tweetDeleted,
                    key: "tweetId",
                    shouldAccept: { _ in true },
                    action: { tweet in viewModel.handleDeletedTweet(tweet.mid) }
                ),
                TweetListNotification(
                    name: .tweetPrivacyChanged,
                    key: "tweetId",
                    shouldAccept: { _ in true },
                    action: { tweet in viewModel.handlePrivacyChangedTweet(tweet) }
                )
            ],
            onScroll: { offset, delta in
                onScroll?(offset, delta)
            },
            onScrollStateChange: { _, isAtTop, isInteracting in
                viewModel.updateMainFeedScrollState(isAtTop: isAtTop, isInteracting: isInteracting)
            },
            topContentInset: topContentInset,
            allowDeleteAll: true,
            preservesScrollPositionOnPrepend: true,
            onRefreshExtra: {
                await viewModel.syncAppUserForUserPull()
            },
            onAvatarTap: { user in onAvatarTap(user) },
            onTweetTap: { tweet in onTweetTap(tweet) },
            onShowLogin: onShowLogin,
            onShowToast: onShowToast
        )
        .background(XTheme.backgroundColor)
        .onReceive(NotificationCenter.default.publisher(for: .tweetDeleted)) { notification in
            // Handle blocked user tweets removal
            if let blockedUserId = notification.userInfo?["blockedUserId"] as? String {
                let originalCount = viewModel.tweets.count
                viewModel.tweets.removeAll { $0.authorId == blockedUserId }
                let removedCount = originalCount - viewModel.tweets.count
                print("[FollowingsTweetView] Removed \(removedCount) tweets from blocked user: \(blockedUserId)")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .userDidLogin)) { _ in
            // Clear tweets and refresh when user logs in
            Task {
                await MainActor.run {
                    viewModel.clearTweets()
                    // Drop the previous session's cursors before warming this one's feed.
                    BackgroundTweetPrefetcher.shared.reset()
                    BackgroundTweetPrefetcher.shared.prefetchMainFeed()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .userDidLogout)) { _ in
            // Clear tweets and refresh when user logs out
            Task {
                await MainActor.run {
                    viewModel.clearTweets()
                    // The cursor and the pages behind it belong to the session that
                    // just ended; the next account must not inherit them.
                    BackgroundTweetPrefetcher.shared.reset()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .appUserReady)) { _ in
            // TweetListView.onAppear handles reloading when returning to an empty feed
        }
        .onAppear {
            onScroll?(0, 0)
            // Read ahead of the visible list while the network is idle, so paging down
            // the feed paints from cache instead of waiting on a page fetch.
            BackgroundTweetPrefetcher.shared.prefetchMainFeed()
        }
    }
}

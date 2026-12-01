//
//  TweetActionBarView.swift
//  Tweet
//
//  Pure UIKit action bar replacing SwiftUI TweetActionButtonsView.
//  5 buttons: comment, retweet, like, bookmark, share.
//  Business logic (optimistic updates, server sync) ported from TweetActionButtonsView.swift.
//
import UIKit
import SwiftUI
import Combine
import AVFoundation

/// Runs `work`, returning its result, or nil once `timeout` elapses.
///
/// `work` runs unstructured and is deliberately *not* awaited when the deadline
/// wins: share-preview generation can sit inside an AVFoundation asset load or a
/// blocking hprose RPC that ignores cancellation, and a task group would keep the
/// caller waiting on precisely the cases this deadline exists to escape. The task
/// is cancelled — cancellation-aware paths bail early — and otherwise left to
/// finish on its own, off the caller's critical path.
func withSharePreviewDeadline(
    _ timeout: TimeInterval,
    work: @escaping @Sendable () async -> UIImage?
) async -> UIImage? {
    let workTask = Task { await work() }
    let winner = SharePreviewDeadlineClaim()

    return await withCheckedContinuation { (continuation: CheckedContinuation<UIImage?, Never>) in
        Task {
            let image = await workTask.value
            if winner.claim() { continuation.resume(returning: image) }
        }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            if winner.claim() {
                workTask.cancel()
                continuation.resume(returning: nil)
            }
        }
    }
}

/// One-shot flag so exactly one racer resumes the continuation.
private final class SharePreviewDeadlineClaim: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

/// Which URL a share action embeds — see DEEPLINKING.md for the policy.
enum TweetShareLinkStyle {
    /// `https://dtweet.com/tweet/{mid}/{authorId}` — public preview-capable share URL;
    /// the OS opens the app when installed (all tweet action-bar share buttons)
    case deeplink
    /// Domain delivered by the backend's `check_upgrade`, using TweetWeb's
    /// domain share-link format — feed dropdown-menu share
    case webDomain
    /// The tweet author's provider-IP entry URL — detail-view dropdown menu
    case providerIP
}

@MainActor
enum TweetActionIcon: String, CaseIterable {
    case reply = "TweetActionReply"
    case repost = "TweetActionRepost"
    case like = "TweetActionLike"
    case liked = "TweetActionLiked"
    case bookmark = "TweetActionBookmark"
    case bookmarked = "TweetActionBookmarked"
    case share = "TweetActionShare"

    static let size: CGFloat = 19

    // Keep asset lookups out of the feed's cell configuration path.
    private static let images: [Self: UIImage] = Dictionary(uniqueKeysWithValues: allCases.compactMap { icon in
        UIImage(named: icon.rawValue).map { (icon, $0.withRenderingMode(.alwaysTemplate)) }
    })

    var uiImage: UIImage? { Self.images[self] }

    func label(_ title: LocalizedStringKey) -> some View {
        Image(rawValue, label: Text(title))
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: Self.size, height: Self.size)
            .frame(width: 20)
    }
}

class TweetActionBarView: UIView, UIAdaptivePresentationControllerDelegate {

    // MARK: - Action Buttons

    private let commentButton = ActionButtonView(icon: .reply)
    private let retweetButton = ActionButtonView(icon: .repost)
    private let likeButton = ActionButtonView(icon: .like)
    private let bookmarkButton = ActionButtonView(icon: .bookmark)
    private let shareButton: UIButton = {
        let btn = UIButton(type: .system)
        btn.setImage(TweetActionIcon.share.uiImage, for: .normal)
        btn.tintColor = XTheme.secondaryText
        btn.contentHorizontalAlignment = .trailing
        return btn
    }()
    private let shareSpinner: UIActivityIndicatorView = {
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.hidesWhenStopped = true
        return spinner
    }()

    // MARK: - State

    private var cancellables = Set<AnyCancellable>()
    private weak var currentTweet: Tweet?
    private var currentTweetId: String?
    private var hproseInstance: HproseInstance?

    // Debounce tracking
    private var lastCommentTime: Date = .distantPast
    private var lastRetweetTap: (tweetId: String, time: Date)?
    private var lastLikeTime: Date = .distantPast
    private var lastBookmarkTime: Date = .distantPast
    private var lastShareTime: Date = .distantPast
    private let cooldown: TimeInterval = 0.5

    // Callbacks
    var onCommentTap: (() -> Void)?
    var onShowLogin: (() -> Void)?
    var onShowToast: ((String, Bool) -> Void)? // (message, isError)
    var onShareVisibilityChange: ((Bool) -> Void)?
    weak var parentViewController: UIViewController?

    // Context
    var isInDetailView = false
    /// Overrides the action bar's default `.deeplink` style for dropdown menus.
    var shareLinkStyleOverride: TweetShareLinkStyle?
    weak var parentTweet: Tweet?       // For comments: the parent tweet this is a comment on
    weak var commentsVMParentTweet: Tweet?  // Fallback: commentsVM?.parentTweet

    // Share state
    private var attachmentPreviewImage: UIImage?
    private var isPreparingShare = false

    // UIKit comment composer overlay currently suppressing feed playback.
    private var activeCommentOverlayId: String?

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupViews()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // Consume all taps within the action bar so they never fall through to the cell.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, alpha > 0.01, self.point(inside: point, with: event) else { return nil }
        if let hit = super.hitTest(point, with: event) { return hit }
        return self
    }

    private func setupViews() {
        let tintColor = XTheme.secondaryText
        commentButton.tintColor = tintColor
        retweetButton.tintColor = tintColor
        likeButton.tintColor = tintColor
        bookmarkButton.tintColor = tintColor

        // Left group: first 4 buttons equally distributed
        let leftStack = UIStackView(arrangedSubviews: [commentButton, retweetButton, likeButton, bookmarkButton])
        leftStack.axis = .horizontal
        leftStack.distribution = .fillEqually
        leftStack.alignment = .center

        // Share button container (alone at right) — button fills container for large tap area
        let shareContainer = UIView()
        shareContainer.addSubview(shareButton)
        shareContainer.addSubview(shareSpinner)
        shareButton.translatesAutoresizingMaskIntoConstraints = false
        shareSpinner.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            shareButton.topAnchor.constraint(equalTo: shareContainer.topAnchor),
            shareButton.leadingAnchor.constraint(equalTo: shareContainer.leadingAnchor),
            shareButton.trailingAnchor.constraint(equalTo: shareContainer.trailingAnchor, constant: -4),
            shareButton.bottomAnchor.constraint(equalTo: shareContainer.bottomAnchor),
            shareSpinner.centerYAnchor.constraint(equalTo: shareContainer.centerYAnchor),
            shareSpinner.trailingAnchor.constraint(equalTo: shareContainer.trailingAnchor, constant: -4),
        ])

        addSubview(leftStack)
        addSubview(shareContainer)

        leftStack.translatesAutoresizingMaskIntoConstraints = false
        shareContainer.translatesAutoresizingMaskIntoConstraints = false

        NSLayoutConstraint.activate([
            leftStack.topAnchor.constraint(equalTo: topAnchor),
            leftStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            leftStack.bottomAnchor.constraint(equalTo: bottomAnchor),
            shareContainer.topAnchor.constraint(equalTo: topAnchor),
            shareContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            shareContainer.bottomAnchor.constraint(equalTo: bottomAnchor),

            // Left 80%, share 20% with padding gap between them
            leftStack.widthAnchor.constraint(equalTo: widthAnchor, multiplier: 0.80),
            shareContainer.widthAnchor.constraint(equalTo: widthAnchor, multiplier: 0.20),

            heightAnchor.constraint(equalToConstant: 30),
        ])

        // Button actions
        commentButton.onTap = { [weak self] in self?.handleComment() }
        retweetButton.onTap = { [weak self] in self?.handleRetweet() }
        likeButton.onTap = { [weak self] in self?.handleLike() }
        bookmarkButton.onTap = { [weak self] in self?.handleBookmark() }
        shareButton.addTarget(self, action: #selector(handleShare), for: .touchUpInside)
    }

    // MARK: - Configure

    func configure(tweet: Tweet, hproseInstance: HproseInstance) {
        self.hproseInstance = hproseInstance
        let previousTweet = currentTweet
        self.currentTweet = tweet
        let unavailable = tweet.authorId.isEmpty
        commentButton.isHidden = unavailable
        retweetButton.isHidden = unavailable
        shareButton.isHidden = unavailable
        likeButton.isHidden = unavailable && !tweet.isFavorite
        bookmarkButton.isHidden = unavailable && !tweet.isBookmarked

        if currentTweetId == tweet.mid, previousTweet === tweet { return }
        currentTweetId = tweet.mid
        cancellables.removeAll()

        // Set initial values
        updateCounts(tweet: tweet)
        updateIcons(tweet: tweet)

        // Subscribe to count changes
        tweet.$commentCount
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] count in
                self?.commentButton.setCount(count ?? 0)
            }
            .store(in: &cancellables)

        tweet.$retweetCount
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] count in
                self?.retweetButton.setCount(count ?? 0)
            }
            .store(in: &cancellables)

        tweet.$favoriteCount
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] count in
                self?.likeButton.setCount(count ?? 0)
            }
            .store(in: &cancellables)

        tweet.$bookmarkCount
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] count in
                self?.bookmarkButton.setCount(count ?? 0)
            }
            .store(in: &cancellables)

        tweet.$favorites
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let tweet = self?.currentTweet else { return }
                self?.updateIcons(tweet: tweet)
            }
            .store(in: &cancellables)
    }

    private func updateCounts(tweet: Tweet) {
        commentButton.setCount(tweet.commentCount ?? 0)
        retweetButton.setCount(tweet.retweetCount ?? 0)
        likeButton.setCount(tweet.favoriteCount ?? 0)
        bookmarkButton.setCount(tweet.bookmarkCount ?? 0)
    }

    private func updateIcons(tweet: Tweet) {
        let isFavorite = tweet.favorites?[UserActions.FAVORITE.rawValue] ?? false
        likeButton.setIcon(isFavorite ? .liked : .like)
        if isFavorite {
            likeButton.tintColor = UIColor.systemRed
        } else {
            likeButton.tintColor = XTheme.secondaryText
        }

        let isBookmarked = tweet.favorites?[UserActions.BOOKMARK.rawValue] ?? false
        bookmarkButton.setIcon(isBookmarked ? .bookmarked : .bookmark)
        if isBookmarked {
            bookmarkButton.tintColor = XTheme.accent
        } else {
            bookmarkButton.tintColor = XTheme.secondaryText
        }

        // Lit while the signed-in user holds at least one retweet of it.
        let hasRetweeted = tweet.favorites?[UserActions.RETWEET.rawValue] ?? false
        retweetButton.tintColor = hasRetweeted ? XTheme.accent : XTheme.secondaryText
    }

    // MARK: - Action Handlers

    private func debounce(_ lastTime: inout Date) -> Bool {
        let now = Date()
        guard now.timeIntervalSince(lastTime) > cooldown else { return false }
        lastTime = now
        return true
    }

    private func handleComment() {
        guard debounce(&lastCommentTime) else { return }
        guard let hproseInstance, !hproseInstance.appUser.isGuest else {
            onShowLogin?()
            return
        }

        // If callback is set, use it; otherwise present comment composer
        if let onCommentTap = onCommentTap {
            onCommentTap()
        } else if let tweet = currentTweet, let parentVC = parentViewController {
            // Present comment composer
            let commentsVM = CommentsViewModel(hproseInstance: hproseInstance, parentTweet: tweet)
            let commentCompose = CommentComposeView(tweet: tweet, commentsVM: commentsVM)
                .environmentObject(hproseInstance)
            let hostingController = UIHostingController(rootView: commentCompose)

            let overlayId = "commentCompose_\(tweet.mid)"
            activeCommentOverlayId = overlayId
            OverlayVisibilityCoordinator.shared.beginOverlay(id: overlayId, source: "TweetActionBarView")

            hostingController.presentationController?.delegate = self

            // Present modally
            parentVC.present(hostingController, animated: true)
        }
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        endActiveCommentOverlay(source: "TweetActionBarView")
    }

    private func endActiveCommentOverlay(source: String) {
        guard let overlayId = activeCommentOverlayId else { return }
        activeCommentOverlayId = nil
        OverlayVisibilityCoordinator.shared.endOverlay(id: overlayId, source: source)
    }

    private func handleRetweet() {
        guard let hproseInstance, !hproseInstance.appUser.isGuest else {
            onShowLogin?()
            return
        }
        guard let tweet = currentTweet else { return }
        let now = Date()
        if let lastRetweetTap, lastRetweetTap.tweetId == tweet.mid,
           now.timeIntervalSince(lastRetweetTap.time) < 2 {
            return
        }
        lastRetweetTap = (tweet.mid, now)
        NotificationCenter.default.post(name: .retweetStarted, object: nil)
        let commentParent = parentTweet ?? commentsVMParentTweet

        Task {
            do {
                guard let retweet = try await hproseInstance.retweet(tweet, commentParent: commentParent) else {
                    throw NSError(domain: "RetweetError", code: -1)
                }
                NotificationCenter.default.post(name: .newTweetCreated, object: nil,
                                                 userInfo: ["tweet": retweet])
            } catch {
                let message = ErrorMessageHelper.userFriendlyMessage(from: error)
                onShowToast?(message, true)
            }
        }
    }

    private func handleLike() {
        guard debounce(&lastLikeTime) else { return }
        guard let hproseInstance, !hproseInstance.appUser.isGuest else {
            onShowLogin?()
            return
        }
        guard let tweet = currentTweet else { return }

        let wasFavorite = tweet.favorites?[UserActions.FAVORITE.rawValue] ?? false
        let originalAppUserFavoriteCount = hproseInstance.appUser.favoritesCount ?? 0
        let originalAppUserFavoriteTweets = hproseInstance.appUser.favoriteTweets
        let originalFavorites = tweet.favorites
        let originalFavoriteCount = tweet.favoriteCount ?? 0

        // Optimistic update. The server's reply carries no tweet (the tweet-side
        // like list is written after it answers), so the count moves here.
        var newFavorites = tweet.favorites ?? [false, false, false]
        newFavorites[UserActions.FAVORITE.rawValue] = !wasFavorite
        tweet.favorites = newFavorites
        tweet.favoriteCount = max(0, originalFavoriteCount + (wasFavorite ? -1 : 1))
        hproseInstance.appUser.favoritesCount = originalAppUserFavoriteCount + (wasFavorite ? -1 : 1)
        if wasFavorite {
            hproseInstance.appUser.favoriteTweets?.removeAll { $0 == tweet.mid }
        } else {
            var favoriteTweets = hproseInstance.appUser.favoriteTweets ?? []
            favoriteTweets.removeAll { $0 == tweet.mid }
            favoriteTweets.insert(tweet.mid, at: 0)
            hproseInstance.appUser.favoriteTweets = favoriteTweets
        }
        NotificationCenter.default.post(
            name: wasFavorite ? .favoriteRemoved : .favoriteAdded,
            object: nil,
            userInfo: ["tweet": tweet, "optimistic": true]
        )

        Task {
            do {
                let (updatedTweet, updatedUser) = try await hproseInstance.toggleFavorite(
                    tweet,
                    isFavorite: !wasFavorite
                )

                if let updatedUser {
                    await MainActor.run {
                        hproseInstance.appUser.favoritesCount = updatedUser.favoritesCount
                        hproseInstance.appUser.favoriteTweets = updatedUser.favoriteTweets
                    }
                }
                if let updatedTweet {
                    await MainActor.run {
                        tweet.favorites = updatedTweet.favorites
                        tweet.favoriteCount = updatedTweet.favoriteCount
                    }
                }
            } catch {
                print("DEBUG: [handleLike] toggleFavorite failed: \(error)")
                await MainActor.run {
                    tweet.favorites = originalFavorites
                    tweet.favoriteCount = originalFavoriteCount
                    hproseInstance.appUser.favoritesCount = originalAppUserFavoriteCount
                    hproseInstance.appUser.favoriteTweets = originalAppUserFavoriteTweets
                    NotificationCenter.default.post(
                        name: wasFavorite ? .favoriteAdded : .favoriteRemoved,
                        object: nil,
                        userInfo: ["tweet": tweet, "rollback": true]
                    )
                    let msg = wasFavorite
                        ? NSLocalizedString("Failed to remove favorite. Please try again.", comment: "")
                        : NSLocalizedString("Failed to add favorite. Please try again.", comment: "")
                    print("DEBUG: [handleLike] Showing toast: \(msg)")
                    self.onShowToast?(msg, true)
                }
            }
        }
    }

    private func handleBookmark() {
        guard debounce(&lastBookmarkTime) else { return }
        guard let hproseInstance, !hproseInstance.appUser.isGuest else {
            onShowLogin?()
            return
        }
        guard let tweet = currentTweet else { return }

        let wasBookmarked = tweet.favorites?[UserActions.BOOKMARK.rawValue] ?? false
        let originalAppUserBookmarkCount = hproseInstance.appUser.bookmarksCount ?? 0
        let originalAppUserBookmarkedTweets = hproseInstance.appUser.bookmarkedTweets
        let originalFavorites = tweet.favorites
        let originalBookmarkCount = tweet.bookmarkCount ?? 0

        // Optimistic update. The server's reply carries no tweet, so the count moves here.
        var newFavorites = tweet.favorites ?? [false, false, false]
        newFavorites[UserActions.BOOKMARK.rawValue] = !wasBookmarked
        tweet.favorites = newFavorites
        tweet.bookmarkCount = max(0, originalBookmarkCount + (wasBookmarked ? -1 : 1))
        hproseInstance.appUser.bookmarksCount = originalAppUserBookmarkCount + (wasBookmarked ? -1 : 1)
        if wasBookmarked {
            hproseInstance.appUser.bookmarkedTweets?.removeAll { $0 == tweet.mid }
        } else {
            var bookmarkedTweets = hproseInstance.appUser.bookmarkedTweets ?? []
            bookmarkedTweets.removeAll { $0 == tweet.mid }
            bookmarkedTweets.insert(tweet.mid, at: 0)
            hproseInstance.appUser.bookmarkedTweets = bookmarkedTweets
        }
        NotificationCenter.default.post(
            name: wasBookmarked ? .bookmarkRemoved : .bookmarkAdded,
            object: nil,
            userInfo: ["tweet": tweet, "optimistic": true]
        )

        Task {
            do {
                let (updatedTweet, updatedUser) = try await hproseInstance.toggleBookmark(
                    tweet,
                    isBookmarked: !wasBookmarked
                )

                if let updatedUser {
                    await MainActor.run {
                        hproseInstance.appUser.bookmarksCount = updatedUser.bookmarksCount
                        hproseInstance.appUser.bookmarkedTweets = updatedUser.bookmarkedTweets
                    }
                }
                if let updatedTweet {
                    await MainActor.run {
                        tweet.favorites = updatedTweet.favorites
                        tweet.bookmarkCount = updatedTweet.bookmarkCount
                    }
                }
            } catch {
                print("DEBUG: [handleBookmark] toggleBookmark failed: \(error)")
                await MainActor.run {
                    tweet.favorites = originalFavorites
                    tweet.bookmarkCount = originalBookmarkCount
                    hproseInstance.appUser.bookmarksCount = originalAppUserBookmarkCount
                    hproseInstance.appUser.bookmarkedTweets = originalAppUserBookmarkedTweets
                    NotificationCenter.default.post(
                        name: wasBookmarked ? .bookmarkAdded : .bookmarkRemoved,
                        object: nil,
                        userInfo: ["tweet": tweet, "rollback": true]
                    )
                    let msg = wasBookmarked
                        ? NSLocalizedString("Failed to remove bookmark. Please try again.", comment: "")
                        : NSLocalizedString("Failed to add bookmark. Please try again.", comment: "")
                    print("DEBUG: [handleBookmark] Showing toast: \(msg)")
                    self.onShowToast?(msg, true)
                }
            }
        }
    }

    @objc private func handleShare() {
        guard debounce(&lastShareTime) else { return }
        guard let tweet = currentTweet, let hprose = hproseInstance else { return }

        isPreparingShare = true
        shareSpinner.startAnimating()
        shareButton.alpha = 0.3

        // Capture the current video frame BEFORE overlay pauses the video.
        // The MediaCellUIView already has an AVPlayerItemVideoOutput attached to the player,
        // so we can grab the pixel buffer synchronously via playerItem.outputs.
        captureVideoFrameBeforePause(for: tweet)

        // Register overlay for video coordination
        OverlayVisibilityCoordinator.shared.beginOverlay(id: "shareSheet_\(tweet.mid)", source: "TweetActionBarView")

        // If in detail view, pause the video explicitly
        if isInDetailView {
            DetailVideoManager.shared.pausePlayer()
        }

        Task { [self] in
            print("DEBUG: [SHARE] Share button tapped for tweet: \(tweet.mid)")

            // Load attachment preview if available
            if attachmentPreviewImage == nil {
                print("DEBUG: [SHARE] Loading attachment preview...")
                let preview = await loadAttachmentPreviewImage(
                    for: tweet,
                    hproseInstance: hprose,
                    timeout: Self.sharePreviewTimeout
                )
                await MainActor.run {
                    self.attachmentPreviewImage = preview
                    print("DEBUG: [SHARE] Preview image loaded: \(preview != nil ? "YES" : "NO")")
                }
            }

            // Create share items with preview
            let shareItems = await buildShareItems(for: tweet, hproseInstance: hprose)

            await MainActor.run { [self] in
                self.isPreparingShare = false
                self.shareSpinner.stopAnimating()
                self.shareButton.alpha = 1.0

                let activityVC = UIActivityViewController(activityItems: shareItems, applicationActivities: nil)

                activityVC.completionWithItemsHandler = { [weak self] _, _, _, _ in
                    guard let self = self else { return }
                    // Clean up
                    self.attachmentPreviewImage = nil
                    self.onShareVisibilityChange?(false)
                    OverlayVisibilityCoordinator.shared.endOverlay(id: "shareSheet_\(tweet.mid)", source: "TweetActionBarView")

                    // Reload visible videos after share sheet dismisses (with delay for overlay state to propagate)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        OverlayVisibilityCoordinator.shared.verifyConsistency(source: "TweetActionBarView share dismiss")
                        NotificationCenter.default.post(name: .reloadVisibleVideosOnly, object: nil)
                        print("DEBUG: [SHARE] Posted reloadVisibleVideosOnly after share sheet dismissed")
                    }
                }

                // Re-resolve parentViewController if it became nil (weak reference)
                let vc = self.parentViewController ?? self.findViewController()
                if let vc = vc {
                    self.parentViewController = vc
                    if let popover = activityVC.popoverPresentationController {
                        popover.sourceView = self.shareButton
                        popover.sourceRect = self.shareButton.bounds
                    }
                    vc.present(activityVC, animated: true)
                    self.onShareVisibilityChange?(true)
                } else {
                    // Presentation failed - clean up overlay
                    print("DEBUG: [SHARE] No parentViewController found, cannot present share sheet")
                    OverlayVisibilityCoordinator.shared.endOverlay(id: "shareSheet_\(tweet.mid)", source: "TweetActionBarView (no VC)")
                }
            }
        }
    }

    /// Build share items with rich preview
    private func buildShareItems(for tweet: Tweet, hproseInstance: HproseInstance) async -> [Any] {
        let effectiveParentTweet = parentTweet ?? commentsVMParentTweet
        // Action-bar shares use dtweet.com. Dropdown menus keep the backend
        // domain (t1.www33.shop) through shareLinkStyleOverride.
        let style = shareLinkStyleOverride ?? .deeplink
        // Both entries send the URL only. The action bar requests dtweet's OG
        // page; the menu requests t1's card path, which nginx proxies to the
        // same OG page. Without card=1 WeChat gets the SPA loader and blanks.
        let cardPreview: Bool
        switch style {
        case .deeplink, .webDomain:
            cardPreview = true
        default:
            cardPreview = false
        }
        let shareText = Self.buildShareText(
            tweet: tweet, hproseInstance: hproseInstance, style: style,
            parentTweet: effectiveParentTweet, cardPreview: cardPreview, urlOnly: true
        )
        // Share a native URL item, not a custom item source. WeChat handles
        // this path like a browser share and does not ask for a placeholder
        // item that can differ from the final URL.
        var items: [Any] = []
        if let url = URL(string: shareText) {
            items.append(url)
        } else {
            items.append(shareText)
        }
        // The Worker can only use a video's previewMid. When the app generated
        // a frame (especially for videos without a previewMid), share it too.
        if let previewImage = attachmentPreviewImage {
            items.append(CustomShareImage(image: previewImage))
        }
        return items
    }

    /// Share items for a tweet's dropdown menu, in the feed and in the detail
    /// view alike: uses the domain returned by `check_upgrade`, without applying
    /// the user's profile-level override.
    ///
    /// Pass `isInDetailView` from the detail screen so the preview reads the frame
    /// off `DetailVideoManager`'s on-screen player. Without it the lookup falls
    /// through to the feed's cached player — detail deliberately does not share
    /// players with MediaCell — and pays for a seek plus a buffer wait to
    /// reproduce a frame that is already on screen.
    @MainActor
    static func buildFeedMenuShareItems(
        tweet: Tweet,
        hproseInstance: HproseInstance,
        isInDetailView: Bool = false
    ) async -> [Any] {
        let helper = TweetActionBarView(frame: .zero)
        // Keep the two original domains: menu shares use the backend domain
        // (currently t1.www33.shop); the action bar uses dtweet.com. t1 proxies
        // card=1 paths to the same OG page.
        helper.shareLinkStyleOverride = .webDomain
        helper.isInDetailView = isInDetailView

        // Grab the on-screen frame synchronously, off the output the player
        // already has attached. On a hit this skips the async load entirely.
        helper.captureVideoFrameBeforePause(for: tweet)

        if helper.attachmentPreviewImage == nil {
            helper.attachmentPreviewImage = await helper.loadAttachmentPreviewImage(
                for: tweet,
                hproseInstance: hproseInstance,
                timeout: Self.sharePreviewTimeout
            )
        }
        return await helper.buildShareItems(for: tweet, hproseInstance: hproseInstance)
    }

    /// Build share text for a tweet.
    ///
    /// Share-URL policy (see DEEPLINKING.md):
    /// - `.deeplink`   action-bar share button — `https://dtweet.com/tweet/{mid}/{authorId}`;
    ///                 the OS opens the app when installed, browsers land on the web app.
    /// - `.webDomain`  dropdown-menu share, feed and detail view alike — domain
    ///                 delivered by the backend's `check_upgrade`
    ///                 (`hproseInstance.backendDomainToShare`).
    /// - `.providerIP` the author's provider-IP entry URL. No share action selects
    ///                 this today; kept as the DNS-free fallback format.
    static func buildShareText(tweet: Tweet, hproseInstance: HproseInstance, style: TweetShareLinkStyle, parentTweet: Tweet? = nil, cardPreview: Bool = false, urlOnly: Bool = false) -> String {
        var shareText = ""

        // Priority: title > content > attachment types
        if let title = tweet.title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let maxLength = 40
            shareText += title.count > maxLength ? String(title.prefix(maxLength)) + "..." : title
        } else if let content = tweet.content, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let maxLength = 40
            let cleaned = content.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            shareText += cleaned.count > maxLength ? String(cleaned.prefix(maxLength)) + "..." : cleaned
        } else {
            shareText += composeAttachmentTypeText(for: tweet)
        }

        // Add two newlines after text if there is text
        if !shareText.isEmpty {
            shareText += "\n\n"
        }

        // Add URL according to the requested link style
        let urlText: String
        let commentParams = parentTweet.map { "?fromComment=true&parentTweetId=\($0.mid)&parentAuthorId=\($0.authorId)" } ?? ""
        // Ask the dtweet Worker for an explicit OG card page even when WeChat's
        // user agent is not in its crawler whitelist. The timestamp keeps
        // WeChat from reusing a card cached under an older title/summary.
        let cardVersion = Int(Date().timeIntervalSince1970)
        let appId = AppConfig.appId
        let dtweetCardQuery = commentParams.isEmpty
            ? "?card=1&v=\(cardVersion)&appId=\(appId)"
            : "\(commentParams)&card=1&v=\(cardVersion)&appId=\(appId)"
        let linkQuery = cardPreview ? dtweetCardQuery : commentParams

        switch style {
        case .deeplink:
            // Keep IDs in the HTTP path so link-preview crawlers can request this tweet.
            urlText = "\(AppConfig.shareDomain)/tweet/\(tweet.mid)/\(tweet.authorId)\(linkQuery)"
        case .webDomain:
            // Domain delivered by the backend's check_upgrade
            var domain = hproseInstance.backendDomainToShare.trimmingCharacters(in: .whitespacesAndNewlines)
            if domain.isEmpty {
                domain = AppConfig.shareDomain
            }
            if !domain.hasPrefix("http://") && !domain.hasPrefix("https://") {
                domain = "http://" + domain
            }
            // t1 has a valid certificate and now serves the browser app over
            // HTTPS. Upgrade its links so WeChat does not show the HTTP warning.
            if let host = URL(string: domain)?.host?.lowercased(),
               ["t1.www33.shop", "www33.shop", "www.www33.shop", "tweet.www33.shop"].contains(host) {
                domain = "https://\(host)"
            }
            // dtweet serves path-based preview pages. The t1 browser host
            // proxies card=1 paths to dtweet; normal links keep its fragment
            // route. Other Leither hosts retain the fragment route.
            if let host = URL(string: domain)?.host?.lowercased(),
               ["dtweet.com", "www.dtweet.com", "dl.dtweet.com"].contains(host) {
                urlText = "\(AppConfig.shareDomain)/tweet/\(tweet.mid)/\(tweet.authorId)\(linkQuery)"
            } else if cardPreview {
                urlText = "\(domain)/tweet/\(tweet.mid)/\(tweet.authorId)\(dtweetCardQuery)"
            } else {
                urlText = "\(domain)/#tweet/\(tweet.mid)/\(tweet.authorId)\(commentParams)"
            }
        case .providerIP:
            // No share action selects this style today. The guard stays so any
            // future caller can only produce a validated public-IPv4 URL.
            guard let baseUrlString = publicIPv4BaseURL(
                from: tweet.author?.baseUrl?.absoluteString
            ) else {
                return ""
            }
            urlText = "\(baseUrlString)/entry?aid=\(AppConfig.appIdHash)&ver=last#/tweet/\(tweet.mid)/\(tweet.authorId)\(commentParams)"
        }

        if urlOnly {
            return urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if !shareText.isEmpty {
            shareText += urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            shareText += urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return shareText
    }

    /// Host part of a `.providerIP` share URL: a strictly public IPv4 base URL.
    /// Domains, IPv6, Tailscale/RFC 6598, private, loopback, link-local, multicast,
    /// and documentation/reserved IPv4 ranges are never returned.
    ///
    /// Currently has no callers — both dropdown menus share the `.webDomain` link.
    /// Kept, with `.providerIP` in `buildShareText`, for a link that works without
    /// DNS. To bring that style back, resolve the host here first and hand it to
    /// `buildShareText(style: .providerIP)`, which composes:
    ///
    ///     http://{public IPv4[:port]}/entry?aid={appIdHash}&ver=last#/tweet/{mid}/{authorId}
    ///
    /// - host: the author's cached `baseUrl` when it already is a public IPv4,
    ///   otherwise a fresh `getProviderIP(v4Only: true)`; nil when neither
    ///   qualifies, so the caller must handle "no public IPv4 available".
    /// - `/entry`: Leither's SPA entry point. It needs `aid` + `ver` as *query*
    ///   params to load the app bundle, which is why they sit before the `#`.
    /// - the route lives in the hash so the node serves `/entry` and the SPA router
    ///   resolves `#/tweet/...` client-side. Comment params append inside the hash.
    ///
    /// The resolved address is used for the share link only: composing a link must not
    /// move the author's read route, which the app picks by health and freshness.
    private static func getPublicIPv4BaseUrl(for tweet: Tweet, hproseInstance: HproseInstance) async -> String? {
        guard let author = tweet.author else {
            return nil
        }

        if let currentBaseUrl = publicIPv4BaseURL(from: author.baseUrl?.absoluteString) {
            return currentBaseUrl
        }

        // Resolve again when the cached route is not a public IPv4. Validate
        // the discovery result here even though getProviderIP also filters it.
        do {
            if let resolvedIP = try await hproseInstance.getProviderIP(author.mid, v4Only: true),
               let ipv4BaseUrl = publicIPv4BaseURL(from: resolvedIP) {
                return ipv4BaseUrl
            }
        } catch {}

        // Do not fall back to AppConfig/base URLs: they may be private routes.
        return nil
    }

    private static func publicIPv4BaseURL(from value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        let normalized = value.hasPrefix("http://") || value.hasPrefix("https://")
            ? value
            : "http://\(value)"
        guard let components = URLComponents(string: normalized),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              isStrictPublicIPv4(host) else {
            return nil
        }
        let portSuffix = components.port.map { ":\($0)" } ?? ""
        return "\(scheme)://\(host)\(portSuffix)"
    }

    private static func isStrictPublicIPv4(_ host: String) -> Bool {
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return false }
        let values = octets.compactMap { UInt8($0) }
        guard values.count == 4 else { return false }

        let a = values[0]
        let b = values[1]
        let c = values[2]
        switch (a, b, c) {
        case (0, _, _), (10, _, _), (127, _, _):
            return false
        case (100, 64...127, _):                         // RFC 6598 / Tailscale
            return false
        case (169, 254, _), (172, 16...31, _), (192, 168, _):
            return false
        case (192, 0, 0), (192, 0, 2), (192, 88, 99):   // special/test ranges
            return false
        case (198, 18...19, _), (198, 51, 100), (203, 0, 113):
            return false
        case (224...255, _, _):                         // multicast/reserved
            return false
        default:
            return true
        }
    }

    /// Ceiling on how long a share action waits for its preview image.
    /// Generating one can need a seek plus a segment fetch, or a cold asset load
    /// over IPFS; the share sheet must not sit behind that. `buildShareItems`
    /// already falls back to the app icon when there is no preview.
    static let sharePreviewTimeout: TimeInterval = 1.5

    /// `loadAttachmentPreviewImage` capped at `timeout`; returns nil when it expires.
    private func loadAttachmentPreviewImage(
        for tweet: Tweet,
        hproseInstance: HproseInstance,
        timeout: TimeInterval
    ) async -> UIImage? {
        await withSharePreviewDeadline(timeout) {
            await self.loadAttachmentPreviewImage(for: tweet, hproseInstance: hproseInstance)
        }
    }

    /// Load attachment preview image (first image or video thumbnail)
    private func loadAttachmentPreviewImage(for tweet: Tweet, hproseInstance: HproseInstance) async -> UIImage? {
        guard let sourceTweet = await resolveSourceTweetWithAttachments(tweet: tweet, hproseInstance: hproseInstance) else {
            return nil
        }

        guard let firstAttachment = sourceTweet.attachments?.first else {
            return nil
        }

        let baseURL = await resolveAttachmentBaseURL(for: sourceTweet, hproseInstance: hproseInstance)

        switch firstAttachment.type {
        case .image:
            // Try to get cached image first
            if let cached = ImageCacheManager.shared.getCachedCompressedImage(forMid: firstAttachment.mid) {
                return cropToCenter(image: cached)
            }

            // Load image from URL
            if let url = resolvedAttachmentURL(for: firstAttachment, baseURL: baseURL) {
                if let image = await ImageCacheManager.shared.loadAndCacheImage(from: url, for: firstAttachment) {
                    return cropToCenter(image: image)
                }
            }

        case .video, .hls_video:
            if let url = resolvedAttachmentURL(for: firstAttachment, baseURL: baseURL) {
                let isHLS = firstAttachment.type == .hls_video
                return await generateVideoPreviewImage(for: url, mediaID: firstAttachment.mid, isHLS: isHLS, tweet: tweet)
            }

        default:
            break
        }

        return nil
    }

    private func resolveSourceTweetWithAttachments(tweet: Tweet, hproseInstance: HproseInstance) async -> Tweet? {
        if let attachments = tweet.attachments, !attachments.isEmpty {
            return tweet
        }
        if let originalTweetId = tweet.originalTweetId,
           let originalAuthorId = tweet.originalAuthorId {
            if let original = Tweet.getInstance(for: originalTweetId),
               let attachments = original.attachments,
               !attachments.isEmpty {
                return original
            }
            if let original = try? await hproseInstance.getTweet(tweetId: originalTweetId, authorId: originalAuthorId),
               let attachments = original.attachments,
               !attachments.isEmpty {
                return original
            }
        }
        return nil
    }

    private func resolveAttachmentBaseURL(for sourceTweet: Tweet, hproseInstance: HproseInstance) async -> URL? {
        if let base = sourceTweet.author?.baseUrl {
            return base
        }
        let author = User.getInstance(mid: sourceTweet.authorId)
        if let base = author.baseUrl {
            return base
        }
        if let user = try? await hproseInstance.fetchUser(sourceTweet.authorId),
           let base = user.baseUrl {
            return base
        }
        return await MainActor.run {
            hproseInstance.appUser.baseUrl
        } ?? URL(string: AppConfig.baseUrl)
    }

    /// Resolve attachment URL with baseURL
    private func resolvedAttachmentURL(for attachment: MimeiFileType, baseURL: URL?) -> URL? {
        if let urlString = attachment.url, let url = URL(string: urlString), url.scheme != nil {
            return url
        }
        if let urlString = attachment.url, let base = baseURL {
            return URL(string: urlString, relativeTo: base) ?? base.appendingPathComponent(urlString)
        }
        if let baseURL = baseURL {
            return attachment.getUrl(baseURL)
        }
        return nil
    }

    // MARK: - Video Preview Generation

    /// Synchronously capture the current video frame before overlay pauses playback.
    /// Reads the AVPlayerItemVideoOutput the playing view already attached — MediaCellUIView
    /// in the feed, DetailVideoManager in the detail view.
    /// Sets attachmentPreviewImage directly so the async load is skipped.
    private func captureVideoFrameBeforePause(for tweet: Tweet) {
        // Resolve the source tweet (retweet → original)
        let sourceTweet: Tweet
        if let attachments = tweet.attachments, !attachments.isEmpty {
            sourceTweet = tweet
        } else if let originalTweetId = tweet.originalTweetId,
                  let original = Tweet.getInstance(for: originalTweetId),
                  let attachments = original.attachments, !attachments.isEmpty {
            sourceTweet = original
        } else {
            return
        }

        guard let firstAttachment = sourceTweet.attachments?.first,
              (firstAttachment.type == .video || firstAttachment.type == .hls_video) else { return }

        let mediaID = firstAttachment.mid

        // For detail view, capture from DetailVideoManager
        if isInDetailView,
           let player = DetailVideoManager.shared.currentPlayer,
           DetailVideoManager.shared.currentVideoMid == mediaID {
            if let frame = VideoFrameExtractor.currentDisplayedFrame(from: player) {
                VideoLastFrameCache.shared.set(frame, for: mediaID)
                attachmentPreviewImage = cropToCenter(image: frame)
            }
            return
        }

        // For the feed, the on-screen player belongs to the media cell: feed cells always
        // build an independent AVPlayer, so SharedAssetCache usually does not hold it.
        guard let player = MediaCellUIView.displayedFeedPlayer(for: mediaID)
                ?? SharedAssetCache.shared.getCachedPlayer(for: mediaID) else { return }
        if let frame = VideoFrameExtractor.currentDisplayedFrame(from: player) {
            VideoLastFrameCache.shared.set(frame, for: mediaID)
            attachmentPreviewImage = cropToCenter(image: frame)
        }
    }

    private func generateVideoPreviewImage(for url: URL, mediaID: String, isHLS: Bool = false, tweet: Tweet) async -> UIImage? {

        // In the feed the cached frame IS what is on screen behind the share sheet:
        // either the frame captureVideoFrameBeforePause() just took, or the cover the
        // cell preserved when playback paused. The detail view is different — it plays
        // its own item, and its cached frame is usually the cover from before the
        // detail view opened, so serving it would show a moment the viewer has already
        // watched past. When the detail player is on screen, read the frame it is
        // showing now and keep the cached frame only as the fallback.
        let cachedFrame = VideoLastFrameCache.shared.image(for: mediaID)
        let hasLiveDetailPlayer = isInDetailView
            && DetailVideoManager.shared.currentPlayer != nil
            && DetailVideoManager.shared.currentVideoMid == mediaID
        if let cachedFrame, !hasLiveDetailPlayer {
            return cropToCenter(image: cachedFrame)
        }

        // Check DetailVideoManager when in detail view
        if isInDetailView,
           let detailPlayer = DetailVideoManager.shared.currentPlayer,
           DetailVideoManager.shared.currentVideoMid == mediaID,
           let playerItem = detailPlayer.currentItem {
            let duration = try? await playerItem.asset.load(.duration)
            if let duration = duration {
                let durationSeconds = CMTimeGetSeconds(duration)
                let currentTime = CMTimeGetSeconds(playerItem.currentTime())
                if durationSeconds > 0 && !durationSeconds.isNaN && !durationSeconds.isInfinite {
                    let captureTime = currentTime > 0.1 ? currentTime : min(1.0, durationSeconds * 0.1)
                    if let image = await captureFrameFromPlayer(detailPlayer, at: captureTime) {
                        return image
                    }
                }
            }
        }

        // For HLS videos, try cached player
        if isHLS {
            if let cachedPlayer = SharedAssetCache.shared.getCachedPlayer(for: mediaID),
               let playerItem = cachedPlayer.currentItem {
                let hasBufferedData = !playerItem.loadedTimeRanges.isEmpty
                if hasBufferedData && playerItem.status == .readyToPlay {
                    let duration = try? await playerItem.asset.load(.duration)
                    if let duration = duration {
                        let durationSeconds = CMTimeGetSeconds(duration)
                        if durationSeconds > 0 && !durationSeconds.isNaN && !durationSeconds.isInfinite {
                            let currentTime = CMTimeGetSeconds(playerItem.currentTime())
                            let captureTime = currentTime > 0.1 ? currentTime : min(1.0, durationSeconds * 0.1)
                            if let image = await captureFrameFromPlayer(cachedPlayer, at: captureTime) {
                                return image
                            }
                        }
                    }
                }
            }
            return cachedFrame.map { cropToCenter(image: $0) }
        }

        // For regular videos, try cached player
        if let cachedPlayer = SharedAssetCache.shared.getCachedPlayer(for: mediaID),
           let playerItem = cachedPlayer.currentItem {
            let currentTime = CMTimeGetSeconds(playerItem.currentTime())
            let duration = try? await playerItem.asset.load(.duration)
            if let duration = duration {
                let durationSeconds = CMTimeGetSeconds(duration)
                if durationSeconds > 0 && !durationSeconds.isNaN && !durationSeconds.isInfinite {
                    let captureTime = currentTime > 0.1 ? currentTime : min(1.0, durationSeconds * 0.1)
                    if let image = await captureFrameFromPlayer(cachedPlayer, at: captureTime) {
                        return image
                    }
                }
            }
        }

        // Fallback: use asset loading
        do {
            let mediaType: MediaType = isHLS ? .hls_video : .video
            let asset = try await SharedAssetCache.shared.getAsset(for: url, mediaID: mediaID, tweetId: tweet.mid, mediaType: mediaType)

            let duration = try await asset.load(.duration)
            let tracks = try await asset.load(.tracks)
            let durationSeconds = CMTimeGetSeconds(duration)

            guard durationSeconds > 0 && !durationSeconds.isNaN && !durationSeconds.isInfinite else {
                return cachedFrame.map { cropToCenter(image: $0) }
            }
            guard !tracks.isEmpty else { return cachedFrame.map { cropToCenter(image: $0) } }

            let captureTime = min(1.0, durationSeconds * 0.1)
            if let image = try? await captureFrame(from: asset, at: captureTime) {
                return image
            }
        } catch {}

        return cachedFrame.map { cropToCenter(image: $0) }
    }

    // MARK: - Frame Capture

    // Track active captures per player to prevent concurrent captures
    private static var activeCaptures: [ObjectIdentifier: Task<Void, Never>] = [:]
    private static let captureLock = NSLock()

    private func captureFrameFromPlayer(_ player: AVPlayer, at seconds: Double) async -> UIImage? {
        guard let playerItem = player.currentItem else { return nil }

        // Serialize captures per player to prevent concurrent interference
        let playerId = ObjectIdentifier(player)

        let existingTask = Self.captureLock.withLock { () -> Task<Void, Never>? in
            return Self.activeCaptures[playerId]
        }
        if let existingTask = existingTask {
            _ = await existingTask.value
        }

        let captureTask = Task<Void, Never> {}
        Self.captureLock.withLock {
            Self.activeCaptures[playerId] = captureTask
        }
        defer {
            Self.captureLock.withLock {
                _ = Self.activeCaptures.removeValue(forKey: playerId)
            }
        }

        // Save playback state before modifying player
        let savedState = await MainActor.run { () -> (wasPlaying: Bool, originalTime: CMTime, originalRate: Float) in
            let wasPlaying = player.rate > 0
            let originalTime = player.currentTime()
            let originalRate = player.rate
            if wasPlaying { player.pause() }
            return (wasPlaying: wasPlaying, originalTime: originalTime, originalRate: originalRate)
        }

        let videoOutput = await MainActor.run { () -> AVPlayerItemVideoOutput in
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ])
            playerItem.add(output)
            return output
        }

        defer {
            Task { @MainActor in
                guard player.currentItem === playerItem else {
                    playerItem.remove(videoOutput)
                    return
                }
                let restoreTime = savedState.originalTime
                player.seek(to: restoreTime, toleranceBefore: .zero, toleranceAfter: .zero) { finished in
                    if finished && savedState.wasPlaying {
                        Task { @MainActor in
                            if player.currentItem === playerItem {
                                player.rate = savedState.originalRate
                            }
                        }
                    }
                }
                playerItem.remove(videoOutput)
            }
        }

        // Try capturing at current position first, then with one small offset.
        // Budget matters: this runs while the share sheet is held back, so the
        // whole loop must stay under `sharePreviewTimeout`. A frame that isn't
        // buffered within ~1s isn't worth the wait — the app icon stands in.
        let retryOffsets = [0.0, 0.2]

        for retryOffset in retryOffsets {
            if Task.isCancelled { return nil }
            let currentItem = await MainActor.run { player.currentItem }
            guard currentItem === playerItem else { return nil }

            let targetTime = seconds + retryOffset
            let tolerance = CMTime(seconds: 0.1, preferredTimescale: 600)
            let targetCMTime = CMTime(seconds: targetTime, preferredTimescale: 600)

            let seekCompleted = await MainActor.run { () -> Task<Bool, Never> in
                guard player.currentItem === playerItem else { return Task { false } }
                return Task {
                    await withCheckedContinuation { continuation in
                        player.seek(to: targetCMTime, toleranceBefore: tolerance, toleranceAfter: tolerance) { finished in
                            continuation.resume(returning: finished)
                        }
                    }
                }
            }

            let didSeek = await seekCompleted.value
            guard didSeek else { continue }

            // Wait for segment to load (8 × 0.1s = 0.8s per offset)
            var attempts = 0
            let maxAttempts = 8
            var hasDataAtTime = false

            while attempts < maxAttempts {
                if Task.isCancelled { return nil }
                hasDataAtTime = await MainActor.run { () -> Bool in
                    guard player.currentItem === playerItem else { return false }
                    let currentTime = playerItem.currentTime()
                    for timeRangeValue in playerItem.loadedTimeRanges {
                        let range = timeRangeValue.timeRangeValue
                        let start = range.start
                        let end = CMTimeAdd(start, range.duration)
                        if CMTimeCompare(currentTime, start) >= 0 && CMTimeCompare(currentTime, end) < 0 {
                            return true
                        }
                    }
                    return false
                }
                if hasDataAtTime { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
                attempts += 1
            }

            if !hasDataAtTime { continue }

            try? await Task.sleep(nanoseconds: 120_000_000)
            if Task.isCancelled { return nil }

            let initialImage = await MainActor.run { () -> UIImage? in
                guard player.currentItem === playerItem else { return nil }
                let currentTime = playerItem.currentTime()
                guard videoOutput.hasNewPixelBuffer(forItemTime: currentTime) else { return nil }
                guard let pixelBuffer = videoOutput.copyPixelBuffer(forItemTime: currentTime, itemTimeForDisplay: nil) else { return nil }
                let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
                let context = CIContext(options: [.useSoftwareRenderer: false])
                guard let cgImage = context.createCGImage(ciImage, from: ciImage.extent) else { return nil }
                return UIImage(cgImage: cgImage)
            }

            if let initialImage = initialImage {
                return await Task.detached(priority: .userInitiated) { [initialImage] in
                    let renderer = UIGraphicsImageRenderer(size: initialImage.size)
                    let cleanImage = renderer.image { _ in
                        initialImage.draw(in: CGRect(origin: .zero, size: initialImage.size))
                    }
                    return self.cropToCenter(image: cleanImage, targetSize: 270)
                }.value
            }
        }

        return nil
    }

    private func captureFrame(from asset: AVAsset, at seconds: Double) async throws -> UIImage {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero

        let time = CMTime(seconds: seconds, preferredTimescale: 600)

        let cgImage = try await withCheckedThrowingContinuation { continuation in
            generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: time)]) { _, image, _, result, error in
                switch result {
                case .succeeded:
                    if let image = image {
                        continuation.resume(returning: image)
                    } else {
                        continuation.resume(throwing: NSError(domain: "AttachmentPreview", code: -2))
                    }
                case .failed:
                    continuation.resume(throwing: error ?? NSError(domain: "AttachmentPreview", code: -3))
                case .cancelled:
                    continuation.resume(throwing: NSError(domain: "AttachmentPreview", code: -4))
                @unknown default:
                    continuation.resume(throwing: NSError(domain: "AttachmentPreview", code: -5))
                }
            }
        }

        let image = UIImage(cgImage: cgImage)

        // Re-render without alpha channel, then crop
        UIGraphicsBeginImageContextWithOptions(image.size, true, image.scale)
        image.draw(in: CGRect(origin: .zero, size: image.size))
        let cleanImage = UIGraphicsGetImageFromCurrentImageContext()
        UIGraphicsEndImageContext()

        return cropToCenter(image: cleanImage ?? image, targetSize: 270)
    }

    /// Crop image to center square and resize to 270x270
    private nonisolated func cropToCenter(image: UIImage, targetSize: CGFloat = 270) -> UIImage {
        let size = image.size
        let scale = image.scale
        let cropSize = min(size.width, size.height)

        let cropRect = CGRect(
            x: (size.width - cropSize) / 2,
            y: (size.height - cropSize) / 2,
            width: cropSize,
            height: cropSize
        )

        let scaledCropRect = CGRect(
            x: cropRect.origin.x * scale,
            y: cropRect.origin.y * scale,
            width: cropRect.size.width * scale,
            height: cropRect.size.height * scale
        )

        guard let cgImage = image.cgImage?.cropping(to: scaledCropRect) else {
            return image
        }

        let croppedImage = UIImage(cgImage: cgImage, scale: scale, orientation: image.imageOrientation)

        // Resize to target size
        UIGraphicsBeginImageContextWithOptions(CGSize(width: targetSize, height: targetSize), true, 1.0)
        defer { UIGraphicsEndImageContext() }

        croppedImage.draw(in: CGRect(x: 0, y: 0, width: targetSize, height: targetSize))
        guard let resized = UIGraphicsGetImageFromCurrentImageContext() else {
            return croppedImage
        }

        return resized
    }

    func prepareForReuse() {
        cancellables.removeAll()
        endActiveCommentOverlay(source: "TweetActionBarView.prepareForReuse")
        currentTweetId = nil
        currentTweet = nil
        hproseInstance = nil
        onCommentTap = nil
        onShowLogin = nil
        onShowToast = nil
        onShareVisibilityChange = nil
        parentViewController = nil
        parentTweet = nil
        commentsVMParentTweet = nil
        shareSpinner.stopAnimating()
        shareButton.alpha = 1.0
        attachmentPreviewImage = nil
        isPreparingShare = false
    }
}

// MARK: - ActionButtonView (reusable icon + count button)

private class ActionButtonView: UIView {

    private let iconView: UIImageView = {
        let iv = UIImageView()
        iv.contentMode = .scaleAspectFit
        return iv
    }()

    private let countLabel: UILabel = {
        let label = UILabel()
        label.font = .monospacedDigitSystemFont(ofSize: 14, weight: .regular)
        label.textColor = XTheme.secondaryText
        return label
    }()

    var onTap: (() -> Void)?

    override var tintColor: UIColor! {
        didSet {
            iconView.tintColor = tintColor
        }
    }

    init(icon: TweetActionIcon) {
        super.init(frame: .zero)
        iconView.image = icon.uiImage
        setupViews()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupViews() {
        let stack = UIStackView(arrangedSubviews: [iconView, countLabel])
        stack.axis = .horizontal
        stack.spacing = 2
        stack.alignment = .center

        addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),

            iconView.widthAnchor.constraint(equalToConstant: 22),
            iconView.heightAnchor.constraint(equalToConstant: TweetActionIcon.size),
            countLabel.widthAnchor.constraint(equalToConstant: 32),
        ])

        // Ensure minimum width
        widthAnchor.constraint(greaterThanOrEqualToConstant: 56).isActive = true

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        addGestureRecognizer(tap)
        isUserInteractionEnabled = true
    }

    @objc private func tapped() {
        // Haptic feedback
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.impactOccurred()

        // Scale animation
        UIView.animate(withDuration: 0.1, animations: {
            self.transform = CGAffineTransform(scaleX: 0.9, y: 0.9)
        }) { _ in
            UIView.animate(withDuration: 0.1) {
                self.transform = .identity
            }
        }

        onTap?()
    }

    func setCount(_ count: Int) {
        countLabel.text = count > 0 ? formatCount(count) : ""
    }

    func setIcon(_ icon: TweetActionIcon) {
        iconView.image = icon.uiImage
    }
}

// MARK: - SwiftUI wrapper for using TweetActionBarView in SwiftUI views

@available(iOS 16.0, *)
struct TweetActionBarRepresentable: UIViewRepresentable {
    @ObservedObject var tweet: Tweet
    @EnvironmentObject private var hproseInstance: HproseInstance
    var onCommentTap: (() -> Void)? = nil
    var onShowLogin: (() -> Void)? = nil
    var isInDetailView: Bool = false
    var parentTweet: Tweet? = nil
    var commentsVMParentTweet: Tweet? = nil
    var onShareVisibilityChange: ((Bool) -> Void)? = nil
    var onShowToast: ((String, Bool) -> Void)? = nil

    func makeUIView(context: Context) -> TweetActionBarView {
        let bar = TweetActionBarView()
        bar.isInDetailView = isInDetailView
        return bar
    }

    func updateUIView(_ bar: TweetActionBarView, context: Context) {
        bar.configure(tweet: tweet, hproseInstance: hproseInstance)
        bar.onCommentTap = onCommentTap
        bar.onShowLogin = onShowLogin
        bar.onShareVisibilityChange = onShareVisibilityChange
        bar.onShowToast = onShowToast
        bar.isInDetailView = isInDetailView
        bar.parentTweet = parentTweet
        bar.commentsVMParentTweet = commentsVMParentTweet

        // Find the hosting controller's parent to use as parentViewController
        if bar.parentViewController == nil, let vc = bar.findViewController() {
            bar.parentViewController = vc
        }
    }
}

// Helper to find the UIViewController from a UIView
private extension UIView {
    func findViewController() -> UIViewController? {
        var responder: UIResponder? = self
        while let next = responder?.next {
            if let vc = next as? UIViewController {
                return vc
            }
            responder = next
        }
        return nil
    }
}

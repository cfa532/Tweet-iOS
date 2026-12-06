//
//  TweetCellContentView.swift
//  Tweet
//
//  Main UIKit cell content view replacing the SwiftUI TweetItemView in the feed.
//  Contains avatar, header, body, action bar, embedded tweet, and retweet banner.
//
import UIKit
import SwiftUI
import Combine

/// Shared SF Symbol cache for the row menus.
///
/// `UIImage(systemName:)` is not a cheap accessor — it goes through CoreUI and does an
/// asset-catalog rendition lookup. The tweet menu builds ~9 actions, each with its own
/// symbol, and its cache key includes the tweet id, so every cell reuse rebuilt the whole
/// menu inside `cellForRowAt`. On a device trace that was a **133ms** main-thread block
/// during deceleration, all of it under `CUIStructuredThemeStore lookupAssetForKey:` —
/// for a popover the user had not opened.
///
/// UIImage is immutable and thread-safe to share, so one lookup per symbol is enough.
enum MenuSymbol {
    @MainActor private static var cache: [String: UIImage] = [:]

    @MainActor
    static func image(_ name: String) -> UIImage? {
        if let cached = cache[name] { return cached }
        guard let image = UIImage(systemName: name) else { return nil }
        cache[name] = image
        return image
    }

    /// Same, for symbols that need a point size. Keyed on both, since a configuration
    /// produces a different rendition.
    @MainActor
    static func image(_ name: String, pointSize: CGFloat) -> UIImage? {
        let key = "\(name)@\(pointSize)"
        if let cached = cache[key] { return cached }
        guard let image = UIImage(
            systemName: name,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: pointSize)
        ) else { return nil }
        cache[key] = image
        return image
    }
}

class TweetCellContentView: UIView {
    private static let authorLoadQueue = DispatchQueue(label: "TweetCellContentView.authorLoad")
    private static var authorCacheLoadsInFlight = Set<String>()
    private static var authorRefreshesInFlight = Set<String>()

    private struct MenuCacheKey: Equatable {
        let tweetId: String
        let isPinned: Bool
        let showDelete: Bool
        let isPrivate: Bool
        let isOwnTweet: Bool
        let showsAdminEdit: Bool
        let commentParentTweetId: String?
    }

    // MARK: - Subviews

    private let avatarView = AvatarUIView()
    private let headerView = TweetHeaderUIView()
    private let bodyView = TweetBodyUIView()
    // Align the Share icon with the center of the header's 44-point menu button.
    private let actionBar = TweetActionBarView(shareTrailingInset: (44 - TweetActionIcon.size) / 2)
    /// Construct the quote card only for rows that need it.
    private var embeddedTweetView: EmbeddedTweetUIView?
    private let separatorView = UIView()

    // Retweet banner ("Forwarded by...") — sits ABOVE the mainStack
    private let retweetBanner: UIView = {
        let v = UIView()
        v.isHidden = true
        return v
    }()
    private let retweetIcon: UIImageView = {
        let iv = UIImageView()
        let config = UIImage.SymbolConfiguration(textStyle: .caption1)
        iv.image = UIImage(systemName: "arrow.2.squarepath", withConfiguration: config)
        iv.tintColor = XTheme.secondaryText
        return iv
    }()
    private let retweetLabel: UILabel = {
        let label = UILabel()
        label.font = .preferredFont(forTextStyle: .caption1)
        label.textColor = XTheme.secondaryText
        return label
    }()

    // Main horizontal layout: [Avatar | ContentColumn]
    private let mainStack: UIStackView = {
        let sv = UIStackView()
        sv.axis = .horizontal
        sv.alignment = .top
        sv.spacing = 4
        return sv
    }()

    private let contentColumn: UIStackView = {
        let sv = UIStackView()
        sv.axis = .vertical
        sv.spacing = 0
        return sv
    }()

    // Wrapper for embedded tweet: provides -4pt leading offset to match old SwiftUI .padding(.leading, -4)
    private let embeddedTweetWrapper: UIView = {
        let v = UIView()
        v.backgroundColor = .clear
        v.clipsToBounds = false
        // Prevent contentColumn (.fill distribution) from stretching the wrapper
        v.setContentHuggingPriority(.required, for: .vertical)
        return v
    }()

    // MARK: - Constraints managed dynamically
    private var embeddedWrapperHeightConstraint: NSLayoutConstraint?
    private var retweetBannerHeightConstraint: NSLayoutConstraint?
    // Mutually exclusive: mainStack top when banner is hidden vs visible
    private var mainStackTopDefault: NSLayoutConstraint!
    private var mainStackTopAfterBanner: NSLayoutConstraint!
    private var interfaceStyleTraitRegistration: UITraitChangeRegistration?

    // MARK: - State
    private var cancellables = Set<AnyCancellable>()
    private var retweetLoadTask: Task<Void, Never>?
    private var currentMenuKey: MenuCacheKey?
    private var cachedMenu: UIMenu?
    private var currentTweetId: String?
    private weak var currentTweet: Tweet?
    private weak var commentParentTweet: Tweet?
    private weak var parentViewController: UIViewController?

    /// Per-feed video coordinator (set by TweetTableViewCell)
    weak var videoCoordinator: VideoPlaybackCoordinator?
    var cellHorizontalPadding: CGFloat = 16 {
        didSet {
            bodyView.cellHorizontalPadding = cellHorizontalPadding
        }
    }
    var rowWidth: CGFloat? {
        didSet {
            bodyView.rowWidth = rowWidth
        }
    }

    // Callbacks (set by cell / controller)
    var onAvatarTap: ((User) -> Void)?
    var onTweetTap: ((Tweet) -> Void)?
    var onShowLogin: (() -> Void)?
    var onShowToast: ((String, Bool) -> Void)?
    var onContentExpanded: (() -> Void)?
    /// Called when async content loads and may have changed cell height (retweet/embedded tweet).
    var onContentDidChangeHeightAsync: (() -> Void)?

    // MARK: - Init

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupViews()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Setup

    private func setupViews() {
        applyTheme()
        interfaceStyleTraitRegistration = registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: TweetCellContentView, _) in
            view.applyTheme()
        }

        // Add tap gesture to entire view for tweet detail navigation
        let tapGesture = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tapGesture.cancelsTouchesInView = false
        addGestureRecognizer(tapGesture)

        // Retweet banner setup — positioned above mainStack, not inside contentColumn
        retweetBanner.addSubview(retweetIcon)
        retweetBanner.addSubview(retweetLabel)
        retweetIcon.translatesAutoresizingMaskIntoConstraints = false
        retweetLabel.translatesAutoresizingMaskIntoConstraints = false
        // Label text aligns with content column leading; icon extends left into avatar area
        NSLayoutConstraint.activate([
            retweetLabel.leadingAnchor.constraint(equalTo: retweetBanner.leadingAnchor),
            retweetLabel.centerYAnchor.constraint(equalTo: retweetBanner.centerYAnchor),
            retweetLabel.trailingAnchor.constraint(lessThanOrEqualTo: retweetBanner.trailingAnchor),
            retweetIcon.trailingAnchor.constraint(equalTo: retweetLabel.leadingAnchor, constant: -4),
            retweetIcon.centerYAnchor.constraint(equalTo: retweetBanner.centerYAnchor),
            retweetIcon.widthAnchor.constraint(equalToConstant: 14),
        ])
        retweetBannerHeightConstraint = retweetBanner.heightAnchor.constraint(equalToConstant: 0)
        retweetBannerHeightConstraint?.isActive = true

        // The embedded tweet itself is installed into this wrapper on first use, by
        // ensureEmbeddedTweetView(). The wrapper stays in the column either way so the
        // stack's arranged-subview order and custom spacing never change.

        // Build content column: [header, body, embeddedWrapper, actionBar]
        // Note: retweetBanner is NOT in contentColumn — it's above mainStack
        contentColumn.addArrangedSubview(headerView)
        contentColumn.addArrangedSubview(bodyView)
        contentColumn.addArrangedSubview(embeddedTweetWrapper)
        contentColumn.addArrangedSubview(actionBar)

        contentColumn.setCustomSpacing(2, after: headerView)  // 2pt here + bodyView's 2pt top inset
        contentColumn.setCustomSpacing(12, after: bodyView)
        contentColumn.setCustomSpacing(10, after: embeddedTweetWrapper)

        // Main stack: [avatar | contentColumn]
        mainStack.addArrangedSubview(avatarView)
        mainStack.addArrangedSubview(contentColumn)

        addSubview(retweetBanner)
        addSubview(mainStack)
        addSubview(separatorView)

        retweetBanner.translatesAutoresizingMaskIntoConstraints = false
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        separatorView.translatesAutoresizingMaskIntoConstraints = false
        avatarView.translatesAutoresizingMaskIntoConstraints = false

        // Retweet banner: aligned with content column (avatar 46 + spacing 4 from mainStack leading)
        NSLayoutConstraint.activate([
            retweetBanner.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            retweetBanner.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 53), // 3 + 46 + 4
            retweetBanner.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
        ])

        // MainStack top: two mutually exclusive constraints
        mainStackTopDefault = mainStack.topAnchor.constraint(equalTo: topAnchor, constant: 16)
        mainStackTopAfterBanner = mainStack.topAnchor.constraint(equalTo: retweetBanner.bottomAnchor, constant: 2)
        mainStackTopDefault.isActive = true

        NSLayoutConstraint.activate([
            mainStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 3),
            mainStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            mainStack.bottomAnchor.constraint(equalTo: separatorView.topAnchor, constant: -8),

            avatarView.widthAnchor.constraint(equalToConstant: 46),
            avatarView.heightAnchor.constraint(equalToConstant: 46),

            separatorView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            separatorView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            separatorView.bottomAnchor.constraint(equalTo: bottomAnchor),
            separatorView.heightAnchor.constraint(equalToConstant: 1),
        ])

        // Embedded tweet wrapper starts hidden
        embeddedTweetWrapper.isHidden = true
        embeddedWrapperHeightConstraint = embeddedTweetWrapper.heightAnchor.constraint(equalToConstant: 0)
        // Don't activate - only activate when hidden
    }

    /// Install the embedded card into its wrapper on first use.
    @discardableResult
    private func ensureEmbeddedTweetView() -> EmbeddedTweetUIView {
        if let embeddedTweetView { return embeddedTweetView }

        let view = EmbeddedTweetUIView()
        embeddedTweetView = view

        // -4pt leading offset matches the old SwiftUI .padding(.leading, -4).
        embeddedTweetWrapper.addSubview(view)
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: embeddedTweetWrapper.topAnchor),
            view.bottomAnchor.constraint(equalTo: embeddedTweetWrapper.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: embeddedTweetWrapper.leadingAnchor, constant: -EmbeddedTweetUIView.leadingExtension),
            view.trailingAnchor.constraint(equalTo: embeddedTweetWrapper.trailingAnchor),
        ])

        return view
    }

    func applyTheme() {
        backgroundColor = XTheme.background
        separatorView.backgroundColor = XTheme.border
        retweetIcon.tintColor = XTheme.secondaryText
        retweetLabel.textColor = XTheme.secondaryText
    }

    /// Show or hide retweet banner and switch mainStack top constraint accordingly
    private func showRetweetBanner(_ show: Bool) {
        retweetBanner.isHidden = !show
        if show {
            retweetBannerHeightConstraint?.constant = 18
            retweetBannerHeightConstraint?.isActive = true
            mainStackTopDefault.isActive = false
            mainStackTopAfterBanner.isActive = true
        } else {
            retweetBannerHeightConstraint?.constant = 0
            retweetBannerHeightConstraint?.isActive = true
            mainStackTopAfterBanner.isActive = false
            mainStackTopDefault.isActive = true
        }
    }

    private func configureRetweetBanner(tweet: Tweet, appUserId: String) {
        showRetweetBanner(true)
        if tweet.authorId == appUserId {
            retweetLabel.text = NSLocalizedString("Forwarded by you", comment: "")
            return
        }

        let authorId = tweet.authorId
        let labelText: (User?) -> String = { author in
            let name = author?.name.flatMap { $0.isEmpty ? nil : $0 } ?? author?.username ?? authorId
            return String(format: NSLocalizedString("Forwarded by %@", comment: ""), name)
        }

        retweetLabel.text = labelText(tweet.author)
        tweet.$author
            .compactMap { $0 }
            .map { author in
                Publishers.CombineLatest(author.$name, author.$username).map { _ in author }
            }
            .switchToLatest()
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak tweet] author in
                guard let self, let tweet, self.currentTweet === tweet else { return }
                self.retweetLabel.text = labelText(author)
            }
            .store(in: &cancellables)
    }

    // MARK: - Tap Handling

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        // Handle taps on the entire tweet content area (like SwiftUI version)
        // Filter out only specific interactive elements: action buttons, avatar, menu, media
        guard let tweet = currentTweet else { return }

        // Get tap location
        let location = gesture.location(in: self)

        // Check if tap is anywhere on the action bar — never open detail view from it
        let actionBarLocation = gesture.location(in: actionBar)
        if actionBar.hitTest(actionBarLocation, with: nil) != nil {
            return
        }

        // Check if tap is on avatar (has its own tap handler)
        if avatarView.frame.contains(location) {
            return
        }

        // Check if tap is on menu button in header
        let headerLocation = gesture.location(in: headerView)
        if headerView.containsMenuButton(at: headerLocation) {
            return
        }

        // Check if tap is on embedded tweet view (quoted tweet)
        // Note: For pure retweets, embeddedTweetWrapper is hidden; for quoted tweets it's visible
        if !embeddedTweetWrapper.isHidden, let embeddedTweetView {
            let wrapperLocation = gesture.location(in: embeddedTweetWrapper)
            if embeddedTweetView.frame.contains(wrapperLocation) {
                // Embedded tweet handles its own tap
                return
            }
        }

        // Check if tap is on body view - need to verify it's not on media
        // Use bodyView's own coordinate system (bounds) — bodyView.frame is in contentColumn's
        // coordinate system, not self's, so frame.contains(location) gives wrong results for
        // taps on the right side of the media (e.g. the mute button).
        let bodyLocation = gesture.location(in: bodyView)
        if bodyView.bounds.contains(bodyLocation) {
            if bodyView.isAudioPlayerPoint(bodyLocation) {
                return
            }

            if bodyView.isURLLinkPoint(bodyLocation) {
                return
            }

            // Use hitTest to check if tap is on an interactive element in body (media grid)
            if let hitView = bodyView.hitTest(bodyLocation, with: nil),
               hitView !== bodyView {
                // Tap is on a subview of body (likely media or document)
                // Check if it's the media grid or a media cell
                var currentView: UIView? = hitView
                while currentView != nil && currentView !== bodyView {
                    if String(describing: type(of: currentView!)).contains("MediaGrid") ||
                       String(describing: type(of: currentView!)).contains("MediaCell") ||
                       String(describing: type(of: currentView!)).contains("Document") {
                        // Tap is on media or document - let it handle itself
                        return
                    }
                    currentView = currentView?.superview
                }
                // Tap is on the content label — let bodyView handle "More..." expansion
                if bodyView.isMoreLinkPoint(bodyLocation) {
                    return
                }
            }
        }

        // For all other taps (header text, body content text, padding, blank areas), navigate to detail
        // For PURE retweets (no own content), navigate to the original tweet's detail view
        // For quoted tweets (has own content), navigate to the quoting tweet's detail view

        // Check if this is a pure retweet (no own content) or quoted tweet (has own content)
        let hasOwnContent = (tweet.content != nil && !(tweet.content?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true))
            || (tweet.attachments != nil && !(tweet.attachments?.isEmpty ?? true))

        if !hasOwnContent,
           let originalTweetId = tweet.originalTweetId,
           let originalTweet = Tweet.getInstance(for: originalTweetId) {
            // Pure retweet: navigate to original tweet
            navigateToTweetDetail(originalTweet, source: "retweetBodyTap")
        } else {
            // Regular tweet or quoted tweet: navigate to current tweet
            navigateToTweetDetail(tweet, source: "tweetBodyTap")
        }
    }

    private func navigateToTweetDetail(_ tweet: Tweet, source: String, allowsVideoHandoff: Bool = true) {
        guard !tweet.authorId.isEmpty else { return }
        let videoMid = allowsVideoHandoff ? Self.firstVideoAttachmentMid(tweet) : nil
        NavigationStateManager.shared.markDetailNavigationPending(
            source: source,
            preserveFeedPlayback: videoMid != nil,
            videoMid: videoMid
        )
        onTweetTap?(tweet)
    }

    private static func firstVideoAttachmentMid(_ tweet: Tweet) -> String? {
        tweet.attachments?.first { $0.type == .video || $0.type == .hls_video }?.mid
    }

    // MARK: - Configure

    func configure(tweet: Tweet, hproseInstance: HproseInstance,
                   isPinned: Bool, isLastItem: Bool,
                   parentViewController: UIViewController,
                   allowDeleteAll: Bool = false,
                   commentParentTweet: Tweet? = nil,
                   savedParentTweetId: String? = nil) {
        self.parentViewController = parentViewController
        let previousTweet = currentTweet
        self.currentTweet = tweet
        self.commentParentTweet = commentParentTweet

        // Propagate per-feed coordinator to subviews
        bodyView.videoCoordinator = videoCoordinator

        // Forward content expansion callback (set before early return so it's always current)
        bodyView.onContentExpanded = { [weak self] in self?.onContentExpanded?() }
        bodyView.onContentDidChangeHeightAsync = { [weak self] in
            self?.onContentDidChangeHeightAsync?()
        }

        separatorView.alpha = commentParentTweet == nil ? 0.45 : 0.7
        separatorView.isHidden = isLastItem
        let unavailable = tweet.authorId.isEmpty
        headerView.isHidden = unavailable
        avatarView.isHidden = unavailable
        if let commentParentTweet {
            applyCommentMenuIfNeeded(
                comment: tweet,
                parentTweet: commentParentTweet,
                hproseInstance: hproseInstance
            )
        } else {
            let showDelete = Gadget.canShowTweetDeleteMenu(
                appUser: hproseInstance.appUser,
                tweetAuthorId: tweet.authorId,
                allowDeleteAll: allowDeleteAll
            )
            applyTweetMenuIfNeeded(
                tweet: tweet,
                isPinned: isPinned,
                showDelete: showDelete,
                hproseInstance: hproseInstance
            )
        }

        if currentTweetId == tweet.mid, previousTweet === tweet { return }
        retweetLoadTask?.cancel()
        retweetLoadTask = nil
        currentTweetId = tweet.mid
        cancellables.removeAll()

        let isRetweet = tweet.originalTweetId != nil && tweet.originalAuthorId != nil
        let savedParentTweet = savedParentTweetId.flatMap { Tweet.getInstance(for: $0) }

        // Determine which tweet's content to show
        if isRetweet {
            configureAsRetweet(tweet: tweet, hproseInstance: hproseInstance,
                               isPinned: isPinned, parentViewController: parentViewController,
                               allowDeleteAll: allowDeleteAll)
        } else if let savedParentTweetId {
            showRetweetBanner(false)
            configureQuotedTweet(
                tweet: tweet,
                embeddedTweet: savedParentTweet,
                originalTweetId: savedParentTweetId,
                originalAuthorId: savedParentTweet?.authorId ?? "",
                hproseInstance: hproseInstance,
                isPinned: isPinned,
                parentViewController: parentViewController,
                allowDeleteAll: allowDeleteAll,
                allowNetworkLoad: false
            )

            if savedParentTweet == nil {
                retweetLoadTask = Task { [weak self] in
                    guard let loadedTweet = await TweetCacheManager.shared.fetchTweet(mid: savedParentTweetId),
                          !Task.isCancelled else { return }
                    await MainActor.run {
                        guard let self, self.currentTweetId == tweet.mid else { return }
                        self.configureQuotedTweet(
                            tweet: tweet,
                            embeddedTweet: loadedTweet,
                            originalTweetId: savedParentTweetId,
                            originalAuthorId: loadedTweet.authorId,
                            hproseInstance: hproseInstance,
                            isPinned: isPinned,
                            parentViewController: parentViewController,
                            allowDeleteAll: allowDeleteAll
                        )
                        self.onContentDidChangeHeightAsync?()
                    }
                }
            }
        } else {
            configureAsRegularTweet(tweet: tweet, hproseInstance: hproseInstance,
                                    isPinned: isPinned, parentViewController: parentViewController,
                                    allowDeleteAll: allowDeleteAll)
        }

        // Load author if needed (background task)
        if !unavailable { loadAuthorIfNeeded(tweet: tweet, hproseInstance: hproseInstance) }

        // Also load original tweet's author for retweets/quoted tweets
        if let embeddedId = tweet.originalTweetId ?? savedParentTweetId,
           let originalTweet = Tweet.getInstance(for: embeddedId),
           originalTweet.author == nil || originalTweet.author?.username == nil {
            loadAuthorIfNeeded(tweet: originalTweet, hproseInstance: hproseInstance)
        }

        // Embed edits change the row's structure, unlike the counts observed by
        // its subviews. Reconfigure when that reference changes, including while
        // this feed is behind a detail editor or when the row is pinned.
        var reference = TweetEmbedEdit(tweetId: tweet.originalTweetId ?? "", authorId: tweet.originalAuthorId ?? "")
        tweet.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak tweet, weak parentViewController] _ in
                guard let self, let tweet, let parentViewController else { return }
                let updated = TweetEmbedEdit(tweetId: tweet.originalTweetId ?? "", authorId: tweet.originalAuthorId ?? "")
                guard updated != reference else { return }
                reference = updated
                self.currentTweetId = nil
                self.configure(tweet: tweet, hproseInstance: hproseInstance,
                               isPinned: isPinned, isLastItem: isLastItem,
                               parentViewController: parentViewController, allowDeleteAll: allowDeleteAll,
                               commentParentTweet: commentParentTweet, savedParentTweetId: savedParentTweetId)
                self.onContentDidChangeHeightAsync?()
            }
            .store(in: &cancellables)

        // No deferred layout needed — Phase 3 media grid is pure UIKit with synchronous sizing
    }

    private func configureAsRegularTweet(tweet: Tweet, hproseInstance: HproseInstance,
                                          isPinned: Bool, parentViewController: UIViewController,
                                          allowDeleteAll: Bool = false) {
        // Hide retweet banner
        showRetweetBanner(false)

        // Hide embedded tweet wrapper and suppress its spacing
        embeddedTweetWrapper.isHidden = true
        embeddedWrapperHeightConstraint?.isActive = true
        contentColumn.setCustomSpacing(0, after: embeddedTweetWrapper)

        // Avatar
        if let author = tweet.author {
            avatarView.configure(user: author, size: 46)
            avatarView.onTap = { [weak self] in self?.onAvatarTap?(author) }
        } else {
            avatarView.onTap = nil
        }

        // Only observe author attachment when it is still missing.
        if tweet.author == nil {
            tweet.$author
                .compactMap { $0 }
                .first()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] author in
                    self?.avatarView.configure(user: author, size: 46)
                    self?.avatarView.onTap = { [weak self] in self?.onAvatarTap?(author) }
                }
                .store(in: &cancellables)
        }

        // Header
        headerView.configure(tweet: tweet)

        // Body
        bodyView.configure(tweet: tweet, isEmbedded: false, cellTweetId: nil,
                           parentViewController: parentViewController)
        bodyView.onTweetBodyTap = { [weak self] in self?.navigateToTweetDetail(tweet, source: "bodyMoreTap") }
        updateBodyToActionSpacing()

        // Action bar
        actionBar.configure(tweet: tweet, hproseInstance: hproseInstance)
        actionBar.parentViewController = parentViewController
        actionBar.parentTweet = commentParentTweet
        // Don't set onCommentTap - let action bar present comment composer directly
        actionBar.onShowLogin = { [weak self] in self?.onShowLogin?() }
        actionBar.onShowToast = { [weak self] msg, isError in self?.onShowToast?(msg, isError) }
    }

    private func configureAsRetweet(tweet: Tweet, hproseInstance: HproseInstance,
                                     isPinned: Bool, parentViewController: UIViewController,
                                     allowDeleteAll: Bool = false) {
        guard let originalTweetId = tweet.originalTweetId,
              let originalAuthorId = tweet.originalAuthorId else { return }

        // Check if this is a pure retweet (no own content) or quoted tweet (has own content)
        let hasOwnContent = (tweet.content != nil && !(tweet.content?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true))
            || (tweet.attachments != nil && !(tweet.attachments?.isEmpty ?? true))

        // Keep quoted-tweet configuration on the fast path by using only the in-memory singleton.
        let embeddedTweet = Tweet.getInstance(for: originalTweetId)

        if hasOwnContent {
            // Quoted tweet: show own content + embedded original tweet below.
            showRetweetBanner(false)
            configureQuotedTweet(tweet: tweet, embeddedTweet: embeddedTweet,
                                  originalTweetId: originalTweetId,
                                  originalAuthorId: originalAuthorId,
                                  hproseInstance: hproseInstance, isPinned: isPinned,
                                  parentViewController: parentViewController,
                                  allowDeleteAll: allowDeleteAll)
            return
        }

        configureRetweetBanner(tweet: tweet, appUserId: hproseInstance.appUser.mid)
        if let embeddedTweet {
            // Pure retweet: show original tweet's content directly, with retweet banner
            configurePureRetweet(tweet: tweet, originalTweet: embeddedTweet,
                                  hproseInstance: hproseInstance, isPinned: isPinned,
                                  parentViewController: parentViewController,
                                  allowDeleteAll: allowDeleteAll)
        } else {
            // Keep the retweeter's row and its menu while the original loads.
            configureQuotedTweet(tweet: tweet, embeddedTweet: nil,
                                  originalTweetId: originalTweetId,
                                  originalAuthorId: originalAuthorId,
                                  hproseInstance: hproseInstance, isPinned: isPinned,
                                  parentViewController: parentViewController,
                                  allowDeleteAll: allowDeleteAll,
                                  allowNetworkLoad: false)

            retweetLoadTask = Task { [weak self] in
                var loadedTweet = await TweetCacheManager.shared.fetchTweet(mid: originalTweetId)
                if loadedTweet == nil, !Task.isCancelled {
                    loadedTweet = try? await hproseInstance.getTweet(
                        tweetId: originalTweetId,
                        authorId: originalAuthorId,
                        nodeUrl: tweet.readNodeURL?.absoluteString
                    )
                }
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, self.currentTweetId == tweet.mid else { return }
                    guard let loadedTweet else {
                        self.ensureEmbeddedTweetView().showPlaceholder(
                            message: NSLocalizedString("Original tweet not found", comment: "Unavailable retweet original")
                        )
                        self.onContentDidChangeHeightAsync?()
                        return
                    }
                    self.configurePureRetweet(
                        tweet: tweet,
                        originalTweet: loadedTweet,
                        hproseInstance: hproseInstance,
                        isPinned: isPinned,
                        parentViewController: parentViewController,
                        allowDeleteAll: allowDeleteAll
                    )
                    self.onContentDidChangeHeightAsync?()
                }
            }
        }
    }

    private func configurePureRetweet(tweet: Tweet, originalTweet: Tweet,
                                       hproseInstance: HproseInstance, isPinned: Bool,
                                       parentViewController: UIViewController,
                                       allowDeleteAll: Bool = false) {
        if originalTweet.quotedCommentAuthorId != nil,
           let parentId = originalTweet.originalTweetId,
           let parentAuthorId = originalTweet.originalAuthorId {
            configureEmbeddedTweet(nil, originalTweetId: parentId, originalAuthorId: parentAuthorId,
                                   hproseInstance: hproseInstance, allowNetworkLoad: true)
        } else {
            embeddedTweetWrapper.isHidden = true
            embeddedWrapperHeightConstraint?.isActive = true
            contentColumn.setCustomSpacing(0, after: embeddedTweetWrapper)
        }

        configureDisplayedAvatar(for: originalTweet)

        // Header from original tweet
        headerView.configure(tweet: originalTweet)

        // Body from original tweet
        bodyView.configure(tweet: originalTweet, isEmbedded: false, cellTweetId: tweet.mid,
                           parentViewController: parentViewController)
        bodyView.onTweetBodyTap = { [weak self] in self?.navigateToTweetDetail(originalTweet, source: "retweetBodyMoreTap") }
        updateBodyToActionSpacing()

        // Action bar on original tweet
        actionBar.configure(tweet: originalTweet, hproseInstance: hproseInstance)
        actionBar.parentViewController = parentViewController
        actionBar.parentTweet = commentParentTweet
        // Don't set onCommentTap - let action bar present comment composer directly
        actionBar.onShowLogin = { [weak self] in self?.onShowLogin?() }
        actionBar.onShowToast = { [weak self] msg, isError in self?.onShowToast?(msg, isError) }
    }

    private func configureQuotedTweet(tweet: Tweet, embeddedTweet: Tweet?,
                                       originalTweetId: String, originalAuthorId: String,
                                       hproseInstance: HproseInstance, isPinned: Bool,
                                       parentViewController: UIViewController,
                                       allowDeleteAll: Bool = false,
                                       allowNetworkLoad: Bool = true) {
        configureDisplayedAvatar(for: tweet)

        // Header from quoting tweet
        headerView.configure(tweet: tweet)

        // Body from quoting tweet
        bodyView.configure(tweet: tweet, isEmbedded: false, cellTweetId: nil,
                           parentViewController: parentViewController)
        bodyView.onTweetBodyTap = { [weak self] in self?.navigateToTweetDetail(tweet, source: "quotedBodyMoreTap") }
        configureEmbeddedTweet(embeddedTweet, originalTweetId: originalTweetId, originalAuthorId: originalAuthorId,
                               hproseInstance: hproseInstance, allowNetworkLoad: allowNetworkLoad)
        updateBodyToActionSpacing()

        // Action bar on quoting tweet
        actionBar.configure(tweet: tweet, hproseInstance: hproseInstance)
        actionBar.parentViewController = parentViewController
        actionBar.parentTweet = commentParentTweet
        // Don't set onCommentTap - let action bar present comment composer directly
        actionBar.onShowLogin = { [weak self] in self?.onShowLogin?() }
        actionBar.onShowToast = { [weak self] msg, isError in self?.onShowToast?(msg, isError) }
    }

    private func configureDisplayedAvatar(for tweet: Tweet) {
        if let author = tweet.displayedAuthor {
            avatarView.configure(user: author, size: 46)
            avatarView.onTap = { [weak self] in self?.onAvatarTap?(author) }
        }

        // Subscribe to original tweet's author appearing (may load async)
        guard tweet.quotedCommentAuthorId == nil else { return }
        tweet.$author
            .compactMap { $0 }
            .first()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] author in
                self?.avatarView.configure(user: author, size: 46)
                self?.avatarView.onTap = { [weak self] in self?.onAvatarTap?(author) }
            }
            .store(in: &cancellables)
    }

    private func configureEmbeddedTweet(_ embeddedTweet: Tweet?, originalTweetId: String, originalAuthorId: String,
                                        hproseInstance: HproseInstance, allowNetworkLoad: Bool) {
        // Show embedded tweet wrapper and restore its spacing
        embeddedTweetWrapper.isHidden = false
        embeddedWrapperHeightConstraint?.isActive = false
        contentColumn.setCustomSpacing(10, after: embeddedTweetWrapper)
        let embeddedTweetView = ensureEmbeddedTweetView()
        if let embeddedTweet {
            embeddedTweetView.configure(tweet: embeddedTweet)
        } else if allowNetworkLoad {
            embeddedTweetView.loadEmbeddedTweet(
                originalTweetId: originalTweetId,
                originalAuthorId: originalAuthorId,
                hproseInstance: hproseInstance
            )
        } else {
            embeddedTweetView.showPlaceholder()
        }
        embeddedTweetView.onTap = { [weak self] original in
            self?.navigateToTweetDetail(original, source: "embeddedTweetTap", allowsVideoHandoff: false)
        }
        // The quoted tweet's avatar opens its own author, not this cell's.
        embeddedTweetView.onAvatarTap = { [weak self] user in self?.onAvatarTap?(user) }
        embeddedTweetView.onAsyncConfigured = { [weak self] in self?.onContentDidChangeHeightAsync?() }
    }

    /// Adjust body→action spacing (or body→embedded spacing for quoted tweets)
    private func updateBodyToActionSpacing() {
        let spacing: CGFloat
        if !embeddedTweetWrapper.isHidden {
            // Quoted tweet: body → embedded tweet needs consistent spacing
            spacing = 12
        } else {
            // Regular/retweet: body → action bar spacing depends on caption
            spacing = bodyView.isCaptionVisible ? 4 : 10
        }
        contentColumn.setCustomSpacing(spacing, after: bodyView)
    }

    // MARK: - Author Loading

    private static func beginAuthorCacheLoad(_ authorId: String) -> Bool {
        authorLoadQueue.sync {
            authorCacheLoadsInFlight.insert(authorId).inserted
        }
    }

    private static func endAuthorCacheLoad(_ authorId: String) {
        _ = authorLoadQueue.sync {
            authorCacheLoadsInFlight.remove(authorId)
        }
    }

    private static func beginAuthorRefresh(_ authorId: String) -> Bool {
        authorLoadQueue.sync {
            authorRefreshesInFlight.insert(authorId).inserted
        }
    }

    private static func endAuthorRefresh(_ authorId: String) {
        _ = authorLoadQueue.sync {
            authorRefreshesInFlight.remove(authorId)
        }
    }

    private func requestAuthorRefreshIfNeeded(authorId: String, hproseInstance: HproseInstance) {
        guard Self.beginAuthorRefresh(authorId) else { return }
        Task(priority: .background) {
            // Yield before the first @MainActor hop so the initial render frame
            // and UIKit event processing can complete before background refreshes pile on.
            await Task.yield()
            _ = try? await hproseInstance.fetchUser(authorId)
            Self.endAuthorRefresh(authorId)
        }
    }

    private func loadAuthorIfNeeded(tweet: Tweet, hproseInstance: HproseInstance) {
        let authorId = tweet.authorId

        if tweet.author == nil {
            // Reuse any already-populated singleton immediately on the main path.
            let singletonAuthor = User.getInstance(mid: authorId)
            if singletonAuthor.username != nil {
                tweet.author = singletonAuthor
                if singletonAuthor.baseUrl == nil {
                    requestAuthorRefreshIfNeeded(authorId: authorId, hproseInstance: hproseInstance)
                }
                return
            }

            guard Self.beginAuthorCacheLoad(authorId) else {
                tweet.author = singletonAuthor
                return
            }

            Task {
                defer { Self.endAuthorCacheLoad(authorId) }
                let cachedAuthor = await TweetCacheManager.shared.fetchUser(mid: authorId)
                await MainActor.run {
                    guard tweet.author == nil || tweet.author?.username == nil else { return }
                    if cachedAuthor.username != nil {
                        tweet.author = cachedAuthor
                    } else {
                        tweet.author = User.getInstance(mid: authorId)
                    }
                }
                requestAuthorRefreshIfNeeded(authorId: authorId, hproseInstance: hproseInstance)
            }
        } else if tweet.author?.username == nil || tweet.author?.baseUrl == nil {
            requestAuthorRefreshIfNeeded(authorId: authorId, hproseInstance: hproseInstance)
        }
    }

    // MARK: - Menu Creation

    private func applyTweetMenuIfNeeded(tweet: Tweet, isPinned: Bool, showDelete: Bool,
                                        hproseInstance: HproseInstance) {
        let showsAdminEdit = Gadget.isResearchAdminUser(hproseInstance.appUser)
        let key = MenuCacheKey(
            tweetId: tweet.mid,
            isPinned: isPinned,
            showDelete: showDelete,
            isPrivate: tweet.isPrivate == true,
            isOwnTweet: tweet.authorId == hproseInstance.appUser.mid,
            showsAdminEdit: showsAdminEdit,
            commentParentTweetId: nil
        )

        if currentMenuKey != key {
            cachedMenu = createTweetMenu(
                tweet: tweet,
                isPinned: isPinned,
                showDelete: showDelete,
                showsAdminEdit: showsAdminEdit,
                hproseInstance: hproseInstance
            )
            currentMenuKey = key
        }

        if let cachedMenu {
            headerView.setMenu(cachedMenu)
        }
    }

    private func presentDeleteConfirmation(
        title: String,
        message: String,
        confirmTitle: String,
        from viewController: UIViewController,
        onConfirm: @escaping () -> Void
    ) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(
            UIAlertAction(
                title: NSLocalizedString("Cancel", comment: "Cancel deletion"),
                style: .cancel
            )
        )
        alert.addAction(
            UIAlertAction(title: confirmTitle, style: .destructive) { _ in
                onConfirm()
            }
        )
        viewController.present(alert, animated: true)
    }

    private func createTweetMenu(tweet: Tweet, isPinned: Bool, showDelete: Bool, showsAdminEdit: Bool,
                                  hproseInstance: HproseInstance) -> UIMenu {
        var actions: [UIAction] = []

        // Copy Tweet ID
        let truncatedId = String(tweet.mid.prefix(8)) + "..."
        let copyAction = UIAction(title: truncatedId, image: MenuSymbol.image("doc.on.clipboard")) { _ in
            UIPasteboard.general.string = tweet.mid
        }
        actions.append(copyAction)

        // Pin/Unpin (only for own tweets) — sits above Share; the detail view's
        // menu mirrors this order.
        if tweet.authorId == hproseInstance.appUser.mid {
            let pinTitle = isPinned ? NSLocalizedString("Unpin", comment: "Menu item") : NSLocalizedString("Pin", comment: "Menu item")
            let pinIcon = isPinned ? "pin.slash" : "pin"
            let pinAction = UIAction(title: pinTitle, image: MenuSymbol.image(pinIcon)) { [weak self] _ in
                guard !hproseInstance.appUser.isGuest else {
                    self?.onShowLogin?()
                    return
                }
                let intendedPinStatus = !isPinned
                NotificationCenter.default.post(
                    name: .tweetPinStatusChanged,
                    object: nil,
                    userInfo: ["tweetId": tweet.mid, "isPinned": intendedPinStatus]
                )

                Task {
                    do {
                        if let newPinStatus = try await hproseInstance.togglePinnedTweet(tweetId: tweet.mid) {
                            if newPinStatus != intendedPinStatus {
                                NotificationCenter.default.post(
                                    name: .tweetPinStatusChanged,
                                    object: nil,
                                    userInfo: ["tweetId": tweet.mid, "isPinned": newPinStatus]
                                )
                            }
                        } else {
                            NotificationCenter.default.post(
                                name: .tweetPinStatusChanged,
                                object: nil,
                                userInfo: ["tweetId": tweet.mid, "isPinned": isPinned]
                            )
                            NotificationCenter.default.post(
                                name: .errorOccurred,
                                object: NSError(
                                    domain: "PinToggle",
                                    code: -1,
                                    userInfo: [NSLocalizedDescriptionKey: NSLocalizedString("Failed to update pinned tweet", comment: "Pin tweet error")]
                                )
                            )
                        }
                    } catch {
                        print("Pin toggle failed: \(error)")
                        NotificationCenter.default.post(
                            name: .tweetPinStatusChanged,
                            object: nil,
                            userInfo: ["tweetId": tweet.mid, "isPinned": isPinned]
                        )
                        NotificationCenter.default.post(
                            name: .errorOccurred,
                            object: NSError(
                                domain: "PinToggle",
                                code: -1,
                                userInfo: [NSLocalizedDescriptionKey: ErrorMessageHelper.userFriendlyMessage(from: error)]
                            )
                        )
                    }
                }
            }
            actions.append(pinAction)
        }

        // Feed-menu sharing deliberately uses the backend domain returned by
        // check_upgrade; action-bar sharing uses dtweet.com instead.
        let shareAction = UIAction(
            title: NSLocalizedString("Share", comment: "Menu item"),
            image: MenuSymbol.image("square.and.arrow.up")
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // A quote tweet shares itself; only a pure retweet (no own
                // content) stands in for the original.
                let shareTweet = Self.hasOwnContent(tweet)
                    ? tweet
                    : await self.resolveOriginalTweet(for: tweet, hproseInstance: hproseInstance)
                #if targetEnvironment(macCatalyst)
                UIPasteboard.general.string = TweetActionBarView.buildFeedMenuShareURL(
                    tweet: shareTweet,
                    hproseInstance: hproseInstance
                )
                #else
                let items = await TweetActionBarView.buildFeedMenuShareItems(
                    tweet: shareTweet,
                    hproseInstance: hproseInstance
                )
                guard let viewController = self.parentViewController else { return }
                let activityViewController = UIActivityViewController(
                    activityItems: items,
                    applicationActivities: nil
                )
                if let popover = activityViewController.popoverPresentationController {
                    popover.sourceView = self.headerView
                    popover.sourceRect = self.headerView.bounds
                }
                viewController.present(activityViewController, animated: true)
                #endif
            }
        }
        actions.append(shareAction)

        // Filter Content
        let filterAction = UIAction(title: NSLocalizedString("Filter Content", comment: "Menu item"),
                                     image: MenuSymbol.image("line.3.horizontal.decrease.circle")) { [weak self] _ in
            guard !hproseInstance.appUser.isGuest else {
                self?.onShowLogin?()
                return
            }
            guard let self, let parentViewController = self.parentViewController else { return }
            let sheet = UIHostingController(
                rootView: ContentFilterView(tweet: tweet).environmentObject(hproseInstance).desktopPresentationStyle()
            )
            sheet.modalPresentationStyle = .pageSheet
            parentViewController.present(sheet, animated: true)
        }
        actions.append(filterAction)

        if showsAdminEdit {
            let editAction = UIAction(
                title: NSLocalizedString("Edit (admin)", comment: "Admin research menu"),
                image: MenuSymbol.image("pencil.line")
            ) { [weak self] _ in
                guard let self, let pvc = self.parentViewController else { return }
                Task { @MainActor [weak self, weak pvc] in
                    guard let self, let pvc else { return }
                    let editTweet: Tweet
                    if Self.hasOwnContent(tweet) {
                        editTweet = tweet
                    } else {
                        editTweet = await self.resolveOriginalTweet(
                            for: tweet,
                            hproseInstance: hproseInstance
                        )
                    }
                    let sheet = UIHostingController(
                        rootView: AdminTweetContentEditSheet(tweet: editTweet)
                            .environmentObject(hproseInstance)
                            .desktopPresentationStyle()
                    )
                    sheet.modalPresentationStyle = .pageSheet
                    pvc.present(sheet, animated: true)
                }
            }
            actions.append(editAction)
        }

        // Report (only for others' tweets)
        if tweet.authorId != hproseInstance.appUser.mid {
            let reportAction = UIAction(title: NSLocalizedString("Report Tweet", comment: "Menu item"),
                                        image: MenuSymbol.image("flag"),
                                        attributes: .destructive) { [weak self] _ in
                guard !hproseInstance.appUser.isGuest else {
                    self?.onShowLogin?()
                    return
                }
                guard let self, let parentViewController = self.parentViewController else { return }
                let sheet = UIHostingController(
                    rootView: ReportTweetView(tweet: tweet).environmentObject(hproseInstance).desktopPresentationStyle()
                )
                sheet.modalPresentationStyle = .pageSheet
                parentViewController.present(sheet, animated: true)
            }
            actions.append(reportAction)
        }

        if tweet.authorId == hproseInstance.appUser.mid {
            // Privacy Toggle
            let privacyTitle = tweet.isPrivate == true ?
                NSLocalizedString("Make Public", comment: "Menu item") :
                NSLocalizedString("Make Private", comment: "Menu item")
            let privacyIcon = tweet.isPrivate == true ? "globe" : "lock"
            let privacyAction = UIAction(title: privacyTitle, image: MenuSymbol.image(privacyIcon)) { [weak self] _ in
                guard !hproseInstance.appUser.isGuest else {
                    self?.onShowLogin?()
                    return
                }
                Task {
                    do {
                        let newPrivacy = try await hproseInstance.toggleTweetPrivacy(tweetId: tweet.mid)
                        await MainActor.run {
                            tweet.isPrivate = newPrivacy
                            TweetCacheManager.shared.saveTweet(tweet, userId: tweet.authorId)
                            NotificationCenter.default.post(
                                name: .tweetPrivacyChanged,
                                object: nil,
                                userInfo: ["tweetId": tweet.mid]
                            )
                        }
                    } catch {
                        print("Privacy toggle failed: \(error)")
                    }
                }
            }
            actions.append(privacyAction)
        }

        // Delete — shown for own tweets, or for any tweet when allowDeleteAll is true (main feed)
        if showDelete {
            let deleteAction = UIAction(title: NSLocalizedString("Delete", comment: "Menu item"),
                                        image: MenuSymbol.image("trash"),
                                        attributes: .destructive) { [weak self] _ in
                guard !hproseInstance.appUser.isGuest else {
                    self?.onShowLogin?()
                    return
                }
                guard let self, let parentViewController = self.parentViewController else { return }
                self.presentDeleteConfirmation(
                    title: NSLocalizedString("Delete Tweet?", comment: "Delete tweet confirmation title"),
                    message: NSLocalizedString(
                        "This tweet will be permanently deleted. This action cannot be undone.",
                        comment: "Delete tweet confirmation message"
                    ),
                    confirmTitle: NSLocalizedString("Delete Tweet", comment: "Confirm tweet deletion"),
                    from: parentViewController
                ) {
                    // Optimistic UI update — remove immediately after confirmation.
                    NotificationCenter.default.post(
                        name: .tweetDeleted,
                        object: nil,
                        userInfo: ["tweetId": tweet.mid]
                    )
                    Task {
                        do {
                            _ = try await hproseInstance.deleteTweet(tweet.mid, tweetAuthorId: tweet.authorId)
                        } catch {
                            print("DEBUG: [TweetCellContentView] deleteTweet FAILED — raw error: \(error) | localizedDescription: \(error.localizedDescription)")
                            // Restore tweet on failure
                            TweetDeletionRegistry.shared.unmarkDeleted(tweet.mid)
                            NotificationCenter.default.post(
                                name: .tweetRestored,
                                object: nil,
                                userInfo: ["tweetId": tweet.mid]
                            )
                            NotificationCenter.default.post(
                                name: .tweetDeleteFailed,
                                object: nil,
                                userInfo: ["error": String(
                                    format: NSLocalizedString("Failed to delete tweet: %@", comment: ""),
                                    ErrorMessageHelper.userFriendlyMessage(from: error)
                                )]
                            )
                        }
                    }
                }
            }
            actions.append(deleteAction)
        }

        return UIMenu(title: "", children: actions)
    }

    /// True for a regular tweet or a quote tweet; false for a pure retweet,
    /// whose cell renders the original tweet's content instead of its own.
    @MainActor
    private static func hasOwnContent(_ tweet: Tweet) -> Bool {
        (tweet.content?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            || (tweet.attachments?.isEmpty == false)
    }

    @MainActor
    private func resolveOriginalTweet(for tweet: Tweet, hproseInstance: HproseInstance) async -> Tweet {
        guard let originalTweetId = tweet.originalTweetId,
              let originalAuthorId = tweet.originalAuthorId else {
            return tweet
        }

        if let originalTweet = Tweet.getInstance(for: originalTweetId) {
            return originalTweet
        }

        return (try? await hproseInstance.getTweet(
            tweetId: originalTweetId,
            authorId: originalAuthorId
        )) ?? tweet
    }

    private func applyCommentMenuIfNeeded(
        comment: Tweet,
        parentTweet: Tweet,
        hproseInstance: HproseInstance
    ) {
        let canDelete = comment.authorId == hproseInstance.appUser.mid
            || parentTweet.authorId == hproseInstance.appUser.mid
            || Gadget.isResearchAdminUser(hproseInstance.appUser)
        let key = MenuCacheKey(
            tweetId: comment.mid,
            isPinned: false,
            showDelete: canDelete,
            isPrivate: comment.isPrivate == true,
            isOwnTweet: comment.authorId == hproseInstance.appUser.mid,
            showsAdminEdit: false,
            commentParentTweetId: parentTweet.mid
        )

        if currentMenuKey != key {
            cachedMenu = createCommentMenu(
                comment: comment,
                parentTweet: parentTweet,
                canDelete: canDelete,
                hproseInstance: hproseInstance
            )
            currentMenuKey = key
        }

        if let cachedMenu {
            headerView.setMenu(cachedMenu)
        }
    }

    private func createCommentMenu(
        comment: Tweet,
        parentTweet: Tweet,
        canDelete: Bool,
        hproseInstance: HproseInstance
    ) -> UIMenu {
        var actions: [UIAction] = []

        let truncatedId = String(comment.mid.prefix(8)) + "..."
        actions.append(UIAction(title: truncatedId, image: MenuSymbol.image("doc.on.clipboard")) { _ in
            UIPasteboard.general.string = comment.mid
        })

        guard canDelete else {
            return UIMenu(title: "", children: actions)
        }

        let deleteAction = UIAction(
            title: NSLocalizedString("Delete", comment: "Menu item"),
            image: MenuSymbol.image("trash"),
            attributes: .destructive
        ) { [weak self] _ in
            guard !hproseInstance.appUser.isGuest else {
                self?.onShowLogin?()
                return
            }
            guard let self, let parentViewController = self.parentViewController else { return }
            self.presentDeleteConfirmation(
                title: NSLocalizedString("Delete Comment?", comment: "Delete comment confirmation title"),
                message: NSLocalizedString(
                    "This comment will be permanently deleted. This action cannot be undone.",
                    comment: "Delete comment confirmation message"
                ),
                confirmTitle: NSLocalizedString("Delete Comment", comment: "Confirm comment deletion"),
                from: parentViewController
            ) {
                // Record the deletion before the optimistic removal, so comment pages
                // still in flight and the comments cache cannot put the row back.
                TweetDeletionRegistry.shared.markDeleted(comment.mid)
                TweetDetailCommentsCache.shared.removeComment(comment.mid, parentTweetId: parentTweet.mid)
                NotificationCenter.default.post(
                    name: .commentDeleted,
                    object: nil,
                    userInfo: ["comment": comment, "parentTweetId": parentTweet.mid]
                )
                parentTweet.commentCount = max(0, (parentTweet.commentCount ?? 1) - 1)

                Task {
                    if let response = try? await hproseInstance.deleteComment(parentTweet: parentTweet, commentId: comment.mid),
                       let count = response["count"] as? Int {
                        await MainActor.run {
                            parentTweet.commentCount = count
                        }
                    } else {
                        TweetDeletionRegistry.shared.unmarkDeleted(comment.mid)
                        TweetDetailCommentsCache.shared.restoreComment(comment, parentTweetId: parentTweet.mid)
                        NotificationCenter.default.post(
                            name: .commentRestored,
                            object: nil,
                            userInfo: ["comment": comment, "parentTweetId": parentTweet.mid]
                        )
                        await MainActor.run {
                            parentTweet.commentCount = (parentTweet.commentCount ?? 0) + 1
                        }
                    }
                }
            }
        }
        actions.append(deleteAction)

        return UIMenu(title: "", children: actions)
    }

    // MARK: - Visibility

    func setMediaVisible(_ visible: Bool) {
        bodyView.mediaGridView.isGridVisible = visible
    }

    func mediaVisibilityIdentifiers(visibleRect: CGRect, coordinateSpace: UIView) -> (loadVisible: [String], continuePlayback: [String], playable: [String]) {
        bodyView.mediaGridView.mediaVisibilityIdentifiers(
            visibleRect: visibleRect, coordinateSpace: coordinateSpace
        )
    }

    func refreshVideoLayersAfterForeground() {
        bodyView.mediaGridView.refreshVideoLayersAfterForeground()
    }

    func prepareMediaForBackground() {
        bodyView.mediaGridView.prepareMediaForBackground()
    }

    // MARK: - Reuse

    func prepareForReuse() {
        retweetLoadTask?.cancel()
        retweetLoadTask = nil
        cancellables.removeAll()
        currentMenuKey = nil
        cachedMenu = nil
        currentTweetId = nil
        currentTweet = nil
        commentParentTweet = nil

        avatarView.prepareForReuse()
        headerView.prepareForReuse()
        bodyView.prepareForReuse()
        actionBar.prepareForReuse()
        embeddedTweetView?.prepareForReuse()

        showRetweetBanner(false)

        embeddedTweetWrapper.isHidden = true
        embeddedWrapperHeightConstraint?.isActive = true

        separatorView.isHidden = false
        onAvatarTap = nil
        onTweetTap = nil
        onShowLogin = nil
        onShowToast = nil
        onContentExpanded = nil
        onContentDidChangeHeightAsync = nil
    }
}

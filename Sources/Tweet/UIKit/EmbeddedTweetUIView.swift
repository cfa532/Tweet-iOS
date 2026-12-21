//
//  EmbeddedTweetUIView.swift
//  Tweet
//
//  Compact original-tweet preview in a feed quote.
//
import UIKit
import Combine

class EmbeddedTweetUIView: UIView {
    static var aspectRatio: CGFloat {
        #if targetEnvironment(macCatalyst)
        3
        #else
        ProcessInfo.processInfo.isiOSAppOnMac ? 3 : 2
        #endif
    }
    private static var avatarSize: CGFloat {
        #if targetEnvironment(macCatalyst)
        30
        #else
        ProcessInfo.processInfo.isiOSAppOnMac ? 30 : 28
        #endif
    }
    static let placeholderHeight: CGFloat = 36
    /// The card's text column shows at most `TweetBodyUIView.maxContentLines` lines beside the
    /// thumbnail, so ~1K UTF-16 units covers it even for narrow Latin text on the widest iPad.
    /// UILabel shapes the whole string it is given when the text is set (on the main thread,
    /// inside cellForRowAt), so the feed body's 4,096 bound was still a visible stall here:
    /// a 3,062-unit CJK quote cost ~53ms in one assignment.
    private static let maxPreviewUTF16Length = 1_024
    // The card's left edge extends past the feed's content column by this inset.
    static let leadingExtension: CGFloat = 4
    private static let inset: CGFloat = 8
    private static let headerHeight: CGFloat = 30
    private static let headerSpacing: CGFloat = 4
    private static var textFont: UIFont {
        #if targetEnvironment(macCatalyst)
        TweetBodyUIView.contentFont
        #else
        .preferredFont(forTextStyle: .subheadline)
        #endif
    }
    private static let measurementLabel = UILabel()

    private let avatarView = AvatarUIView()
    private let headerView = TweetHeaderUIView()
    private let previewRow = UIView()
    private let attachmentView = UIView()
    private let thumbnailView = UIImageView()
    private let attachmentIcon = UIImageView()
    private let playBadge = UIImageView()
    private let textLabel = UILabel()
    private let contentStack = UIStackView()
    private let placeholderLabel = UILabel()

    /// Fixed card size, used when there is an attachment thumbnail to fill it.
    private var cardHeight: NSLayoutConstraint!
    /// A text-only card fits its text instead, up to that same size.
    private var cardMaxHeight: NSLayoutConstraint!
    private var textBottom: NSLayoutConstraint!
    private var placeholderHeight: NSLayoutConstraint!
    private var contentBottom: NSLayoutConstraint!
    private var attachmentAspect: NSLayoutConstraint!
    private var emptyAttachmentWidth: NSLayoutConstraint!
    private var textLeading: NSLayoutConstraint!
    private var avatarSubscription: AnyCancellable?
    private var posterSubscription: AnyCancellable?
    private var routeSubscription: AnyCancellable?
    /// The node the attachment preview was requested from.
    private var previewBaseURL: URL?
    private var imageRequestID: String?
    private var loadTask: Task<Void, Never>?
    private weak var loadedTweet: Tweet?

    var onTap: ((Tweet) -> Void)?
    var onAvatarTap: ((User) -> Void)?
    var onAsyncConfigured: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupViews()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupViews() {
        backgroundColor = XTheme.cardBackground
        layer.borderWidth = 0.5
        layer.borderColor = XTheme.border.resolvedColor(with: traitCollection).cgColor
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        clipsToBounds = true
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: EmbeddedTweetUIView, _) in
            view.layer.borderColor = XTheme.border.resolvedColor(with: view.traitCollection).cgColor
        }

        let headerRow = UIStackView(arrangedSubviews: [avatarView, headerView])
        headerRow.alignment = .center
        headerRow.spacing = 6
        headerView.useCompactLayout()

        contentStack.axis = .vertical
        contentStack.spacing = Self.headerSpacing
        contentStack.addArrangedSubview(headerRow)
        contentStack.addArrangedSubview(previewRow)
        textLabel.font = Self.textFont
        #if !targetEnvironment(macCatalyst)
        textLabel.adjustsFontForContentSizeCategory = true
        #endif
        textLabel.textColor = XTheme.text
        // This size-capped card is a feed preview. An unlimited label typesets the
        // entire quoted document during setText and intrinsic-size calculation,
        // even though the card clips it. Use the feed's existing preview line cap.
        textLabel.numberOfLines = TweetBodyUIView.maxContentLines
        textLabel.lineBreakMode = .byTruncatingTail
        textLabel.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        attachmentView.backgroundColor = .tertiarySystemFill
        attachmentView.layer.cornerRadius = 8
        attachmentView.clipsToBounds = true
        thumbnailView.contentMode = .scaleAspectFill
        attachmentIcon.contentMode = .scaleAspectFit
        attachmentIcon.tintColor = .secondaryLabel
        attachmentIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 20)
        // High-contrast play badge for embedded videos; the small secondaryLabel
        // attachmentIcon is hard to read over an arbitrary poster frame.
        playBadge.image = UIImage(systemName: "play.fill")
        playBadge.tintColor = .white
        playBadge.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 16)
        playBadge.contentMode = .center
        playBadge.backgroundColor = UIColor.black.withAlphaComponent(0.5)
        playBadge.layer.cornerRadius = 16
        playBadge.layer.cornerCurve = .continuous
        playBadge.isHidden = true

        placeholderLabel.textColor = XTheme.secondaryText
        placeholderLabel.font = .preferredFont(forTextStyle: .subheadline)
        addSubview(placeholderLabel)
        addSubview(contentStack)
        previewRow.addSubview(attachmentView)
        previewRow.addSubview(textLabel)
        attachmentView.addSubview(thumbnailView)
        attachmentView.addSubview(attachmentIcon)
        attachmentView.addSubview(playBadge)
        for view in [placeholderLabel, contentStack, attachmentView, textLabel, thumbnailView, attachmentIcon, playBadge] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }

        cardHeight = heightAnchor.constraint(equalTo: widthAnchor, multiplier: 1 / Self.aspectRatio)
        placeholderHeight = heightAnchor.constraint(equalToConstant: Self.placeholderHeight)
        cardHeight.priority = UILayoutPriority(999)
        cardMaxHeight = heightAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 1 / Self.aspectRatio)
        cardMaxHeight.priority = UILayoutPriority(999)
        textBottom = textLabel.bottomAnchor.constraint(equalTo: previewRow.bottomAnchor)
        placeholderHeight.priority = .defaultHigh
        contentBottom = contentStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.inset)
        attachmentAspect = attachmentView.widthAnchor.constraint(equalTo: attachmentView.heightAnchor)
        emptyAttachmentWidth = attachmentView.widthAnchor.constraint(equalToConstant: 0)
        textLeading = textLabel.leadingAnchor.constraint(equalTo: attachmentView.trailingAnchor)
        NSLayoutConstraint.activate([
            headerRow.heightAnchor.constraint(equalToConstant: Self.headerHeight),
            avatarView.widthAnchor.constraint(equalToConstant: Self.avatarSize),
            avatarView.heightAnchor.constraint(equalToConstant: Self.avatarSize),
            contentStack.topAnchor.constraint(equalTo: topAnchor, constant: Self.inset),
            contentStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset),
            contentStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.inset),
            placeholderLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            placeholderLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            placeholderLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            attachmentView.leadingAnchor.constraint(equalTo: previewRow.leadingAnchor),
            attachmentView.topAnchor.constraint(equalTo: previewRow.topAnchor),
            attachmentView.bottomAnchor.constraint(equalTo: previewRow.bottomAnchor),
            thumbnailView.leadingAnchor.constraint(equalTo: attachmentView.leadingAnchor),
            thumbnailView.trailingAnchor.constraint(equalTo: attachmentView.trailingAnchor),
            thumbnailView.topAnchor.constraint(equalTo: attachmentView.topAnchor),
            thumbnailView.bottomAnchor.constraint(equalTo: attachmentView.bottomAnchor),
            attachmentIcon.centerXAnchor.constraint(equalTo: attachmentView.centerXAnchor),
            attachmentIcon.centerYAnchor.constraint(equalTo: attachmentView.centerYAnchor),
            attachmentIcon.widthAnchor.constraint(equalToConstant: 24),
            attachmentIcon.heightAnchor.constraint(equalToConstant: 24),
            playBadge.centerXAnchor.constraint(equalTo: attachmentView.centerXAnchor),
            playBadge.centerYAnchor.constraint(equalTo: attachmentView.centerYAnchor),
            playBadge.widthAnchor.constraint(equalToConstant: 32),
            playBadge.heightAnchor.constraint(equalToConstant: 32),
            textLeading,
            textLabel.trailingAnchor.constraint(equalTo: previewRow.trailingAnchor),
            textLabel.topAnchor.constraint(equalTo: previewRow.topAnchor),
            textLabel.bottomAnchor.constraint(lessThanOrEqualTo: previewRow.bottomAnchor),
            emptyAttachmentWidth
        ])
        showPlaceholder()

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        tap.cancelsTouchesInView = false
        addGestureRecognizer(tap)
    }

    @objc private func handleTap() {
        if let loadedTweet { onTap?(loadedTweet) }
    }

    private static func previewText(for tweet: Tweet) -> String {
        let text = [tweet.title, tweet.content]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        // A line cap does not stop CoreText from shaping the whole string it is given,
        // so a long quoted document still stalled the cell. Hand the label only a
        // prefix sized to what this clipped card can show.
        return TweetBodyUIView.contentForTruncationLayout(text, maxLength: maxPreviewUTF16Length).text
    }

    /// Height of a loaded card, equal to what its constraints lay out to.
    /// Pass `measuresText: false` where many rows are sized at once: text that has not
    /// been measured yet is then estimated instead of typeset.
    static func height(for tweet: Tweet, width: CGFloat, measuresText: Bool) -> CGFloat {
        let maxHeight = width / aspectRatio
        guard tweet.attachments?.isEmpty ?? true else { return maxHeight }

        let textWidth = width - inset * 2
        let chrome = inset + headerHeight + headerSpacing + inset
        if tweet.cachedQuoteTextHeight >= 0, tweet.cachedQuoteTextWidth == textWidth {
            return min(maxHeight, chrome + tweet.cachedQuoteTextHeight)
        }

        let text = previewText(for: tweet)
        guard !text.isEmpty else { return min(maxHeight, chrome) }
        let font = textFont
        func estimatedHeight(width: CGFloat) -> CGFloat {
            TweetBodyUIView.estimatedTextHeight(
                for: text, availableWidth: width, font: font, lineHeight: font.lineHeight
            )
        }
        guard measuresText else { return min(maxHeight, chrome + estimatedHeight(width: textWidth)) }
        // Text that overflows the card even at twice its width needs no typesetting.
        if chrome + estimatedHeight(width: textWidth * 2) >= maxHeight { return maxHeight }

        measurementLabel.font = font
        measurementLabel.numberOfLines = TweetBodyUIView.maxContentLines
        measurementLabel.lineBreakMode = .byTruncatingTail
        measurementLabel.text = text
        let textHeight = measurementLabel.sizeThatFits(
            CGSize(width: textWidth, height: .greatestFiniteMagnitude)
        ).height
        tweet.cachedQuoteTextHeight = textHeight
        tweet.cachedQuoteTextWidth = textWidth
        return min(maxHeight, chrome + textHeight)
    }

    func configure(tweet: Tweet) {
        if loadedTweet === tweet { return }
        loadTask?.cancel()
        loadTask = nil
        clearPreview()
        loadedTweet = tweet

        placeholderLabel.isHidden = true
        placeholderHeight.isActive = false
        contentStack.isHidden = false
        contentBottom.isActive = true
        headerView.configure(tweet: tweet)
        textLabel.text = Self.previewText(for: tweet)

        avatarSubscription = tweet.$author
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] author in
                guard let self else { return }
                self.avatarView.configure(user: author, size: Self.avatarSize)
                self.avatarView.onTap = { [weak self] in self?.onAvatarTap?(author) }
            }

        if let attachment = tweet.attachments?.first {
            cardHeight.isActive = true
            emptyAttachmentWidth.isActive = false
            attachmentAspect.isActive = true
            attachmentView.isHidden = false
            textLeading.constant = 8
            loadPreview(attachment, from: tweet)
            // The preview's node is chosen once, often before the original author's
            // route is known (a cached original's author is refreshed in the
            // background). Reload a preview that has not arrived when that route
            // moves, as the feed's own media cells do.
            let authorId = tweet.authorId
            routeSubscription = NotificationCenter.default.publisher(for: .userDidUpdate)
                .compactMap { $0.userInfo?["userId"] as? String }
                .filter { $0 == authorId }
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.reloadPreviewAfterRouteChange() }
        } else {
            cardMaxHeight.isActive = true
            textBottom.isActive = true
        }
    }

    private static func previewBaseURL(for tweet: Tweet) -> URL {
        tweet.mediaBaseURL ?? HproseInstance.shared.appUser.baseUrl ?? HproseInstance.baseUrl
    }

    private func reloadPreviewAfterRouteChange() {
        guard let tweet = loadedTweet,
              let attachment = tweet.attachments?.first,
              thumbnailView.image == nil,
              Self.previewBaseURL(for: tweet) != previewBaseURL else { return }
        if let imageRequestID { GlobalImageLoadManager.shared.cancelLoad(id: imageRequestID) }
        imageRequestID = nil
        posterSubscription = nil
        BlackList.shared.clearAfterRouteChange(MimeiId(attachment.mid))
        loadPreview(attachment, from: tweet)
    }

    private func loadPreview(_ attachment: MimeiFileType, from tweet: Tweet) {
        let mediaId = attachment.mid
        let baseURL = Self.previewBaseURL(for: tweet)
        previewBaseURL = baseURL
        guard let url = attachment.getUrl(baseURL) else { return }

        switch attachment.type {
        case .image:
            attachmentIcon.image = UIImage(systemName: "photo")
            let requestId = UUID().uuidString
            imageRequestID = requestId
            GlobalImageLoadManager.shared.loadImageNormalPriority(
                id: requestId, url: url, attachment: attachment, baseUrl: baseURL
            ) { [weak self] image in
                guard let self, self.imageRequestID == requestId, let image else { return }
                self.thumbnailView.image = image
                self.attachmentIcon.isHidden = true
            }
        case .video, .hls_video:
            // Replace the low-contrast icon glyph with the play badge; the badge
            // stays visible over the poster frame once it loads.
            attachmentIcon.isHidden = true
            playBadge.isHidden = false
            if let poster = SharedAssetCache.shared.cachedThumbnail(for: mediaId) {
                thumbnailView.image = poster
            } else {
                posterSubscription = NotificationCenter.default.publisher(for: .videoThumbnailCached)
                    .compactMap { $0.userInfo?["mediaID"] as? String }
                    .filter { $0 == mediaId }
                    .receive(on: DispatchQueue.main)
                    .first()
                    .sink { [weak self] _ in
                        self?.thumbnailView.image = SharedAssetCache.shared.cachedThumbnail(for: mediaId)
                    }
                SharedAssetCache.shared.preloadPoster(for: url, mediaID: mediaId, tweetId: tweet.mid, mediaType: attachment.type, poster: attachment.videoPoster(baseUrl: baseURL))
            }
        case .audio:
            attachmentIcon.image = UIImage(systemName: "waveform")
        default:
            attachmentIcon.image = UIImage(systemName: "doc")
        }
    }

    func showPlaceholder(message: String = NSLocalizedString("Loading quoted tweet...", comment: "")) {
        loadTask?.cancel()
        loadTask = nil
        clearPreview()
        loadedTweet = nil
        placeholderLabel.text = message
        placeholderLabel.isHidden = false
        contentStack.isHidden = true
        contentBottom.isActive = false
        placeholderHeight.isActive = true
    }

    func loadEmbeddedTweet(originalTweetId: String, originalAuthorId: String, hproseInstance: HproseInstance) {
        showPlaceholder()
        loadTask = Task { [weak self] in
            let cached = await TweetCacheManager.shared.fetchTweet(mid: originalTweetId)
            guard !Task.isCancelled else { return }
            let original: Tweet?
            if let cached {
                original = cached
            } else {
                original = try? await hproseInstance.getTweet(tweetId: originalTweetId, authorId: originalAuthorId)
            }
            guard let self, !Task.isCancelled else { return }
            self.loadTask = nil
            if let original {
                self.configure(tweet: original)
                self.onAsyncConfigured?()
            } else {
                self.showPlaceholder(message: NSLocalizedString("Original tweet not found", comment: ""))
            }
        }
    }

    private func clearPreview() {
        if let imageRequestID { GlobalImageLoadManager.shared.cancelLoad(id: imageRequestID) }
        imageRequestID = nil
        posterSubscription = nil
        routeSubscription = nil
        previewBaseURL = nil
        avatarSubscription = nil
        avatarView.prepareForReuse()
        headerView.prepareForReuse()
        cardHeight.isActive = false
        cardMaxHeight.isActive = false
        textBottom.isActive = false
        attachmentView.isHidden = true
        attachmentAspect.isActive = false
        emptyAttachmentWidth.isActive = true
        textLeading.constant = 0
        thumbnailView.image = nil
        attachmentIcon.image = nil
        attachmentIcon.isHidden = false
        playBadge.isHidden = true
        textLabel.text = nil
    }

    func prepareForReuse() {
        showPlaceholder()
        onTap = nil
        onAvatarTap = nil
        onAsyncConfigured = nil
    }

    deinit {
        loadTask?.cancel()
    }
}

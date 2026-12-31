//
//  TweetBodyUIView.swift
//  Tweet
//
//  Pure UIKit tweet body replacing SwiftUI TweetItemBodyView.
//  Shows text content and media grid.
//  Phase 3: Media grid uses pure UIKit MediaGridUIView (no UIHostingController).
//  Refactored to use internal UIStackView for robust, predictable layout.
//
import UIKit
import SwiftUI
import Combine

extension NSAttributedString.Key {
    static let moreLinkTap = NSAttributedString.Key("com.tweet.moreLinkTap")
    static let tweetDetectedURL = NSAttributedString.Key("com.tweet.detectedURL")
}

// NSDataDetector is expensive to initialize (regex compilation, ~10–50ms).
// Reuse one instance across all calls — enumerateMatches is thread-safe for read-only use.
private let _tweetBodyURLDetector: NSDataDetector? = try? NSDataDetector(
    types: NSTextCheckingResult.CheckingType.link.rawValue
)

class TweetBodyUIView: UIView {
    // The body renders exactly the fields Tweet.RenderSignature covers, and the model
    // invalidates its render caches against that same signature. One definition keeps
    // "what this view draws" and "what invalidates the caches it draws from" in step.
    private typealias BodyRenderSignature = Tweet.RenderSignature

    // Internal stack view to manage all content
    private let contentStack: UIStackView = {
        let sv = UIStackView()
        sv.axis = .vertical
        sv.alignment = .fill
        sv.spacing = 0
        return sv
    }()

    private let contentLabel: UILabel = {
        let label = UILabel()
        label.font = .systemFont(ofSize: 16)
        label.numberOfLines = 7
        label.lineBreakMode = .byTruncatingTail
        label.textColor = XTheme.text
        label.setContentHuggingPriority(.required, for: .vertical)
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        return label
    }()

    // Video caption label (for single-video tweets with title)
    private let captionLabel: UILabel = {
        let label = UILabel()
        label.font = .systemFont(ofSize: 14)
        label.textColor = XTheme.secondaryText
        label.numberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        return label
    }()

    // Pure UIKit media grid (Phase 3)
    let mediaGridView = MediaGridUIView()
    private var mediaContainerView: UIView = {
        let v = UIView()
        return v
    }()

    // Audio playlist hosting
    private var audioHostingController: UIHostingController<AnyView>?
    private let audioContainerView = UIView()
    private var audioContainerHeightConstraint: NSLayoutConstraint!

    // Document attachments hosting (keeps SwiftUI, but reuses one host per cell)
    private var documentHostingController: UIHostingController<AnyView>?
    private let documentContainerView = UIView()
    private var documentContainerHeightConstraint: NSLayoutConstraint!

    var onTweetBodyTap: (() -> Void)?
    var onContentExpanded: (() -> Void)?
    /// The observed tweet changed after initial configuration and may need a new row height.
    /// Kept separate from `onContentExpanded`, which represents a user tapping "More...".
    var onContentDidChangeHeightAsync: (() -> Void)?
    /// An on-screen grid with a video changed its attachments for the same tweet. New cells
    /// start invisible and without a player, so the feed must run its visibility pass again.
    var onVisibleVideoGridRebuilt: (() -> Void)?
    /// Per-feed video coordinator (set by TweetCellContentView)
    weak var videoCoordinator: VideoPlaybackCoordinator?
    var cellHorizontalPadding: CGFloat = 16 {
        didSet {
            mediaGridView.cellHorizontalPadding = cellHorizontalPadding
        }
    }
    /// Whether the video caption label is currently visible (for single-video tweets with title)
    private(set) var isCaptionVisible: Bool = false
    /// Whether the content is truncated with a "More..." suffix
    private(set) var isTruncated: Bool = false
    /// Whether content has been expanded by the user tapping "More..."
    private(set) var isExpanded: Bool = false
    private var currentFullContent: String?
    private var currentTweetId: String?
    private var currentCellTweetId: String?
    private var currentIsEmbedded: Bool = false
    private weak var parentViewController: UIViewController?
    private weak var contentLabelTapGesture: UITapGestureRecognizer?
    private var contentCancellable: AnyCancellable?
    private var bodyRenderSignature: BodyRenderSignature?

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupViews()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // isolated deinit (SE-0371): the runtime hops to the main actor if the last
    // reference is dropped off-main, instead of MainActor.assumeIsolated trapping
    // (the build-117 crash class). Required — this body does UIKit work.
    isolated deinit {
        if let hostingController = audioHostingController {
            hostingController.willMove(toParent: nil)
            hostingController.view.removeFromSuperview()
            hostingController.removeFromParent()
        }
        if let hostingController = documentHostingController {
            hostingController.willMove(toParent: nil)
            hostingController.view.removeFromSuperview()
            hostingController.removeFromParent()
        }
    }

    private func setupViews() {
        backgroundColor = .clear

        // Add media grid to its container (4pt trailing inset for right margin)
        mediaGridView.clipsToBounds = true
        mediaGridView.layer.cornerRadius = 8
        mediaContainerView.addSubview(mediaGridView)
        mediaGridView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            mediaGridView.topAnchor.constraint(equalTo: mediaContainerView.topAnchor),
            mediaGridView.leadingAnchor.constraint(equalTo: mediaContainerView.leadingAnchor),
            mediaGridView.trailingAnchor.constraint(equalTo: mediaContainerView.trailingAnchor, constant: -2),
            mediaGridView.bottomAnchor.constraint(equalTo: mediaContainerView.bottomAnchor),
        ])

        // Build content stack: [contentLabel, audioContainer, mediaContainer, captionLabel, documentContainer]
        contentStack.addArrangedSubview(contentLabel)
        contentStack.addArrangedSubview(audioContainerView)
        contentStack.addArrangedSubview(mediaContainerView)
        contentStack.addArrangedSubview(captionLabel)
        contentStack.addArrangedSubview(documentContainerView)

        audioContainerHeightConstraint = audioContainerView.heightAnchor.constraint(equalToConstant: 0)
        documentContainerHeightConstraint = documentContainerView.heightAnchor.constraint(equalToConstant: 0)

        // Set initial spacing (will be adjusted per tweet)
        contentStack.setCustomSpacing(4, after: contentLabel)  // text → attachments gap
        contentStack.setCustomSpacing(8, after: audioContainerView)  // audio → media gap
        contentStack.setCustomSpacing(2, after: mediaContainerView)  // media → caption gap
        contentStack.setCustomSpacing(0, after: captionLabel)  // caption → documents gap

        addSubview(contentStack)
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        // Anchor stack to edges with 2pt top padding
        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            contentStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            contentStack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        // Tap gesture on content label
        let tap = UITapGestureRecognizer(target: self, action: #selector(bodyTapped))
        contentLabel.addGestureRecognizer(tap)
        contentLabel.isUserInteractionEnabled = true
        contentLabelTapGesture = tap
    }

    @objc private func bodyTapped() {
        if let tap = contentLabelTapGesture {
            let tapPoint = tap.location(in: contentLabel)
            if let url = Self.detectedURL(in: contentLabel, at: tapPoint) {
                Self.openExternalURL(url)
                return
            }
        }

        if isTruncated, !isExpanded, let tap = contentLabelTapGesture {
            let tapPoint = tap.location(in: contentLabel)
            if isMoreLinkTap(at: tapPoint) {
                expandContent()
                return
            }
        }
        onTweetBodyTap?()
    }

    /// Check whether a point (in TweetBodyUIView coordinate space) hits the "More..." link.
    func isMoreLinkPoint(_ pointInBodyView: CGPoint) -> Bool {
        guard isTruncated, !isExpanded else { return false }
        let labelPoint = convert(pointInBodyView, to: contentLabel)
        return isMoreLinkTap(at: labelPoint)
    }

    func isURLLinkPoint(_ pointInBodyView: CGPoint) -> Bool {
        let labelPoint = convert(pointInBodyView, to: contentLabel)
        return Self.detectedURL(in: contentLabel, at: labelPoint) != nil
    }

    func isAudioPlayerPoint(_ pointInBodyView: CGPoint) -> Bool {
        !audioContainerView.isHidden && audioContainerView.frame.contains(pointInBodyView)
    }

    private func isMoreLinkTap(at pointInContentLabel: CGPoint) -> Bool {
        guard let attrText = contentLabel.attributedText,
              attrText.length > 0,
              contentLabel.bounds.contains(pointInContentLabel) else { return false }

        // The "More..." suffix is one contiguous attributed range at the end of the text.
        var moreRange = NSRange(location: NSNotFound, length: 0)
        attrText.enumerateAttribute(
            .moreLinkTap, in: NSRange(location: 0, length: attrText.length)
        ) { value, range, _ in
            if value != nil, moreRange.location == NSNotFound {
                moreRange = range
            }
        }
        guard moreRange.location != NSNotFound else { return false }

        let textStorage = NSTextStorage(attributedString: attrText)
        let layoutManager = NSLayoutManager()
        let textContainer = NSTextContainer(size: contentLabel.bounds.size)
        textContainer.lineFragmentPadding = 0
        textContainer.maximumNumberOfLines = contentLabel.numberOfLines
        textContainer.lineBreakMode = contentLabel.lineBreakMode
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: textContainer)

        // Hit-test the rect of the suffix, not the character under the point. The label
        // draws this string with TextKit2 while this reconstruction is TextKit1, and the
        // two can break lines differently (see truncationCheckLabel). With a
        // character-index lookup, one disagreed line break maps the tap to a body
        // character, the attribute lookup misses, and both tap handlers fall through to
        // detail navigation. The suffix rect tolerates that drift: everything to the
        // right of "More..." on its line and below it is blank, so extending the rect
        // there costs nothing; the half-line slacks overlap only the descender zone of
        // the line above and one character at the seam.
        let glyphRange = layoutManager.glyphRange(forCharacterRange: moreRange, actualCharacterRange: nil)
        guard glyphRange.length > 0 else { return false }
        let moreRect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
        let lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphRange.location, effectiveRange: nil)
        guard moreRect.width > 0, lineRect.height > 0 else { return false }

        // Half a line of vertical slack: the label height comes from the (TextKit1)
        // prewarmer measurement, and UILabel vertically centers its TextKit2 rendering
        // when that needs fewer lines, shifting every drawn line by up to half a line
        // against this top-anchored reconstruction. The horizontal slack covers about
        // one character of line-break drift at the seam before the link.
        let hitX = max(0, moreRect.minX - lineRect.height / 2)
        let hitY = max(0, lineRect.minY - lineRect.height / 2)
        let hitRect = CGRect(
            x: hitX, y: hitY,
            width: textContainer.size.width - hitX,
            height: textContainer.size.height - hitY
        )
        return hitRect.contains(pointInContentLabel)
    }

    private func expandContent() {
        guard let content = currentFullContent, !isExpanded else { return }
        isExpanded = true

        contentLabel.numberOfLines = 0
        contentLabel.lineBreakMode = .byWordWrapping
        contentLabel.attributedText = Self.makeFullContentAttributedString(content: content)

        setNeedsLayout()
        onContentExpanded?()
    }

    /// Row width used to derive text width, matching TweetTableViewController's
    /// currentRowLayoutWidth (tableView.bounds.width). Falls back to UIScreen.main.bounds.width
    /// only if never set. MUST use the same width source as calculateTweetHeight — if this ever
    /// falls back to UIScreen.main.bounds.width while the deterministic height calculator uses
    /// tableView.bounds.width (which can differ, e.g. on iPad/Slide Over/Catalyst), the two
    /// text-attributed-string caches permanently invalidate each other: each write here
    /// overwrites cachedContentWidth to this view's width, which the height calculator then
    /// treats as a cache miss and overwrites back to its own width, forcing full CoreText/CJK
    /// typesetting on every single cell configure AND every height calculation, forever.
    var rowWidth: CGFloat?

    private func renderTextContent(tweet: Tweet, isEmbedded: Bool) {
        if let content = tweet.content, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Compute available text width (must match deterministic height calculator)
            let screenWidth = rowWidth ?? UIScreen.main.bounds.width
            let regularContentWidth = (
                screenWidth
                - cellHorizontalPadding
                - 3 // mainStack leading
                - 46 // avatar
                - 4 // avatar/content spacing
            )
            let textWidth: CGFloat
            if isEmbedded {
                // bodyView is below headerRow (full contentStack width, NOT beside embedded avatar)
                // regular content width + embedded wrapper extension (4)
                // - embedded content stack padding (8 + 8)
                textWidth = regularContentWidth + 4 - 16
            } else {
                textWidth = regularContentWidth
            }
            if let cached = tweet.cachedContentAttributedString,
               tweet.cachedContentWidth == textWidth {
                contentLabel.attributedText = cached
            } else {
                let attrString = Self.makeContentAttributedString(content: content, availableWidth: textWidth)
                tweet.cachedContentAttributedString = attrString
                tweet.cachedContentWidth = textWidth
                contentLabel.attributedText = attrString
            }
            // Detect truncation: the "More..." suffix carries the .moreLinkTap attribute
            let attrText = contentLabel.attributedText
            let lastIndex = (attrText?.length ?? 0) - 1
            if lastIndex >= 0, let attr = attrText,
               attr.attribute(.moreLinkTap, at: lastIndex, effectiveRange: nil) != nil {
                isTruncated = true
                currentFullContent = content
            } else {
                isTruncated = false
                currentFullContent = nil
            }
            contentLabel.isHidden = false
        } else {
            contentLabel.attributedText = nil
            contentLabel.isHidden = true
            isTruncated = false
            currentFullContent = nil
        }
    }

    private func bindTweetContentUpdates(_ tweet: Tweet) {
        // Rebind only when switching to a different tweet object.
        guard observedTweet !== tweet else { return }
        observedTweet = tweet
        contentCancellable?.cancel()
        contentCancellable = tweet.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                guard let self else { return }
                // Published properties notify before mutation. Re-check on the
                // next run-loop turn so attachment and content changes are final.
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.observedTweet === tweet,
                          let parentViewController = self.parentViewController else {
                        return
                    }

                    let previousSignature = self.bodyRenderSignature
                    let newSignature = BodyRenderSignature(tweet)
                    guard previousSignature != newSignature else { return }

                    // Normally the mutation site already did this (see
                    // Tweet.applyRenderAffectingUpdate). Repeat it for the paths that
                    // write the body directly on the instance; it is idempotent.
                    if previousSignature?.content != newSignature.content {
                        tweet.invalidateRenderCaches()
                    }

                    self.configure(
                        tweet: tweet,
                        isEmbedded: self.currentIsEmbedded,
                        cellTweetId: self.currentCellTweetId,
                        parentViewController: parentViewController
                    )
                    self.setNeedsLayout()
                    self.superview?.setNeedsLayout()
                    self.onContentDidChangeHeightAsync?()
                }
            }
    }

    private weak var observedTweet: Tweet?

    func configure(tweet: Tweet, isEmbedded: Bool, cellTweetId: String?,
                   parentViewController: UIViewController) {
        self.parentViewController = parentViewController
        bindTweetContentUpdates(tweet)
        let newBodyRenderSignature = BodyRenderSignature(tweet)

        // Pure retweets render the original tweet's media inside the retweet cell.
        // The media owner tweet can be unchanged while the visible cell context changes,
        // so include cellTweetId/isEmbedded in the reuse guard to keep video identifiers fresh.
        if currentTweetId == tweet.mid,
           currentCellTweetId == cellTweetId,
           currentIsEmbedded == isEmbedded,
           bodyRenderSignature == newBodyRenderSignature {
            return
        }
        // Same tweet, same media, only the text moved — an in-place edit rather than
        // cell reuse. Tearing the grid down here would cancel the in-flight image loads,
        // clear the decoded images, and reset `isGridVisible`; nothing re-runs the
        // visibility pass outside a scroll, so the media sat as empty grey tiles until
        // the row was next realized. Leaving it intact lets MediaGridUIView.configure
        // take its `isSameGrid` path and keep what is already on screen.
        let isMediaContextUnchanged = currentTweetId == tweet.mid
            && currentCellTweetId == cellTweetId
            && currentIsEmbedded == isEmbedded
            && bodyRenderSignature?.attachments == newBodyRenderSignature.attachments
        // Same row, but its attachments really did change. MediaGridUIView.configure keeps
        // the cells whose media survives, so the grid must not be torn down first.
        let isSameRowEdited = !isMediaContextUnchanged
            && currentTweetId == tweet.mid
            && currentCellTweetId == cellTweetId
            && currentIsEmbedded == isEmbedded
        // Remember that it was on screen: a teardown resets `isGridVisible`, and the feed
        // only re-runs its visibility pass while scrolling.
        let wasVisibleGridRebuiltInPlace = !isMediaContextUnchanged
            && currentTweetId == tweet.mid
            && mediaGridView.isGridVisible
        // Includes the old attachments: a removed video may be the one that was playing.
        let didRebuildVisibleVideoGrid = wasVisibleGridRebuiltInPlace
            && [bodyRenderSignature, newBodyRenderSignature].contains { signature in
                signature?.attachments?.contains {
                    $0.type == MediaType.video.rawValue || $0.type == MediaType.hls_video.rawValue
                } == true
            }

        currentTweetId = tweet.mid
        currentCellTweetId = cellTweetId
        currentIsEmbedded = isEmbedded
        bodyRenderSignature = newBodyRenderSignature

        // Reset expansion state for new tweet
        isExpanded = false
        isTruncated = false
        currentFullContent = nil
        contentLabel.numberOfLines = Self.maxContentLines
        contentLabel.lineBreakMode = .byTruncatingTail

        // Clean up media grid and reset document content for reuse
        if !isMediaContextUnchanged, !isSameRowEdited {
            mediaGridView.prepareForReuse()
        }
        audioContainerView.isHidden = true
        audioHostingController?.rootView = AnyView(EmptyView())
        documentContainerView.isHidden = true
        documentHostingController?.rootView = AnyView(EmptyView())

        // --- Text content ---
        renderTextContent(tweet: tweet, isEmbedded: isEmbedded)

        // --- Attachments ---
        let audioAttachments = tweet.attachments?.filter { $0.type == .audio } ?? []
        let mediaAttachments = tweet.attachments?.filter { Self.isMediaType($0.type) } ?? []
        let documentAttachments = tweet.attachments?.filter { Self.isDocumentType($0.type) } ?? []
        let hasAudio = !audioAttachments.isEmpty
        let hasMedia = !mediaAttachments.isEmpty
        let hasDocuments = !documentAttachments.isEmpty

        // --- Audio playlist ---
        if hasAudio {
            audioContainerView.isHidden = false
            audioContainerHeightConstraint.constant = Self.audioPlaylistHeight
            audioContainerHeightConstraint.isActive = true
            let audioView = CompactAudioPlaylistPlayer(
                parentTweet: tweet,
                attachments: audioAttachments
            )
            let hostingController = ensureAudioHostingController(parentViewController: parentViewController)
            hostingController.rootView = AnyView(audioView.desktopButtonStyle())
            hostingController.view.invalidateIntrinsicContentSize()
            hostingController.view.setNeedsLayout()

            contentStack.setCustomSpacing(contentLabel.isHidden ? 4 : 8, after: contentLabel)
            contentStack.setCustomSpacing(hasMedia ? 8 : 0, after: audioContainerView)
        } else {
            audioContainerHeightConstraint.isActive = false
            audioContainerView.isHidden = true
            audioHostingController?.rootView = AnyView(EmptyView())
            contentStack.setCustomSpacing(0, after: audioContainerView)
        }

        // --- Media grid ---
        if hasMedia {
            mediaContainerView.isHidden = false

            // Configure pure UIKit media grid
            mediaGridView.videoCoordinator = videoCoordinator
            mediaGridView.configure(
                tweet: tweet,
                attachments: mediaAttachments,
                isEmbedded: isEmbedded,
                cellTweetId: cellTweetId,
                shouldLoadVideo: true,
                parentViewController: parentViewController
            )

            // Put back the visibility the rebuild cleared, and start the image loads the
            // next scroll pass would have started. Videos wait for the feed's pass, which
            // onVisibleVideoGridRebuilt requests below, because the coordinator owns autoplay.
            if wasVisibleGridRebuiltInPlace {
                mediaGridView.isGridVisible = true
                mediaGridView.markImageCellsVisibleIfNeeded()
            }

            // Caption for single video
            let caption = singleVideoCaption(tweet: tweet, attachments: mediaAttachments, hasTextContent: !contentLabel.isHidden)
            if let caption {
                captionLabel.text = caption
                captionLabel.isHidden = false
                isCaptionVisible = true
            } else {
                captionLabel.isHidden = true
                captionLabel.text = nil
                isCaptionVisible = false
            }

            // Adjust spacing based on whether there's text/audio above media
            if hasAudio {
                contentStack.setCustomSpacing(8, after: audioContainerView)
            } else {
                contentStack.setCustomSpacing(8, after: contentLabel)
            }
        } else {
            if isSameRowEdited {
                // The edit removed all media. The row itself is still on screen.
                mediaGridView.prepareForReuse()
                mediaGridView.isGridVisible = wasVisibleGridRebuiltInPlace
            }
            mediaContainerView.isHidden = true
            captionLabel.isHidden = true
            isCaptionVisible = false

            // Collapse spacing after content label if no media
            if !hasAudio {
                contentStack.setCustomSpacing(0, after: contentLabel)
            }
        }

        // --- Documents ---
        if hasDocuments {
            documentContainerView.isHidden = false
            documentContainerHeightConstraint.constant = Self.documentAttachmentsHeight(for: documentAttachments)
            documentContainerHeightConstraint.isActive = true

            // Reuse one hosting controller per cell instead of recreating it on every configure.
            let docView = DocumentAttachmentsView(
                parentTweet: tweet,
                documents: documentAttachments,
                maxDocuments: 2
            )
            let hostingController = ensureDocumentHostingController(parentViewController: parentViewController)
            hostingController.rootView = AnyView(docView.desktopButtonStyle())
            hostingController.view.invalidateIntrinsicContentSize()
            hostingController.view.setNeedsLayout()

            // Add spacing before documents if there's media or text
            if hasMedia {
                contentStack.setCustomSpacing(8, after: captionLabel.isHidden ? mediaContainerView : captionLabel)
            } else if hasAudio {
                contentStack.setCustomSpacing(8, after: audioContainerView)
            } else if !contentLabel.isHidden {
                contentStack.setCustomSpacing(8, after: contentLabel)
            }
        } else {
            documentContainerHeightConstraint.isActive = false
            documentContainerView.isHidden = true
            documentHostingController?.rootView = AnyView(EmptyView())
        }

        if didRebuildVisibleVideoGrid {
            onVisibleVideoGridRebuilt?()
        }
    }

    func prepareForReuse() {
        contentCancellable?.cancel()
        contentCancellable = nil
        observedTweet = nil
        currentTweetId = nil
        currentCellTweetId = nil
        bodyRenderSignature = nil
        contentLabel.attributedText = nil
        contentLabel.numberOfLines = Self.maxContentLines
        contentLabel.lineBreakMode = .byTruncatingTail
        captionLabel.text = nil
        captionLabel.isHidden = true
        isCaptionVisible = false
        isTruncated = false
        isExpanded = false
        currentFullContent = nil
        onTweetBodyTap = nil
        onContentExpanded = nil
        onContentDidChangeHeightAsync = nil
        onVisibleVideoGridRebuilt = nil
        mediaGridView.prepareForReuse()
        audioContainerHeightConstraint.isActive = false
        audioContainerView.isHidden = true
        audioHostingController?.rootView = AnyView(EmptyView())
        documentContainerHeightConstraint.isActive = false
        documentContainerView.isHidden = true
        documentHostingController?.rootView = AnyView(EmptyView())

        // Reset spacing to defaults
        contentStack.setCustomSpacing(4, after: contentLabel)
        contentStack.setCustomSpacing(8, after: audioContainerView)
        contentStack.setCustomSpacing(2, after: mediaContainerView)
        contentStack.setCustomSpacing(0, after: captionLabel)
    }

    private func ensureAudioHostingController(parentViewController: UIViewController) -> UIHostingController<AnyView> {
        if let hostingController = audioHostingController {
            if hostingController.parent !== parentViewController {
                hostingController.willMove(toParent: nil)
                hostingController.view.removeFromSuperview()
                hostingController.removeFromParent()
                parentViewController.addChild(hostingController)
                audioContainerView.addSubview(hostingController.view)
                hostingController.didMove(toParent: parentViewController)
                hostingController.view.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    hostingController.view.topAnchor.constraint(equalTo: audioContainerView.topAnchor),
                    hostingController.view.leadingAnchor.constraint(equalTo: audioContainerView.leadingAnchor),
                    hostingController.view.trailingAnchor.constraint(equalTo: audioContainerView.trailingAnchor, constant: -2),
                    hostingController.view.bottomAnchor.constraint(equalTo: audioContainerView.bottomAnchor),
                ])
            }
            return hostingController
        }

        let hostingController = UIHostingController(rootView: AnyView(EmptyView()))
        hostingController.view.backgroundColor = .clear
        hostingController.view.insetsLayoutMarginsFromSafeArea = false
        hostingController.sizingOptions = [.intrinsicContentSize]

        parentViewController.addChild(hostingController)
        audioContainerView.addSubview(hostingController.view)
        hostingController.didMove(toParent: parentViewController)

        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            hostingController.view.topAnchor.constraint(equalTo: audioContainerView.topAnchor),
            hostingController.view.leadingAnchor.constraint(equalTo: audioContainerView.leadingAnchor),
            hostingController.view.trailingAnchor.constraint(equalTo: audioContainerView.trailingAnchor, constant: -2),
            hostingController.view.bottomAnchor.constraint(equalTo: audioContainerView.bottomAnchor),
        ])

        audioHostingController = hostingController
        return hostingController
    }

    private func ensureDocumentHostingController(parentViewController: UIViewController) -> UIHostingController<AnyView> {
        if let hostingController = documentHostingController {
            if hostingController.parent !== parentViewController {
                hostingController.willMove(toParent: nil)
                hostingController.view.removeFromSuperview()
                hostingController.removeFromParent()
                parentViewController.addChild(hostingController)
                documentContainerView.addSubview(hostingController.view)
                hostingController.didMove(toParent: parentViewController)
                hostingController.view.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    hostingController.view.topAnchor.constraint(equalTo: documentContainerView.topAnchor),
                    hostingController.view.leadingAnchor.constraint(equalTo: documentContainerView.leadingAnchor),
                    hostingController.view.trailingAnchor.constraint(equalTo: documentContainerView.trailingAnchor),
                    hostingController.view.bottomAnchor.constraint(equalTo: documentContainerView.bottomAnchor),
                ])
            }
            return hostingController
        }

        let hostingController = UIHostingController(rootView: AnyView(EmptyView()))
        hostingController.view.backgroundColor = .clear
        hostingController.view.insetsLayoutMarginsFromSafeArea = false
        hostingController.sizingOptions = [.intrinsicContentSize]

        parentViewController.addChild(hostingController)
        documentContainerView.addSubview(hostingController.view)
        hostingController.didMove(toParent: parentViewController)

        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            hostingController.view.topAnchor.constraint(equalTo: documentContainerView.topAnchor),
            hostingController.view.leadingAnchor.constraint(equalTo: documentContainerView.leadingAnchor),
            hostingController.view.trailingAnchor.constraint(equalTo: documentContainerView.trailingAnchor),
            hostingController.view.bottomAnchor.constraint(equalTo: documentContainerView.bottomAnchor),
        ])

        documentHostingController = hostingController
        return hostingController
    }

    // MARK: - Helpers

    private func singleVideoCaption(tweet: Tweet, attachments: [MimeiFileType], hasTextContent: Bool) -> String? {
        guard attachments.count == 1 else { return nil }
        let attachment = attachments[0]
        guard attachment.type == .video || attachment.type == .hls_video else { return nil }

        if let rawTitle = tweet.title?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawTitle.isEmpty {
            return rawTitle
        }

        // Only show filename when the tweet has no text content
        if !hasTextContent,
           let rawFileName = attachment.fileName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawFileName.isEmpty {
            let components = rawFileName.split(separator: ".")
            if components.count > 1 {
                return components.dropLast().joined(separator: ".")
            }
            return rawFileName
        }

        return nil
    }

    static func isMediaType(_ type: MediaType) -> Bool {
        switch type {
        case .image, .video, .hls_video:
            return true
        default:
            return false
        }
    }

    static func isDocumentType(_ type: MediaType) -> Bool {
        switch type {
        case .pdf, .word, .excel, .ppt, .zip, .txt, .html, .unknown:
            return true
        default:
            return false
        }
    }

    /// Fixed feed height of CompactAudioPlaylistPlayer. Every constituent view has a fixed
    /// height except the Dynamic Type caption line, which is included explicitly here.
    static var audioPlaylistHeight: CGFloat {
        ceil(16 + 40 + 8 + 48 + 8 + 8 + 5 + UIFont.preferredFont(forTextStyle: .caption1).lineHeight)
    }

    /// Fixed feed height of DocumentAttachmentsView(maxDocuments: 2). The hosting view is
    /// constrained to this same value so the row calculator and renderer cannot disagree.
    static func documentAttachmentsHeight(for documents: [MimeiFileType]) -> CGFloat {
        let displayed = Array(documents.prefix(2))
        let titleLineHeight = ceil(UIFont.systemFont(ofSize: 14).lineHeight)
        let metadataLineHeight = ceil(UIFont.preferredFont(forTextStyle: .caption2).lineHeight)
        let rowHeights = displayed.map { document -> CGFloat in
            let textHeight = titleLineHeight + (document.size == nil ? 0 : 2 + metadataLineHeight)
            return max(24, textHeight) + 8
        }
        let rowSpacing = CGFloat(max(0, displayed.count - 1)) * 2
        let moreHeight: CGFloat = documents.count > 2
            ? 2 + ceil(max(UIFont.systemFont(ofSize: 20, weight: .bold).lineHeight,
                           UIFont.systemFont(ofSize: 13).lineHeight))
            : 0
        return 8 + rowHeights.reduce(0, +) + rowSpacing + moreHeight
    }

    // MARK: - Truncation with "More>>" indicator

    // nonisolated: constant values, safe to read from background threads.
    nonisolated static let contentFont = UIFont.systemFont(ofSize: 16, weight: .regular)
    nonisolated static let maxContentLines = 7
    nonisolated static let contentLineHeight: CGFloat = 22

    nonisolated private static func makeContentParagraphStyle() -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        // Allow taller fallback glyphs, including emoji, to use their natural height.
        style.minimumLineHeight = contentLineHeight
        style.lineBreakMode = .byWordWrapping
        return style
    }

    /// Sub-millisecond height estimate used before the real (CoreText) measurement lands.
    ///
    /// Advances characters by script instead of assuming one average width for all of
    /// them: a CJK/fullwidth glyph in this font is a full em while Latin averages
    /// about half that, so a flat 8.5pt per character counted roughly twice as many
    /// characters per line as a Chinese tweet actually fits — the estimate came out whole
    /// lines short, and `contentSize` then jumped every time such a row was realized.
    /// `EmbeddedTweetUIView` passes its own font metrics.
    nonisolated static func estimatedTextHeight(
        for content: String,
        availableWidth: CGFloat,
        font: UIFont = contentFont,
        lineHeight: CGFloat = contentLineHeight
    ) -> CGFloat {
        let width = max(1, availableWidth)
        let wideAdvance = font.pointSize
        let narrowAdvance = wideAdvance / 2
        var consumed: CGFloat = 0
        var lines = 1

        for scalar in content.unicodeScalars {
            if scalar == "\n" {
                lines += 1
                consumed = 0
                if lines >= maxContentLines { break }
                continue
            }
            let advance = isWideScalar(scalar) ? wideAdvance : narrowAdvance
            if consumed + advance > width {
                lines += 1
                consumed = 0
                if lines >= maxContentLines { break }
            }
            consumed += advance
        }

        let capped = max(1, min(maxContentLines, lines))
        return CGFloat(capped) * lineHeight
    }

    /// True for scripts whose glyphs occupy a full em in this font.
    nonisolated private static func isWideScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x1100...0x115F,   // Hangul Jamo
             0x2E80...0x303E,   // CJK radicals, Kangxi, CJK symbols & punctuation
             0x3041...0x33FF,   // Kana, Hangul compatibility Jamo, CJK compatibility
             0x3400...0x4DBF,   // CJK Extension A
             0x4E00...0x9FFF,   // CJK Unified Ideographs
             0xA000...0xA4CF,   // Yi
             0xAC00...0xD7A3,   // Hangul syllables
             0xF900...0xFAFF,   // CJK compatibility ideographs
             0xFE30...0xFE6F,   // CJK compatibility forms
             0xFF00...0xFF60,   // Fullwidth forms
             0xFFE0...0xFFE6,
             0x20000...0x3FFFD: // CJK Extension B and beyond
            return true
        default:
            return scalar.properties.isEmojiPresentation
        }
    }

    /// Text beyond this point can never be useful for the seven-line feed preview. Keeping
    /// truncation layout bounded prevents unusually large remote content from making CoreText
    /// shape the entire string synchronously on the main thread. The limit is deliberately much
    /// larger than the visible preview on supported device widths.
    nonisolated private static let maxTruncationLayoutUTF16Length = 4_096

    /// Bounds work by UTF-16 code units rather than grapheme count so a single adversarially large
    /// composed character cannot bypass the limit. A split encoding sequence is repaired with the
    /// Unicode replacement character; the eventual seven-line cutoff is far before this boundary.
    /// Also used by `EmbeddedTweetUIView` with its own, smaller `maxLength`.
    nonisolated static func contentForTruncationLayout(
        _ content: String,
        maxLength: Int = maxTruncationLayoutUTF16Length
    ) -> (text: String, wasCapped: Bool) {
        let utf16 = content.utf16
        guard let limit = utf16.index(
            utf16.startIndex,
            offsetBy: maxLength,
            limitedBy: utf16.endIndex
        ), limit != utf16.endIndex else {
            return (content, false)
        }

        return (String(decoding: utf16[..<limit], as: Unicode.UTF16.self), true)
    }

    /// Shared UILabel for truncation detection — matches UILabel's TextKit2 rendering.
    /// NSLayoutManager (TextKit1) and UILabel (TextKit2) can disagree on line breaking,
    /// so we trust UILabel since that's what actually renders the text in cells.
    private static let truncationCheckLabel: UILabel = {
        let label = UILabel()
        label.font = contentFont
        return label
    }()

    /// Build attributed text. If text exceeds maxContentLines, truncate and append accent-colored " More>>".
    static func makeContentAttributedString(content: String, availableWidth: CGFloat) -> NSAttributedString {
        let font = contentFont
        let maxLines = maxContentLines

        let paragraphStyle = makeContentParagraphStyle()

        let textAttributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: XTheme.text,
            .paragraphStyle: paragraphStyle
        ]

        // Use UILabel to detect whether text exceeds maxLines. Probe only one line beyond the
        // preview instead of laying out the complete string with numberOfLines == 0.
        let checkLabel = truncationCheckLabel
        let layoutContent = contentForTruncationLayout(content)
        let attrText = NSAttributedString(string: layoutContent.text, attributes: textAttributes)
        checkLabel.attributedText = attrText
        let fitSize = CGSize(width: availableWidth, height: .greatestFiniteMagnitude)

        checkLabel.numberOfLines = maxLines + 1
        let overflowProbeHeight = checkLabel.sizeThatFits(fitSize).height
        checkLabel.numberOfLines = maxLines
        let clampedHeight = checkLabel.sizeThatFits(fitSize).height

        let needsTruncation = layoutContent.wasCapped || overflowProbeHeight > clampedHeight + 1

        // No truncation needed — return plain text
        guard needsTruncation else {
            return makeFullContentAttributedString(content: content)
        }

        // Use the same UILabel renderer for the cutoff as for display. This avoids
        // renderer-specific branches and guarantees that the suffix fits in maxLines.
        let moreString = " " + NSLocalizedString("More...", comment: "")
        let characterBoundaries = Array(layoutContent.text.indices) + [layoutContent.text.endIndex]
        var lo = 0
        var hi = characterBoundaries.count - 1
        checkLabel.numberOfLines = maxLines + 1
        while lo < hi {
            let mid = lo + (hi - lo + 1) / 2
            let candidate = String(layoutContent.text[..<characterBoundaries[mid]]) + moreString
            checkLabel.attributedText = NSAttributedString(string: candidate, attributes: textAttributes)
            if checkLabel.sizeThatFits(fitSize).height <= clampedHeight + 1 {
                lo = mid
            } else {
                hi = mid - 1
            }
        }

        var bodyText = String(layoutContent.text[..<characterBoundaries[lo]])
        while bodyText.hasSuffix(" ") || bodyText.hasSuffix("\n") || bodyText.hasSuffix("\r") {
            bodyText = String(bodyText.dropLast())
        }

        // Build final attributed string
        let result = NSMutableAttributedString(string: bodyText, attributes: textAttributes)
        result.append(NSAttributedString(string: moreString, attributes: [
            .font: font,
            .foregroundColor: XTheme.accent,
            .paragraphStyle: paragraphStyle,
            .moreLinkTap: true,
        ]))
        applyDetectedLinks(to: result, in: NSRange(location: 0, length: bodyText.utf16.count))

        return result
    }

    nonisolated static func makeFullContentAttributedString(content: String) -> NSAttributedString {
        let result = NSMutableAttributedString(string: content, attributes: [
            .font: contentFont,
            .foregroundColor: XTheme.text,
            .paragraphStyle: makeContentParagraphStyle(),
        ])
        applyDetectedLinks(to: result, in: NSRange(location: 0, length: result.length))
        return result
    }

    /// Background-safe variant of makeContentAttributedString.
    // nonisolated: does not touch UIKit main-thread state — NSLayoutManager/NSTextStorage
    // are created fresh per call, contentFont/XTheme are thread-safe value types.
    /// Replaces the shared UILabel (TextKit2, main-thread-only) with a fresh NSLayoutManager
    /// (TextKit1) for truncation detection. All objects are created fresh — safe to call from
    /// any thread concurrently. The resulting attributed string is cached for cell display,
    /// so the complete localized suffix must fit within the preview's line limit.
    nonisolated static func makeContentAttributedStringBackground(content: String, availableWidth: CGFloat) -> NSAttributedString {
        let font = contentFont
        let maxLines = maxContentLines
        let layoutContent = contentForTruncationLayout(content)

        let paragraphStyle = makeContentParagraphStyle()

        let textAttributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: XTheme.text,
            .paragraphStyle: paragraphStyle
        ]

        let attrText = NSAttributedString(string: layoutContent.text, attributes: textAttributes)

        let textStorage = NSTextStorage(attributedString: attrText)
        let textContainer = NSTextContainer(size: CGSize(width: availableWidth, height: .greatestFiniteMagnitude))
        textContainer.lineFragmentPadding = 0
        textContainer.maximumNumberOfLines = maxLines + 1
        textContainer.lineBreakMode = .byWordWrapping
        let layoutManager = NSLayoutManager()
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: textContainer)

        var lineGlyphRanges: [NSRange] = []
        var glyphIndex = 0
        while glyphIndex < layoutManager.numberOfGlyphs {
            var lineRange = NSRange()
            layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: &lineRange)
            lineGlyphRanges.append(lineRange)
            glyphIndex = NSMaxRange(lineRange)
            if lineGlyphRanges.count > maxLines { break }
        }

        guard layoutContent.wasCapped || lineGlyphRanges.count > maxLines else {
            return makeFullContentAttributedString(content: content)
        }

        guard !lineGlyphRanges.isEmpty else {
            return makeFullContentAttributedString(content: layoutContent.text)
        }

        let moreString = " " + NSLocalizedString("More...", comment: "")
        let characterBoundaries = Array(layoutContent.text.indices) + [layoutContent.text.endIndex]
        var lo = 0
        var hi = characterBoundaries.count - 1
        // Shape the body and suffix together. Adding their standalone widths misses
        // contextual CJK line breaks and can leave only part of "更多..." on line seven.
        while lo < hi {
            let mid = lo + (hi - lo + 1) / 2
            let candidate = String(layoutContent.text[..<characterBoundaries[mid]]) + moreString
            textStorage.setAttributedString(NSAttributedString(string: candidate, attributes: textAttributes))
            layoutManager.ensureLayout(for: textContainer)

            var candidateLineCount = 0
            layoutManager.enumerateLineFragments(
                forGlyphRange: layoutManager.glyphRange(for: textContainer)
            ) { _, _, _, _, _ in
                candidateLineCount += 1
            }
            if candidateLineCount <= maxLines {
                lo = mid
            } else {
                hi = mid - 1
            }
        }

        var bodyText = String(layoutContent.text[..<characterBoundaries[lo]])
        while bodyText.hasSuffix(" ") || bodyText.hasSuffix("\n") || bodyText.hasSuffix("\r") {
            bodyText = String(bodyText.dropLast())
        }

        let result = NSMutableAttributedString(string: bodyText, attributes: textAttributes)
        result.append(NSAttributedString(string: moreString, attributes: [
            .font: font,
            .foregroundColor: XTheme.accent,
            .paragraphStyle: paragraphStyle,
            .moreLinkTap: true,
        ]))
        applyDetectedLinks(to: result, in: NSRange(location: 0, length: bodyText.utf16.count))
        return result
    }

    static func detectedURL(in label: UILabel, at point: CGPoint) -> URL? {
        guard let attrText = label.attributedText,
              attrText.length > 0,
              label.bounds.contains(point) else { return nil }

        let textStorage = NSTextStorage(attributedString: attrText)
        let layoutManager = NSLayoutManager()
        let textContainer = NSTextContainer(size: label.bounds.size)
        textContainer.lineFragmentPadding = 0
        textContainer.maximumNumberOfLines = label.numberOfLines
        textContainer.lineBreakMode = label.lineBreakMode
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: textContainer)

        let characterIndex = layoutManager.characterIndex(
            for: point,
            in: textContainer,
            fractionOfDistanceBetweenInsertionPoints: nil
        )
        guard characterIndex < attrText.length,
              let url = attrText.attribute(.tweetDetectedURL, at: characterIndex, effectiveRange: nil) as? URL else {
            return nil
        }
        return url
    }

    static func openExternalURL(_ url: URL) {
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }

    /// True if `text` contains a character every URL form NSDataDetector recognises must
    /// have: a dot (domain) or a colon (scheme). Cheap byte scan, no allocation.
    ///
    /// Worth the check because `NSDataDetector` is far from free on CJK text — it drops
    /// into CoreNLP language identification (`liblangid`), which showed up on device as a
    /// 122ms main-thread block inside `renderTextContent` during scroll. Chinese prose
    /// ends sentences with U+3002 IDEOGRAPHIC FULL STOP, not ASCII '.', so a feed of
    /// Chinese text without links skips the scanner entirely.
    private nonisolated static func mayContainLink(_ text: String) -> Bool {
        for byte in text.utf8 where byte == UInt8(ascii: ".") || byte == UInt8(ascii: ":") {
            return true
        }
        return false
    }

    private nonisolated static func applyDetectedLinks(to attributedString: NSMutableAttributedString, in range: NSRange) {
        guard range.location >= 0,
              range.length > 0,
              NSMaxRange(range) <= attributedString.length,
              let detector = _tweetBodyURLDetector,
              mayContainLink(attributedString.string) else {
            return
        }

        let fullString = attributedString.string as NSString
        detector.enumerateMatches(in: attributedString.string, options: [], range: range) { match, _, _ in
            guard let match,
                  let url = match.url,
                  NSMaxRange(match.range) <= attributedString.length else { return }

            let matchedText = fullString.substring(with: match.range)
            let trimmedLength = matchedText.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:)］】》」'\"")).utf16.count
            let linkRange = NSRange(location: match.range.location, length: trimmedLength)
            guard linkRange.length > 0 else { return }

            attributedString.addAttributes([
                .tweetDetectedURL: url,
                .foregroundColor: XTheme.accent,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
            ], range: linkRange)
        }
    }
}

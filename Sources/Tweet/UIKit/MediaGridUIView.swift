//
//  MediaGridUIView.swift
//  Tweet
//
//  Pure UIKit media grid replacing SwiftUI MediaGridView in the feed.
//  Uses frame-based layout for synchronous, deterministic sizing.
//  Reuses MediaGridViewModel for aspect ratio and height calculations.
//
import UIKit
import Combine

class MediaGridUIView: UIView {
    private static let containerTrailingInset: CGFloat = 2

    // MARK: - State

    private var cellViews: [MediaCellUIView] = []
    private var moreLabel: UILabel?  // "+N more" overlay
    private var moreLabelOverlay: UIView?

    private var currentTweetId: String?
    private weak var parentTweet: Tweet?
    private var attachments: [MimeiFileType] = []
    private var originalAttachmentIndices: [Int] = []
    private var isEmbedded: Bool = false
    private var cellTweetId: String?
    private var shouldLoadVideo: Bool = true
    private weak var parentViewController: UIViewController?
    var cellHorizontalPadding: CGFloat = 16

    /// Per-feed video coordinator (set by TweetBodyUIView)
    weak var videoCoordinator: VideoPlaybackCoordinator?

    private var hasInitialized: Bool = false
    private var cancellables = Set<AnyCancellable>()
    private var interfaceStyleTraitRegistration: UITraitChangeRegistration?

    // Track whether layout needs recalculation
    private var needsFrameRecalculation: Bool = false
    private var lastLayoutWidth: CGFloat = 0
    /// Height last computed from actual bounds.width — drives intrinsicContentSize
    private var computedGridHeight: CGFloat = 0
    private let playbackContinueVisibilityThreshold = FeedPlaybackTuning.videoContinueVisibilityRatio

    var isGridVisible: Bool = false {
        didSet {
            guard isGridVisible != oldValue else { return }
            if isGridVisible {
                handleBecameVisible()
            } else {
                handleBecameInvisible()
                cellViews.forEach { $0.setVisible(false) }
            }
        }
    }

    // MARK: - Init

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        layer.cornerRadius = 8
        layer.borderWidth = 1 / UIScreen.main.scale
        applyBorderColor()
        interfaceStyleTraitRegistration = registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: MediaGridUIView, _) in
            view.applyBorderColor()
        }
    }

    /// A step darker than `XTheme.border` in light mode. In dark mode "darker" would sink the
    /// border into the background, so it goes slightly lighter instead — same intent: a bit more
    /// pronounced than the standard theme border.
    private static let gridBorderColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.259, green: 0.278, blue: 0.294, alpha: 1.0)
            : UIColor(red: 0.690, green: 0.729, blue: 0.753, alpha: 1.0)
    }

    private func applyBorderColor() {
        layer.borderColor = Self.gridBorderColor.cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Configure

    func configure(
        tweet: Tweet,
        attachments: [MimeiFileType],
        isEmbedded: Bool,
        cellTweetId: String?,
        shouldLoadVideo: Bool,
        parentViewController: UIViewController
    ) {
        let isSameGrid = currentTweetId == tweet.mid &&
            self.attachments.elementsEqual(attachments) { current, updated in
                current.mid == updated.mid &&
                    current.type.rawValue == updated.type.rawValue &&
                    current.size == updated.size &&
                    current.fileName == updated.fileName &&
                    current.timestamp == updated.timestamp &&
                    current.aspectRatio == updated.aspectRatio &&
                    current.url == updated.url
            }
        if isSameGrid {
            self.isEmbedded = isEmbedded
            self.cellTweetId = cellTweetId
            self.shouldLoadVideo = shouldLoadVideo
            self.parentViewController = parentViewController
            let displayCount = min(cellViews.count, attachments.count, 4)
            for i in 0..<displayCount {
                let cellView = cellViews[i]
                cellView.videoCoordinator = videoCoordinator
                cellView.configure(
                    parentTweet: tweet,
                    attachmentIndex: originalAttachmentIndex(i),
                    aspectRatio: cellView.bounds.height > 0 ? Float(cellView.bounds.width / cellView.bounds.height) : 1.0,
                    shouldAcquirePlayer: shouldLoadVideo,
                    isEmbedded: isEmbedded,
                    cellTweetId: cellTweetId,
                    isSingleMedia: attachments.count == 1,
                    parentViewController: parentViewController
                )
            }
            return
        }
        // After an edit, a cell whose media is still displayed is kept, so a playing video
        // carries on instead of losing its player and cover.
        let isSameRow = currentTweetId == tweet.mid
            && self.cellTweetId == cellTweetId
            && self.isEmbedded == isEmbedded
        let previousAttachments = isSameRow ? self.attachments : []
        currentTweetId = tweet.mid
        self.parentTweet = tweet
        self.attachments = attachments
        self.originalAttachmentIndices = attachments.enumerated().map { displayIndex, attachment in
            tweet.attachments?.firstIndex(where: { $0.mid == attachment.mid }) ?? displayIndex
        }
        self.isEmbedded = isEmbedded
        self.cellTweetId = cellTweetId
        self.shouldLoadVideo = shouldLoadVideo
        self.parentViewController = parentViewController
        hasInitialized = false
        seedIntrinsicHeightIfNeeded(for: attachments, isEmbedded: isEmbedded)

        guard !attachments.isEmpty else { return }

        // Reuse cells (max 4 shown) - frames will be set in layoutSubviews()
        let displayCount = min(attachments.count, 4)
        prepareReusableCells(displayCount: displayCount, previousAttachments: previousAttachments)

        for i in 0..<displayCount {
            let cellView = cellViews[i]
            cellView.videoCoordinator = videoCoordinator
            // Aspect ratio will be updated in layoutSubviews with correct dimensions
            cellView.configure(
                parentTweet: tweet,
                attachmentIndex: originalAttachmentIndex(i),
                aspectRatio: 1.0,  // Placeholder, will be updated in layoutSubviews
                shouldAcquirePlayer: shouldLoadVideo,
                isEmbedded: isEmbedded,
                cellTweetId: cellTweetId,
                isSingleMedia: attachments.count == 1,
                parentViewController: parentViewController
            )

        }

        if attachments.count > 4 {
            addMoreOverlay(count: attachments.count - 4, frame: .zero)
        }

        // Mark that we need to calculate frames in layoutSubviews
        needsFrameRecalculation = true
        setNeedsLayout()

    }

    private func originalAttachmentIndex(_ displayIndex: Int) -> Int {
        guard originalAttachmentIndices.indices.contains(displayIndex) else { return displayIndex }
        return originalAttachmentIndices[displayIndex]
    }

    override func layoutSubviews() {
        super.layoutSubviews()

        // Only recalculate if width changed or if we haven't laid out yet
        guard bounds.width > 0 &&
              (needsFrameRecalculation || bounds.width != lastLayoutWidth) else {
            return
        }

        lastLayoutWidth = bounds.width
        needsFrameRecalculation = false

        // Calculate frames using actual container width
        guard let parentTweet,
              !attachments.isEmpty,
              !cellViews.isEmpty else { return }

        let gridWidth = bounds.width
        let gridHeight = calculatedGridHeight(forWidth: gridWidth)

        // Notify Auto Layout of the new height so the parent container self-sizes correctly.
        // This is the UIKit equivalent of Compose's fillMaxWidth() — no hardcoded offsets needed.
        if abs(gridHeight - computedGridHeight) > 1.0 {
            computedGridHeight = gridHeight
            invalidateIntrinsicContentSize()
        }

        let frames = calculateCellFrames(
            attachments: attachments,
            gridWidth: gridWidth,
            gridHeight: gridHeight
        )

        // Update cell frames and aspect ratios
        let displayCount = min(cellViews.count, frames.count, attachments.count, 4)
        for i in 0..<displayCount {
            let cellView = cellViews[i]
            cellView.frame = frames[i]

            // Update aspect ratio based on actual frame
            let cellAspectRatio = Float(frames[i].width / max(1, frames[i].height))
            if let parentVC = parentViewController {
                cellView.configure(
                    parentTweet: parentTweet,
                    attachmentIndex: originalAttachmentIndex(i),
                    aspectRatio: cellAspectRatio,
                    shouldAcquirePlayer: shouldLoadVideo,
                    isEmbedded: isEmbedded,
                    cellTweetId: cellTweetId,
                    isSingleMedia: attachments.count == 1,
                    parentViewController: parentVC
                )
            }
        }

        // Update "+N more" overlay position if present
        if attachments.count > 4, frames.count >= 4 {
            moreLabelOverlay?.frame = frames[3]
            moreLabel?.frame = moreLabelOverlay?.bounds ?? .zero
        }
    }

    // MARK: - Intrinsic Size

    /// Reports the grid height computed from the actual bounds.width in layoutSubviews.
    /// The parent container (mediaContainerView in TweetBodyUIView) has no explicit height
    /// constraint — it sizes itself from this intrinsic height, just like Android Compose's
    /// fillMaxWidth() / BoxWithConstraints pattern.
    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric,
               height: computedGridHeight > 0 ? computedGridHeight : UIView.noIntrinsicMetric)
    }

    override func systemLayoutSizeFitting(
        _ targetSize: CGSize,
        withHorizontalFittingPriority horizontalFittingPriority: UILayoutPriority,
        verticalFittingPriority: UILayoutPriority
    ) -> CGSize {
        guard !attachments.isEmpty else {
            return super.systemLayoutSizeFitting(
                targetSize,
                withHorizontalFittingPriority: horizontalFittingPriority,
                verticalFittingPriority: verticalFittingPriority
            )
        }

        let fittingWidth: CGFloat
        if targetSize.width.isFinite, targetSize.width > 0 {
            fittingWidth = targetSize.width
        } else if bounds.width > 0 {
            fittingWidth = bounds.width
        } else {
            fittingWidth = estimatedGridWidth(isEmbedded: isEmbedded)
        }

        let fittingHeight = calculatedGridHeight(forWidth: fittingWidth)
        if computedGridHeight <= 0 || abs(fittingHeight - computedGridHeight) > 0.5 {
            computedGridHeight = fittingHeight
        }

        return CGSize(width: fittingWidth, height: fittingHeight)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        guard !attachments.isEmpty else { return .zero }
        let fittingWidth = size.width.isFinite && size.width > 0
            ? size.width
            : (bounds.width > 0 ? bounds.width : estimatedGridWidth(isEmbedded: isEmbedded))
        return CGSize(width: fittingWidth, height: calculatedGridHeight(forWidth: fittingWidth))
    }

    private func calculatedGridHeight(forWidth width: CGFloat) -> CGFloat {
        ceil(MediaGridViewModel.calculateHeight(for: attachments, gridWidth: max(10, width)))
    }

    private func seedIntrinsicHeightIfNeeded(for attachments: [MimeiFileType], isEmbedded: Bool) {
        guard !attachments.isEmpty else { return }

        let knownWidth: CGFloat
        if bounds.width > 0 {
            knownWidth = bounds.width
        } else if let containerWidth = superview?.bounds.width, containerWidth > 0 {
            knownWidth = max(10, containerWidth - Self.containerTrailingInset)
        } else {
            knownWidth = 0
        }
        let estimatedWidth = knownWidth > 0 ? knownWidth : estimatedGridWidth(isEmbedded: isEmbedded)
        let estimatedHeight = calculatedGridHeight(forWidth: estimatedWidth)
        guard estimatedHeight > 0, abs(estimatedHeight - computedGridHeight) > 1.0 else { return }

        computedGridHeight = estimatedHeight
        invalidateIntrinsicContentSize()
    }

    private func estimatedGridWidth(isEmbedded: Bool) -> CGFloat {
        MediaGridViewModel.defaultGridWidth(
            isEmbedded: isEmbedded,
            cellHorizontalPadding: cellHorizontalPadding
        )
    }

    // MARK: - Frame Calculations

    /// Calculate frames for each cell, matching SwiftUI MediaGridView layout exactly
    private func calculateCellFrames(
        attachments: [MimeiFileType],
        gridWidth: CGFloat,
        gridHeight: CGFloat
    ) -> [CGRect] {
        let spacing: CGFloat = 1

        switch attachments.count {
        case 1:
            return [CGRect(x: 0, y: 0, width: gridWidth, height: gridHeight)]

        case 2:
            return calculateTwoCellFrames(
                attachments: attachments,
                gridWidth: gridWidth,
                gridHeight: gridHeight,
                spacing: spacing
            )

        case 3:
            return calculateThreeCellFrames(
                attachments: attachments,
                gridWidth: gridWidth,
                gridHeight: gridHeight,
                spacing: spacing
            )

        default: // 4+
            return calculateFourCellFrames(
                gridWidth: gridWidth,
                gridHeight: gridHeight,
                spacing: spacing
            )
        }
    }

    private func calculateTwoCellFrames(
        attachments: [MimeiFileType],
        gridWidth: CGFloat,
        gridHeight: CGFloat,
        spacing: CGFloat
    ) -> [CGRect] {
        let ar0 = MediaGridViewModel.getAspectRatio(for: attachments[0])
        let ar1 = MediaGridViewModel.getAspectRatio(for: attachments[1])
        let isLandscape0 = ar0 > 1
        let isLandscape1 = ar1 > 1

        if isLandscape0 && isLandscape1 {
            // Both landscape: vertical stack, equal height
            let height = (gridHeight - spacing) / 2
            return [
                CGRect(x: 0, y: 0, width: gridWidth, height: height),
                CGRect(x: 0, y: height + spacing, width: gridWidth, height: height)
            ]
        } else {
            // Side-by-side, equal width
            let width = (gridWidth - spacing) / 2
            return [
                CGRect(x: 0, y: 0, width: width, height: gridHeight),
                CGRect(x: width + spacing, y: 0, width: width, height: gridHeight)
            ]
        }
    }

    private func calculateThreeCellFrames(
        attachments: [MimeiFileType],
        gridWidth: CGFloat,
        gridHeight: CGFloat,
        spacing: CGFloat
    ) -> [CGRect] {
        let ar0 = MediaGridViewModel.getAspectRatio(for: attachments[0])
        let ar1 = MediaGridViewModel.getAspectRatio(for: attachments[1])
        let ar2 = MediaGridViewModel.getAspectRatio(for: attachments[2])
        let allPortrait = ar0 < 1 && ar1 < 1 && ar2 < 1
        let allLandscape = ar0 > 1 && ar1 > 1 && ar2 > 1

        if allPortrait {
            // Hero left (golden ratio), two stacked right
            let heroWidth = gridWidth * 0.618 - 1
            let sideWidth = gridWidth - heroWidth - spacing

            let idealHeight1 = sideWidth / CGFloat(ar1)
            let idealHeight2 = sideWidth / CGFloat(ar2)
            let totalIdealHeight = idealHeight1 + idealHeight2
            let height1 = (gridHeight - spacing) * (idealHeight1 / totalIdealHeight)
            let height2 = (gridHeight - spacing) * (idealHeight2 / totalIdealHeight)

            return [
                CGRect(x: 0, y: 0, width: heroWidth, height: gridHeight),
                CGRect(x: heroWidth + spacing, y: 0, width: sideWidth, height: height1),
                CGRect(x: heroWidth + spacing, y: height1 + spacing, width: sideWidth, height: height2)
            ]
        } else if allLandscape {
            // Hero top (golden ratio), two side-by-side bottom
            let heroHeight = gridHeight * 0.618 - 1
            let bottomHeight = gridHeight - heroHeight - spacing

            let idealWidth1 = bottomHeight * CGFloat(ar1)
            let idealWidth2 = bottomHeight * CGFloat(ar2)
            let totalIdealWidth = idealWidth1 + idealWidth2
            let width1 = (gridWidth - spacing) * (idealWidth1 / totalIdealWidth)
            let width2 = (gridWidth - spacing) * (idealWidth2 / totalIdealWidth)

            return [
                CGRect(x: 0, y: 0, width: gridWidth, height: heroHeight),
                CGRect(x: 0, y: heroHeight + spacing, width: width1, height: bottomHeight),
                CGRect(x: width1 + spacing, y: heroHeight + spacing, width: width2, height: bottomHeight)
            ]
        } else if ar0 < 1 {
            // Mixed: first is portrait (hero on left)
            let idealWidth0 = gridHeight * CGFloat(ar0)
            let idealWidth1 = gridHeight * CGFloat(ar1)
            let idealWidth2 = gridHeight * CGFloat(ar2)
            let rightIdealWidth = max(idealWidth1, idealWidth2)
            let totalIdealWidth = idealWidth0 + rightIdealWidth
            let proportionalLeftWidth = (gridWidth - spacing) * (idealWidth0 / totalIdealWidth)
            let minLeftWidthGoldenRatio = gridWidth * 0.618 - 1
            let leftWidth = max(proportionalLeftWidth, minLeftWidthGoldenRatio)
            let rightWidth = gridWidth - leftWidth - spacing

            let idealHeight1 = rightWidth / CGFloat(ar1)
            let idealHeight2 = rightWidth / CGFloat(ar2)
            let totalIdealHeight = idealHeight1 + idealHeight2
            let height1 = (gridHeight - spacing) * (idealHeight1 / totalIdealHeight)
            let height2 = (gridHeight - spacing) * (idealHeight2 / totalIdealHeight)

            return [
                CGRect(x: 0, y: 0, width: leftWidth, height: gridHeight),
                CGRect(x: leftWidth + spacing, y: 0, width: rightWidth, height: height1),
                CGRect(x: leftWidth + spacing, y: height1 + spacing, width: rightWidth, height: height2)
            ]
        } else {
            // Mixed: first is landscape (hero on top)
            let idealHeight0 = gridWidth / CGFloat(ar0)
            let idealHeight1 = gridWidth / CGFloat(ar1)
            let idealHeight2 = gridWidth / CGFloat(ar2)
            let bottomIdealHeight = max(idealHeight1, idealHeight2)
            let totalIdealHeight = idealHeight0 + bottomIdealHeight
            let proportionalTopHeight = (gridHeight - spacing) * (idealHeight0 / totalIdealHeight)
            let minTopHeightGoldenRatio = gridHeight * 0.618 - 1
            let topHeight = max(proportionalTopHeight, minTopHeightGoldenRatio)
            let bottomHeight = gridHeight - topHeight - spacing

            let idealWidth1 = bottomHeight * CGFloat(ar1)
            let idealWidth2 = bottomHeight * CGFloat(ar2)
            let totalIdealWidth = idealWidth1 + idealWidth2
            let width1 = (gridWidth - spacing) * (idealWidth1 / totalIdealWidth)
            let width2 = (gridWidth - spacing) * (idealWidth2 / totalIdealWidth)

            return [
                CGRect(x: 0, y: 0, width: gridWidth, height: topHeight),
                CGRect(x: 0, y: topHeight + spacing, width: width1, height: bottomHeight),
                CGRect(x: width1 + spacing, y: topHeight + spacing, width: width2, height: bottomHeight)
            ]
        }
    }

    private func calculateFourCellFrames(
        gridWidth: CGFloat,
        gridHeight: CGFloat,
        spacing: CGFloat
    ) -> [CGRect] {
        let cellW = (gridWidth - spacing) / 2
        let cellH = (gridHeight - spacing) / 2

        return [
            CGRect(x: 0, y: 0, width: cellW, height: cellH),
            CGRect(x: cellW + spacing, y: 0, width: cellW, height: cellH),
            CGRect(x: 0, y: cellH + spacing, width: cellW, height: cellH),
            CGRect(x: cellW + spacing, y: cellH + spacing, width: cellW, height: cellH)
        ]
    }

    // MARK: - "+N more" Overlay

    private func addMoreOverlay(count: Int, frame: CGRect) {
        let overlay = UIView(frame: frame)
        overlay.backgroundColor = UIColor.black.withAlphaComponent(0.4)
        overlay.isUserInteractionEnabled = false

        let label = UILabel()
        label.text = String(format: NSLocalizedString("+%d", comment: "Additional media count"), count)
        label.textColor = .white
        label.font = .systemFont(ofSize: 24, weight: .bold)
        label.textAlignment = .center
        label.frame = overlay.bounds
        label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.addSubview(label)

        addSubview(overlay)
        moreLabel = label
        moreLabelOverlay = overlay
    }

    // MARK: - Visibility Management

    private func handleBecameVisible() {
        if hasInitialized { return }
        hasInitialized = true
    }

    /// Marks non-video (image) cells visible so they start loading, for callers with
    /// no scroll-based visibility tracker of their own. The feed drives per-cell
    /// visibility precisely via TweetTableViewController's
    /// mediaVisibilityIdentifiers()/setVisible() on every scroll pass; isGridVisible
    /// alone was never enough to load images — it only flips this grid's own flag,
    /// never MediaCellUIView.isVisible, so images sat blank with no spinner in
    /// SwiftUI-only contexts (e.g. comments) that just set isGridVisible on appear.
    /// Video cells are intentionally skipped: comments drive video visibility
    /// separately via CommentsVideoPlaybackCoordinator, and mixing this in would
    /// double up on that flow.
    func markImageCellsVisibleIfNeeded() {
        guard isGridVisible else { return }
        for cellView in cellViews where !cellView.isVideoAttachment {
            cellView.setVisible(true)
        }
    }

    /// Embedded media lives in the detail table header. Use the table's viewport
    /// and coordinator, just like the main attachments and comment videos.
    func reportEmbeddedVideoVisibility(
        to coordinator: CommentsVideoPlaybackCoordinator,
        outerTweetId: String,
        visibleRect: CGRect,
        coordinateSpace: UIView
    ) -> String? {
        guard isEmbedded, let parentTweet else { return nil }
        _ = mediaVisibilityIdentifiers(visibleRect: visibleRect, coordinateSpace: coordinateSpace)
        // Replace this grid's sample as a group, including attachments removed by an edit.
        coordinator.reportVideoNotVisible(commentId: parentTweet.mid)
        let displayCount = min(cellViews.count, attachments.count, 4)
        var hasVideo = false
        for index in 0..<displayCount where cellViews[index].isVideoAttachment {
            hasVideo = true
            let cellView = cellViews[index]
            let frame = cellView.convert(cellView.bounds, to: coordinateSpace)
            let visibleHeight = max(0, frame.intersection(visibleRect).height)
            let ratio = isGridVisible && frame.height > 0 ? visibleHeight / frame.height : 0
            coordinator.reportVideoVisible(
                commentId: parentTweet.mid,
                outerTweetId: outerTweetId,
                videoMid: attachments[index].mid,
                attachmentIndex: originalAttachmentIndex(index),
                visibilityRatio: ratio,
                yPosition: frame.minY
            )
        }
        return hasVideo ? parentTweet.mid : nil
    }

    private func handleBecameInvisible() {
        guard let parentTweet else { return }
        let hasVideos = attachments.contains { $0.type == .video || $0.type == .hls_video }
        if hasVideos {
            SharedAssetCache.shared.cancelLoadingForOutOfSightTweet(parentTweet.mid)
        }
    }

    // MARK: - Cleanup

    /// Orders `cellViews` to match `attachments`. Cells already showing one of them move to
    /// its new position untouched; the rest are reset, with frames set in layoutSubviews.
    private func prepareReusableCells(displayCount: Int, previousAttachments: [MimeiFileType]) {
        moreLabelOverlay?.removeFromSuperview()
        moreLabelOverlay = nil
        moreLabel = nil

        var showing = Array(zip(previousAttachments, cellViews))
        let keptCells: [MediaCellUIView?] = attachments.prefix(displayCount).map { attachment in
            guard let match = showing.firstIndex(where: {
                $0.0.mid == attachment.mid && $0.0.type == attachment.type
            }) else { return nil }
            return showing.remove(at: match).1
        }

        var resetCells = cellViews.filter { cell in !keptCells.contains { $0 === cell } }
        for cell in resetCells {
            // Releases a removed video's player and visibility marks before the reset.
            cell.setVisible(false)
            cell.prepareForReuse()
            cell.frame = .zero
            cell.isHidden = true
        }

        let displayed = keptCells.map { kept -> MediaCellUIView in
            if let kept { return kept }
            if !resetCells.isEmpty {
                let cell = resetCells.removeFirst()
                cell.isHidden = false
                return cell
            }
            let cell = MediaCellUIView()
            addSubview(cell)
            return cell
        }
        cellViews = displayed + resetCells
    }

    /// Updates per-media visibility.
    /// `loadVisible` uses a near-viewport band so media can start attaching/warming
    /// shortly before it scrolls on screen.
    /// `playable` starts autoplay at 50%; `continuePlayback` keeps the active
    /// primary playing down to 40%, without admitting new candidates below 50%.
    func mediaVisibilityIdentifiers(visibleRect: CGRect, coordinateSpace: UIView) -> (loadVisible: [String], continuePlayback: [String], playable: [String]) {
        var loadVisible: [String] = []
        var continuePlayback: [String] = []
        var playable: [String] = []
        let loadPrewarmMargin = max(240, visibleRect.height * 0.75)
        let loadVisibleRect = visibleRect.insetBy(dx: 0, dy: -loadPrewarmMargin)
        let displayCount = min(cellViews.count, attachments.count, 4)
        for cellView in cellViews.prefix(displayCount) {
            let cellFrame = cellView.convert(cellView.bounds, to: coordinateSpace)
            let intersection = cellFrame.intersection(visibleRect)
            let loadIntersection = cellFrame.intersection(loadVisibleRect)
            let cellArea = cellFrame.width * cellFrame.height
            let visibleArea = max(0, intersection.width) * max(0, intersection.height)
            let loadVisibleArea = max(0, loadIntersection.width) * max(0, loadIntersection.height)
            let ratio = cellArea > 0 ? visibleArea / cellArea : 0

            let isLoadVisible = isGridVisible && loadVisibleArea > 0
            let isActuallyVisible = isGridVisible && visibleArea > 0
            let shouldWarmPlayer = ratio > 0 && ratio >= FeedPlaybackTuning.videoWarmVisibilityRatio
            let isPlayable = ratio >= FeedPlaybackTuning.videoStartVisibilityRatio
            let shouldMarkCellVisible = cellView.isVideoAttachment ? isActuallyVisible : isLoadVisible
            cellView.setVisible(
                shouldMarkCellVisible,
                shouldAcquirePlayer: shouldWarmPlayer && AppDelegate.isVideoInfrastructureReady
            )

            guard cellView.isVideoAttachment,
                  let identifier = cellView.videoIdentifier else { continue }
            if isLoadVisible {
                loadVisible.append(identifier)
            }
            if ratio >= playbackContinueVisibilityThreshold {
                continuePlayback.append(identifier)
            }
            if isPlayable {
                playable.append(identifier)
            }
        }
        return (loadVisible, continuePlayback, playable)
    }

    /// Updates per-media visibility and returns video identifiers eligible for primary playback.
    func onScreenVideoIdentifiers(visibleRect: CGRect, coordinateSpace: UIView) -> [String] {
        mediaVisibilityIdentifiers(visibleRect: visibleRect, coordinateSpace: coordinateSpace).playable
    }

    func refreshVideoLayersAfterForeground() {
        for cell in cellViews {
            cell.refreshVideoLayerAfterForeground()
        }
    }

    func prepareMediaForBackground() {
        for cell in cellViews {
            cell.prepareForBackground()
        }
    }

    func prepareForReuse() {
        cancellables.removeAll()
        currentTweetId = nil
        parentTweet = nil
        attachments = []
        originalAttachmentIndices = []
        isGridVisible = false
        hasInitialized = false
        shouldLoadVideo = true
        for cell in cellViews {
            cell.prepareForReuse()
            cell.frame = .zero
            cell.isHidden = true
        }
        moreLabelOverlay?.removeFromSuperview()
        moreLabelOverlay = nil
        moreLabel = nil
        // Reset height so a recycled cell doesn't report a stale intrinsic size
        if computedGridHeight != 0 {
            computedGridHeight = 0
            lastLayoutWidth = 0
            needsFrameRecalculation = false
            invalidateIntrinsicContentSize()
        }
    }
}

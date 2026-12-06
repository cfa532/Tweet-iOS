//
//  CommentsVideoPlaybackCoordinator.swift
//  Tweet
//
//  Coordinates video playback for comments in TweetDetailView
//  Tracks visible comments and autoplays the topmost visible video
//

import Foundation
import SwiftUI
import Combine

/// Tracks video information within a comment
struct CommentVideoInfo: Equatable, Hashable {
    let outerTweetId: String
    let commentId: String
    let videoMid: String
    let attachmentIndex: Int

    var identifier: String {
        "\(outerTweetId)_\(commentId)_\(videoMid)_\(attachmentIndex)"
    }
}

/// Coordinates video playback for comments in TweetDetailView
/// Only one video plays at a time - the topmost visible video
/// Comment videos only play when the main tweet's video attachment is scrolled out of view
@MainActor
class CommentsVideoPlaybackCoordinator: ObservableObject {

    // MARK: - Published State

    /// Currently playing video identifier
    @Published private(set) var currentlyPlayingVideoId: String?
    private var currentlyPlayingVideoInfo: CommentVideoInfo?

    // MARK: - Video List for Fullscreen Navigation

    /// Ordered list of all video attachments across comments (for fullscreen swipe-between-videos)
    private(set) var allVideos: [VideoPlaybackInfo] = []
    private var currentOuterTweetId: String?

    // MARK: - Private State

    /// Visible comments with their video info and visibility ratios
    /// Keyed by media instance so multiple embedded attachments can compete independently.
    private var visibleCommentVideos: [String: (info: CommentVideoInfo, ratio: CGFloat, yPosition: CGFloat)] = [:]

    /// Coalesces visibility samples without postponing selection during a drag.
    private nonisolated(unsafe) var visibilityDebounceTimer: Timer?
    private let debounceInterval = FeedPlaybackTuning.videoVisibilityThrottleInterval

    /// New videos can start once half of the media is visible.
    private let startVisibilityRatio = FeedPlaybackTuning.videoStartVisibilityRatio
    /// Stop the current video early as the user scrolls it away, matching feed behavior.
    private let continueVisibilityRatio = FeedPlaybackTuning.videoContinueVisibilityRatio

    /// Track if coordinator is active
    private var isActive: Bool = false

    /// Track if the main tweet's video attachment is visible
    /// When true, comment videos should NOT autoplay
    /// Kept for backward compatibility but unified tracking now uses visibleCommentVideos
    private var isMainTweetVideoVisible: Bool = false

    /// Observes videos finishing so the primary video can be replayed when nothing else can take over.
    private nonisolated(unsafe) var finishObserver: NSObjectProtocol?

    // MARK: - Lifecycle

    init() {
        print("📹 [CommentsVideoCoordinator] Initialized")
    }

    deinit {
        visibilityDebounceTimer?.invalidate()
        if let finishObserver {
            NotificationCenter.default.removeObserver(finishObserver)
        }
        print("📹 [CommentsVideoCoordinator] Deinitialized")
    }

    // MARK: - Public API

    /// Activate the coordinator (call when TweetDetailView appears)
    /// - Parameter hasMainVideo: Whether the main tweet has a video attachment (unused — kept for call-site compat)
    func activate(hasMainVideo: Bool = false) {
        isActive = true
        isMainTweetVideoVisible = false

        if finishObserver == nil {
            finishObserver = NotificationCenter.default.addObserver(
                forName: .videoDidFinishPlaying, object: nil, queue: .main
            ) { [weak self] notification in
                let videoMid = notification.userInfo?["videoMid"] as? String
                let videoIdentifier = notification.userInfo?["videoIdentifier"] as? String
                Task { @MainActor [weak self] in
                    self?.handlePrimaryVideoFinished(videoMid: videoMid, videoIdentifier: videoIdentifier)
                }
            }
        }
        print("📹 [CommentsVideoCoordinator] Activated")
    }

    /// Deactivate the coordinator (call when TweetDetailView disappears)
    func deactivate() {
        isActive = false
        // Don't send pause notification - comment videos will naturally stop when their views disappear
        // This avoids any potential interference with feed videos when returning to the tweet list
        currentlyPlayingVideoId = nil
        currentlyPlayingVideoInfo = nil
        visibleCommentVideos.removeAll()
        allVideos.removeAll()
        currentOuterTweetId = nil
        isMainTweetVideoVisible = false
        visibilityDebounceTimer?.invalidate()
        visibilityDebounceTimer = nil
        if let finishObserver {
            NotificationCenter.default.removeObserver(finishObserver)
        }
        finishObserver = nil
        print("📹 [CommentsVideoCoordinator] Deactivated")
    }

    /// Build the ordered video list from all comments (for fullscreen navigation)
    /// Call whenever the comments array changes (initial load, pagination, new comment)
    func buildVideoList(from comments: [Tweet], outerTweetId: String) {
        currentOuterTweetId = outerTweetId
        var videos: [VideoPlaybackInfo] = []
        for comment in comments {
            guard let attachments = comment.attachments else { continue }
            for (index, attachment) in attachments.enumerated() {
                if attachment.type == .video || attachment.type == .hls_video {
                    videos.append(VideoPlaybackInfo(
                        outerTweetId: outerTweetId,
                        cellTweetId: comment.mid,
                        mediaTweetId: comment.mid,
                        videoMid: attachment.mid,
                        attachmentIndex: index
                    ))
                }
            }
        }
        allVideos = videos
    }

    /// Returns the ordered video list for fullscreen navigation
    func getVideoListForFullscreen() -> [VideoPlaybackInfo] {
        return allVideos
    }

    /// Re-emit playback intent after foreground recovery. The player manager may
    /// have dropped a broken AVPlayer while this coordinator still remembers the
    /// same visible video as "current".
    func refreshVisiblePlaybackAfterForeground(reason: String) {
        guard isActive else { return }
        print("📹 [CommentsVideoCoordinator] Foreground visibility refresh: \(reason)")
        currentlyPlayingVideoId = nil
        currentlyPlayingVideoInfo = nil
        processVisibilityUpdate()
    }

    /// Report that a comment video has become visible
    /// - Parameters:
    ///   - commentId: The comment's ID
    ///   - videoMid: The video attachment's mid
    ///   - attachmentIndex: Index of the video attachment
    ///   - visibilityRatio: How much of the video is visible (0.0 - 1.0)
    ///   - yPosition: The Y position of the video in the scroll coordinate space
    func reportVideoVisible(
        commentId: String,
        outerTweetId: String? = nil,
        videoMid: String,
        attachmentIndex: Int,
        visibilityRatio: CGFloat,
        yPosition: CGFloat
    ) {
        guard isActive else { return }

        let info = CommentVideoInfo(
            outerTweetId: outerTweetId ?? currentOuterTweetId ?? commentId,
            commentId: commentId,
            videoMid: videoMid,
            attachmentIndex: attachmentIndex
        )

        visibleCommentVideos[info.identifier] = (info: info, ratio: visibilityRatio, yPosition: yPosition)

        // UIKit releases an offscreen embedded player immediately. End its selection
        // in the same sample so returning before the next selection tick can restart it.
        if visibilityRatio == 0, currentlyPlayingVideoInfo == info {
            stopCurrentVideo()
        }

        scheduleVisibilityUpdate()
    }

    /// Report that a comment video is no longer visible
    func reportVideoNotVisible(commentId: String) {
        guard isActive else { return }

        visibleCommentVideos = visibleCommentVideos.filter { $0.value.info.commentId != commentId }

        scheduleVisibilityUpdate()
    }

    /// Report the visibility of the main tweet's video attachment
    /// When the main tweet video is visible, comment videos should NOT autoplay
    /// - Parameter isVisible: Whether the main tweet video is visible on screen
    /// Deprecated: use reportAttachmentVideoVisible/NotVisible instead for unified tracking
    func reportMainTweetVideoVisibility(isVisible: Bool) {
        guard isActive else { return }

        let wasVisible = isMainTweetVideoVisible
        isMainTweetVideoVisible = isVisible

        if wasVisible && !isVisible {
            print("📹 [CommentsVideoCoordinator] Main tweet video scrolled out - enabling comment autoplay")
            scheduleVisibilityUpdate()
        } else if !wasVisible && isVisible {
            print("📹 [CommentsVideoCoordinator] Main tweet video visible - pausing comment videos")
            stopCurrentVideo()
        }
    }

    /// Report that a main tweet attachment video became visible (unified tracking)
    func reportAttachmentVideoVisible(
        attachmentIndex: Int,
        videoMid: String,
        visibilityRatio: CGFloat,
        yPosition: CGFloat
    ) {
        guard isActive else { return }
        // Synthetic comment id keeps main attachment videos in the same visibility map
        // as comment videos while the outer tweet id remains part of the identifier.
        let syntheticId = "att\(attachmentIndex)"
        let info = CommentVideoInfo(
            outerTweetId: currentOuterTweetId ?? syntheticId,
            commentId: syntheticId,
            videoMid: videoMid,
            attachmentIndex: attachmentIndex
        )
        visibleCommentVideos[info.identifier] = (info: info, ratio: visibilityRatio, yPosition: yPosition)
        scheduleVisibilityUpdate()
    }

    /// Report that a main tweet attachment video is no longer visible
    func reportAttachmentVideoNotVisible(attachmentIndex: Int) {
        guard isActive else { return }
        visibleCommentVideos = visibleCommentVideos.filter { $0.value.info.commentId != "att\(attachmentIndex)" }
        scheduleVisibilityUpdate()
    }

    // MARK: - Private Methods

    private func scheduleVisibilityUpdate() {
        guard visibilityDebounceTimer == nil else { return }
        let timer = Timer(timeInterval: debounceInterval, repeats: false) { [weak self] _ in
            // This timer is installed only on the main run loop, including tracking mode.
            MainActor.assumeIsolated {
                self?.visibilityDebounceTimer = nil
                self?.processVisibilityUpdate()
            }
        }
        visibilityDebounceTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func processVisibilityUpdate() {
        guard isActive else { return }

        if let currentInfo = currentlyPlayingVideoInfo,
           let currentEntry = visibleCommentVideos[currentInfo.identifier],
           currentEntry.info == currentInfo,
           currentEntry.ratio >= continueVisibilityRatio {
            return
        }

        // Find the topmost stable video. Attachment videos and comment videos compete
        // on equal footing, but a new video must be more visible than a continuing one.
        let eligibleVideos = visibleCommentVideos.values
            .filter { $0.ratio >= startVisibilityRatio }
            .sorted { $0.yPosition < $1.yPosition } // Sort by Y position (topmost first)

        guard let topVideo = eligibleVideos.first else {
            // No eligible videos visible - stop current playback
            stopCurrentVideo()
            return
        }

        let videoId = topVideo.info.identifier

        // If the same video is already playing, do nothing
        if currentlyPlayingVideoId == videoId {
            return
        }

        // Stop current video and start the new one
        stopCurrentVideo()
        startVideo(topVideo.info)
    }

    private func startVideo(_ videoInfo: CommentVideoInfo) {
        currentlyPlayingVideoId = videoInfo.identifier
        currentlyPlayingVideoInfo = videoInfo

        print("▶️ [CommentsVideoCoordinator] Playing video: \(videoInfo.videoMid) in comment \(videoInfo.commentId)")

        // Send play notification to the specific video
        // Uses the same notification name as VideoPlaybackCoordinator
        // "isPrimary" tells SimpleVideoPlayer to restart from zero if this video already
        // finished playing, instead of a no-op play() call on an ended item.
        NotificationCenter.default.post(
            name: Notification.Name("shouldPlayVideo"),
            object: nil,
            userInfo: [
                "videoMid": videoInfo.videoMid,
                "videoId": videoInfo.identifier,
                "isPrimary": true,
                "source": "commentsCoordinator"
            ]
        )
    }

    /// Called when any video finishes playing (main tweet attachment or comment video).
    /// If no other video is currently eligible to become primary, replay the one that just
    /// finished instead of leaving it frozen on its last frame.
    private func handlePrimaryVideoFinished(videoMid: String?, videoIdentifier: String?) {
        guard isActive, let currentInfo = currentlyPlayingVideoInfo else { return }

        let isCurrentVideo = videoIdentifier == currentInfo.identifier || videoMid == currentInfo.videoMid
        guard isCurrentVideo else { return }

        let hasOtherCandidate = visibleCommentVideos.values.contains {
            $0.ratio >= startVisibilityRatio && $0.info.identifier != currentInfo.identifier
        }
        guard !hasOtherCandidate else { return }

        print("🔁 [CommentsVideoCoordinator] No other candidate to become primary — replaying \(currentInfo.videoMid)")
        startVideo(currentInfo)
    }

    private func stopCurrentVideo() {
        guard let currentVideoInfo = currentlyPlayingVideoInfo else { return }
        let videoMid = currentVideoInfo.videoMid

        print("⏹️ [CommentsVideoCoordinator] Stopping video: \(videoMid)")

        // Send pause notification
        // Uses the same notification name as VideoPlaybackCoordinator
        NotificationCenter.default.post(
            name: Notification.Name("shouldPauseVideo"),
            object: nil,
            userInfo: [
                "videoMid": videoMid,
                "videoId": currentVideoInfo.identifier,
                "source": "commentsCoordinator"
            ]
        )

        currentlyPlayingVideoId = nil
        currentlyPlayingVideoInfo = nil
    }
}

// MARK: - View Modifier for Comment Video Visibility Tracking

/// A view modifier that tracks video visibility within a comment
@available(iOS 16.0, *)
struct CommentVideoVisibilityTracker: ViewModifier {
    let commentId: String
    let outerTweetId: String?
    let videoMid: String
    let attachmentIndex: Int
    let coordinator: CommentsVideoPlaybackCoordinator
    let scrollCoordinateSpace: String

    @State private var isInViewport = false

    func body(content: Content) -> some View {
        content
            .background(
                GeometryReader { geometry in
                    Color.clear
                        .onAppear {
                            updateVisibility(geometry: geometry)
                        }
                        .onChange(of: geometry.frame(in: .named(scrollCoordinateSpace))) { _, _ in
                            updateVisibility(geometry: geometry)
                        }
                }
            )
            .onDisappear {
                coordinator.reportVideoNotVisible(commentId: commentId)
            }
    }

    private func updateVisibility(geometry: GeometryProxy) {
        let frame = geometry.frame(in: .named(scrollCoordinateSpace))
        let screenBounds = UIScreen.main.bounds

        // Calculate how much of the video is visible
        let visibleTop = max(frame.minY, 0)
        let visibleBottom = min(frame.maxY, screenBounds.height)
        let visibleHeight = max(0, visibleBottom - visibleTop)
        let totalHeight = frame.height

        let visibilityRatio = totalHeight > 0 ? visibleHeight / totalHeight : 0

        if visibilityRatio > 0 {
            coordinator.reportVideoVisible(
                commentId: commentId,
                outerTweetId: outerTweetId,
                videoMid: videoMid,
                attachmentIndex: attachmentIndex,
                visibilityRatio: visibilityRatio,
                yPosition: frame.minY
            )
        } else {
            coordinator.reportVideoNotVisible(commentId: commentId)
        }
    }
}

@available(iOS 16.0, *)
extension View {
    /// Track video visibility for comments video playback coordination
    func trackCommentVideoVisibility(
        commentId: String,
        outerTweetId: String? = nil,
        videoMid: String,
        attachmentIndex: Int,
        coordinator: CommentsVideoPlaybackCoordinator,
        scrollCoordinateSpace: String
    ) -> some View {
        self.modifier(CommentVideoVisibilityTracker(
            commentId: commentId,
            outerTweetId: outerTweetId,
            videoMid: videoMid,
            attachmentIndex: attachmentIndex,
            coordinator: coordinator,
            scrollCoordinateSpace: scrollCoordinateSpace
        ))
    }

    /// Track video visibility for main tweet attachment video playback coordination
    func trackAttachmentVideoVisibility(
        attachmentIndex: Int,
        videoMid: String,
        coordinator: CommentsVideoPlaybackCoordinator,
        scrollCoordinateSpace: String
    ) -> some View {
        self.modifier(AttachmentVideoVisibilityTracker(
            attachmentIndex: attachmentIndex,
            videoMid: videoMid,
            coordinator: coordinator,
            scrollCoordinateSpace: scrollCoordinateSpace
        ))
    }
}

// MARK: - View Modifier for Attachment Video Visibility Tracking

/// Tracks visibility of a main tweet attachment video in TweetDetailView's scroll space
@available(iOS 16.0, *)
struct AttachmentVideoVisibilityTracker: ViewModifier {
    let attachmentIndex: Int
    let videoMid: String
    let coordinator: CommentsVideoPlaybackCoordinator
    let scrollCoordinateSpace: String

    func body(content: Content) -> some View {
        content
            .background(
                GeometryReader { geometry in
                    Color.clear
                        .onAppear {
                            updateVisibility(geometry: geometry)
                        }
                        .onChange(of: geometry.frame(in: .named(scrollCoordinateSpace))) { _, _ in
                            updateVisibility(geometry: geometry)
                        }
                }
            )
            .onDisappear {
                coordinator.reportAttachmentVideoNotVisible(attachmentIndex: attachmentIndex)
                print("📹 [AttachmentTracker] Disappeared: idx=\(attachmentIndex)")
            }
    }

    private func updateVisibility(geometry: GeometryProxy) {
        let frame = geometry.frame(in: .named(scrollCoordinateSpace))
        let screenHeight = UIScreen.main.bounds.height
        let visibleTop = max(frame.minY, 0)
        let visibleBottom = min(frame.maxY, screenHeight)
        let visibleHeight = max(0, visibleBottom - visibleTop)
        let ratio = frame.height > 0 ? visibleHeight / frame.height : 0

        if ratio > 0 {
            coordinator.reportAttachmentVideoVisible(
                attachmentIndex: attachmentIndex,
                videoMid: videoMid,
                visibilityRatio: ratio,
                yPosition: frame.minY
            )
        } else {
            coordinator.reportAttachmentVideoNotVisible(attachmentIndex: attachmentIndex)
        }
    }
}

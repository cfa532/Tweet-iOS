//
//  Constants.swift
//  Tweet
//
//  Created by Tomás Hongo on 2025/7/3.
//
import Foundation
import CoreGraphics

enum Constants {
    static let GUEST_ID = "000000000000000000000000000"
    static let MAX_TWEET_SIZE = 28000
    static let MIMEI_ID_LENGTH = 27
    static let USER_BATCH_SIZE = 20
    static let USER_VISIBLE_BATCH_SIZE = 6
    
    // Localhost Configuration
    static let LOCAL_HOST = "http://127.0.0.1"
    
    // Cache Configuration - RESTORED to original limits for better performance
    static let MAX_ASSET_CACHE_SIZE = 40
    static let MAX_PLAYER_CACHE_SIZE = 8 // number of players to cache (players released on background)
    static let MAX_CONCURRENT_PLAYER_CREATIONS = 2 // Conservative: 1 slot reserved for visible content, preloads only when idle
    static let CACHE_EXPIRATION_SECONDS: TimeInterval = 300 // 5 minutes - reasonable balance of memory vs performance
    
    // File Upload Limits
    static let MAX_FILE_SIZE = 512 * 1024 * 1024 // 512MB in bytes - applies to all file types
    
    // Video Processing Thresholds
    static let PROGRESSIVE_VIDEO_THRESHOLD_BYTES: Int64 = 50 * 1024 * 1024  // 50MB
    
    // Image Loading Timeout
    static let IMAGE_LOAD_TIMEOUT: TimeInterval = 15.0  // 15 seconds for all image loading requests
}

enum FeedPlaybackTuning {
    // Directional preloading
    static let directionalVideoPreloadCount = 1
    /// Cover-image-only preloads (AVAssetImageGenerator) beyond the player-preloaded video.
    static let directionalVideoCoverPreloadCount = 3
    /// Rows ahead whose disk-cached images are promoted to memory while the list moves.
    static let directionalImagePreloadRowCount = 2
    static let maxDirectionalImagePreloadsInFlight = 4
    /// Idle media window, nearest rows first in the last scroll direction, then opposite it.
    static let idleDirectionalMediaPreloadRowCount = 10
    static let idleOppositeMediaPreloadRowCount = 2
    /// Idle preload downloads at most this many media files at a time.
    static let idleMediaPreloadConcurrency = 2
    /// Seconds of each off-screen video the idle preload caches on disk (no player).
    static let idleVideoPrefetchSeconds: Double = 4
    /// Fullscreen: once the playing video has this many seconds left, this many seconds
    /// of the next video are cached on disk (no player).
    static let fullscreenNextVideoPrefetchSeconds: Double = 10
    static let directionalVideoPreloadRefreshInterval: CFTimeInterval = 0.35

    // Scroll visibility
    static let videoVisibilityThrottleInterval: TimeInterval = 0.15
    static let tweetVisibleRatio: CGFloat = 0.50

    // Video playback visibility
    /// Any positively-visible video acquires a player (was 0.50). Overload is bounded by
    /// MAX_PLAYER_CACHE_SIZE (8, LRU-evicts oldest non-visible/non-primary) and
    /// MAX_CONCURRENT_PLAYER_CREATIONS (2). Autoplay still requires videoStartVisibilityRatio.
    static let videoWarmVisibilityRatio: CGFloat = 0
    static let videoStartVisibilityRatio: CGFloat = 0.50
    /// Hysteresis: a new video needs 50% visibility, while the active video can
    /// continue down to 40% so small movements around the start boundary do not restart it.
    static let videoContinueVisibilityRatio: CGFloat = 0.40

    // Overlay/layout settling
    static let overlayDismissSettleDelay: TimeInterval = 0.35
    static let barAppearanceCompensationTimeout: TimeInterval = 0.15

    /// Above this scroll speed (pt/s), visible video cells defer AVPlayer creation and
    /// AVPlayerLayer attachment until the deceleration slows — player setup on the main
    /// thread mid-fling costs 100–350ms and visibly hitches the scroll. The
    /// coordinator-selected primary (coordinatorWantsToPlay) is exempt, so slow-scroll
    /// autoplay is unaffected. Deferred cells self-recover: the throttled visibility
    /// passes re-enter setVisible → schedulePlayerAcquireIfNeeded as velocity decays.
    /// Feed speed above which AVPlayer creation/attachment is deferred, in pt/s.
    ///
    /// 800 pt/s is 13pt per frame at 60Hz — still very visibly moving, so the gate opened
    /// while a 100–350ms block would still cost 6–24 dropped frames and a large lurch.
    /// The error a deferred-work block puts on screen is velocity × duration, so for a
    /// ~200ms acquisition to stay under ~30pt of displacement the feed has to be under
    /// roughly 150 pt/s. Below this the list is coasting to a stop, which is also when the
    /// user has settled on the video they want playing.
    static let playerAcquireMaxScrollVelocity: CGFloat = 150
}

enum UserContentType: String {
    case FAVORITES = "favorite_list"     // get favorite tweet list of an user
    case BOOKMARKS = "bookmark_list"     // get bookmarks
    case COMMENTS = "comment_list"       // comments made by an user
    case FOLLOWER = "get_followers_sorted"      // follower list of an user
    case FOLLOWING = "get_followings_sorted"    // following list
    case BLACK_LIST = "get_black_list"          // blocked user list
}

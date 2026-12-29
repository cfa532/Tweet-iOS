import SwiftUI
import BackgroundTasks
import MetricKit

@MainActor
class AppState: ObservableObject {
    @Published var isInitialized = false
    @Published var error: Error?
    @Published var isLoading = true  // Add loading state
    @Published var canShowCachedContent = false  // Allow showing cached content immediately
    private var appEntryRetryObserver: NSObjectProtocol?

    /// The startup entry lookup is otherwise tried once. On the first launch on an
    /// iPhone that asks "Allow … to use WLAN & cellular data?", iOS denies every request
    /// until that prompt is answered, so the lookup fails and a guest never gets the
    /// alphaId tweets. Answering the prompt reactivates the app: retry on each
    /// activation until the lookup succeeds. Success posts .appUserReady, which
    /// reloads the feed and opens the alphaId profile.
    private func retryAppEntryOnActivation() {
        guard appEntryRetryObserver == nil else { return }
        appEntryRetryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task {
                    do {
                        try await HproseInstance.shared.initAppEntry()
                    } catch {
                        print("DEBUG: [AppState] initAppEntry retry on activation failed: \(error)")
                        return
                    }
                    self.isInitialized = true
                    self.error = nil
                    if let observer = self.appEntryRetryObserver {
                        NotificationCenter.default.removeObserver(observer)
                        self.appEntryRetryObserver = nil
                    }
                }
            }
        }
    }
    
    func initialize() async {
        // Initialize basic components first (no network calls)
        HproseInstance.shared.preferenceHelper = PreferenceHelper()

        // Cache screen width for background tweet height pre-warming.
        // Formula: screenWidth - 8(leading) - 8(trailing) - 3 - 46(avatar) - 4 = screenWidth - 69.
        // Must track the avatar width used by the feed cell; a stale value here keys every
        // launch-window prewarm to a width the table never queries, so each row pays the full
        // measurement on the scroll frame that first shows it.
        TweetHeightPrewarmer.shared.standardContentWidth = UIScreen.main.bounds.width - 69

        // Must complete before canShowCachedContent so the feed loads with the
        // real appUser (correct cache key, non-guest path, correct pagination).
        await HproseInstance.shared.initializeAppUser()

        // Let SwiftUI paint cached content immediately. Network initialization
        // continues below without holding the launch screen.
        canShowCachedContent = true
        isLoading = false

        // Yield so SwiftUI can process the isLoading=false state change and paint
        // ContentView before initAppEntry starts making @MainActor calls (fetchUser
        // hops back to @MainActor repeatedly and would otherwise delay the first paint).
        await Task.yield()

        // Continue with full network initialization off the first paint path.
        Task.detached(priority: .userInitiated) {
            do {
                try await HproseInstance.shared.initAppEntry()
                await MainActor.run {
                    self.isInitialized = true
                }
                
                // Refresh mute state from preferences after HproseInstance is ready
                await MuteState.shared.refreshFromPreferences()
                
                // Refresh theme state from preferences after HproseInstance is ready
                await ThemeManager.shared.refreshFromPreferences()
                
                // Audio session and video players will be initialized lazily when first needed
                // to avoid blocking app startup
                
                // Cleanup caches after a delay
                Task.detached(priority: .background) {
                    // Wait 30 seconds after app initialization
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    // Clean up image cache
                    ImageCacheManager.shared.cleanupOldCache()
                }
            } catch {
                // Even if initAppEntry fails, mark initialization as complete
                // so the app can still function and fetch users from server
                await MainActor.run {
                    self.error = error
                    // Mark HproseInstance initialization as complete even on failure
                    // This allows user fetches to proceed with resolved IPs
                    HproseInstance.shared.markInitializationComplete()
                    self.retryAppEntryOnActivation()
                }
                print("DEBUG: [AppState] initAppEntry failed but marking initialization complete: \(error)")
            }
            
            // Always start periodic tasks (idempotent inside HproseInstance)
            HproseInstance.shared.startPeriodicBlackListProcessing()
        }
    }
}

@available(iOS 17.0, *)
@main
struct TweetApp: App {
    @StateObject private var appState = AppState()
    @StateObject private var themeManager = ThemeManager.shared
    @StateObject private var orientationManager = OrientationManager.shared
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    init() {
        // Initialize MetricKit
        _ = MetricKitManager.shared
    }
    
    var body: some Scene {
        WindowGroup {
            Group {
                if appState.isLoading {
                    // Show loading view during basic initialization
                    ProgressView(NSLocalizedString("Initializing...", comment: "App initialization progress"))
                        .task {
                            await appState.initialize()
                        }
                } else if appState.canShowCachedContent {
                    // Show content view immediately with cached data
                    ContentView()
                        .environmentObject(themeManager)
                        .environmentObject(orientationManager)
                } else if appState.error != nil {
                    // Show error state if initialization failed
                    VStack {
                        Text(NSLocalizedString("Failed to initialize app", comment: "App initialization error"))
                        if let error = appState.error {
                            Text(error.localizedDescription)
                                .foregroundColor(.red)
                        }
                        Button(NSLocalizedString("Retry", comment: "Retry button")) {
                            Task {
                                await appState.initialize()
                            }
                        }
                    }
                } else {
                    // Fallback loading state
                    ProgressView(NSLocalizedString("Loading...", comment: "App loading progress"))
                }
            }
            #if targetEnvironment(macCatalyst)
            .background(MacWindowConfiguration())
            .buttonStyle(.plain)
            #endif
            .onReceive(NotificationCenter.default.publisher(for: .backgroundUploadFailed)) { notification in
                presentError(notification, fallback: NSLocalizedString("Background upload failed.", comment: "Background upload error"))
            }
            // Tweet and comment publication failures are dismissible toasts in ContentView.
            .onReceive(NotificationCenter.default.publisher(for: .tweetDeleteFailed)) { notification in
                presentError(notification, fallback: NSLocalizedString("Failed to delete tweet.", comment: "Tweet delete error"))
            }
            .onReceive(NotificationCenter.default.publisher(for: .commentDeleteFailed)) { notification in
                presentError(notification, fallback: NSLocalizedString("Failed to delete comment.", comment: "Comment delete error"))
            }
            .onReceive(NotificationCenter.default.publisher(for: .openChatFromNotification)) { notification in
                // Handle chat notification tap
                if let senderId = notification.userInfo?["senderId"] as? String {
                    // Navigate to chat screen with the sender
                    // This will be handled by the navigation system
                    print("[TweetApp] Received notification to open chat with: \(senderId)")
                }
            }
            .onOpenURL { url in
                // SwiftUI's onOpenURL handler - works for both custom schemes and Universal Links
                print("[TweetApp] ✅ SwiftUI onOpenURL received: \(url.absoluteString)")
                print("[TweetApp] URL scheme: \(url.scheme ?? "nil"), host: \(url.host ?? "nil"), path: \(url.path)")
                
                DeeplinkDelivery.shared.deliver(url)
            }
        }
        #if targetEnvironment(macCatalyst)
        .commands { MacAppCommands() }
        #endif
    }

    private func presentError(_ notification: Notification, fallback: String) {
        GlobalErrorAlert.shared.present(notification.userInfo?["error"] as? String ?? fallback)
    }
}

/// Report a failed write (like, bookmark, retweet, pin, privacy, follow, block, profile save).
/// A transient toast vanishes while the user may be looking elsewhere, leaving a change that
/// silently did not happen; this alert stays until the user taps OK.
@MainActor
func reportWriteFailure(_ message: String) {
    GlobalErrorAlert.shared.present(message)
}

/// The one privacy action behind the "…" menus of feed rows and the tweet screen.
/// The server flips its stored value on every request, so a second tap made while the first
/// is still waiting would undo it. Until the reply arrives the menu item is disabled.
@MainActor
enum PrivacyAction {
    private static var updating: Set<MimeiId> = []

    static func menuItem(for tweet: Tweet, onSelect: @escaping () -> Void) -> UIAction {
        if updating.contains(tweet.mid) {
            return UIAction(
                title: NSLocalizedString("Updating...", comment: "Menu item while a privacy change is waiting for the server"),
                image: MenuSymbol.image("hourglass"),
                attributes: .disabled
            ) { _ in }
        }
        let isPrivate = tweet.isPrivate == true
        return UIAction(
            title: isPrivate
                ? NSLocalizedString("Make Public", comment: "Menu item")
                : NSLocalizedString("Make Private", comment: "Menu item"),
            image: MenuSymbol.image(isPrivate ? "globe" : "lock")
        ) { _ in onSelect() }
    }

    static func toggle(_ tweet: Tweet) {
        guard updating.insert(tweet.mid).inserted else { return }
        Task {
            defer { updating.remove(tweet.mid) }
            do {
                tweet.isPrivate = try await HproseInstance.shared.toggleTweetPrivacy(tweetId: tweet.mid)
            } catch {
                print("Privacy toggle failed: \(error)")
                reportWriteFailure(NSLocalizedString("Failed to update privacy setting", comment: "Error message when privacy toggle fails"))
                return
            }
            TweetCacheManager.shared.saveTweet(tweet, userId: tweet.authorId)
            NotificationCenter.default.post(name: .tweetPrivacyChanged, object: nil, userInfo: ["tweetId": tweet.mid])
        }
    }
}

/// The one follow action behind every Follow button (the profile header and user-list rows).
/// Screens keep only their button state; this sets the follow on the server, then updates the
/// signed-in user's followingList and following count, the target's fansList and followers
/// count, and the main feed. A failure is reported in an alert naming the user.
@MainActor
enum FollowAction {
    /// Returns the server's follow state, or nil when the write failed.
    static func setFollowing(_ user: User, to wanted: Bool) async -> Bool? {
        let hproseInstance = HproseInstance.shared
        guard let ret = try? await hproseInstance.toggleFollowing(followingId: user.mid, isFollowing: wanted) else {
            reportWriteFailure(failureMessage(for: user, following: wanted))
            return nil
        }

        let appUser = hproseInstance.appUser
        if ret {
            if appUser.followingList == nil {
                appUser.followingList = []
            }
            if !appUser.followingList!.contains(user.mid) {
                appUser.followingList!.append(user.mid)
            }
            if user.fansList == nil {
                user.fansList = []
            }
            if !user.fansList!.contains(appUser.mid) {
                user.fansList!.append(appUser.mid)
            }
            user.followersCount = (user.followersCount ?? 0) + 1
            appUser.followingCount = (appUser.followingCount ?? 0) + 1
            Task {
                await FollowingsTweetViewModel.shared.addTweetsFromNewlyFollowedUser(user)
            }
        } else {
            appUser.followingList?.removeAll { $0 == user.mid }
            user.fansList?.removeAll { $0 == appUser.mid }
            user.followersCount = max(0, (user.followersCount ?? 0) - 1)
            appUser.followingCount = max(0, (appUser.followingCount ?? 0) - 1)
            FollowingsTweetViewModel.shared.removeTweetsFromUser(user.mid)
        }
        return ret
    }

    /// Names the user: name, then username, then id.
    private static func failureMessage(for user: User, following: Bool) -> String {
        let key = following
            ? "Could not follow %@. Please try again."
            : "Could not unfollow %@. Please try again."
        return String(
            format: NSLocalizedString(key, comment: "Follow action error"),
            user.name ?? user.username ?? user.mid
        )
    }
}

/// App-wide error alert, one at a time, oldest first.
///
/// Presented with UIKit on the top-most view controller rather than with a SwiftUI `.alert`
/// on the root view: a root alert cannot appear while a sheet or full-screen cover is up
/// (Edit Profile, the media browser), so a failure reported from there would be lost.
@MainActor
final class GlobalErrorAlert {
    static let shared = GlobalErrorAlert()
    private var queue: [String] = []
    private var isShowing = false

    func present(_ message: String) {
        queue.append(message)
        showNextIfIdle()
    }

    private func showNextIfIdle() {
        guard !isShowing, !queue.isEmpty,
              var top = UIApplication.shared.topMostViewController else { return }
        // A sheet on its way out cannot present; use the screen it is returning to.
        while top.isBeingDismissed, let presenting = top.presentingViewController {
            top = presenting
        }
        let alert = UIAlertController(
            title: NSLocalizedString("Error", comment: "Error alert title"),
            message: queue.removeFirst(),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: NSLocalizedString("OK", comment: "OK button"), style: .default) { [weak self] _ in
            self?.isShowing = false
            self?.showNextIfIdle()
        })
        isShowing = true
        top.present(alert, animated: true)
    }
}

#if targetEnvironment(macCatalyst)
/// Apply desktop window limits after SwiftUI attaches the root view to its scene.
private struct MacWindowConfiguration: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView { WindowView() }
    func updateUIView(_ uiView: UIView, context: Context) {}

    private final class WindowView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            window?.windowScene?.sizeRestrictions?.minimumSize = CGSize(width: 840, height: 620)
        }
    }
}
#endif

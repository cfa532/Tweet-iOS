import SwiftUI
import BackgroundTasks
import MetricKit

@MainActor
class AppState: ObservableObject {
    @Published var isInitialized = false
    @Published var error: Error?
    @Published var isLoading = true  // Add loading state
    @Published var canShowCachedContent = false  // Allow showing cached content immediately
    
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
    @State private var globalAlert: ErrorAlert?
    @State private var queuedGlobalAlerts: [ErrorAlert] = []

    private struct ErrorAlert: Identifiable {
        let id = UUID()
        let message: String
    }
    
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
            .alert(item: $globalAlert) { alert in
                Alert(title: Text("Error"), message: Text(alert.message), dismissButton: .default(Text("OK")))
            }
            .onChange(of: globalAlert?.id) { _, id in
                // Keep the current error visible, then show the next after dismissal.
                if id == nil, !queuedGlobalAlerts.isEmpty {
                    globalAlert = queuedGlobalAlerts.removeFirst()
                }
            }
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
        let alert = ErrorAlert(message: notification.userInfo?["error"] as? String ?? fallback)
        if globalAlert == nil, queuedGlobalAlerts.isEmpty {
            globalAlert = alert
        } else {
            queuedGlobalAlerts.append(alert)
        }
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

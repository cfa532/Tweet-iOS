import SwiftUI

/// One toast occurrence. The id tells two toasts with the same text apart, so a
/// repeated message restarts its timer or is dismissed on its own.
private struct ToastItem: Equatable, Identifiable {
    let id = UUID()
    let message: String
}

// Main ContentView
@available(iOS 17.0, *)
struct ContentView: View {
    @StateObject private var hproseInstance = HproseInstance.shared
    @StateObject private var chatSessionManager = ChatSessionManager.shared
    @StateObject private var uploadProgressManager = UploadProgressManager.shared
    @StateObject private var followingsTweetViewModel = FollowingsTweetViewModel.shared
    @EnvironmentObject private var themeManager: ThemeManager
    @State private var selectedTab = 0
    @State private var searchFocusRequest = 0
    #if targetEnvironment(macCatalyst)
    @StateObject private var desktopActions = MacWindowActions()
    @State private var profileNavigationPath = NavigationPath()
    @State private var isSidebarCompact = true
    @State private var showDesktopSettings = false
    #endif
    @State private var showComposeSheet = false
    @State private var isNavigationVisible = true
    @State private var animateNavigationVisibility = true
    @State private var shouldHideHeight = false // Flag for TweetDetailView to hide height
    @State private var navigationPath = NavigationPath()
    @State private var chatNavigationPath = NavigationPath()
    @State private var isInChatScreen = false
    @State private var isInProfileFromChat = false
    @State private var showToast = false
    @State private var toastMessage = ""
    @State private var toastType: ToastView.ToastType = .success
    /// "Retweeting…", "Posting tweet…": shown briefly when work starts in the background.
    @State private var startToast: ToastItem?
    /// Tweet and comment publication failures, shown one at a time until dismissed.
    @State private var publishErrors: [ToastItem] = []
    @State private var pendingUpload: TweetUploadManager.PendingTweetUpload? = nil
    @State private var showPendingUploadDialog = false
    @State private var showCloudDriveLimitAlert = false
    @State private var showLoginSheet = false
    @State private var notificationObservers: [NSObjectProtocol] = []
    @State private var didClearStartupNewTweetsBanner = false
    #if !targetEnvironment(macCatalyst)
    @State private var bottomNavigationHeight: CGFloat = 0
    #endif
    @State private var isHandlingDeeplink = false
    @State private var isHomeNavigationReady = false
    @State private var deeplinkNavigationTask: Task<Void, Never>?
    @State private var deeplinkNavigationID = UUID()
    
    private var applicationLayout: some View {
        ZStack(alignment: .bottom) {
            #if targetEnvironment(macCatalyst)
            desktopLayout
            #else
            primaryContent
            #endif
            
            #if !targetEnvironment(macCatalyst)
            // Custom Tab Bar - Hide when in chat screen, but show when in profile from chat
            if !isInChatScreen || isInProfileFromChat {
                HStack(spacing: 0) {
                // Home Tab
                Button(action: {
                    if selectedTab != 0 {
                        selectedTab = 0
                    } else if !navigationPath.isEmpty {
                        navigationPath.removeLast(navigationPath.count)
                        selectedTab = 0
                    } else {
                        // Already on home tab at root - scroll to top
                        NotificationCenter.default.post(name: .scrollToTop, object: nil)
                    }
                }) {
                    let isHomeActive = navigationPath.isEmpty && selectedTab == 0
                    Image(systemName: isHomeActive ? "house.fill" : "house")
                        .font(.system(size: 24))
                        .foregroundColor(isHomeActive ? XTheme.accentColor : XTheme.secondaryTextColor)
                }
                .frame(maxWidth: .infinity)
                .accessibilityLabel(Text("Home"))
                .keyboardShortcut("1", modifiers: .command)
                
                // Chat Tab
                Button(action: {
                    if hproseInstance.appUser.isGuest {
                        showLoginSheet = true
                    } else if selectedTab != 1 {
                        selectedTab = 1
                    } else {
                        // Already on chat tab - navigate back to chat list
                        chatNavigationPath.removeLast(chatNavigationPath.count)
                        isInChatScreen = false
                        isInProfileFromChat = false
                    }
                }) {
                    ZStack {
                        Image(systemName: "message")
                            .font(.system(size: 24))
                            .foregroundColor(selectedTab == 1 ? XTheme.accentColor : XTheme.secondaryTextColor)
                        
                        // Badge for unread messages
                        BadgeView(count: chatSessionManager.unreadMessageCount)
                            .offset(x: 12, y: -12)
                    }
                }
                .frame(maxWidth: .infinity)
                .accessibilityLabel(Text("Chat"))
                .keyboardShortcut("2", modifiers: .command)
                
                // Compose Tab
                Button(action: {
                    presentComposer()
                }) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 24))
                        .foregroundColor(XTheme.secondaryTextColor)
                }
                .frame(maxWidth: .infinity)
                .accessibilityLabel(Text("New Tweet"))
                .keyboardShortcut("n", modifiers: .command)
                
                // Search Tab
                Button(action: {
                    selectedTab = 3
                }) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 24))
                        .foregroundColor(selectedTab == 3 ? XTheme.accentColor : XTheme.secondaryTextColor)
                }
                .frame(maxWidth: .infinity)
                .accessibilityLabel(Text("Search"))
                .keyboardShortcut("f", modifiers: .command)
            }
            .padding(.top, 16)
            .padding(.bottom, 2)
            .frame(height: (shouldHideHeight && !isNavigationVisible) ? 0 : nil)
            .clipped()
            .background(
                XTheme.backgroundColor
                    .opacity(isNavigationVisible ? 1.0 : 0.0)
            )
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(XTheme.borderColor.opacity(isNavigationVisible ? 1.0 : 0.0))
                    .frame(height: 0.5)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                bottomNavigationHeight = height
            }
            .opacity(isNavigationVisible ? 1.0 : 0.3)
            .allowsHitTesting(true)
            .animation(animateNavigationVisibility ? .easeInOut(duration: 0.25) : nil, value: isNavigationVisible)
            .animation(animateNavigationVisibility ? .easeInOut(duration: 0.25) : nil, value: shouldHideHeight)
        }

        #endif

        if isHandlingDeeplink {
            DeeplinkLoadingPlaceholderView()
                .ignoresSafeArea()
                .zIndex(3000)
        }
        }
        .overlay(alignment: .top) {
            if shouldShowMainFeedNewTweetsBanner {
                NewTweetsBannerOverlay(viewModel: followingsTweetViewModel) {
                    openMainFeedAndShowNewTweets()
                }
                .zIndex(1500)
            }
        }
        .background(XTheme.backgroundColor)
        .ignoresSafeArea(.keyboard, edges: .bottom)
    }

    // Separate layout from presentation/lifecycle modifiers to keep SwiftUI's
    // generic expression small enough for the compiler to check reliably.
    private var presentedLayout: some View {
        applicationLayout
        #if targetEnvironment(macCatalyst)
        .focusedSceneObject(desktopActions)
        .onAppear { configureDesktopActions() }
        .onChange(of: selectedTab) { _, tab in
            desktopActions.title = tab == 1 ? "Chats" : tab == 3 ? "Search" : tab == 4 ? "Profile" : "Home"
        }
        .appSheet(isPresented: $showDesktopSettings) {
            SettingsView()
                .environmentObject(hproseInstance)
                .environmentObject(themeManager)
                .frame(width: 620, height: 640)
        }
        #endif
        .appSheet(isPresented: $showComposeSheet) {
            // Native Mac sheet toolbars host their content separately. Supply
            // dependencies at this presentation boundary, including toolbar views.
            ComposeTweetView()
                .environmentObject(hproseInstance)
                .environmentObject(themeManager)
                #if targetEnvironment(macCatalyst)
                .frame(width: 640, height: 620)
                #endif
        }
        .appSheet(isPresented: $showLoginSheet) {
            LoginView()
                .environmentObject(hproseInstance)
                .environmentObject(themeManager)
                #if targetEnvironment(macCatalyst)
                .frame(width: 520, height: 600)
                #endif
        }
        .onChange(of: showComposeSheet) { _, isPresented in
            if isPresented {
                OverlayVisibilityCoordinator.shared.beginOverlay(id: "composeSheet", source: "ContentView")
            } else {
                OverlayVisibilityCoordinator.shared.endOverlay(id: "composeSheet", source: "ContentView")
            }
        }
        .alert(NSLocalizedString("Tweet Limit Reached", comment: "Tweet limit alert title"), isPresented: $showCloudDriveLimitAlert) {
            Button(NSLocalizedString("Learn More", comment: "Learn more button")) {
                Task {
                    await fetchDeveloperUserAndNavigate()
                }
            }
            Button(NSLocalizedString("Cancel", comment: "Cancel button"), role: .cancel) {
                // Do nothing, just dismiss the alert
            }
        } message: {
            Text(NSLocalizedString("This is a Web3 tweet app. You have reached the maximum number of benevolently hosted tweets. Please set up your own node or ask a friend to host your future tweets.", comment: "Tweet limit message"))
        }
        .onChange(of: showCloudDriveLimitAlert) { _, isPresented in
            if isPresented {
                OverlayVisibilityCoordinator.shared.beginOverlay(id: "tweetLimitAlert", source: "ContentView")
            } else {
                OverlayVisibilityCoordinator.shared.endOverlay(id: "tweetLimitAlert", source: "ContentView")
            }
        }
    }

    private var statusLayout: some View {
        presentedLayout
        .overlay(
            // Toast message overlay
            VStack(spacing: 8) {
                Spacer()
                // A publication error stays until the user closes it.
                if let error = publishErrors.first {
                    ToastView(message: error.message, type: .error, onDismiss: {
                        publishErrors.removeAll { $0.id == error.id }
                    })
                        .padding(.horizontal, 16)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if showToast || startToast != nil {
                    ToastView(
                        message: startToast?.message ?? toastMessage,
                        type: startToast == nil ? toastType : .info
                    )
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .padding(.bottom, 60) // Position to overlap tab bar
            // Stay with the tab bar, which ignores the keyboard; a closing composer's
            // keyboard would otherwise lift the toast far above it.
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .animation(.easeInOut(duration: 0.3), value: showToast)
            .animation(.easeInOut(duration: 0.3), value: startToast)
            .animation(.easeInOut(duration: 0.3), value: publishErrors)
        )
        .onReceive(NotificationCenter.default.publisher(for: .retweetStarted)) { _ in
            startToast = ToastItem(message: ToastView.retweetingMessage)
        }
        .onReceive(NotificationCenter.default.publisher(for: .backgroundPostStarted)) { notification in
            guard let message = notification.userInfo?["message"] as? String else { return }
            startToast = ToastItem(message: message)
        }
        .onReceive(NotificationCenter.default.publisher(for: .tweetPublishFailed)) { notification in
            publishErrors.append(ToastItem(message: notification.userInfo?["error"] as? String
                ?? NSLocalizedString("Failed to publish tweet.", comment: "Tweet publish error")))
        }
        .onReceive(NotificationCenter.default.publisher(for: .commentPublishFailed)) { notification in
            publishErrors.append(ToastItem(message: notification.userInfo?["error"] as? String
                ?? NSLocalizedString("Failed to publish comment.", comment: "Comment publish error")))
        }
        .task(id: startToast) {
            guard let toast = startToast else { return }
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, startToast == toast else { return }
            startToast = nil
        }
        .overlay(
            // Pending upload dialog
            Group {
                if showPendingUploadDialog, let upload = pendingUpload {
                    ZStack {
                        Color.black.opacity(0.4)
                            .edgesIgnoringSafeArea(.all)
                            .onTapGesture {
                                // Prevent dismissal by tapping background
                            }
                        
                        PendingUploadDialog(
                            pendingUpload: upload,
                            onRetry: {
                                showPendingUploadDialog = false
                                retryPendingUpload(upload)
                            },
                            onCancel: {
                                showPendingUploadDialog = false
                                cancelPendingUpload()
                            },
                            onLater: {
                                showPendingUploadDialog = false
                                pendingUpload = nil
                            }
                        )
                    }
                    .transition(.opacity)
                    .zIndex(2000)
                }
            }
        )
    }

    var body: some View {
        statusLayout
        .onAppear {
            if !didClearStartupNewTweetsBanner {
                didClearStartupNewTweetsBanner = true
                Task { @MainActor in
                    followingsTweetViewModel.clearPendingNewTweetsBanner(reason: "app start")
                }
            }
            checkForPendingUpload()
            setupNotificationObservers()
            handlePendingDeeplinks()
        }
        .onChange(of: uploadProgressManager.isUploading) { _, isUploading in
            if !isUploading { checkForPendingUpload() }
        }
        .onDisappear {
            cleanupNotificationObservers()
            #if targetEnvironment(macCatalyst)
            desktopActions.disconnect()
            #endif
        }
        .environmentObject(hproseInstance)
        .environmentObject(themeManager)
    }
    

    private var primaryContent: some View {
        VStack(spacing: 0) {
            if selectedTab == 0 {
                NavigationStack(path: $navigationPath) {
                    HomeView(
                        navigationPath: $navigationPath,
                        onNavigationVisibilityChanged: { isVisible in
                            // Disabled to prevent dual updates (NotificationCenter handles this)
                        },
                        onReturnToHome: {
                            selectedTab = 0
                        },
                        onShowLogin: {
                            showLoginSheet = true
                        },
                        onShowToast: { message, isError in
                            toastMessage = message
                            toastType = isError ? .error : .success
                            showToast = true
                            let delay = isError ? 5.0 : 2.0
                            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                                withAnimation { showToast = false }
                            }
                        }
                    )
                }
                .desktopBackNavigation(path: $navigationPath)
                .onAppear {
                    isHomeNavigationReady = true
                }
                .onDisappear {
                    isHomeNavigationReady = false
                }
            } else if selectedTab == 1 {
                NavigationStack(path: $chatNavigationPath) {
                    ChatListScreen(
                        navigationPath: $chatNavigationPath,
                        onProfileNavigate: {
                            isInProfileFromChat = true
                        },
                        onChatNavigate: {
                            isInProfileFromChat = false
                            isInChatScreen = true
                        },
                        onShowLogin: {
                            showLoginSheet = true
                        },
                        onShowToast: { message, isError in
                            toastMessage = message
                            toastType = isError ? .error : .success
                            showToast = true
                            let delay = isError ? 5.0 : 2.0
                            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                                withAnimation { showToast = false }
                            }
                        }
                    )
                }
                .desktopBackNavigation(path: $chatNavigationPath)
                .onChange(of: chatNavigationPath.count) { _, count in
                    if count == 0 {
                        // Reset all flags when back at root
                        isInChatScreen = false
                        isInProfileFromChat = false
                    } else if !isInProfileFromChat {
                        // If count > 0 and we haven't explicitly set profile flag, assume it's ChatScreen
                        isInChatScreen = true
                    }
                    // If isInProfileFromChat is true, keep tab bar visible (isInChatScreen stays false)
                }
            } else if selectedTab == 4 {
                #if targetEnvironment(macCatalyst)
                NavigationStack(path: $profileNavigationPath) {
                    ProfileView(user: hproseInstance.appUser, onLogout: { selectedTab = 0 },
                        navigationPath: $profileNavigationPath,
                        onShowLogin: { showLoginSheet = true }, onShowToast: showDesktopToast)
                    .appNavigationDestinations(path: $profileNavigationPath,
                        onShowLogin: { showLoginSheet = true }, onShowToast: showDesktopToast)
                }
                .desktopBackNavigation(path: $profileNavigationPath)
                #endif
            } else if selectedTab == 3 {
                SearchScreen(
                    focusRequest: searchFocusRequest,
                    onShowLogin: {
                        showLoginSheet = true
                    },
                    onShowToast: { message, isError in
                        toastMessage = message
                        toastType = isError ? .error : .success
                        showToast = true
                        let delay = isError ? 5.0 : 2.0
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                            withAnimation { showToast = false }
                        }
                    }
                )
                #if !targetEnvironment(macCatalyst)
                .safeAreaPadding(.bottom, bottomNavigationHeight)
                #endif
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(XTheme.backgroundColor)

    }

    private func presentComposer() {
        if hproseInstance.appUser.isGuest {
            showLoginSheet = true
            return
        }
        // Check if user has no valid cloudDrivePort and has reached tweet limit
        let cloudDrivePort = hproseInstance.appUser.cloudDrivePort
        let tweetCount = hproseInstance.appUser.tweetCount ?? 0

        print("DEBUG: [Tweet Limit Check] cloudDrivePort: \(cloudDrivePort), tweetCount: \(tweetCount)")

        if (cloudDrivePort <= 0) && (tweetCount >= 5) {
            print("DEBUG: [Tweet Limit Check] ❌ LIMIT REACHED - Showing alert")
            showCloudDriveLimitAlert = true
        } else {
            print("DEBUG: [Tweet Limit Check] ✅ ALLOWED - cloudDrivePort: \(cloudDrivePort > 0 ? "valid" : "invalid"), tweetCount: \(tweetCount)/5")
            showComposeSheet = true
        }
    }


    #if targetEnvironment(macCatalyst)

    private func configureDesktopActions() {
        desktopActions.home = { navigateDesktop(to: 0) }
        desktopActions.chats = { navigateDesktop(to: 1) }
        desktopActions.search = { navigateDesktop(to: 3) }
        desktopActions.profile = { navigateDesktop(to: 4) }
        desktopActions.compose = presentComposer
        desktopActions.settings = { showDesktopSettings = true }
        desktopActions.toggleSidebar = { isSidebarCompact.toggle() }
        desktopActions.pageUp = { [weak desktopActions] in desktopActions?.scrollPage(-1) }
        desktopActions.pageDown = { [weak desktopActions] in desktopActions?.scrollPage(1) }
    }

    private var desktopLayout: some View {
        HStack(spacing: 0) {
            if isSidebarCompact {
                desktopIconSidebar
                    .frame(width: 64)
                Divider()
            }
            NavigationSplitView(columnVisibility: Binding(
                get: { isSidebarCompact ? .detailOnly : .all },
                set: { isSidebarCompact = $0 == .detailOnly }
            )) {
                VStack(spacing: 0) {
                    List(selection: Binding<Int?>(get: { selectedTab }, set: { value in
                        if let value { navigateDesktop(to: value) }
                    })) {
                        Section("Tweetd") {
                            Label("Home", systemImage: "house").tag(0)
                            Label("Chats", systemImage: "bubble.left.and.bubble.right")
                                .badge(chatSessionManager.unreadMessageCount).tag(1)
                            Label("Search", systemImage: "magnifyingglass").tag(3)
                            Label("Profile", systemImage: "person.crop.circle").tag(4)
                        }
                    }
                    .listStyle(.sidebar)
                    VStack(spacing: 16) {
                        Button(action: presentComposer) {
                            Label("New Tweet", systemImage: "square.and.pencil")
                                .frame(maxWidth: .infinity)
                        }
                        .appButtonStyle(.borderedProminent)
                        .controlSize(.large)
                        Divider()
                        HStack(spacing: 10) {
                            Button { navigateDesktop(to: 4) } label: {
                                HStack(spacing: 10) {
                                    Avatar(user: hproseInstance.appUser, size: 32)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(hproseInstance.appUser.isGuest ? "Login" : (hproseInstance.appUser.name ?? "Profile"))
                                            .font(.subheadline.weight(.semibold)).lineLimit(1)
                                        if let username = hproseInstance.appUser.username {
                                            Text("@" + username).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            Spacer(minLength: 0)
                            Button { showDesktopSettings = true } label: {
                                Image(systemName: "gearshape")
                            }
                            .buttonStyle(.borderless)
                            .help("Settings")
                            .accessibilityLabel("Settings")
                        }
                    }
                    .padding(16)
                }
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 280)
                .toolbar(.hidden, for: .navigationBar)
            } detail: {
                primaryContent
                    .frame(maxWidth: 780)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(uiColor: .secondarySystemBackground))
                    .background(MacToolbarAttachment(actions: desktopActions))
            }
            .navigationSplitViewStyle(.balanced)
        }
    }

    private var desktopIconSidebar: some View {
        VStack(spacing: 8) {
            Image("tweet_icon")
                .resizable().scaledToFit()
                .frame(width: 28, height: 28)
                .clipShape(Circle())
                .padding(.vertical, 12)
            desktopSidebarIcon("Home", symbol: "house", tab: 0)
            desktopSidebarIcon("Chats", symbol: "bubble.left.and.bubble.right", tab: 1)
                .overlay(alignment: .topTrailing) {
                    BadgeView(count: chatSessionManager.unreadMessageCount)
                        .allowsHitTesting(false)
                }
            desktopSidebarIcon("Search", symbol: "magnifyingglass", tab: 3)
            desktopSidebarIcon("Profile", symbol: "person.crop.circle", tab: 4)
            Spacer(minLength: 16)
            Button(action: presentComposer) {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 18))
                    .frame(width: 28, height: 30)
            }
            .appButtonStyle(.borderedProminent)
            .help("New Tweet")
            .accessibilityLabel("New Tweet")
            Divider().padding(.horizontal, 12).padding(.vertical, 8)
            Button { navigateDesktop(to: 4) } label: {
                Avatar(user: hproseInstance.appUser, size: 32)
            }
            .buttonStyle(.plain)
            .help(hproseInstance.appUser.isGuest ? "Login" : (hproseInstance.appUser.name ?? "Profile"))
            .accessibilityLabel(hproseInstance.appUser.isGuest ? "Login" : "Profile")
            Button { showDesktopSettings = true } label: {
                Image(systemName: "gearshape").frame(width: 44, height: 40)
            }
            .buttonStyle(.plain)
            .help("Settings")
            .accessibilityLabel("Settings")
        }
        .frame(maxHeight: .infinity)
        .background(Color(uiColor: .secondarySystemBackground))
    }

    private func desktopSidebarIcon(_ title: LocalizedStringKey, symbol: String, tab: Int) -> some View {
        Button { navigateDesktop(to: tab) } label: {
            Image(systemName: symbol)
                .font(.system(size: 20))
                .frame(width: 44, height: 44)
                .foregroundStyle(selectedTab == tab ? XTheme.accentColor : XTheme.secondaryTextColor)
                .background {
                    if selectedTab == tab {
                        RoundedRectangle(cornerRadius: 10).fill(XTheme.accentColor.opacity(0.12))
                    }
                }
        }
        .buttonStyle(.plain)
        .help(Text(title))
        .accessibilityLabel(Text(title))
        .accessibilityAddTraits(selectedTab == tab ? .isSelected : [])
    }

    private func navigateDesktop(to tab: Int) {
        if (tab == 1 || tab == 4), hproseInstance.appUser.isGuest {
            showLoginSheet = true
            return
        }
        if tab == 0, selectedTab == 0 {
            if !navigationPath.isEmpty { navigationPath.removeLast(navigationPath.count) }
            else { NotificationCenter.default.post(name: .scrollToTop, object: nil) }
        }
        selectedTab = tab
        if tab == 3 { searchFocusRequest += 1 }
    }

    private func showDesktopToast(_ message: String, _ isError: Bool) {
        toastMessage = message
        toastType = isError ? .error : .success
        showToast = true
        DispatchQueue.main.asyncAfter(deadline: .now() + (isError ? 5 : 2)) {
            withAnimation { showToast = false }
        }
    }
    #endif

    // MARK: - Notification Observer Management

    private var shouldShowMainFeedNewTweetsBanner: Bool {
        !isHandlingDeeplink
            && !hproseInstance.appUser.isGuest
            && selectedTab == 0
            && navigationPath.isEmpty
    }

    private func openMainFeedAndShowNewTweets() {
        selectedTab = 0
        if !navigationPath.isEmpty {
            navigationPath.removeLast(navigationPath.count)
        }
        isInChatScreen = false
        isInProfileFromChat = false
        isNavigationVisible = true

        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: .scrollToTop,
                object: nil,
                userInfo: ["scrollTarget": "firstRegularTweet"]
            )
        }
    }
    
    private func setupNotificationObservers() {
        cleanupNotificationObservers()
        
        // 1. Tweet submitted
        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .showMainFeedNewTweets,
                object: nil,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    self.openMainFeedAndShowNewTweets()
                }
            }
        )

        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .tweetSubmitted,
                object: nil,
                queue: .main
            ) { notification in
                let message = notification.userInfo?["message"] as? String
                MainActor.assumeIsolated {
                    if let message {
                    self.toastMessage = message
                    self.toastType = .success
                    self.showToast = true
                    
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                        MainActor.assumeIsolated {
                            withAnimation { self.showToast = false }
                        }
                    }
                    }
                }
            }
        )
        
        // 2. Tweet privacy updated
        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .tweetPrivacyUpdated,
                object: nil,
                queue: .main
            ) { notification in
                let message = notification.userInfo?["message"] as? String
                let typeString = notification.userInfo?["type"] as? String
                MainActor.assumeIsolated {
                    if let message, let typeString {
                    self.toastMessage = message
                    self.toastType = typeString == "error" ? .error : .success
                    self.showToast = true
                    
                    let delay = typeString == "error" ? 5.0 : 2.0
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                        MainActor.assumeIsolated {
                            withAnimation { self.showToast = false }
                        }
                    }
                    }
                }
            }
        )
        
        // 3. Navigation visibility changed
        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .navigationVisibilityChanged,
                object: nil,
                queue: .main
            ) { notification in
                let isVisible = notification.userInfo?["isVisible"] as? Bool
                let hideHeight = notification.userInfo?["hideHeight"] as? Bool ?? false
                let animated = notification.userInfo?["animated"] as? Bool ?? true
                MainActor.assumeIsolated {
                    if let isVisible {
                    guard self.isNavigationVisible != isVisible else { return }
                    
                    // Check if TweetDetailView wants height hidden (only affects TweetDetailView)
                    
                    print("[ContentView] Navigation visibility changed to: \(isVisible), hideHeight: \(hideHeight)")
                    if animated {
                        self.animateNavigationVisibility = true
                        withAnimation(.easeInOut(duration: 0.25)) {
                            self.isNavigationVisible = isVisible
                            self.shouldHideHeight = hideHeight && !isVisible // Only hide height when hidden and flag is set
                        }
                    } else {
                        var transaction = Transaction(animation: nil)
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            self.animateNavigationVisibility = false
                            self.isNavigationVisible = isVisible
                            self.shouldHideHeight = hideHeight && !isVisible // Only hide height when hidden and flag is set
                        }
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                self.animateNavigationVisibility = true
                            }
                        }
                    }
                    }
                }
            }
        )
        
        // 4. New tweet created
        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .newTweetCreated,
                object: nil,
                queue: .main
            ) { notification in
                let hasTweet = notification.userInfo?["tweet"] is Tweet
                MainActor.assumeIsolated {
                    if hasTweet {
                    self.startToast = nil
                    self.toastMessage = NSLocalizedString("Tweet posted successfully", comment: "Tweet upload success")
                    self.toastType = .success
                    self.showToast = true
                    
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                        MainActor.assumeIsolated {
                            withAnimation { self.showToast = false }
                        }
                    }
                    }
                }
            }
        )
        
        // 5. New comment added
        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .newCommentAdded,
                object: nil,
                queue: .main
            ) { notification in
                let hasComment = notification.userInfo?["comment"] is Tweet
                MainActor.assumeIsolated {
                    if hasComment {
                    self.toastMessage = NSLocalizedString("Comment posted successfully", comment: "Comment upload success")
                    self.toastType = .success
                    self.showToast = true
                    
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                        MainActor.assumeIsolated {
                            withAnimation { self.showToast = false }
                        }
                    }
                    }
                }
            }
        )
        
        // 6. Background upload failed
        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .backgroundUploadFailed,
                object: nil,
                queue: .main
            ) { notification in
                let errorMessage = (notification.userInfo?["error"] as? Error).map {
                    ErrorMessageHelper.userFriendlyMessage(from: $0)
                }
                MainActor.assumeIsolated {
                    if let errorMessage {
                    self.toastMessage = errorMessage
                    self.toastType = .error
                    self.showToast = true
                    
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) {
                        MainActor.assumeIsolated {
                            withAnimation { self.showToast = false }
                        }
                    }
                    }
                }
            }
        )

        // 6a. Pin toggle failed
        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .errorOccurred,
                object: nil,
                queue: .main
            ) { notification in
                guard let error = notification.object as? NSError, error.domain == "PinToggle" else { return }
                let message = ErrorMessageHelper.userFriendlyMessage(from: error)
                MainActor.assumeIsolated {
                    self.toastMessage = message
                    self.toastType = .warning
                    self.showToast = true

                    DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) {
                        MainActor.assumeIsolated {
                            withAnimation { self.showToast = false }
                        }
                    }
                }
            }
        )

        // 6b. Audio playback warning
        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .audioPlaybackWarning,
                object: nil,
                queue: .main
            ) { notification in
                let message = notification.userInfo?["message"] as? String
                MainActor.assumeIsolated {
                    if let message {
                    self.toastMessage = message
                    self.toastType = .warning
                    self.showToast = true

                    DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
                        MainActor.assumeIsolated {
                            withAnimation { self.showToast = false }
                        }
                    }
                    }
                }
            }
        )

        // 6c. Video upload format warning
        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .videoUploadFormatWarning,
                object: nil,
                queue: .main
            ) { notification in
                let message = notification.userInfo?["message"] as? String
                MainActor.assumeIsolated {
                    if let message {
                    self.toastMessage = message
                    self.toastType = .warning
                    self.showToast = true

                    DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
                        MainActor.assumeIsolated {
                            withAnimation { self.showToast = false }
                        }
                    }
                    }
                }
            }
        )
        
        // 7. Memory warning critical
        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .memoryWarningCritical,
                object: nil,
                queue: .main
            ) { notification in
                let memoryMB = notification.userInfo?["memoryMB"] as? UInt64
                let severity = notification.userInfo?["severity"] as? String
                MainActor.assumeIsolated {
                    if let memoryMB, let severity {
                    
                    let memoryGB = String(format: "%.1f", Double(memoryMB) / 1024.0)
                    
                    if severity == "critical" {
                        self.toastMessage = String(format: NSLocalizedString("Memory critically low (%@GB). Please restart the app to free resources.", comment: ""), memoryGB)
                    } else {
                        self.toastMessage = String(format: NSLocalizedString("Memory is running low (%@GB). Consider restarting the app if issues persist.", comment: ""), memoryGB)
                    }
                    
                    self.toastType = .error
                    self.showToast = true
                    
                    DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) {
                        MainActor.assumeIsolated {
                            withAnimation { self.showToast = false }
                        }
                    }
                    }
                }
            }
        )
        
        // 8. Will enter foreground
        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: .main
            ) { _ in
                Task { @MainActor in
                    self.isNavigationVisible = true
                    self.checkForPendingUpload()
                }
            }
        )
        
        // 9. Navigate guest user to alphaId profile
        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .appUserReady,
                object: nil,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    guard self.hproseInstance.appUser.isGuest else { return }
                    guard !self.isHandlingDeeplink else { return }
                    guard self.navigationPath.isEmpty else { return }
                    guard let alphaId = Gadget.getAlphaIds().first else { return }
                    let alphaUser = User.getInstance(mid: alphaId)
                    guard alphaUser.username != nil else { return }
                    self.selectedTab = 0
                    self.navigationPath.append(alphaUser)
                }
            }
        )

        // 10. Deeplink received
        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .deeplinkReceived,
                object: nil,
                queue: .main
            ) { notification in
                let url = notification.userInfo?["url"] as? URL
                MainActor.assumeIsolated {
                    print("[ContentView] ✅ Received deeplink notification")
                    if let url {
                        print("[ContentView] URL from notification: \(url.absoluteString)")
                        guard DeeplinkDelivery.shared.startHandling(url) else {
                            print("[ContentView] Skipping duplicate/in-flight deeplink notification: \(url.absoluteString)")
                            return
                        }
                        self.handleDeeplink(url)
                    } else {
                        print("[ContentView] ⚠️ No URL found in notification userInfo")
                    }
                }
            }
        )
        
        // 11. After successful login, return to the main (home) screen
        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .userDidLogin,
                object: nil,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    self.selectedTab = 0
                    self.navigationPath = NavigationPath()
                    self.chatNavigationPath = NavigationPath()
                    self.isInChatScreen = false
                    self.isInProfileFromChat = false
                    NotificationCenter.default.post(name: .scrollToTop, object: nil)
                }
            }
        )
    }
    
    private func cleanupNotificationObservers() {
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        notificationObservers.removeAll()
    }
    
    // MARK: - Developer Profile Navigation
    
    private func fetchDeveloperUserAndNavigate() async {
        do {
            // Fetch developer user by username
            if let userId = try await hproseInstance.getUserId("developer"),
               let user = try await hproseInstance.fetchUser(userId) {
                await MainActor.run {
                    // Switch to home tab and navigate to developer's profile
                    selectedTab = 0
                    // Clear any existing navigation and push developer user
                    navigationPath = NavigationPath()
                    navigationPath.append(user)
                }
            } else {
                print("DEBUG: Could not find @developer user")
            }
        } catch {
            print("DEBUG: Error fetching @developer user: \(error)")
        }
    }
    
    // MARK: - Pending Upload Handling
    
    private func checkForPendingUpload() {
        guard !showPendingUploadDialog && !uploadProgressManager.hasActiveOrQueuedUploads else { return }
        Task { @MainActor in
            do {
                let uploads = try await hproseInstance.uploadManager.pendingUploads()
                guard !showPendingUploadDialog, !uploadProgressManager.hasActiveOrQueuedUploads,
                      let upload = uploads.first(where: { $0.record.authorId == hproseInstance.appUser.mid }) else { return }
                pendingUpload = upload
                showPendingUploadDialog = true
            } catch {
                print("[Upload] Could not read pending uploads: \(error)")
            }
        }
    }

    private func retryPendingUpload(_ upload: TweetUploadManager.PendingTweetUpload) {
        pendingUpload = nil
        // A background grant must follow a user action. Never automatically
        // retry an upload whose publication may already have reached the node.
        hproseInstance.uploadManager.enqueue(upload)
        switch upload.type {
        case "tweet": startToast = ToastItem(message: ToastView.postingTweetMessage)
        case "comment": startToast = ToastItem(message: ToastView.postingCommentMessage)
        default: break
        }
    }

    private func cancelPendingUpload() {
        guard let upload = pendingUpload else { return }
        Task { @MainActor in
            do {
                try await hproseInstance.uploadManager.removePendingUpload(upload)
                pendingUpload = nil
                showPendingUploadDialog = false
                checkForPendingUpload()
            } catch {
                print("[Upload] Could not discard pending upload: \(error)")
            }
        }
    }

    // MARK: - Deeplink Handling

    private func handlePendingDeeplinks() {
        let urls = DeeplinkDelivery.shared.consumePendingURLs()
        guard !urls.isEmpty else { return }

        print("[ContentView] Handling \(urls.count) pending deeplink(s)")
        for url in urls {
            handleDeeplink(url)
        }
    }
    
    private func handleDeeplink(_ url: URL) {
        print("[ContentView] Handling deeplink: \(url.absoluteString)")
        
        // Parse the URL
        let deeplinkType = DeeplinkManager.shared.parseURL(url)
        guard case .unknown = deeplinkType else {
            isHandlingDeeplink = true
            selectedTab = 0

            deeplinkNavigationTask?.cancel()
            let navigationID = UUID()
            deeplinkNavigationID = navigationID
            deeplinkNavigationTask = Task { @MainActor in
                guard await waitForDeeplinkNavigationReadiness() else {
                    DeeplinkDelivery.shared.finishHandling(url, succeeded: true)
                    return
                }

                let succeeded = await DeeplinkManager.shared.handleDeeplink(
                    deeplinkType,
                    navigationPath: $navigationPath,
                    hproseInstance: hproseInstance
                )
                guard !Task.isCancelled else {
                    DeeplinkDelivery.shared.finishHandling(url, succeeded: true)
                    return
                }

                let completion = DeeplinkDelivery.shared.finishHandling(url, succeeded: succeeded)
                guard deeplinkNavigationID == navigationID else { return }

                deeplinkNavigationTask = nil
                switch completion {
                case .succeeded:
                    print("[ContentView] ✅ Deeplink destination replaced the loading placeholder")
                    isHandlingDeeplink = false
                case .retryScheduled:
                    print("[ContentView] Deeplink resolution failed; keeping placeholder for the single retry")
                    // Keep the placeholder visible while cold-start recovery retries.
                    break
                case .failed:
                    print("[ContentView] ❌ Deeplink resolution failed after the retry")
                    isHandlingDeeplink = false
                    showDeeplinkFailureToast()
                }
            }
            return
        }

        print("[ContentView] Ignoring unknown deeplink: \(url.absoluteString)")
        DeeplinkDelivery.shared.finishHandling(url, succeeded: true)
        showDeeplinkFailureToast()
    }

    private func waitForDeeplinkNavigationReadiness() async -> Bool {
        // A universal link can arrive during willEnterForeground, before SwiftUI has
        // remounted the Home NavigationStack. Installing a cached destination in that
        // window can leave the path populated without presenting its destination.
        while UIApplication.shared.applicationState != .active || !isHomeNavigationReady {
            do {
                try await Task.sleep(nanoseconds: 50_000_000)
            } catch {
                return false
            }
        }

        // Give the newly mounted stack one update cycle to bind to navigationPath.
        await Task.yield()
        return !Task.isCancelled
    }

    private func showDeeplinkFailureToast() {
        toastMessage = NSLocalizedString(
            "Couldn’t open this link. The content may be unavailable, or there may be a connection problem.",
            comment: "Deeplink loading failure"
        )
        toastType = .error
        showToast = true

        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) {
            withAnimation { showToast = false }
        }
    }
}

@available(iOS 17.0, *)
private struct DeeplinkLoadingPlaceholderView: View {
    var body: some View {
        VStack(spacing: 16) {
            ProgressView()
                .controlSize(.large)
                .tint(XTheme.accentColor)

            Text(NSLocalizedString("Opening link…", comment: "Deeplink loading title"))
                .font(.headline)
                .foregroundColor(XTheme.textColor)

            Text(NSLocalizedString("This may take a moment.", comment: "Deeplink loading subtitle"))
                .font(.subheadline)
                .foregroundColor(XTheme.secondaryTextColor)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(XTheme.backgroundColor)
        .accessibilityElement(children: .combine)
    }
}

@available(iOS 17.0, *)
struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
            .environmentObject(ThemeManager.shared)
    }
}

@available(iOS 16.0, *)
private struct NewTweetsBannerOverlay: View {
    @ObservedObject var viewModel: FollowingsTweetViewModel
    let onTap: () -> Void

    var body: some View {
        NewTweetsBanner(
            tweets: viewModel.visiblePendingNewTweets,
            isPresented: viewModel.showNewTweetsBanner
        ) {
            viewModel.applyPendingNewTweets()
            onTap()
        }
    }
}

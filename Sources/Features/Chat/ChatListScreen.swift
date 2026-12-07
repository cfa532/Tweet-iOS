import SwiftUI

struct ChatListScreen: View {
    @Binding var navigationPath: NavigationPath
    let onProfileNavigate: (() -> Void)?
    let onChatNavigate: (() -> Void)?
    let onShowLogin: (() -> Void)?
    let onShowToast: ((String, Bool) -> Void)?
    @StateObject private var chatRepository = ChatRepository()
    @StateObject private var chatSessionManager = ChatSessionManager.shared
    @State private var sessionToDelete: ChatSession?
    @State private var showDeleteConfirmation = false
    @State private var followingUsers: [User] = []
    @State private var isLoadingFollowings = false
    @State private var showStartNewChat = false
    @State private var isLoadingHistory = false
    @EnvironmentObject private var hproseInstance: HproseInstance

    init(navigationPath: Binding<NavigationPath>, onProfileNavigate: (() -> Void)? = nil, onChatNavigate: (() -> Void)? = nil, onShowLogin: (() -> Void)? = nil, onShowToast: ((String, Bool) -> Void)? = nil) {
        self._navigationPath = navigationPath
        self.onProfileNavigate = onProfileNavigate
        self.onChatNavigate = onChatNavigate
        self.onShowLogin = onShowLogin
        self.onShowToast = onShowToast
    }
    
    // Computed property for filtered and sorted sessions
    private var currentUserSessions: [ChatSession] {
        chatSessionManager.chatSessions
            .filter { $0.userId == HproseInstance.shared.appUser.mid }
            .filter { 
                // Always show sessions with unread messages (hasNews: true)
                if $0.hasNews {
                    return true
                }
                // Filter out sessions with nil or empty message content (only if already read)
                guard let content = $0.lastMessage.content else { return false }
                return !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            .sorted(by: { $0.timestamp > $1.timestamp })
    }
    
    var body: some View {
        VStack {
                if currentUserSessions.isEmpty {
                    // Show followings list when no chats exist or all messages are empty
                    FollowingsListForChat(
                        followingUsers: followingUsers,
                        isLoadingFollowings: isLoadingFollowings,
                        onSelectUser: { user in
                            navigationPath.append(user.mid)
                        }
                    )
                } else {
                    List {
                        ForEach(currentUserSessions) { session in
                            ChatSessionRow(session: session)
                        }
                        .onDelete(perform: deleteChatSession)
                    }
                    // Edge to edge: the default inset style draws rows as cards
                    // with side margins.
                    .listStyle(.plain)
                }
            }
            .background { NavigationBarShadowHider() }
            .navigationTitle(LocalizedStringKey("Chats"))
            .navigationBarTitleDisplayMode(.inline)
            .appToolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button {
                            showStartNewChat = true
                        } label: {
                            Label(LocalizedStringKey("Start Chat"), systemImage: "square.and.pencil")
                        }
                        Button {
                            Task { await loadChatHistory() }
                        } label: {
                            Label(LocalizedStringKey("Load Chat History"), systemImage: "icloud.and.arrow.down")
                        }
                        .disabled(isLoadingHistory || hproseInstance.appUser.isGuest)
                    } label: {
                        if isLoadingHistory {
                            ProgressView()
                        } else {
                            Image(systemName: "ellipsis.circle")
                                .font(.system(size: 18, weight: .medium))
                        }
                    }
                }
            }
            .navigationDestination(for: String.self) { receiptId in
                ChatScreen(
                    receiptId: receiptId,
                    navigationPath: $navigationPath,
                    onProfileNavigate: {
                        onProfileNavigate?()
                    },
                    onShowLogin: onShowLogin,
                    onShowToast: onShowToast
                )
                .onAppear {
                    // When ChatScreen appears, reset profile flag
                    onChatNavigate?()
                }
            }
            .appNavigationDestinations(
                path: $navigationPath,
                onShowLogin: onShowLogin,
                onShowToast: onShowToast
            )
            .appSheet(isPresented: $showStartNewChat) {
                NavigationStack {
                    FollowingsListForChat(
                        followingUsers: followingUsers,
                        isLoadingFollowings: isLoadingFollowings,
                        onSelectUser: { user in
                            showStartNewChat = false
                            DispatchQueue.main.async {
                                navigationPath.append(user.mid)
                            }
                        }
                    )
                        .navigationTitle(LocalizedStringKey("Start Chat"))
                        .navigationBarTitleDisplayMode(.inline)
                        .appNavigationBarItems(trailing: Button(LocalizedStringKey("Done")) {
                            showStartNewChat = false
                        })
                }
                .onAppear {
                    // Refresh followings when opening the sheet
                    if followingUsers.isEmpty {
                        Task {
                            await loadFollowings()
                        }
                    }
                }
            }
            .task {
                // Only load chat sessions if they're empty
                if chatSessionManager.chatSessions.isEmpty {
                    await loadChatSessions()
                }
                // This screen is rebuilt on every tab switch, so followings must load
                // whenever the followings list is what the screen shows — the filtered
                // sessions, not the raw ones.
                if currentUserSessions.isEmpty {
                    await loadFollowings()
                }
            }
            .onChange(of: currentUserSessions.isEmpty) { oldValue, newValue in
                // When sessions become empty, load followings to show the empty state
                if newValue && followingUsers.isEmpty {
                    Task {
                        await loadFollowings()
                    }
                }
            }
            .onAppear {
                // Every time the list appears: bring each chat's preview up to the
                // server's newest message (sent or received, from any device), then
                // check for unread messages to mark.
                Task {
                    if !hproseInstance.appUser.isGuest {
                        do {
                            try await chatSessionManager.syncConversationsFromServer()
                        } catch {
                            print("[ChatListScreen] Error syncing chats from the server: \(error)")
                        }
                    }
                    await chatSessionManager.checkBackendForNewMessages()
                }

                // Clear badge count when chat list is opened
                DispatchQueue.main.async {
                    // Clear system badge (app icon)
                    UNUserNotificationCenter.current().setBadgeCount(0) { error in
                        if let error = error {
                            print("[ChatListScreen] Error clearing badge count: \(error)")
                        }
                    }
                    
                    // Clear internal unread count by marking all sessions as read
                    ChatSessionManager.shared.markAllMessagesAsRead()
                    print("[ChatListScreen] Cleared all unread message badges")
                }
            }
            .alert(NSLocalizedString("Delete Chat", comment: "Delete chat alert title"), isPresented: $showDeleteConfirmation) {
                Button(NSLocalizedString("Cancel", comment: "Cancel button"), role: .cancel) {
                    sessionToDelete = nil
                }
                Button(NSLocalizedString("Delete", comment: "Delete button"), role: .destructive) {
                    confirmDeleteChatSession()
                }
            } message: {
                if let session = sessionToDelete {
                    let partner = User.getInstance(mid: session.receiptId)
                    let partnerName = partner.name ?? partner.username.map { "@\($0)" } ?? session.receiptId
                    Text(String(format: NSLocalizedString("Delete the chat with %@? All its messages will be permanently deleted from this device and from the server. The other person keeps their copy.", comment: "Delete chat confirmation; the argument is the other person's name"), partnerName))
                }
            }
    }

    private func loadChatSessions() async {
        await chatRepository.loadChatSessions()
    }

    // MARK: - Chat Session Management
    
    private func deleteChatSession(offsets: IndexSet) {
        // Get the filtered sessions array
        let sessions = currentUserSessions
        
        for index in offsets {
            // Use the index from the filtered array, not the full array
            let session = sessions[index]
            sessionToDelete = session
            showDeleteConfirmation = true
        }
    }
    
    private func confirmDeleteChatSession() {
        guard let session = sessionToDelete else { return }
        sessionToDelete = nil
        showDeleteConfirmation = false

        // Deletes the server copy first; the local copy goes only once that succeeds.
        Task {
            do {
                try await chatSessionManager.removeChatSession(receiptId: session.receiptId)
            } catch {
                print("[ChatListScreen] Error deleting chat: \(error)")
                onShowToast?(ErrorMessageHelper.failureMessage(
                    NSLocalizedString("Couldn't delete the chat. Please try again.", comment: "Chat delete failed"),
                    for: error), true)
            }
        }
    }

    // MARK: - Chat History

    private func loadChatHistory() async {
        isLoadingHistory = true
        defer { isLoadingHistory = false }
        do {
            let count = try await chatSessionManager.loadChatHistoryFromServer()
            onShowToast?(String(format: NSLocalizedString("Loaded %d chats from the server", comment: "Chat history restored"), count), false)
        } catch {
            print("[ChatListScreen] Error loading chat history: \(error)")
            onShowToast?(ErrorMessageHelper.failureMessage(
                NSLocalizedString("Couldn't load chat history. Please try again.", comment: "Chat history restore failed"),
                for: error), true)
        }
    }
    
    // MARK: - Followings Loading
    
    private func loadFollowings() async {
        // Don't reload if we already have followings cached
        guard followingUsers.isEmpty else {
            print("[ChatListScreen] Followings already loaded, skipping reload")
            return
        }
        
        isLoadingFollowings = true
        
        // Try to get following IDs from cached appUser first (instant, no network call)
        var followingIds = hproseInstance.appUser.followingList ?? []
        
        // If cache is empty, fetch from server
        if followingIds.isEmpty {
            do {
                followingIds = try await hproseInstance.getListByType(
                    user: hproseInstance.appUser,
                    entry: .FOLLOWING
                )
                print("[ChatListScreen] Fetched \(followingIds.count) following IDs from server")
            } catch {
                print("[ChatListScreen] Error fetching followings from server: \(error)")
                await MainActor.run {
                    isLoadingFollowings = false
                }
                return
            }
        } else {
            print("[ChatListScreen] Using \(followingIds.count) cached following IDs")
        }
        
        guard !followingIds.isEmpty else {
            await MainActor.run {
                isLoadingFollowings = false
            }
            return
        }
        
        // Use singleton pattern - get users instantly from cache
        // Include ALL users, even without username (they'll be fetched)
        var users: [User] = []
        for userId in followingIds {
            let user = User.getInstance(mid: userId)
            users.append(user)
        }
        
        await MainActor.run {
            self.followingUsers = users
            self.isLoadingFollowings = false
        }
        
        // Refresh user data in background for all users to ensure data is fresh
        let instance = hproseInstance
        Task.detached(priority: .background) {
            for userId in followingIds {
                _ = try? await instance.fetchUser(userId)
            }
        }
    }
}

// MARK: - Followings List for Chat

struct FollowingsListForChat: View {
    let followingUsers: [User]
    let isLoadingFollowings: Bool
    let onSelectUser: ((User) -> Void)?
    
    var body: some View {
        VStack {
            if isLoadingFollowings {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if followingUsers.isEmpty {
                VStack(spacing: 20) {
                    Image(systemName: "person.2")
                        .font(.system(size: 48))
                        .foregroundColor(.gray)
                    Text(NSLocalizedString("No followings found", comment: "Empty followings list message"))
                        .font(.headline)
                        .foregroundColor(.gray)
                    Text(NSLocalizedString("Follow some users to start chatting", comment: "Empty followings instruction"))
                        .font(.caption)
                        .foregroundColor(.gray)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(followingUsers) { user in
                    FollowingRowForChat(user: user, onSelectUser: onSelectUser)
                }
                .listStyle(.plain)
            }
        }
    }
}

// Separate row view for better performance
struct FollowingRowForChat: View {
    let user: User
    let onSelectUser: ((User) -> Void)?
    
    var body: some View {
        // Only show the row if user data is already loaded (has username)
        if let username = user.username {
            if let onSelectUser = onSelectUser {
                Button(action: { onSelectUser(user) }) {
                    rowContent(username: username)
                }
                .buttonStyle(PlainButtonStyle())
            } else {
                NavigationLink(value: user.mid) {
                    rowContent(username: username)
                }
            }
        }
    }

    private func rowContent(username: String) -> some View {
        HStack {
            Avatar(user: user, size: 40)
            
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("\(user.name ?? "")@\(username)")
                        .font(.headline)
                        .foregroundColor(.primary)
                    Spacer()
                }
                
                if let profile = user.profile, !profile.isEmpty {
                    Text(profile)
                        .font(.body)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
            }
            
            Image(systemName: "message")
                .foregroundColor(.blue)
                .font(.system(size: 16, weight: .medium))
        }
        .padding(.vertical, 4)
    }
}

// Overrides the navigation bar's hairline divider only while this screen is
// the top of its stack, via the per-item appearance (UINavigationItem),
// rather than the global UINavigationBar.appearance() proxy in ThemeManager.
private struct NavigationBarShadowHider: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController {
        UIViewController()
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {
        DispatchQueue.main.async {
            guard let navigationBar = controller.navigationController?.navigationBar,
                  let topItem = controller.navigationController?.topViewController?.navigationItem,
                  let appearance = navigationBar.standardAppearance.copy() as? UINavigationBarAppearance else { return }
            appearance.shadowColor = .clear
            topItem.standardAppearance = appearance
            topItem.scrollEdgeAppearance = appearance
            topItem.compactAppearance = appearance
        }
    }
}

struct ChatSessionRow: View {
    let session: ChatSession
    @EnvironmentObject private var hproseInstance: HproseInstance
    @StateObject private var chatSessionManager = ChatSessionManager.shared
    
    // Initialize with cached singleton immediately (synchronous, instant)
    @State private var user: User
    @State private var isLoading = false
    
    init(session: ChatSession) {
        self.session = session
        // Get cached user singleton synchronously - this is instant and doesn't block
        _user = State(initialValue: User.getInstance(mid: session.receiptId))
    }
    
    var body: some View {
        NavigationLink(value: session.receiptId) {
            HStack(alignment: .center, spacing: 12) {
                // User Avatar - always show immediately from cached singleton
                Avatar(user: user, size: 44)
                
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        // Name and Handle on one line
                        if let username = user.username {
                            HStack(spacing: 0) {
                                Text(user.name ?? "")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundColor(.primary)
                                Text("@\(username)")
                                    .font(.system(size: 16, weight: .regular))
                                    .foregroundColor(.secondary)
                            }
                            .lineLimit(1)
                            .truncationMode(.tail)
                        } else {
                            HStack(spacing: 4) {
                                Text(NSLocalizedString("Loading...", comment: "Loading message"))
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundColor(.gray)
                                    .lineLimit(1)
                                if isLoading {
                                    ProgressView()
                                        .scaleEffect(0.7)
                                }
                            }
                        }
                        
                        Spacer()
                        
                        // Date
                        Text(formatDate(session.timestamp))
                            .font(.system(size: 14, weight: .regular))
                            .foregroundColor(.secondary)
                    }
                    
                    // Message preview
                    Text(getMessagePreview())
                        .font(.system(size: 16, weight: .regular))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.leading)
                }
                
                if session.hasNews {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 8, height: 8)
                }
            }
            .frame(height: 68)
        }
        // Zero out the system's own vertical row insets so our .frame(height:)
        // above is the row's actual height, not height-plus-system-padding.
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        .listRowSeparator(.hidden)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color(UIColor.separator.withAlphaComponent(0.6)))
                .frame(height: 0.5)
                .padding(.horizontal, 4)
        }
        .onAppear {
            // If user data is missing, fetch it in background and update the view
            if user.username == nil || user.baseUrl == nil {
                isLoading = true
                Task(priority: .userInitiated) {
                    // Fetch user data
                    if let freshUser = try? await hproseInstance.fetchUser(session.receiptId) {
                        await MainActor.run {
                            self.user = freshUser
                            self.isLoading = false
                        }
                    } else {
                        await MainActor.run {
                            self.isLoading = false
                        }
                    }
                }
            }
        }
    }
    
    private func getMessagePreview() -> String {
        let message = session.lastMessage
        if let preview = message.previewText(for: hproseInstance.appUser.mid) {
            return preview
        }
        let isFromCurrentUser = message.authorId == hproseInstance.appUser.mid
        return isFromCurrentUser ? NSLocalizedString("Message sent", comment: "Sent fallback") : NSLocalizedString("Message received", comment: "Received fallback")
    }
    
    private func formatDate(_ timestamp: TimeInterval) -> String {
        let date = Date(timeIntervalSince1970: timestamp)
        let calendar = Calendar.current
        let now = Date()
        
        if calendar.isDate(date, inSameDayAs: now) {
            let formatter = DateFormatter()
            formatter.timeStyle = .short
            return formatter.string(from: date)
        } else if calendar.isDate(date, equalTo: calendar.date(byAdding: .day, value: -1, to: now) ?? now, toGranularity: .day) {
            return NSLocalizedString("Yesterday", comment: "Yesterday label")
        } else {
            let formatter = DateFormatter()
            formatter.dateStyle = .short
            formatter.timeStyle = .none
            return formatter.string(from: date)
        }
    }
}

 

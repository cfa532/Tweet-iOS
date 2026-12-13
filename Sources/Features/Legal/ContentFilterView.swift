import SwiftUI

struct ContentFilterView: View {
    @ObservedObject var tweet: Tweet
    @Environment(\.dismiss) private var dismiss
    @StateObject private var appUser = HproseInstance.shared.appUser
    @EnvironmentObject private var hproseInstance: HproseInstance
    @State private var showToast = false
    @State private var toastMessage = ""
    @State private var toastType: ToastView.ToastType = .info
    @State private var showLoginSheet = false
    @State private var showBlockConfirmation = false
    
    @State private var blockUser = false

    private var blockUserDisplayName: String {
        if let username = tweet.author?.username?.trimmingCharacters(in: .whitespacesAndNewlines),
           !username.isEmpty {
            return "@\(username)"
        }
        if let name = tweet.author?.name?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            return name
        }
        return NSLocalizedString("this user", comment: "Fallback name in block confirmation")
    }
    
    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // Header
                    VStack(alignment: .leading, spacing: 8) {
                        Text(LocalizedStringKey("Content Filtering"))
                            .font(.largeTitle)
                            .fontWeight(.bold)
                        
                        Text(LocalizedStringKey("Control what content you see on your timeline"))
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal)
                    
                    // User-specific filters
                    VStack(alignment: .leading, spacing: 16) {
                        Text(LocalizedStringKey("User Actions"))
                            .font(.headline)
                            .padding(.horizontal)
                        
                        Toggle(LocalizedStringKey("Block this user"), isOn: $blockUser)
                            .padding()
                            .background(Color(.systemGray6))
                            .cornerRadius(10)
                            .padding(.horizontal)
                    }
                    
                    // Information section
                    VStack(alignment: .leading, spacing: 12) {
                        Text(LocalizedStringKey("How Content Filtering Works"))
                            .font(.headline)
                            .padding(.horizontal)
                        
                        VStack(alignment: .leading, spacing: 8) {
                            Label(LocalizedStringKey("Blocking users prevents them from interacting with you"), systemImage: "person.crop.circle.badge.xmark")
                        }
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding()
                        .background(Color(.systemGray6))
                        .cornerRadius(10)
                        .padding(.horizontal)
                    }
                }
                .padding(.bottom, 20)
            }
            .navigationBarTitleDisplayMode(.inline)
            .appNavigationBarItems(
                leading: Button(LocalizedStringKey("Cancel")) {
                    dismiss()
                },
                trailing: Button(LocalizedStringKey("Apply Filters")) {
                    showBlockConfirmation = true
                }
                .fontWeight(.semibold)
                .disabled(!blockUser)
            )
        }
        .overlay(
            // Toast message overlay
            VStack {
                Spacer()
                if showToast {
                    ToastView(message: toastMessage, type: toastType)
                        .padding(.bottom, 40)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.3), value: showToast)
        )
        .appSheet(isPresented: $showLoginSheet) {
            LoginView()
        }
        .alert(
            String(
                format: NSLocalizedString("Block %@?", comment: "Content filter block confirmation title"),
                blockUserDisplayName
            ),
            isPresented: $showBlockConfirmation
        ) {
            Button(NSLocalizedString("Block and Apply Filters", comment: "Confirm blocking from content filters"), role: .destructive) {
                applyFilters()
            }
            Button(NSLocalizedString("Cancel", comment: "Cancel content filter block"), role: .cancel) { }
        } message: {
            Text(
                String(
                    format: NSLocalizedString(
                        "Applying these filters will also block %@ and hide their posts.",
                        comment: "Content filter block confirmation message"
                    ),
                    blockUserDisplayName
                )
            )
        }
    }
    
    private func applyFilters() {
        guard !hproseInstance.appUser.isGuest else {
            showLoginSheet = true
            return
        }
        Task {
            do {
                try await hproseInstance.blockUser(userId: tweet.authorId)

                // Handle UI updates after successful backend call
                await MainActor.run {
                    // Remove blocked user from following list
                    if let followingList = hproseInstance.appUser.followingList {
                        hproseInstance.appUser.followingList = followingList.filter { $0 != tweet.authorId }
                        print("[ContentFilterView] Removed \(tweet.authorId) from following list")
                    }

                    // Remove all tweets from the blocked user from current views
                    NotificationCenter.default.post(
                        name: .tweetDeleted,
                        object: nil,
                        userInfo: ["blockedUserId": tweet.authorId]
                    )
                    print("[ContentFilterView] Posted notification to remove tweets from blocked user: \(tweet.authorId)")

                    toastMessage = NSLocalizedString("User blocked successfully", comment: "Block user success")
                    toastType = .success
                    showToast = true
                }


                // Dismiss after a short delay
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    dismiss()
                }
                
            } catch {
                await MainActor.run {
                    reportWriteFailure(NSLocalizedString("Failed to apply filters", comment: "Filter error"))
                }
            }
        }
    }
}

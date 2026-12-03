//
//  CommentMenu.swift
//  Tweet
//
//  Created by Tomás Hongo on 2025/6/6.
//

import SwiftUI

@available(iOS 16.0, *)
struct CommentMenu: View {
    @ObservedObject var comment: Tweet
    @ObservedObject var parentTweet: Tweet
    @Environment(\.dismiss) private var dismiss
    @StateObject private var appUser = HproseInstance.shared.appUser
    @EnvironmentObject private var hproseInstance: HproseInstance
    @State private var showAlert = false
    @State private var alertMessage = ""
    @State private var isDeleting = false
    @State private var showDeleteConfirmation = false

    private var canDeleteComment: Bool {
        comment.authorId == appUser.mid
            || parentTweet.authorId == appUser.mid
            || Gadget.isResearchAdminUser(appUser)
    }

    var body: some View {
        Menu {
            if canDeleteComment {
                Button(role: .destructive) {
                    showDeleteConfirmation = true
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                .disabled(isDeleting)
            }
        } label: {
            Image(systemName: "ellipsis")
                .foregroundColor(.secondary)
                .padding(12)
                .contentShape(Rectangle())
                // IMPROVED: Expand touch area using background (doesn't affect layout)
                .background(
                    Color.clear
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                )
        }
        .confirmationDialog(
            NSLocalizedString("Delete Comment?", comment: "Delete comment confirmation title"),
            isPresented: $showDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button(NSLocalizedString("Delete Comment", comment: "Confirm comment deletion"), role: .destructive) {
                isDeleting = true
                Task {
                    do {
                        try await deleteComment(comment)
                    } catch {
                        await MainActor.run {
                            alertMessage = String(format: NSLocalizedString("Failed to delete comment. %@", comment: ""), error.localizedDescription)
                            showAlert = true
                        }
                    }
                    isDeleting = false
                }
            }
            Button(NSLocalizedString("Cancel", comment: "Cancel comment deletion"), role: .cancel) { }
        } message: {
            Text(
                NSLocalizedString(
                    "This comment will be permanently deleted. This action cannot be undone.",
                    comment: "Delete comment confirmation message"
                )
            )
        }
        .alert(NSLocalizedString("Delete Comment", comment: "Delete comment alert title"), isPresented: $showAlert) {
            Button(NSLocalizedString("OK", comment: "OK button"), role: .cancel) { }
        } message: {
            Text(alertMessage)
        }
    }
    
    private func deleteComment(_ comment: Tweet) async throws {
        // Record the deletion before the optimistic removal, so comment pages still in
        // flight and the comments cache cannot put the row back.
        TweetDeletionRegistry.shared.markDeleted(comment.mid)
        TweetDetailCommentsCache.shared.removeComment(comment.mid, parentTweetId: parentTweet.mid)
        // Post notification for optimistic UI update
        NotificationCenter.default.post(
            name: .commentDeleted,
            object: nil,
            userInfo: ["comment": comment, "parentTweetId": parentTweet.mid]
        )
        await MainActor.run {
            parentTweet.commentCount = max(0, (parentTweet.commentCount ?? 1) - 1)
        }
        // Attempt actual deletion
        if let response = try? await hproseInstance.deleteComment(parentTweet: parentTweet, commentId: comment.mid),
           let count = response["count"] as? Int {
            // Update parent tweet's comment count
            await MainActor.run {
                parentTweet.commentCount = count
            }
        } else {
            // If deletion fails, undo every optimistic step above.
            TweetDeletionRegistry.shared.unmarkDeleted(comment.mid)
            TweetDetailCommentsCache.shared.restoreComment(comment, parentTweetId: parentTweet.mid)
            await MainActor.run {
                parentTweet.commentCount = (parentTweet.commentCount ?? 0) + 1
            }
            NotificationCenter.default.post(
                name: .commentRestored,
                object: nil,
                userInfo: ["comment": comment, "parentTweetId": parentTweet.mid]
            )
            throw NSError(domain: "CommentService", code: -1, userInfo: [NSLocalizedDescriptionKey: NSLocalizedString("Failed to delete comment", comment: "")])
        }
    }
}
